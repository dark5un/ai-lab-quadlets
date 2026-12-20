#!/usr/bin/env bash
# generate-secrets.sh — create the stack's secret-bearing env files from the
# repo's .example templates, straight into the runtime config dir. Existing
# files are kept (their secrets are live); --force regenerates them.
#
#   ./scripts/generate-secrets.sh [--force] [--with-hermes]
#
# Writes (dirs 700, files 600) under $AI_LAB_CONFIG_DIR
# (default ~/.config/containers/config):
#   open-webui/service.env       WEBUI_SECRET_KEY
#   llama-cpp/keys.txt           API key shared by every llama.cpp server
#   openviking/service.env       root API key (memory group)
#   honcho/service.env           DB password + JWT secret (memory group)
#   dufs/config.yaml + service.env  WebDAV px password (hashed + plaintext mirror)
#   s3-webdav/htpasswd + service.env  Garage-buckets WebDAV account (apr1
#                                hash + plaintext mirror) + mirrored GARAGE keys
#   vscode/service.env           VSCODE_CONNECTION_TOKEN (serve-web)
#   ragflow/service.env          doc-engine/metadata/object-store/cache
#                                passwords + admin bootstrap password (KB group)
#   ragflow/mysql.env            mysql SERVER root password (mirrors the
#                                client MYSQL_PASSWORD; separate file because
#                                the mysql entrypoint rejects MYSQL_USER=root)
#   kb-postgres/service.env      LightRAG DB password
#   lightrag/service.env         DB password mirror + strata/embeddings keys
#   kb-watcher/service.env       strata key copy; RAGFLOW_API_KEY stays empty
#                                until scripts/kb-bootstrap.sh fills it
#   windmill-postgres/service.env Windmill DB password
#   windmill/service.env         DATABASE_URL (mirrors the DB password) +
#                                SUPERADMIN_SECRET (bootstrap bearer token)
#   notebook/jupyter-token       notebook server auth token (FILE)
#   notebook/service.env         platform URLs; key copies filled by install.sh
#   ailab-api/service.env        AILAB_API_TOKEN (tailnet control API bearer)
#   forge/postgres.env           Forgejo DB password
#   forge/service.env            Forgejo secrets + tailnet URLs (DB password
#                                mirrored from forge/postgres.env)
#   s3/garage.toml               Garage rpc secret + admin/metrics tokens
#   concourse-postgres/service.env ATC DB password (db/user atc)
#   concourse/web.env            external URL + local-user passwords +
#                                DB password mirror
#   concourse/worker.env         non-secret TSA/DNS settings (copied as-is)
#   concourse/keys/              tsa_host_key, session_signing_key, worker_key
#                                (+ authorized_worker_keys); kept on --force
#                                (rotating them force-re-registers workers)
#   concourse/mcp.env            two MCP bearer tokens + Concourse credential
#                                mirrors from web.env (pipeline/agent users)
#   siyuan/service.env           SIYUAN_ACCESS_AUTH_CODE (generated); the
#                                SiYuan-ISSUED API token stays empty until
#                                scripts/siyuan-bootstrap.sh fills + mirrors it
#   hermes-service/service.env   only with --with-hermes (opt-in container)
# Strata's API key is created by install-strata.sh.
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
CONF="${AI_LAB_CONFIG_DIR:-${HOME}/.config/containers/config}"
FORCE=0 WITH_HERMES=0
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=1 ;;
        --with-hermes) WITH_HERMES=1 ;;
        *) printf 'Unknown option: %s (supported: --force --with-hermes)\n' "$arg" >&2; exit 2 ;;
    esac
done

rand_hex() { openssl rand -hex "${1:-32}"; }

want() {  # want <dst>: true when the file must be (re)generated
    [ ! -f "$1" ] || [ "$FORCE" = 1 ]
}

mkdir -p "$CONF"
chmod 700 "$CONF"

# Open WebUI session secret.
dst="$CONF/open-webui/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 32)/" \
        "$ROOT/config/open-webui/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# llama.cpp API key (LLAMA_ARG_API_KEY_FILE of every llama.cpp server).
