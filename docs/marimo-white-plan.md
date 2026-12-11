# marimo as a quadlet on white, wired to the local Strata model (plan v1, 2026-12-11)

STATUS: INSTALLED + DOOR LIVE 2026-12-11 — all §5 checks pass, incl. the
:8459 tailnet door (opened after owner set operator=px; health 200 with TLS
verified, noauth 303 to door-origin login). openai pkg was
already in the image (3.63.0). Boot-armed via inline [Install]; volumes
marimo-home + marimo-venv live; login discrimination verified (303 /auth/login
vs 303 /).

Goal: run a marimo notebook server (`marimo edit`) as a rootless Podman quadlet on
white.local, with its AI features (chat panel, cell edit, optional completion) and
notebook code pointed at the Strata model served on the same box
(`qwen4-35b-a3b-ud-q4_k_xl`, 524K ctx, PARALLEL=4 — the live `qwen4-q4` hawk profile).

Prior art check (inventory rule): the stack registry already has `notebook`
(services.json, host 3118) — that is JupyterLab + marimo-jupyter-extension,
ai-box only; white's live quadlet dir has no notebook unit. No conflict; this
plan is a native marimo server, white-only.

## 0. Home-tidiness contract (owner directive 2026-12-11)

Nothing in this install may create new stray paths in /home/px on white:
- state: podman named volumes only (`marimo-home`, `marimo-venv`) — land in
  `~/.local/share/containers/storage`, which is podman-owned tooling state;
- config + token: `~/.config/containers/config/marimo/` (stack convention);
- notebooks: `~/workspace/notebooks` (own git repo, mirrors the registry note);
- unit file: `~/.config/containers/systemd/marimo-white.container`.
No new top-level ~ dirs, no model weights in home beyond what already exists.
Scope note: tidiness governs ONLY the paths this work creates — pre-existing
content of white's home is out of scope and is not moved or cleaned by this plan.

## 1. The image (all resolved live 2026-12-11, same-session pins)

- Project: github.com/marimo-team/marimo (Apache-2.0). Latest release 0.26.1,
  published 2026-12-03T22:18:46Z (GitHub releases API, live).
- Chosen variant: `ghcr.io/marimo-team/marimo:0.26.1-sql` — marimo +
  `[recommended,lsp,sql]` extras plus data stack per docs "Prebuilt containers"
  page. Built on python:3.13-slim; uv 0.10.9 baked in (`/bin/uv`, `/bin/uvx`).
- Digest pin (amd64 platform child, from a live ghcr index probe; cross-verified
  against the GH packages page): `sha256:d076aed220539f63eecf4d249c5aa195ecb82cf380a5dc8655bd5ea6319e6136`
- Image size: 404 MB compressed, 12 layers (live manifest sum). Pre-pull anyway
  (background) — quadlet-managed pulls have a hard 5-min cap.
- Image config blob (live probe at the pin): NO ENTRYPOINT; default
  `Cmd = sh -c 'exec marimo edit --no-token -p $PORT --host $HOST'` with
  `PORT=8080 HOST=0.0.0.0`. **Trap: the stock image serves unauthenticated
  `marimo edit` — anyone who can reach the port runs Python on the host.** The
  quadlet MUST override `Exec=` (below). Confirmed also in Dockerfile
  `docker/Dockerfile` @ commit 9fcf34d6 (the OCI revision label of the pin).
- `USER appuser` (`useradd -m appuser`, Debian default uid/gid 1000),
  `WORKDIR /app`, venv at `/opt/venv`. white's px is uid 1000 → mount with
  `UserNS=keep-id:uid=1000,gid=1000` so the container user can read the 0600
  token/env files from the host config dir (rootless default mapping would not).
- `MARIMO_SKIP_UPDATE_CHECK=1` already baked in.

## 2. Files to create on white (live side)

### 2.1 ~/.config/containers/systemd/marimo-white.container

