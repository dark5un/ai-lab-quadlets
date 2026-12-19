#!/usr/bin/env python3
"""
refresh-presets.py — Regenerate the per-model section of llama.cpp presets.ini
with HARDWARE-FITTED context sizes, leaving the [*] global block untouched.

KV sizing is validated against live llama-server allocations:
  atom        = 2 * n_head_kv * head_dim * bpe(cache)
  linear_layers = n_layer / interval     (full_attention_interval or sliding_window_pattern)
  KV bytes(ct) = atom * linear_layers * ct   [+ Llama-4 SWA constant]
Checked exact: Qwen3.8 atom=1152B -> 144MiB@8k; Muse atom=288B -> 29.25MiB@8k.

Per-model ctx = min( hardware_max_ctx, n_ctx_train ) capped by a VRAM safety margin
so a loaded model leaves GPU headroom for the desktop.

Usage:
  refresh-presets.py [--models-dir DIR] [--gpu IDX] [--reserve N] [--margin PCT]
                     [--presets FILE] [--write]
  (default: dry-run, prints proposed config)

Models live one per subdir of ~/.local/share/llama.cpp/cards/<card>/ (hardlinks
made by hf-download); the subdir name is the router's model id and the preset
section name. The largest file in a subdir supplies the numbers (or a file
given by --model PATH targets one). --card both sizes for the layer split over
both cards: VRAM = the sum of both cards, --reserve held back on each.
"""

import argparse
import glob
import os
import struct
import subprocess
import sys

SZ = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8}
CACHE_BPE = {"f16": 2.0, "f32": 4.0, "q8_0": 34 / 32, "q4_0": 18 / 32}


# ── GGUF metadata (no deps) ────────────────────────────────────────────────
class GGUF:
    def __init__(self, path):
        self.meta = {}
        with open(path, "rb") as f:
            assert f.read(4) == b"GGUF"
            struct.unpack("<I", f.read(4))
            struct.unpack("<Q", f.read(8))
            nkv = struct.unpack("<Q", f.read(8))[0]
            for _ in range(nkv):
                klen = struct.unpack("<Q", f.read(8))[0]
                key = f.read(klen).decode("utf-8", "replace")
                self.meta[key] = self._val(f)

    def _val(self, f):
        t = struct.unpack("<I", f.read(4))[0]
        if t == 8:
            l = struct.unpack("<Q", f.read(8))[0]
            return f.read(l).decode("utf-8", "replace")
        if t == 9:
            at = struct.unpack("<I", f.read(4))[0]
            cnt = struct.unpack("<Q", f.read(8))[0]
            o = []
            for _ in range(cnt):
                if at == 8:
                    l = struct.unpack("<Q", f.read(8))[0]
                    o.append(f.read(l).decode("utf-8", "replace"))
                else:
                    o.append(self._plain(f, at))
            return o
        return self._plain(f, t)

    def _plain(self, f, t):
        m = {
            0: ("<B", 1),
            1: ("<b", 1),
            2: ("<H", 2),
            3: ("<h", 2),
            4: ("<I", 4),
            5: ("<i", 4),
            6: ("<f", 4),
            7: ("<?", 1),
            10: ("<Q", 8),
            11: ("<q", 8),
            12: ("<d", 8),
        }
        if t in m:
            fmt, sz = m[t]
            return struct.unpack(fmt, f.read(sz))[0]
        raise ValueError(t)