dst="$CONF/llama-cpp/keys.txt"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    rand_hex 16 > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Grafana admin password (monitoring tier; GF_SECURITY_ADMIN_PASSWORD).
dst="$CONF/grafana/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if [ ! -f "$dst" ] && [ -f "$ROOT/config/grafana/service.env.example" ]; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 16)/" \
        "$ROOT/config/grafana/service.env.example" > "$dst"
    echo "  created $dst"
fi
chmod 600 "$dst"

# OpenViking root API key (server.root_api_key; install.sh renders it into
# ov.conf from the same file).
dst="$CONF/openviking/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 32)/" \
        "$ROOT/config/openviking/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Honcho (memory group): one DB password reused in POSTGRES_PASSWORD and in
# DB_CONNECTION_URI, plus the JWT signing secret. The strata/llama.cpp LLM
# keys are managed lines rewritten by install.sh.
dst="$CONF/honcho/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed -e "s/change-me-to-a-random-hex-string/$(rand_hex 16)/g" \
        -e "s/change-me-to-another-random-hex-string/$(rand_hex 32)/" \
        "$ROOT/config/honcho/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# dufs WebDAV (files tier): sha-512 hashed password for the px account in
# the mounted config.yaml; the plaintext lives only in dufs/service.env
# (DAV_PASSWORD) so clients can be configured. The hash never touches argv.
dst="$CONF/dufs/config.yaml"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    dav_pass="$(openssl rand -hex 16)"
    dav_hash="$(openssl passwd -6 "$dav_pass")"
    sed "s|change-me-to-a-random-hashed-password|$dav_hash|" \
        "$ROOT/config/dufs/config.yaml.example" > "$dst"
    printf 'DAV_USER=px\nDAV_PASSWORD=%s\n' "$dav_pass" > "$CONF/dufs/service.env"
    echo "  created $dst (user px; password in dufs/service.env, not printed)"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst" "$CONF/dufs/service.env"

# S3 WebDAV front (rclone serve webdav over Garage): apr1 htpasswd for the
# webdav account + Garage key pair mirrored from s3/service.env (one-key
# pattern, no separate bucket credentials). apr1 (openssl passwd -1) is the
# hash format rclone's htpasswd parser accepts (verified live 2026-11-10;
# dufs's sha-512-crypt is NOT).
dst="$CONF/s3-webdav/htpasswd"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    dav_pass="$(openssl rand -hex 16)"
    printf 'webdav:%s\n' "$(openssl passwd -1 "$dav_pass")" > "$dst"
    # awk -v (not sed): keys/passwords may contain regex-special characters.
    # s3/service.env is minted by pipeline-bootstrap.sh; when it does not
    # exist yet (fresh sandbox install order) leave the mirrors empty —
    # render-units/install re-runs the generator after the bootstrap.
    gk=""; gs=""
    if [ -f "$CONF/s3/service.env" ]; then
        gk=$(sed -n 's/^GARAGE_KEY_ID=//p' "$CONF/s3/service.env" | head -1)
        gs=$(sed -n 's/^GARAGE_SECRET=//p' "$CONF/s3/service.env" | head -1)
    fi
    awk -v pw="$dav_pass" -v gk="$gk" -v gs="$gs" \
        '{ if ($0 == "S3_WEBDAV_PASSWORD=change-me-to-a-random-hex-string") print "S3_WEBDAV_PASSWORD=" pw;
          else if ($0 == "RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID=") print "RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID=" gk;
          else if ($0 == "RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY=") print "RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY=" gs;
          else print }' \
        "$ROOT/config/s3-webdav/service.env.example" > "$CONF/s3-webdav/service.env"
    echo "  created $dst (user webdav; plaintext in s3-webdav/service.env, not printed)"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst" "$CONF/s3-webdav/service.env"

# VS Code Server (serve-web) connection token + strata BYOK key for the box.
dst="$CONF/vscode/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 16)/" \
        "$ROOT/config/vscode/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
