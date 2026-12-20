# SiYuan on the quadlet stack — plan (deployed 2026-12-20)

Research + decision record for running SiYuan (siyuan-note/siyuan) as a tailnet
webapp whose built-in MCP server serves Hermes and the rest of the stack.
Full investigation with source-level evidence:
`~/workspace/research/siyuan-quadlet/RESEARCH.md` (private research dir; this
doc is the public-repo summary).

## Goal

One container serving the SiYuan web UI and its MCP endpoint, reachable from
the tailnet (browser + remote MCP clients) and from in-stack services
(Hermes containers, Concourse tasks, host processes), with secrets kept out of
the repo and the unit boot-armed.

## Owner decisions (2026-12-20)

1. Storage: named volume `siyuan-workspace` (not a bind mount).
2. Version policy: pin the stable line (v3.9.0 index digest), not 3.9.1 betas.
3. MCP consumers wired at deploy time: hermes-coding container AND native
   Hermes on this host (one `mcp_servers.siyuan` block each).
4. Boot tier: yes — `[Install] WantedBy=default.target`, registry `boot: true`.
5. Tool exposure policy: default allow-all. Rationale: the API token is a
   full-admin credential restricted to 0600 env files and trusted consumers
   anyway; SiYuan upgrades rename/add tools often and a stale policy silently
   hides tools from clients; tighten the per-tool exposure policy in SiYuan's
   AI settings only if an untrusted consumer ever appears.
6. Ports: host loopback 3125 -> container 6806; tailnet door :8458.
   (Initially 3109 — moved: the registry reserves 3109 for the dormant
   embeddings service; see the verification appendix.)

## Why no MCP sidecar

SiYuan's Go kernel ships an MCP server since the 3.8.x line: `kernel/mcp/`
registers POST/GET/DELETE `/mcp` (Streamable HTTP, official MCP Go SDK) on the
same HTTP port as the web UI, guarded by `CheckMCPAuth + CheckAdminRole`. A
valid API token grants the admin role (`kernel/model/session.go
authByAPIToken`), so `Authorization: Bearer <api-token>` is the whole client
auth story. The official Docker image bakes `ENV RUN_IN_CONTAINER=true`, which
is one of the two container signals the kernel checks (`kernel/util/path.go
isRunningInDockerContainer`) — so it binds 0.0.0.0:6806 under podman without
`.dockerenv`. Community sidecar MCP servers (mcp-siyuan et al.) exist but add
a second image to keep in step for zero capability gain.

## Architecture

```
browser / MCP client (tailnet) --> https://ai.<tailnet>.ts.net:8458
        (tailscale serve, TLS at tailscaled)      |
                                                  v
 hermes-coding container --http://systemd-siyuan:6806/mcp--> systemd-siyuan
 native hermes / host ----http://127.0.0.1:3125/mcp-------->  b3log/siyuan
 concourse tasks / windmill --in-network DNS-------------------->  :6806
```

- Quadlet: `quadlets/siyuan.container` — loopback-only PublishPort, named
  volume workspace, `EnvironmentFile=%h/.config/containers/config/siyuan/
  service.env`, `TZ=Europe/London`, no `Exec=` override (image CMD `["serve"]`
  is correct; the entrypoint appends `--workspace=` itself).
- Secrets: `config/siyuan/service.env.example` -> `generate-secrets.sh` mints
  `SIYUAN_ACCESS_AUTH_CODE` (lock-screen password). `SIYUAN_MCP_TOKEN` is
  kernel-issued: `scripts/siyuan-bootstrap.sh` sets it via
  `POST /api/system/loginAuth` + `POST /api/system/setAPIToken` (request
  shapes from the v3.9.0 apicontract sources), writes the canonical copy into
  `config/siyuan/service.env`, and mirrors it into
  `config/hermes-service/service.env` + `~/.hermes/.env` (hermes expands
  `${SIYUAN_MCP_TOKEN}` in config.yaml from the gateway environment).
- Rotation: `rotate-secrets.sh` rotates the access code (restarts the unit);
  the MCP token rotates via `siyuan-bootstrap.sh --rotate` (kernel + all
  copies in one operation), then restart the hermes consumers.
- Registry: `services.json` entry `siyuan` (tier web, boot true, auth
  password, stable digest pin). Boot allowlists: policy-test `BOOT_OK` +
  `[Install]` case list, install.sh UNITS + enable loop.

## Hermes wiring (the consumers)

```yaml
mcp_servers:
  siyuan:
    url: "http://systemd-siyuan:6806/mcp"   # native host: http://127.0.0.1:3125/mcp
    headers:
      Authorization: "Bearer ${SIYUAN_MCP_TOKEN}"
```

- hermes-coding: block appended to the container's `/opt/data/config.yaml`
  (no `mcp_servers` key existed before; append is duplicate-safe), token via
  hermes-service/service.env, unit restart applies.