```ini
[Unit]
Description=marimo notebooks (white) — AI features bound to strata
Wants=ai.network.service
After=ai.network.service
After=strata-white.service

[Container]
ContainerName=systemd-marimo
Image=ghcr.io/marimo-team/marimo:0.26.1-sql@sha256:d076aed220539f63eecf4d249c5aa195ecb82cf380a5dc8655bd5ea6319e6136
Network=ai.network
UserNS=keep-id:uid=1000,gid=1000
RunInit=true
PublishPort=127.0.0.1:3119:8080/tcp
EnvironmentFile=%h/.config/containers/config/marimo/service.env
Volume=%h/.config/containers/config/marimo:/config:ro
Volume=%h/.config/containers/config/marimo/marimo.toml:/home/appuser/.config/marimo/marimo.toml
Volume=%h/workspace/notebooks:/app/notebooks
Volume=marimo-home:/home/appuser
Volume=marimo-venv:/opt/venv
# MUST replace the image's --no-token default. -q keeps the token out of logs.
Exec=marimo -q edit --host 0.0.0.0 --port 8080 --headless --token-password-file /config/marimo-token --allow-origins https://white.<TAILNET>.ts.net:8459
# (fill <TAILNET> with the real tailnet name at install time — never commit it)

[Service]
SuccessExitStatus=143
Restart=on-failure
RestartSec=15
TimeoutStartSec=300

# [Install] intentionally absent until first run is verified; then add it
# (boot-armed, matching the other white units).
```

Notes:
- `Exec=` replaces the whole CMD (there is no ENTRYPOINT to prepend to).
- Port 3119 chosen: 3118 is reserved in the stack registry for the Jupyter
  `notebook` slot; white's live `ss -ltn` had nothing on 31xx/8459. Door 8459 =
  next after white's existing 8458 (verified `tailscale serve status`).
- The rw bind of `marimo.toml` into the XDG location: marimo's Settings UI
  writes to the first existing config file in its search order
  (CWD `.marimo.toml` → parents → `~/.marimo.toml` → XDG); pre-seeding the XDG
  file makes UI edits persist to the host file (single file, no secrets inside —
  the key lives in env, referenced as `env:STRATA_API_KEY`). Env/CLI-supplied
  values, when set, cannot be overridden by the UI (docs "Configuration").
- `server.token_password(_file)` is trusted-config-only: workspace/notebook
  `.marimo.toml` files cannot set or strip auth (docs "Configuration" —
  Restrictions). Good against malicious repo config.

### 2.2 ~/.config/containers/config/marimo/ (mode 700)

- `marimo-token` — generated, mode 600, never printed:
  `openssl rand -base64 24 > ~/.config/containers/config/marimo/marimo-token`