# Copy the live strata key (created by install-strata.sh) into the vscode
# env when that line is empty/missing -- same pattern as sketchlab's
# STRATA_API_KEY. Never prints the value.
if [ -f "$CONF/strata/service.env" ] && ! grep -q '^STRATA_API_KEY=..' "$dst"; then
    sk=$(sed -n 's/^API_KEY=//p' "$CONF/strata/service.env" | head -1)
    if [ -n "$sk" ]; then
        if grep -q '^STRATA_API_KEY=' "$dst"; then
            # awk with -v, not sed: a key containing & or | would corrupt a
            # sed replacement (review finding #12). Generated keys are hex,
            # but these files are hand-editable.
            awk -v k="$sk" '/^STRATA_API_KEY=/{print "STRATA_API_KEY=" k; next} 1' "$dst" > "$dst.tmp" && mv "$dst.tmp" "$dst"
        else
            printf 'STRATA_API_KEY=%s\n' "$sk" >> "$dst"
        fi
        echo "  synced STRATA_API_KEY into $dst from config/strata/service.env"
    fi
fi
chmod 600 "$dst"

# ─── KB group (knowledge-base plan: ragflow / lightrag / watcher) ───────────
# One shared env feeds ragflow + its dependency servers; cross-file mirrors
# keep each server's own variable-name contract satisfied.
dst="$CONF/ragflow/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed -e "s/change-me-to-a-random-hex-string/$(rand_hex 16)/" \
        -e "s/change-me-to-another-random-hex-string/$(rand_hex 16)/" \
        -e "s/change-me-to-a-third-random-hex-string/$(rand_hex 16)/" \
        -e "s/change-me-to-a-fourth-random-hex-string/$(rand_hex 16)/" \
        -e "s/change-me-to-a-fifth-random-hex-string/$(rand_hex 16)/" \
        "$ROOT/config/ragflow/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
dst2="$CONF/ragflow/mysql.env"
if want "$dst2"; then
    mp=$(sed -n 's/^MYSQL_PASSWORD=//p' "$dst" | tail -1)
    awk -v p="$mp" '/^MYSQL_ROOT_PASSWORD=/{print "MYSQL_ROOT_PASSWORD=" p; next} 1' \
        "$ROOT/config/ragflow/mysql.env.example" > "$dst2"
    echo "  created $dst2 (mirrors ragflow MYSQL_PASSWORD)"
else
    echo "  kept    $dst2"
fi
chmod 600 "$dst" "$dst2"

dst="$CONF/kb-postgres/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 16)/" \
        "$ROOT/config/kb-postgres/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

dst="$CONF/lightrag/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    # same DB password as the kb-postgres server (separate file, one secret)
    pgpw=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$CONF/kb-postgres/service.env" | tail -1)
    awk -v p="$pgpw" '/^POSTGRES_PASSWORD=/{print "POSTGRES_PASSWORD=" p; next} 1' \
        "$ROOT/config/lightrag/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
# Empty API-key lines are filled from the live llama-cpp/strata secrets
# (same pattern as the vscode STRATA_API_KEY copy; never prints values).
# KB LLM slot = llama-cpp-4070ti router (Gemma 4): LLM_BINDING_API_KEY takes
# the shared llama-cpp key, not strata's.
if [ -f "$CONF/llama-cpp/keys.txt" ] && ! grep -q '^LLM_BINDING_API_KEY=..' "$dst"; then
    sk=$(head -1 "$CONF/llama-cpp/keys.txt" | tr -d ' \n')
    [ -n "$sk" ] && awk -v k="$sk" '/^LLM_BINDING_API_KEY=/{print "LLM_BINDING_API_KEY=" k; next} 1' "$dst" > "$dst.tmp" && mv "$dst.tmp" "$dst"