- Native host: block added under the existing `mcp_servers:` mapping, token
  in `~/.hermes/.env`; live sessions pick it up via /reload-mcp or the next
  gateway restart.
- Verification that closed the loop at deploy time: MCP `initialize` +
  `tools/list` over streamable HTTP from inside the hermes-coding container
  with the Bearer token (HTTP 200, serverInfo SiYuan, non-empty tool list).

## Security posture

- The API token is a FULL-ADMIN key (delete notes, write workspace files,
  install plugins, purge snapshots). 0600 env files, tailnet-only door, never
  in the repo or argv.
- `/mcp` requires the admin role by design (source comment: stops reader/editor
  JWTs reaching admin primitives). Read-only mode would block MCP writes —
  not wanted here.
- Lock-screen password set from first boot: without it, non-loopback access
  is refused outright and loopback gets anonymous admin.
- SiYuan's opt-in MCP-OAuth mode (for public HTTPS deployments) stays off.
- Door is tailnet-only; 3125 publishes loopback only.

## Deploy steps (what was run on the ai box)

1. Repo edits (this commit): quadlet, secrets example, bootstrap script,
   registry entry, generator/rotator/installer/policy-test/port-plan wiring.
2. `scripts/generate-secrets.sh` -> `config/siyuan/service.env` (600).
3. Pre-pull the image (quadlet pulls carry a hard ~5 min timeout), then
   `scripts/render-units.sh siyuan`, `systemctl --user daemon-reload`, start.
4. `scripts/siyuan-bootstrap.sh` -> token issued + mirrored.
5. `tailscale serve --bg --https=8458 http://127.0.0.1:3125`.
6. Hermes wiring (both consumers) + restarts.
7. Acceptance: unit active; generator wants-link present (boot arming);
   door answers; token-authenticated API call; MCP initialize/tools-list from
   inside hermes-coding; `scripts/run-tests.sh` green.

## Verification appendix (probes behind every claim)

- v3.9.0 stable released 2026-12-10; v3.9.1-beta.7 published 2026-12-20 with
  further MCP tools (GitHub releases API). Docker Hub: 413 tags, current.
- Index digest for v3.9.0 resolved live from the Docker Hub registry API
  2026-12-20 (linux/amd64 child `sha256:75ceadd5...`); quadlet pins the index.
- `/mcp` routes + admin-role guard: `kernel/mcp/server.go` @ v3.9.0
  (POST/GET/DELETE `/mcp` -> CheckMCPAuth, CheckAdminRole, CheckReadonly).
- API token -> admin role + throttle: `kernel/model/session.go`
  `authByAPIToken` @ v3.9.0. Token empty by default: `kernel/conf/api.go`.
- loginAuth/setAPIToken request shapes: `kernel/apicontract/system.go` @
  v3.9.0 (`{"authCode": ..., "rememberMe": true}` / `{"token": ...}`).
- Container detection: `kernel/util/path.go` `isRunningInDockerContainer`
  (RUN_IN_CONTAINER env or /.dockerenv); `ENV RUN_IN_CONTAINER=true` in the
  repo Dockerfile; entrypoint PUID/PGID + su-exec: `kernel/entrypoint.sh`.
- Hermes `${VAR}` expansion reads plain `os.environ`: `hermes_cli/config.py
  _expand_env_vars` + `hermes_cli/config_env_refs.py _env_ref_lookup` in the
  pinned hermes-agent image (inspected inside systemd-hermes-coding).
- Ports: 3109 chosen at planning time from `ss -ltn` ALONE — that was wrong:
  the registry reserves 3109 for the dormant embeddings service (its live
  quadlet publishes 127.0.0.1:3109:8080; dormant services hold reservations
  without live sockets). Moved to 3125 the same day: free in registry
  host_port fields + every quadlet PublishPort + `ss -ltn` + vscode-pr marker
  files; outside the pre-owned 3100-3119 range, before the 3130-3135 vscode-pr
  pool; door 8458 retargeted, no data moved (named volume). Lesson: port
  precedence is registry + quadlets + sockets, never sockets alone.
- 8458 free at planning time; 3100-3119 is
  the stack's pre-owned loopback range (docs/port-plan.md).
- Live acceptance (2026-12-20, ai box): unit active; boot wants-link present;
  door 8458 answers over TLS; MCP initialize/tools-list 200 from inside
  hermes-coding; token-authenticated `/api/notebook/lsNotebooks` code 0.

## Out of scope

- SiYuan data sync / backup to Garage or s3-webdav (needs its own research).
- OIDC / MCP-OAuth (tailnet + token suffices).
- Public internet exposure (never).
- Note migration from existing corpora (the Docker build reportedly lacks
  Markdown import / some export formats — verify before any migration ask).