- `service.env` — two entries:
  - `STRATA_API_KEY=<same value as strata>` — mirror without echoing, from the
    strata file (white's strata env names the key `API_KEY=`):
    `sed -n 's/^API_KEY=/STRATA_API_KEY=/p' ~/.config/containers/config/strata/service.env >> ~/.config/containers/config/marimo/service.env`
  - Optional notebook-code convenience (does NOT affect marimo's own AI config):
    `OPENAI_BASE_URL=http://systemd-strata:8080/v1` and
    `OPENAI_API_KEY=` mirrored like above, so `openai` SDK calls in notebooks
    just work.
- `marimo.toml`:

```toml
# marimo server config (white) — AI roles bound to the box-local Strata server.
# base_url MUST include /v1 (custom providers speak OpenAI chat-completions;
# the plain /v1/responses route is OpenAI-only). api_key MUST be the explicit
# env: reference — marimo does NOT fall back to OPENAI_API_KEY for custom
# providers (marimo#10431, maintainer-confirmed).
[ai]
mode = "agent"          # tool calls allowed; strata tool-calling verified live
max_tokens = 4000       # Qwen4 emits reasoning_content first; small budgets
                        # starve the visible answer (observed finish_reason=length)

[ai.models]
chat_model = "strata/qwen4-35b-a3b-ud-q4_k_xl"
edit_model = "strata/qwen4-35b-a3b-ud-q4_k_xl"
custom_models = ["strata/qwen4-35b-a3b-ud-q4_k_xl"]
# autocomplete_model intentionally unset — inline completion burns the 4
# serving slots interactively. Enable if wanted:
# autocomplete_model = "strata/qwen4-35b-a3b-ud-q4_k_xl"

[ai.custom_providers.strata]
base_url = "http://systemd-strata:8080/v1"
api_key = "env:STRATA_API_KEY"
```

### 2.3 Notebooks home

`mkdir -p ~/workspace/notebooks && git init ~/workspace/notebooks` (own git repo
convention, as the registry note for `notebook` already prescribes). marimo
notebooks are plain .py files — versionable.

## 3. Bring-up sequence on white

1. `mkdir -p ~/.config/containers/config/marimo && chmod 700 ...` + write the
   three files above (token 600).
2. Pre-pull: `podman pull ghcr.io/marimo-team/marimo:0.26.1-sql@sha256:d076...`
   (foreground ok at 404 MB; background if flaky Wi-Fi — actually white's Wi-Fi
   note: rsync was the slow path, HF fetch worked; fine).
3. `systemctl --user daemon-reload && systemctl --user start marimo-white`
4. Verify (see §5) — then add `[Install] WantedBy=default.target` inline to the
   unit file, `daemon-reload`. Linger already yes (probed).

## 4. Tailnet door (browser needs HTTPS; white serves LAN too?)

As px (operator rights already established on white — door 8458 exists; if this
returns "Access denied", Panos runs the sudo form):

```
tailscale serve --bg --https=8459 http://127.0.0.1:3119
# sudo fallback: sudo tailscale set --operator=px   (one-time), or
# sudo tailscale serve --bg --https=8459 http://127.0.0.1:3119
```

- `--bg` mandatory (without it serve blocks and never commits from scripts).
- App stays at the URL ROOT on its own port (least-breakage for marimo's
  WebSocket-heavy UI). The `--allow-origins` value above must exactly match the
  door origin, else WS handshakes are rejected.
- LAN-direct http is intentionally not opened (Wi-Fi box); if ever wanted, add
  `--allow-origins http://white.local:3119` to Exec.
- Login: open `https://white.<TAILNET>.ts.net:8459`, paste the token from
  `marimo-token` into the login page (also accepted as `?access_token=` or Basic
  auth password — docs Authentication).

## 5. Verification checklist (each with the exact probe)

1. Up: `curl -s http://127.0.0.1:3119/health` → 200 (health route used by the
   coolify/pethost community templates; confirm at runtime with
   `podman exec systemd-marimo curl -s localhost:8080/health` if the route moved).
2. Auth ON: `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3119/` →
   403/redirect to login, NOT the editor.
3. Door: `curl -sk https://white.<TAILNET>.ts.net:8459/health` from white
   itself (serve self-reach proven pattern on this fleet).
4. In-netns reach to strata:
   `podman exec systemd-marimo /opt/venv/bin/python -c "import urllib.request,os;print(urllib.request.urlopen('http://systemd-strata:8080/v1/models',timeout=5).status)"`
   → expect 401 (alias resolves, key required) then with the env key → 200.
5. `openai` package presence (marimo needs it for OpenAI-compatible providers):
   `podman exec systemd-marimo /opt/venv/bin/python -c "import openai;print(openai.__version__)"`.
   If missing: `podman exec systemd-marimo uv pip install --python /opt/venv openai`
   (lands in the marimo-venv volume; survives restarts, lost on image bump —
   revisit as a Containerfile overlay if it becomes a pattern).
6. End-to-end AI: browser → chat panel → ask a question that forces a tool call
   ("use a tool to compute 24*7"). Strata-side proof: hawkd/monitor request rows
   or `journalctl --user -u strata-white --since "-5 min"` traffic bump.
7. Notebook code: create notebook, cell with
   `openai.OpenAI()` (env-supplied base URL+key), `client.chat.completions.create(model="qwen4-35b-a3b-ud-q4_k_xl", ...)` → 200.
8. Persistence: restart unit → notebook listing survives (marimo-home +
   marimo-venv volumes + ~/workspace/notebooks bind).

## 6. Slot-capacity note (shared with everything else on white)

Strata white profile = 524K ctx, 4 slots. marimo adds: chat panel (1 request at
a time), edit_model refactors, optional completion. Concurrent heavy coding
sessions against white (hawk clients) will queue with the same 503/queue
behavior already measured (REPORT-2026-12-11). No dedicated slot reserved; keep
autocomplete off until proven needed.

## 7. Repo-side integration (ai-lab-quadlets / hawk) — deferred to implementation

Per the integration-points lesson, before merging add (mirroring the `notebook`
entry shape): services.json entry (`marimo`, host_port 3119, container_port
8080, bind 127.0.0.1, health /health, tier web, auth token, image
ghcr.io/marimo-team/marimo, image_digest the amd64 child above, boot true);
port-plan.md row; scripts/generate-secrets.sh marimo token block (mirror the
notebook/jupyter-token line at scripts/generate-secrets.sh:66);
tests/test-quadlet-policy.sh BOOT_OK if boot-armed. hawk registry entry only if
marimo should learn to switch alongside strata profiles — NOT required now.

## 8. Open questions for the owner

- Boot-tier: arm marimo at boot by default, or dormant (jupyter `notebook` is
  boot=false)? Assumed boot=true here (dev tool on a headless server), flip by
  deleting the `[Install]` stanza.
- Variant: `-sql` chosen (widest batteries incl. SQL/DuckDB). `-data` child
  digest resolved live too (sha256:c82b2226...) if SQL extras are unwanted;
  bare variant (sha256:0c2b0efd...) is smallest.

## Appendix — verification sources (every claim probed 2026-12-11)

| Claim | Probe |
| --- | --- |
| marimo 0.26.1 latest, 2026-12-03 | GitHub releases API `/releases/latest` |
| variants + python:3.13-slim base | docs.marimo.io/guides/deploying/prebuilt_containers/ |
| default CMD is `marimo edit --no-token` | image config blob via ghcr API at the pin + Dockerfile@9fcf34d raw |
| USER appuser uid1000, WORKDIR /app, PORT/HOST envs | same two sources |
| amd64 digest d076aed2... | ghcr token+index probe; matches GH packages page |
| 404 MB compressed | manifest layer-size sum |
| edit flags (--token-password-file, --allow-origins, --headless, -q) | docs.marimo.io/cli/ ; auth docs page |
| token login shapes (page / access_token / Basic) | docs.marimo.io/guides/deploying/authentication/ |
| config search order, trusted config, env pattern, UI-vs-env precedence | docs.marimo.io/guides/configuration/ |
| custom_providers + `env:` key syntax, /v1 requirement, chat-completions routing | docs.marimo.io/guides/configuration/llm_providers/; marimo#8597 (maintainer), #10431 (no implicit env fallback) |
| white: strata keyed (401), model id, tool_calls work, reasoning_content behavior | live curl on white:11434 with key from service.env |
| white: ai.network alias systemd-strata:8080, unit conventions (PublishPort loopback, SuccessExitStatus=143, [Install]) | live cat of strata-white/comfyui-white |
| white: 3119/8459 free, tailscale door 8458 exists, Linger=yes, px uid=1000 | live `ss -ltn`, `tailscale serve status`, `loginctl`, `id` |
| prior art: 'notebook' jupyter entry at 3118, white has no notebook unit | hawk + ai-lab-quadlets registry + live quadlet dir listing |