fi
if [ -f "$CONF/llama-cpp/keys.txt" ] && ! grep -q '^EMBEDDING_BINDING_API_KEY=..' "$dst"; then
    ek=$(head -1 "$CONF/llama-cpp/keys.txt" | tr -d ' \n')
    [ -n "$ek" ] && awk -v k="$ek" '/^EMBEDDING_BINDING_API_KEY=/{print "EMBEDDING_BINDING_API_KEY=" k; next} 1' "$dst" > "$dst.tmp" && mv "$dst.tmp" "$dst"
fi
chmod 600 "$dst"


dst="$CONF/kb-watcher/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    cp "$ROOT/config/kb-watcher/service.env.example" "$dst"
    echo "  created $dst (RAGFLOW_API_KEY filled by scripts/kb-bootstrap.sh)"
else
    echo "  kept    $dst"
fi
if [ -f "$CONF/strata/service.env" ] && ! grep -q '^STRATA_API_KEY=..' "$dst"; then
    sk=$(sed -n 's/^API_KEY=//p' "$CONF/strata/service.env" | head -1)
    [ -n "$sk" ] && awk -v k="$sk" '/^STRATA_API_KEY=/{print "STRATA_API_KEY=" k; next} 1' "$dst" > "$dst.tmp" && mv "$dst.tmp" "$dst"
fi
# KB_LLM_API_KEY: shared llama-cpp key (router-backed KB LLM slot, 2026-11-05)
if [ -f "$CONF/llama-cpp/keys.txt" ] && ! grep -q '^KB_LLM_API_KEY=..' "$dst"; then
    lk=$(head -1 "$CONF/llama-cpp/keys.txt" | tr -d ' \n')
    [ -n "$lk" ] && awk -v k="$lk" '/^KB_LLM_API_KEY=/{print "KB_LLM_API_KEY=" k; next} 1' "$dst" > "$dst.tmp" && mv "$dst.tmp" "$dst"
fi
# WM_API_TOKEN: Windmill agent token (completion hook -> f/kb/w1_discrepancy;
# created by scripts/windmill-bootstrap.sh)
if [ -f "$CONF/windmill/agent-token" ] && ! grep -q '^WM_API_TOKEN=..' "$dst"; then
    wt=$(head -1 "$CONF/windmill/agent-token" | tr -d ' \n')
    [ -n "$wt" ] && awk -v k="$wt" '/^WM_API_TOKEN=/{print "WM_API_TOKEN=" k; next} 1' "$dst" > "$dst.tmp" && mv "$dst.tmp" "$dst"
fi
chmod 600 "$dst"

# ─── automation group (Windmill: windmill-jupyter plan P0) ────────────────
dst="$CONF/windmill-postgres/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 16)/" \
        "$ROOT/config/windmill-postgres/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

dst="$CONF/windmill/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    # the password inside DATABASE_URL is the same secret as the
    # windmill-postgres server's (separate file, one secret - stack mirror rule)
    wmpw=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$CONF/windmill-postgres/service.env" | tail -1)
    sed -e "s|change-me-to-a-random-hex-string|$wmpw|" \
        -e "s/change-me-to-another-random-hex-string/$(rand_hex 32)/" \
        "$ROOT/config/windmill/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# ─── notebook server (windmill-jupyter plan P2) ───────────────────────────
# Server auth is a token FILE (jupyter ServerApp.token_file); the env file
# carries platform URLs + managed key copies (filled by install.sh from the
# owning services' secrets - never minted here).
dst="$CONF/notebook/jupyter-token"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    rand_hex 32 > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

dst="$CONF/notebook/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    cp "$ROOT/config/notebook/service.env.example" "$dst"
    echo "  created $dst (key copies filled by install.sh)"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Control API (ailab-api): bearer token for the tailnet door.
dst="$CONF/ailab-api/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed -e "s/change-me-to-a-random-hex-string$/$(rand_hex 32)/" \
        -e "s/change-me-to-a-second-random-hex-string/$(rand_hex 32)/" \
        "$ROOT/config/ailab-api/service.env.example" > "$dst"
    echo "  created $dst"
