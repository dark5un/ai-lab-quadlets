#!/usr/bin/env bash
# install.sh — install the ai-lab-quadlets stack on THIS host (Arch, RTX 5090 +
# RTX 4070 Ti, rootless podman). Idempotent: re-running changes nothing that
# is already in place.
#
#   ./install.sh [--no-images] [--rebuild] [--with-deepseek-harness] [--with-hermes]
#
#   --no-images              skip pulling/building images (configs + units only)
#   --rebuild                rebuild the locally built images
#   --with-deepseek-harness  also deploy the opt-in DeepSeek Harness (dsh)
#   --with-hermes            also deploy the opt-in Hermes gateway container
#                            (this host runs Hermes natively; normally not wanted)
#
# Nothing is started, and nothing is enabled at boot EXCEPT the boot tier:
# monitoring (prometheus, exporters, logs AND grafana), the files tier (dufs
# WebDAV, s3-webdav, syncthing), the control plane (ailab-api), sketchlab,
# the pipeline group (forge, forge-postgres, s3, concourse-web/worker/
# postgres/mcp), the vscode dev box, comfyui-4070ti and siyuan (web tier,
# notes + MCP, 2026-12-20). GPU boot is limited
# to the two card-disjoint units (strata-5090-1m on the 5090, comfyui-4070ti
# on the 4070 Ti). Everything else starts on demand:
# `scripts/ai-lab start <name>` or the AI Lab bar widget.
set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REG="$ROOT/services.json"
CONF="${HOME}/.config/containers/config"
QUADLET_DIR="${HOME}/.config/containers/systemd"
DATA="${HOME}/.local/share"

NO_IMAGES=0 REBUILD=0 WITH_DSH=0 WITH_HERMES=0
for arg in "$@"; do
    case "$arg" in
        --no-images) NO_IMAGES=1 ;;
        --rebuild) REBUILD=1 ;;
        --with-deepseek-harness) WITH_DSH=1 ;;
        --with-hermes) WITH_HERMES=1 ;;
        -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $arg (see --help)" >&2; exit 2 ;;
    esac
done

say() { printf '\n== %s\n' "$*"; }

# ─── 1. Prerequisites ────────────────────────────────────────────────────────
say "1/6 prerequisites"
for cmd in podman nvidia-smi python3 openssl systemctl hostnamectl; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "  ! missing command: $cmd" >&2; exit 1; }
done
[ "$(podman info --format '{{.Host.Security.Rootless}}')" = true ] || { echo "  ! podman is not rootless" >&2; exit 1; }
GPUS="$(nvidia-smi --query-gpu=name --format=csv,noheader)"
for card in "RTX 5090" "RTX 4070 Ti"; do
    grep -q "$card" <<<"$GPUS" || { echo "  ! nvidia-smi does not list the $card; this installer is for the 5090 + 4070 Ti host" >&2; exit 1; }
done
echo "  ✓ podman $(podman --version | awk '{print $3}') rootless; GPUs: $(paste -sd, <<<"$GPUS")"
command -v hf >/dev/null 2>&1 && echo "  ✓ hf (Hugging Face CLI)" \
    || echo "  ~ hf not installed (needed by hf-download): sudo pacman -S python-huggingface-hub"

# ─── 2. Configs ──────────────────────────────────────────────────────────────
say "2/6 configs in $CONF"
umask 077
mkdir -p "$CONF"; chmod 700 "$CONF"

# Legacy layout: llama.cpp/ + llama.cpp-research/ (generator output). Keep
# only the API key, under the new name.
if [ -f "$CONF/llama.cpp/keys.txt" ] && [ ! -f "$CONF/llama-cpp/keys.txt" ]; then
    mkdir -p "$CONF/llama-cpp"; chmod 700 "$CONF/llama-cpp"
    mv "$CONF/llama.cpp/keys.txt" "$CONF/llama-cpp/keys.txt"
    chmod 600 "$CONF/llama-cpp/keys.txt"
    echo "  moved llama.cpp/keys.txt -> llama-cpp/keys.txt"