class ModelInfo:
    def __init__(self, path):
        g = GGUF(path)
        self.path = path
        self.meta = g.meta
        self.arch = g.meta.get("general.architecture", "?")
        self.name = g.meta.get("general.name") or os.path.basename(
            os.path.dirname(path)
        )
        self.ft = g.meta.get("general.file_type")
        a = self.arch + "."
        self.n_layer = int(g.meta.get(f"{a}block_count", 0) or 0)
        hc = (g.meta.get(f"{a}attention.head_count_kv")
              or g.meta.get(f"{a}attention.head_count") or 0)
        pat = g.meta.get(f"{a}attention.sliding_window_pattern", 0)
        # Hybrid per-layer models (e.g. gemma4): head_count_kv and the
        # sliding-window pattern are per-layer ARRAYS, and sliding layers
        # use their own key/value dims (key_length_swa/value_length_swa).
        self.hybrid = None
        if isinstance(hc, list) and isinstance(pat, list):
            k_full = int(g.meta.get(f"{a}attention.key_length", 0) or 0)
            v_full = int(g.meta.get(f"{a}attention.value_length", 0) or k_full)
            k_swa = int(g.meta.get(f"{a}attention.key_length_swa", 0) or k_full)
            v_swa = int(g.meta.get(f"{a}attention.value_length_swa", 0) or v_full)
            self.hybrid = [(int(n), bool(s), k_full, v_full, k_swa, v_swa)
                           for n, s in zip(hc, pat)]
            self.n_head_kv = max(int(x) for x in hc) or 0
            self.hd_k = k_full
        elif isinstance(hc, list):
            # per-layer KV heads without a sliding pattern (nemochonk DSA:
            # sparse layers keep 0 kv heads; only dense layers carry KV).
            k_full = int(g.meta.get(f"{a}attention.key_length", 0) or 0)
            self.n_head_kv = max(int(x) for x in hc) or 0
            self.hd_k = k_full
            self.kv_layers = [int(x) for x in hc]
        else:
            self.n_head_kv = int(hc or 0)
            self.hd_k = int(
                g.meta.get(f"{a}attention.key_length", 0)
                or g.meta.get(f"{a}attention.head_count", 0)
                or 0
            )
        self.n_ctx_train = int(
            g.meta.get(f"{a}context_length", 0) or g.meta.get(f"{a}ctx_length", 0) or 0
        )
        self.interval = int(g.meta.get(f"{a}full_attention_interval", 0) or 0)
        swp_raw = g.meta.get(f"{a}attention.sliding_window_pattern", 0)
        self.sw_pattern = 0 if isinstance(swp_raw, list) else int(swp_raw or 0)
        self.sw_win = int(g.meta.get(f"{a}attention.sliding_window", 0) or 0)
        crit = self.interval or self.sw_pattern or 1
        self.linear_layers = (self.n_layer // crit) if crit > 1 else self.n_layer
        if self.hybrid:
            self.linear_layers = sum(1 for _, s, *_ in self.hybrid if not s)
        if getattr(self, "kv_layers", None):
            # per-layer heads folded into the atom override below
            self.linear_layers = 1
        self.bytes = os.path.getsize(path)

    def atom(self, cache):
        if getattr(self, "kv_layers", None):
            return sum(2 * h * self.hd_k for h in self.kv_layers) * CACHE_BPE[cache]
        return 2 * self.n_head_kv * self.hd_k * CACHE_BPE[cache]

    def max_ctx(self, cache, vram_mib, reserve_mib):
        bpe = CACHE_BPE[cache]
        if self.hybrid:
            lin = sum(n * (kf + vf) for n, s, kf, vf, ks, vs in self.hybrid
                      if not s) * bpe
            swa = 0
            if self.sw_win > 0:
                swa = sum(n * (ks + vs) for n, s, kf, vf, ks, vs in self.hybrid
                          if s) * bpe * self.sw_win
            avail = (vram_mib - reserve_mib) * 1024 * 1024 - self.bytes - swa
            return max(0, int(avail // lin)) if lin > 0 else 0
        atom = self.atom(cache)
        linear_bpt = atom * self.linear_layers
        swa = 0
        if self.sw_pattern > 1 and self.sw_win > 0:
            sl = self.n_layer - self.linear_layers
            if sl > 0:
                swa = sl * atom * self.sw_win
        avail = (vram_mib - reserve_mib) * 1024 * 1024 - self.bytes - swa
        return max(0, int(avail // linear_bpt)) if linear_bpt > 0 else 0


def round_down(ctx):
    return (ctx // 2048) * 2048


def card_index(card):
    """nvidia-smi index of a card (matched by name, never by position)."""
    want = {"5090": "RTX 5090", "4070ti": "RTX 4070 Ti"}[card]
    out = subprocess.run(["nvidia-smi", "--query-gpu=index,name", "--format=csv,noheader"],
                         capture_output=True, text=True, check=False).stdout
    for line in out.splitlines():
        idx, _, name = line.partition(",")
        if want in name:
            return int(idx)
    sys.exit(f"refresh-presets: no {want} in nvidia-smi")


def gpu_label(idx=0):
    out = subprocess.run(
        ["nvidia-smi", "-L"], capture_output=True, text=True, check=False
    ).stdout.splitlines()
    if idx < len(out):
        return out[idx].split(":")[0]
    return f"GPU {idx}"


def gpu_vram(idx=0):
    out = (
        subprocess.run(
            ["nvidia-smi", "--query-gpu=memory.total", "--format=csv,noheader"],
            capture_output=True,
            text=True,
            check=False,
        )
        .stdout.strip()
        .splitlines()
    )
    return int(out[idx].replace(" MiB", ""))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--models-dir", default=None,
                    help="default: ~/.local/share/llama.cpp/cards/<card>")
    ap.add_argument("--card", choices=("5090", "4070ti", "both"), default=os.environ.get("LLAMA_CARD", "5090"),
                    help="llama.cpp server to size for: llama-cpp-5090, -4070ti or -both")
    ap.add_argument("--gpu", type=int, default=None,
                    help="nvidia-smi index (default: the --card's card, found by name)")
    ap.add_argument("--cache", default="q4_0", choices=sorted(CACHE_BPE))
    ap.add_argument(
        "--reserve",
        type=int,
        default=2048,
        help="fixed MiB held back (CUDA ctx, desktop)",
    )
    ap.add_argument(
        "--margin", type=float, default=0.10, help="fraction of max_ctx held back"
    )
    ap.add_argument("--presets", default=None,
                    help="default: ~/.config/containers/config/llama-cpp-<card>/presets.ini")
    ap.add_argument("--write", action="store_true")
    ap.add_argument(
        "--model", help="target a single gguf path instead of the whole dir"
    )
    args = ap.parse_args()
    if args.presets is None:
        args.presets = os.path.expanduser(
            f"~/.config/containers/config/llama-cpp-{args.card}/presets.ini")
    if args.models_dir is None:
        args.models_dir = os.path.expanduser(f"~/.local/share/llama.cpp/cards/{args.card}")
    if args.card == "both" and args.gpu is None:
        idxs = [card_index("5090"), card_index("4070ti")]
        vram = sum(gpu_vram(i) for i in idxs)
        args.reserve *= len(idxs)
        gname = " + ".join(gpu_label(i) for i in idxs)
    else:
        if args.gpu is None:
            args.gpu = card_index(args.card)
        vram = gpu_vram(args.gpu)
        gname = gpu_label(args.gpu)
    if args.model:
        files = [args.model]
    else:
        files = sorted(glob.glob(os.path.join(args.models_dir, "*", "*.gguf")))
        # mmproj projectors ride along with a model; they are not models.
        files = [f for f in files if not os.path.basename(f).lower().startswith("mmproj")]
    if not files:
        print(f"no models under {args.models_dir}: per-model sections cleared")

    # One model per directory. A split model's metadata lives in its first
    # part (-00001-of-N); its weight bytes are the sum of every part.
    by_dir = {}
    for p in files:
        by_dir.setdefault(os.path.dirname(p), []).append(p)
    picks = []
    for d, ps in sorted(by_dir.items()):
        firsts = [p for p in ps if "-00001-of-" in os.path.basename(p)]
        rep = sorted(firsts)[0] if firsts else max(ps, key=os.path.getsize)
        weight = sum(os.path.getsize(p) for p in ps) if firsts else os.path.getsize(rep)
        picks.append((rep, weight))

    entries = []
    print(
        f"{gname}  VRAM={vram}MiB reserve={args.reserve}MiB margin={int(args.margin * 100)}%"
    )
    for p, weight in picks:
        mi = ModelInfo(p)
        mi.bytes = weight
        hard = mi.max_ctx(args.cache, vram, args.reserve)
        if hard <= 0:
            # weights alone exceed VRAM: only viable with KV offload to CPU.
            # fit math cannot size ctx from VRAM; start at a modest floor.
            ctx = round_down(min(mi.n_ctx_train or 262144, 262144))
            kind = "kv-offload floor"
        elif mi.n_ctx_train and mi.n_ctx_train <= hard:
            ctx = round_down(mi.n_ctx_train)  # train-bound: model's native context
            kind = "train-capped"
        else:
            ctx = round_down(
                int(hard * (1 - args.margin))
            )  # vram-bound: leave headroom
            kind = "vram-bound"
        entries.append((mi, ctx, hard, kind))
        print(
            f"  {os.path.basename(os.path.dirname(p)):42s} {mi.name:20s} "
            f"ctx={ctx:>7,} (hardmax={hard:>8,} train={mi.n_ctx_train or '-':,} [{kind}]) "
            f"[{os.path.basename(p)}]"
        )

    # ── build output, preserving [*] and hand-written per-model extras ──────
    # ctx-size is ours (recomputed every refresh); every other key/line inside
    # a model section (sampling, chat-template-kwargs, ...) is hand-written
    # and carried over verbatim. Sections whose model is gone are dropped.
    with open(args.presets) as fh:
        cur = fh.read()
    lines = cur.rstrip().split("\n")
    cut = None
    for i, ln in enumerate(lines):
        if ln.lstrip().startswith(";") and "Per-model overrides" in ln:
            cut = i  # drop this line and everything after
            break
    head = "\n".join(lines[:cut]).rstrip() if cut is not None else cur.rstrip()
    extras = {}  # section name -> preserved body lines (no ctx-size, no ours)
    sec, buf = None, []
    for ln in lines[cut + 1:] if cut is not None else []:
        s = ln.strip()
        if s.startswith("[") and s.endswith("]"):
            if sec:
                extras[sec] = buf
            sec, buf = s[1:-1], []
        elif sec is not None:
            if "ctx-size" in s and not s.startswith(";"):
                continue  # recomputed below
            if s.startswith(";") and "computed: hardmax=" in s:
                continue  # our annotation line
            buf.append(ln)
    if sec:
        extras[sec] = buf
    out = head + "\n"
    out += "\n; ─── Per-model overrides (AUTO-REFRESHED by refresh-presets.py) ──\n"
    for mi, ctx, hard, kind in entries:
        rel = os.path.basename(
            os.path.dirname(mi.path)
        )  # models dir name == router alias
        out += f"\n[{rel}]\n"
        out += f"ctx-size = {ctx}\n"
        out += f"; computed: hardmax={hard} train={mi.n_ctx_train or 'n/a'} linear={mi.linear_layers}L atom={mi.atom(args.cache):.0f}B ({args.cache})\n"
        for ln in extras.get(rel, []):
            out += ln + "\n"
    out += "\n"
    if args.write:
        with open(args.presets, "w") as fh:
            fh.write(out)
        print(f"\nWROTE {args.presets}")
    else:
        print("\n=== proposed presets.ini (dry-run) ===")
        print(out)


if __name__ == "__main__":
    main()