else
    # add newly-introduced keys to pre-existing files without rotating the rest
    if ! grep -q '^VSCODE_PR_SIGNING_SECRET=' "$dst"; then
        printf 'VSCODE_PR_SIGNING_SECRET=%s\n' "$(rand_hex 32)" >> "$dst"
        echo "  added VSCODE_PR_SIGNING_SECRET to $dst"
    fi
fi
chmod 600 "$dst"

# ─── SiYuan notes (web UI + built-in MCP server) ───────────────────────────
# SIYUAN_ACCESS_AUTH_CODE is generated here; SIYUAN_MCP_TOKEN is issued by the
# SiYuan kernel and filled (and mirrored to the hermes env files) by
# scripts/siyuan-bootstrap.sh — never generated here (kb-watcher RAGFLOW_API_KEY
# pattern: empty until the bootstrap writes it back).
dst="$CONF/siyuan/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 24)/" \
        "$ROOT/config/siyuan/service.env.example" > "$dst"
    echo "  created $dst (SIYUAN_MCP_TOKEN filled by scripts/siyuan-bootstrap.sh)"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Containerized Hermes gateway (opt-in; this host runs Hermes natively).
if [ "$WITH_HERMES" = 1 ]; then
    dst="$CONF/hermes-service/service.env"
    mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
    if want "$dst"; then
        sed -e "s/change-me-to-a-random-hex-string/$(rand_hex 16)/" \
            -e "s/change-me-to-another-random-hex-string/$(rand_hex 32)/" \
            "$ROOT/config/hermes-service/service.env.example" > "$dst"
        echo "  created $dst (dashboard password stored in this file)"
    else
        echo "  kept    $dst"
    fi
    chmod 600 "$dst"
fi

# ─── pipeline group (agentic-pipeline plan) ────────────────────────────────
# Concourse CI + Garage S3 + Forgejo + the concourse-mcp bridge. Tailnet
# FQDNs are resolved live from `tailscale status --json` (never committed:
# public-repo hygiene); placeholders in the templates survive only if the
# node has no tailscale at generation time.
ts_fqdn="$(tailscale status --json 2>/dev/null \
    | python3 -c 'import sys,json;print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null || true)"
ts_base="${ts_fqdn#*.}"   # tailnet domain, e.g. <name>.ts.net

# Forgejo DB sidecar (server env: keep foreign vars OUT of postgres files).
dst="$CONF/forge/postgres.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 16)/" \
        "$ROOT/config/forge/postgres.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Forgejo app env: SECRET_KEY (64 hex) + admin bootstrap password + the
# DB password mirror + tailnet URLs.
dst="$CONF/forge/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    fpw=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$CONF/forge/postgres.env" | tail -1)
    sed -e "s|^FORGEJO__security__SECRET_KEY=.*|FORGEJO__security__SECRET_KEY=$(rand_hex 32)|" \
        -e "s|^FORGEJO__database__PASSWD=.*|FORGEJO__database__PASSWD=${fpw}|" \
        -e "s|^FORGEJO_ADMIN_PASSWORD=.*|FORGEJO_ADMIN_PASSWORD=$(rand_hex 16)|" \
        -e "s|<node-tailnet-fqdn>|${ts_fqdn:-<node-tailnet-fqdn>}|" \
        -e "s|<tailnet>|${ts_base:-<tailnet>}|g" \
        "$ROOT/config/forge/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Garage config (single node): rpc secret + admin/metrics tokens.
dst="$CONF/s3/garage.toml"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed -e "s|rpc_secret = \"change-me-to-a-random-hex-string\"|rpc_secret = \"$(rand_hex 32)\"|" \
        -e "s|admin_token = \"change-me-to-another-random-hex-string\"|admin_token = \"$(rand_hex 32)\"|" \
        -e "s|metrics_token = \"change-me-to-a-third-random-hex-string\"|metrics_token = \"$(rand_hex 32)\"|" \
        "$ROOT/config/s3/garage.toml.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Concourse ATC DB sidecar.