fi
if [ -f "$CONF/llama-cpp/keys.txt" ]; then
    for legacy in llama.cpp llama.cpp-research; do
        [ -d "$CONF/$legacy" ] || continue
        rm -rf "${CONF:?}/$legacy"
        echo "  removed legacy $legacy/ (old generated service.env/presets.ini, no models)"
    done
fi
# Build markers whose image is gone, and template copies an older installer
# deployed (the repo's .example files are the only templates).
[ -f "$CONF/.comfyui-cu130-built" ] && { rm -f "$CONF/.comfyui-cu130-built"; echo "  removed stale .comfyui-cu130-built"; }
if [ -f "$CONF/.deepseek-harness-built" ] && ! podman image exists localhost/deepseek-harness:0.1.2-rc.1; then
    rm -f "$CONF/.deepseek-harness-built"; echo "  removed stale .deepseek-harness-built"
fi
while IFS= read -r -d '' ex; do
    rm -f "$ex"; echo "  removed deployed template ${ex#"$CONF"/}"
done < <(find "$CONF" -name '*.example' -print0)

AI_LAB_CONFIG_DIR="$CONF" "$ROOT/scripts/generate-secrets.sh" \
    $([ "$WITH_HERMES" = 1 ] && echo --with-hermes)

# Non-secret configs: copy each repo template once; the deployed copy is
# the user's to edit afterwards.
copy_examples() {  # copy_examples <svc>
    local svc="$1" ex dst
    mkdir -p "$CONF/$svc"; chmod 700 "$CONF/$svc"
    for ex in "$ROOT/config/$svc"/*.example; do
        [ -f "$ex" ] || continue
        dst="$CONF/$svc/$(basename "${ex%.example}")"
        if [ ! -f "$dst" ]; then
            install -m 600 "$ex" "$dst"; echo "  created $svc/$(basename "$dst")"
        fi
        chmod 600 "$dst"
    done
}
for svc in llama-cpp-5090 llama-cpp-4070ti llama-cpp-both sketchlab grafana \
           ragflow lightrag kb-postgres kb-watcher \
           windmill windmill-postgres notebook; do copy_examples "$svc"; done
# KB group runtime files (not secret templates): the mysql init script and
# the kvrocks config renderer are bind-mounted by their quadlets from here.
for f in init.sql kvrocks-entrypoint.sh; do
    [ -f "$CONF/ragflow/$f" ] || install -m 600 "$ROOT/config/ragflow/$f" "$CONF/ragflow/$f"
done
# notebook runtime file (non-secret; pins the token file into jupyter config)
[ -f "$CONF/notebook/jupyter_server_config.py" ] || \
    install -m 600 "$ROOT/config/notebook/jupyter_server_config.py" "$CONF/notebook/jupyter_server_config.py"

# Strata: image (if missing) + its units (5 variants + coder) + service.env with the key.
say "3/6 strata (scripts/install-strata.sh)"
AI_LAB_NO_RELOAD=1 "$ROOT/scripts/install-strata.sh" | sed 's/^/  /'

# Project Maya: units + per-context configs, only when the maya checkout with
# its installed base configs is here (maya setup is run by hand; see README).
if [ -f "$HOME/src/project-maya/maya-maya-s24.json" ] && [ -f "$HOME/src/project-maya/maya-maya-s-v2-iq2_xxs.json" ]; then
    say "3/6 maya (scripts/install-maya.sh)"
    "$ROOT/scripts/install-maya.sh" | sed 's/^/  /'
else
    echo "  maya: skipped (no ~/src/project-maya base configs; run maya setup first, then scripts/install-maya.sh)"
fi

# Managed lines, rewritten on every run from the live keys (values never printed).
set_kv() {  # set_kv <file> <KEY> <value>
    python3 - "$@" <<'EOF'
import os, sys
path, key, val = sys.argv[1:4]
lines = open(path).read().splitlines() if os.path.exists(path) else []
out, done = [], False
for ln in lines:
    if ln.startswith(key + "="):
        if not done:
            out.append(f"{key}={val}"); done = True
        continue
    out.append(ln)
if not done:
    out.append(f"{key}={val}")
tmp = path + ".tmp"
with open(tmp, "w") as f:
    f.write("\n".join(out) + "\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
EOF
}
env_get() { sed -n "s/^$2=//p" "$1" | tail -1; }
STRATA_KEY="$(env_get "$CONF/strata/service.env" API_KEY)"
LLAMA_KEY="$(grep -v '^#' "$CONF/llama-cpp/keys.txt" | grep -m1 . || true)"
[ -n "$STRATA_KEY" ] && [ -n "$LLAMA_KEY" ] || { echo "  ! strata or llama.cpp key missing" >&2; exit 1; }
HOST_LOCAL="$(hostnamectl --static).local"

OW="$CONF/open-webui/service.env"
set_kv "$OW" WEBUI_URL "http://${HOST_LOCAL}:3100"
set_kv "$OW" CORS_ALLOW_ORIGIN "http://${HOST_LOCAL}:3100"
set_kv "$OW" OPENAI_API_BASE_URLS "http://systemd-strata:8080/v1;http://systemd-strata-coder:8080/v1;http://systemd-llama-cpp-5090:8080/v1;http://systemd-llama-cpp-4070ti:8080/v1;http://systemd-llama-cpp-both:8080/v1"
set_kv "$OW" OPENAI_API_KEYS "${STRATA_KEY};${STRATA_KEY};${LLAMA_KEY};${LLAMA_KEY};${LLAMA_KEY}"
set_kv "$OW" ENABLE_PERSISTENT_CONFIG false
# OTLP metrics push straight into Prometheus (plan D5): no collector,
# metrics only, HTTP exporter (grpc is the default and Prometheus does
# not accept it). Prometheus runs at boot (D1) so pushes rarely drop.
set_kv "$OW" ENABLE_OTEL true
set_kv "$OW" ENABLE_OTEL_METRICS true
set_kv "$OW" ENABLE_OTEL_TRACES false
set_kv "$OW" ENABLE_OTEL_LOGS false
set_kv "$OW" OTEL_METRICS_OTLP_SPAN_EXPORTER http
set_kv "$OW" OTEL_METRICS_EXPORTER_OTLP_ENDPOINT "http://systemd-prometheus:9090/api/v1/otlp/v1/metrics"
set_kv "$OW" OTEL_SERVICE_NAME open-webui
set_kv "$OW" OTEL_METRICS_EXPORT_INTERVAL_MILLIS 15000
echo "  open-webui: 5 backends (strata, strata-coder, llama-cpp-5090/4070ti/both), URL http://${HOST_LOCAL}:3100, OTLP -> prometheus"
set_kv "$CONF/sketchlab/service.env" STRATA_API_KEY "$STRATA_KEY"
echo "  sketchlab: /v1 proxy key = strata key"
# KB LLM slot runs on the llama-cpp-4070ti router (owner directive
# 2026-11-05): lightrag's LLM/embedding keys and kb-watcher's KB_LLM_API_KEY
# are managed copies of the shared llama.cpp key.
[ -f "$CONF/lightrag/service.env" ] && {
    set_kv "$CONF/lightrag/service.env" LLM_BINDING_API_KEY "$LLAMA_KEY"
    set_kv "$CONF/lightrag/service.env" EMBEDDING_BINDING_API_KEY "$LLAMA_KEY"
    echo "  lightrag: LLM+embedding keys = llama.cpp shared key"
}
[ -f "$CONF/kb-watcher/service.env" ] && {
    set_kv "$CONF/kb-watcher/service.env" KB_LLM_API_KEY "$LLAMA_KEY"
    echo "  kb-watcher: KB_LLM_API_KEY = llama.cpp shared key"
}
# Windmill completion hook (plan windmill-jupyter P1): WM_API_TOKEN is a
# managed copy of the agent token created by windmill-bootstrap.sh.
[ -f "$CONF/kb-watcher/service.env" ] && [ -f "$CONF/windmill/agent-token" ] && {
    set_kv "$CONF/kb-watcher/service.env" WM_API_TOKEN "$(head -1 "$CONF/windmill/agent-token" | tr -d ' \n')"
    echo "  kb-watcher: WM_API_TOKEN = Windmill agent token"
}
# Notebook server (windmill-jupyter plan P2): platform key COPIES for kernels,
# each mirrored from its owning service's secret (never re-minted).
[ -f "$CONF/notebook/service.env" ] && {
    [ -f "$CONF/llama-cpp/keys.txt" ] && \
        set_kv "$CONF/notebook/service.env" KB_ROUTER_KEY "$(head -1 "$CONF/llama-cpp/keys.txt" | tr -d ' \n')"
    [ -f "$CONF/kb-watcher/service.env" ] && {
        set_kv "$CONF/notebook/service.env" RAGFLOW_API_KEY "$(sed -n 's/^RAGFLOW_API_KEY=//p' "$CONF/kb-watcher/service.env" | tail -1)"
        set_kv "$CONF/notebook/service.env" LIGHTRAG_API_KEY "$(sed -n 's/^LIGHTRAG_API_KEY=//p' "$CONF/kb-watcher/service.env" | tail -1)"
    }
    [ -f "$CONF/windmill/agent-token" ] && \
        set_kv "$CONF/notebook/service.env" WM_AGENT_TOKEN "$(head -1 "$CONF/windmill/agent-token" | tr -d ' \n')"
    echo "  notebook: platform key copies mirrored"
}
# Memory group (plan ~/Documents/plans/ai-memory-services-plan.md):
# OpenViking + Honcho on CPU. ov.conf is re-rendered from the template with
# the LIVE keys on every run (values never printed); honcho's LLM key lines
# are managed the same way.
OV_ROOT="$(env_get "$CONF/openviking/service.env" OPENVIKING_ROOT_API_KEY)"
[ -n "$OV_ROOT" ] || { echo "  ! openviking root key missing (scripts/generate-secrets.sh)" >&2; exit 1; }
mkdir -p "$DATA/ai-lab/openviking" && chmod 700 "$DATA/ai-lab/openviking"  # first-run render target (dirs step runs later)
tmp="$DATA/ai-lab/openviking/ov.conf.tmp"
# the template header is shell comments; strip them (the entrypoint json.loads
# the file, comments are fatal) and substitute the live keys.
sed -e "/^#/d" -e "s|__ROOT_API_KEY__|$OV_ROOT|" -e "s|__STRATA_API_KEY__|$STRATA_KEY|" \
    -e "s|__LLAMA_CPP_KEY__|$LLAMA_KEY|" "$ROOT/config/openviking/ov.conf.example" > "$tmp"
chmod 600 "$tmp"; mv "$tmp" "$DATA/ai-lab/openviking/ov.conf"
echo "  openviking: ov.conf rendered (root key; strata VLM; bge-m3 embeddings)"
HC="$CONF/honcho/service.env"
if [ -f "$HC" ]; then
    set_kv "$HC" LLM_OPENAI_API_KEY "$STRATA_KEY"
    set_kv "$HC" EMBEDDING_API_KEY "$LLAMA_KEY"
    echo "  honcho: strata LLM + llama.cpp embedding keys (managed lines)"
if ! ls "$DATA"/ai-lab/embeddings/models/*/*.gguf >/dev/null 2>&1; then
    echo "  ~ embeddings: no GGUF under ~/.local/share/ai-lab/embeddings/models/<id>/ - first start crash-loops until:" >&2
    echo "    hf download ggml-org/bge-m3-Q8_0-GGUF bge-m3-q8_0.gguf --local-dir ~/.local/share/ai-lab/embeddings/models/bge-m3" >&2
fi
fi
DSH="$CONF/deepseek-harness/service.env"
if [ "$WITH_DSH" = 1 ] || [ -f "$DSH" ]; then
    # An existing dsh env holds copies of both keys: keep them current (key
    # rotation) even without --with-deepseek-harness; only the flag creates it.
    mkdir -p "$(dirname "$DSH")"; chmod 700 "$(dirname "$DSH")"
    [ -f "$DSH" ] || printf '# DeepSeek Harness. DSH_PORT: dsh binds 127.0.0.1:<port> (Network=host).\nDSH_PORT=3105\n' > "$DSH"
    set_kv "$DSH" STRATA_API_KEY "$STRATA_KEY"
    set_kv "$DSH" LLAMA_CPP_API_KEY "$LLAMA_KEY"
    echo "  deepseek-harness: strata + llama.cpp keys"
fi
if [ "$WITH_DSH" = 1 ]; then
    DSH_SETTINGS="$DATA/deepseek-harness/settings.yaml"
    if [ ! -f "$DSH_SETTINGS" ]; then
        mkdir -p "$(dirname "$DSH_SETTINGS")"
        install -m 600 "$ROOT/config/deepseek-harness/settings.yaml.example" "$DSH_SETTINGS"
        echo "  created $DSH_SETTINGS"
    fi
fi
umask 022

# ─── 4. Units ────────────────────────────────────────────────────────────────
say "4/6 units in $QUADLET_DIR"
UNITS=(ai llama-cpp-5090 llama-cpp-4070ti llama-cpp-both comfyui-5090 comfyui-4070ti rizzo open-webui sketchlab hyperframes docling-cpu docling-4070ti prometheus grafana node-exporter gpu-exporter podman-exporter blackbox-exporter victorialogs fluent-bit embeddings openviking honcho-database honcho-api honcho-deriver dufs s3-webdav syncthing vscode ragflow ragflow-elasticsearch ragflow-mysql ragflow-minio ragflow-kvrocks ragflow-nats kb-postgres lightrag kb-watcher kb-analysis windmill-postgres windmill-server windmill-worker notebook ailab-api forge forge-postgres s3 concourse-web concourse-worker concourse-postgres concourse-mcp max-face max-bridge maxface siyuan)
[ "$WITH_DSH" = 1 ] && UNITS+=(deepseek-harness)
[ "$WITH_HERMES" = 1 ] && UNITS+=(hermes)
"$ROOT/scripts/render-units.sh" "${UNITS[@]}"
# Deployed units are pinned to the registry image_digest (the repo template
# keeps the readable tag; the runtime inode gets name@sha256). Security gate:
# digest pinning recorded but never applied was a SHOULD finding.
python3 - "$REG" "$QUADLET_DIR" <<'PY'
import json, sys, pathlib, re
reg, qd = sys.argv[1], pathlib.Path(sys.argv[2])
for s in json.load(open(reg))["services"]:
    dg = s.get("image_digest")
    if not dg:
        continue
    p = qd / (s["name"] + ".container")
    if not p.is_file():
        continue
    txt = p.read_text()
    new = re.sub(r"(?m)^Image=" + re.escape(s["image"]) + r"\s*$", "Image=" + dg, txt)
    if new != txt:
        p.write_text(new)
        print("  pinned %s -> digest" % s["name"])
    else:
        cur=[l.split("=",1)[1].strip() for l in txt.splitlines() if l.startswith("Image=")]
        if cur and not any(c == dg or c == s["image"] for c in cur):
            print("  ! %s: Image=%s differs from registry image %s; left unpinned" % (s["name"], cur[0], s["image"]))
PY

LEGACY=(llama-cpp-main llama-cpp-research llama-cpp-cpu comfyui comfyui-cpu strata caddy)
[ "$WITH_DSH" = 1 ] || LEGACY+=(deepseek-harness)
[ "$WITH_HERMES" = 1 ] || LEGACY+=(hermes)
for f in "$QUADLET_DIR"/llama-cpp-extra-*.container; do
    [ -f "$f" ] && LEGACY+=("$(basename "$f" .container)")
done
for name in "${LEGACY[@]}"; do
    [ -f "$QUADLET_DIR/$name.container" ] || continue
    systemctl --user stop "$name.service" 2>/dev/null || true
    rm -f "$QUADLET_DIR/$name.container"
    echo "  removed legacy $name.container"
done
# podman 6 makes every quadlet wait for podman-user-wait-network-online, which
# times out on Arch: the stack is local-only, so mask it (uninstall unmasks).
systemctl --user mask podman-user-wait-network-online.service >/dev/null 2>&1 || true
systemctl --user reset-failed podman-user-wait-network-online.service >/dev/null 2>&1 || true
# podman-exporter reads the user podman socket: it must be enabled.
systemctl --user enable --now podman.socket >/dev/null 2>&1 || true
# Monitoring configs are generated from services.json (registry = source of truth).
python3 "$ROOT/scripts/render-prometheus.py" | sed 's/^/  /'
# Project Maya serves JSON-only /metrics: the relay turns it into text for
# node-exporter's textfile collector (a pure read; it never starts a model).
# Same gate as the maya block above: without the ~/src/project-maya base
# configs there is nothing on :11440 to read, so the relay units are not
# installed and the 15 s timer is not armed (owner directive 2026-11-15).
if [ -f "$HOME/src/project-maya/maya-maya-s24.json" ] && [ -f "$HOME/src/project-maya/maya-maya-s-v2-iq2_xxs.json" ]; then
    install -m 644 "$ROOT/services/maya-metrics-relay.service" "$HOME/.config/systemd/user/"
    install -m 644 "$ROOT/services/maya-metrics-relay.timer" "$HOME/.config/systemd/user/"
    systemctl --user enable --now maya-metrics-relay.timer >/dev/null 2>&1 || true
    echo "  ✓ maya-metrics-relay.timer (15 s, only while maya is installed)"
else
    echo "  maya-relay: skipped (no ~/src/project-maya base configs)"
fi
# KB group (knowledge-base plan): the units stay dormant; the nightly ingest
# is driven by this plain user timer activating the quadlet-generated
# kb-watcher.service (podman 6.1 quadlets have no native [Timer] section).
install -m 644 "$ROOT/services/kb-watcher.timer" "$HOME/.config/systemd/user/"
systemctl --user enable --now kb-watcher.timer >/dev/null 2>&1 || true
echo "  ✓ kb-watcher.timer (nightly ~03:30, wakes the KB group on demand)"
# Boot tier (owner directive 2026-11-15): monitoring units INCLUDING grafana
# (the dashboards must answer after a reboot), the files tier (dufs,
# s3-webdav, syncthing: no GPU, headless box, access must never gap while the
# owner is at the Mac), sketchlab (always-available diagramming SPA,
# 2026-11-05), the control plane (ailab-api: the Mac menu-bar widget must
# always reach the stack, 2026-11-10), the pipeline group (forge +
# forge-postgres, s3, concourse-web/worker/postgres/mcp), the vscode dev box
# and comfyui-4070ti. The GPU boot pair sits on disjoint cards (strata-5090-1m
# on the 5090, comfyui-4070ti on the 4070 Ti); Conflicts= lines still stop
# either when another variant takes over its card.
# Units whose templates carry no [Install] (pipeline group, vscode,
# comfyui-4070ti, grafana) are armed with a boot.conf drop-in; the quadlet
# generator merges it and materializes the default.target wants link.
for u in grafana vscode comfyui-4070ti forge forge-postgres s3 \
         concourse-web concourse-worker concourse-postgres concourse-mcp; do
    mkdir -p "$QUADLET_DIR/$u.container.d"
    printf '[Install]\nWantedBy=default.target\n' > "$QUADLET_DIR/$u.container.d/boot.conf"
done
for u in prometheus node-exporter gpu-exporter podman-exporter blackbox-exporter victorialogs fluent-bit strata-5090-1m dufs s3-webdav syncthing sketchlab ailab-api grafana vscode comfyui-4070ti forge forge-postgres s3 concourse-web concourse-worker concourse-postgres concourse-mcp siyuan; do
    systemctl --user enable "$u.service" >/dev/null 2>&1 || true
done
systemctl --user daemon-reload
echo "  ✓ daemon-reload (boot tier enabled at boot: monitoring incl. grafana, files, pipeline, strata-5090-1m, vscode, comfyui-4070ti, siyuan)"

# ─── 5. Data dirs ────────────────────────────────────────────────────────────
say "5/6 data dirs"
mkdir -p "$DATA"/llama.cpp/cards/{5090,4070ti,both} "$DATA"/comfyui "$DATA"/sketchlab "$DATA"/rizzo
mkdir -p "$DATA"/prometheus "$DATA"/victorialogs "$DATA"/node-exporter/textfile
# Memory group data dirs (create BEFORE first start: statfs pitfall). The
# embeddings dir is separate from the llama.cpp card dirs on purpose.
mkdir -p "$DATA"/ai-lab/embeddings/models "$DATA"/ai-lab/openviking "$DATA"/ai-lab/honcho-database
# V05.4: the door gateway writes one directory per meeting here (uplink.wav, downlink.wav).
mkdir -p "$DATA"/ai-lab/recordings
# files tier: syncthing config/db home + the user-editable ignore list for
# the shared home folder (created once; afterwards the user's to edit).
mkdir -p "$DATA"/syncthing
if [ ! -f "$HOME/.stignore" ]; then
    install -m 644 "$ROOT/config/syncthing/stignore.example" "$HOME/.stignore"
    echo "  created ~/.stignore (syncthing home-folder excludes)"
fi
chmod 700 "$DATA"/ai-lab/embeddings "$DATA"/ai-lab/embeddings/models "$DATA"/ai-lab/openviking "$DATA"/ai-lab/honcho-database
[ "$WITH_HERMES" = 1 ] && mkdir -p "$DATA"/hermes-service
echo "  ✓ ~/.local/share/{llama.cpp/cards/{5090,4070ti,both},comfyui,sketchlab,rizzo,prometheus,victorialogs,node-exporter/textfile}"
mkdir -p "${HOME}/.local/bin"
for tool in ai-lab:scripts/ai-lab hf-download:scripts/hf-download.sh; do
    ln -sfn "$ROOT/${tool#*:}" "${HOME}/.local/bin/${tool%%:*}"
done
echo "  ✓ ~/.local/bin/ai-lab, ~/.local/bin/hf-download -> repo scripts"

# ─── 6. Images ───────────────────────────────────────────────────────────────
say "6/6 images"
if [ "$NO_IMAGES" = 1 ]; then
    echo "  skipped (--no-images)"
else
    IMAGES=(open-webui llama-cpp comfyui rizzo sketchlab hyperframes docling memory dufs syncthing)
    [ "$WITH_DSH" = 1 ] && IMAGES+=(deepseek-harness)
    [ "$WITH_HERMES" = 1 ] && IMAGES+=(hermes)
    "$ROOT/scripts/build-images.sh" $([ "$REBUILD" = 1 ] && echo --rebuild) "${IMAGES[@]}" \
        || echo "  ! some images are missing (see above); their services will not start until built"
fi

# ─── Summary ─────────────────────────────────────────────────────────────────
say "deployed (none started, none at boot)"
python3 - "$REG" "$QUADLET_DIR" <<'EOF'
import json, os, sys
reg, qdir = json.load(open(sys.argv[1])), sys.argv[2]
print(f"  {'SERVICE':<18} {'PORT':<16} {'CARD':<7} AUTH")
for s in reg["services"]:
    if os.path.exists(os.path.join(qdir, s["unit"].replace(".service", ".container"))):
        print(f"  {s['name']:<18} {s['bind'] + ':' + str(s['host_port']):<16} {s.get('gpu', '-'):<7} {s['auth']}")
EOF
cat <<EOF

Start/stop on demand (GPU rules applied by scripts/gpu-arbiter.py):
  ai-lab start <name>   |  ai-lab strata 5090|5090-524k|5090-1m|4070ti|both|duo|off  |  ai-lab status
  or the AI Lab bar widget (plugin/ailab).
Models for llama.cpp: hf-download <repo> <quant> --card 5090|4070ti|both
EOF