dst="$CONF/concourse-postgres/service.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    sed "s/change-me-to-a-random-hex-string/$(rand_hex 16)/" \
        "$ROOT/config/concourse-postgres/service.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Concourse web: DB password mirror + two local users (pipeline = main team,
# agent = restricted MCP-team) + external URL from the live tailnet.
dst="$CONF/concourse/web.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    cpw=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$CONF/concourse-postgres/service.env" | tail -1)
    sed -e "s|^CONCOURSE_POSTGRES_PASSWORD=.*|CONCOURSE_POSTGRES_PASSWORD=${cpw}|" \
        -e "s|pipeline:change-me-to-another-random-hex-string|pipeline:$(rand_hex 16)|" \
        -e "s|agent:change-me-to-a-third-random-hex-string|agent:$(rand_hex 16)|" \
        -e "s|<tailnet>|${ts_base:-<tailnet>}|" \
        "$ROOT/config/concourse/web.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Concourse worker: no secrets (paths + DNS settings only).
dst="$CONF/concourse/worker.env"
mkdir -p "$(dirname "$dst")"; chmod 700 "$(dirname "$dst")"
if want "$dst"; then
    cp "$ROOT/config/concourse/worker.env.example" "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"

# Concourse key trio (official generating-keys roles). Generated once;
# --force deliberately does NOT rotate them (worker re-registration churn;
# rotate by hand with the plan's keygen block + a worker restart).
# ALL THREE are RSA in PEM (-m pem), verified live 2026-11-10 against
# concourse-ci.org/docs/install/generating-keys ("components use RSA keys")
# and flag/private_key.go (jwt.ParseRSAPrivateKeyFromPEM: PKCS#1/#8 PEM only;
# modern ssh-keygen defaults to the OPENSSH format which Concourse rejects;
# ed25519 fails outright).
kdir="$CONF/concourse/keys"
mkdir -p "$kdir"; chmod 700 "$kdir"
if [ ! -f "$kdir/tsa_host_key" ]; then
    ssh-keygen -q -t rsa -m pem -C '' -f "$kdir/tsa_host_key" -N ''
    echo "  created $kdir/tsa_host_key(.pub)"
fi
if [ ! -f "$kdir/session_signing_key" ]; then
    ssh-keygen -q -t rsa -m pem -C '' -f "$kdir/session_signing_key" -N ''
    echo "  created $kdir/session_signing_key(.pub)"
fi
if [ ! -f "$kdir/worker_key" ]; then
    ssh-keygen -q -t rsa -m pem -C '' -f "$kdir/worker_key" -N ''
    echo "  created $kdir/worker_key(.pub)"
fi
cp -f "$kdir/worker_key.pub" "$kdir/authorized_worker_keys"
chmod 600 "$kdir"/*

# MCP bridge: two static bearer tokens (Hermes-grade vs in-pipeline
# low-privilege) + the Concourse credential mirrors from web.env.
dst="$CONF/concourse/mcp.env"
if want "$dst"; then
    ppw=$(sed -n 's/^CONCOURSE_ADD_LOCAL_USER=pipeline:\([^,]*\),.*/\1/p' "$CONF/concourse/web.env" | tail -1)
    apw=$(sed -n 's/^CONCOURSE_ADD_LOCAL_USER=[^,]*,agent:\(.*\)$/\1/p' "$CONF/concourse/web.env" | tail -1)
    sed -e "s|^MCP_TOKEN_HERMES=.*|MCP_TOKEN_HERMES=$(rand_hex 32)|" \
        -e "s|^MCP_TOKEN_PIPELINE=.*|MCP_TOKEN_PIPELINE=$(rand_hex 32)|" \
        -e "s|^CONCOURSE_PASSWORD=.*|CONCOURSE_PASSWORD=${ppw}|" \
        -e "s|^CONCOURSE_LOWPRIV_PASSWORD=.*|CONCOURSE_LOWPRIV_PASSWORD=${apw}|" \
        "$ROOT/config/concourse/mcp.env.example" > "$dst"
    echo "  created $dst"
else
    echo "  kept    $dst"
fi
chmod 600 "$dst"
