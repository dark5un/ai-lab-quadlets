#!/usr/bin/env bash
# siyuan-bootstrap.sh — set the SiYuan API token (the kernel issues it; it is
# empty on a fresh workspace) and mirror it to every MCP consumer. Idempotent.
#
#   ./scripts/siyuan-bootstrap.sh           # fill SIYUAN_MCP_TOKEN when empty
#   ./scripts/siyuan-bootstrap.sh --rotate  # issue a NEW token, update all copies
#
# Does (request shapes verified against v3.9.0 sources, deployed 2026-12-20):
#   1. waits for the siyuan loopback port to answer
#   2. POST /api/system/loginAuth {"authCode": <lock-screen code>,
#      "rememberMe": true} -> session cookie. With an access code set, loopback
#      alone does NOT authorize most routes, so the code must establish a
#      session first (setAPIToken requires the admin role).
#   3. POST /api/system/setAPIToken {"token": <generated>} with the cookie.
#      The API token grants RoleAdministrator, which is what /mcp requires.
#   4. writes SIYUAN_MCP_TOKEN into config/siyuan/service.env (canonical copy)
#   5. mirrors it into config/hermes-service/service.env + ~/.hermes/.env when
#      those files exist (hermes mcp_servers.siyuan headers expand
#      ${SIYUAN_MCP_TOKEN} from the gateway's environment / dotenv).
#
# The token is a FULL-ADMIN key (delete notes, write workspace files, install
# plugins). Rotate = this script with --rotate: it updates kernel + all copies
# in ONE operation (stack rotation rule), then restart the consumers:
#   systemctl --user restart hermes-coding   (container reads its env at start)
#   native hermes: new sessions pick ~/.hermes/.env up; a running gateway
#   needs /reload-mcp or a restart.
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
CONF="${AI_LAB_CONFIG_DIR:-${HOME}/.config/containers/config}"
B="http://127.0.0.1:3125"
ROTATE=0
[ "${1:-}" = "--rotate" ] && ROTATE=1
[ $# -gt 0 ] && [ "$ROTATE" = 0 ] && { echo "usage: siyuan-bootstrap.sh [--rotate]" >&2; exit 2; }

ENVF="$CONF/siyuan/service.env"
[ -f "$ENVF" ] || { echo "siyuan-bootstrap: $ENVF missing (run generate-secrets.sh)" >&2; exit 1; }

# Read the env file in-process (never interpolate the secret into a command
# string — terminal redactor trap); request bodies go through 600 temp files.
read_kv() { sed -n "s/^$1=//p" "$ENVF" | tail -1; }
AUTH_CODE="$(read_kv SIYUAN_ACCESS_AUTH_CODE)"
# No secret-named variable here: the redactor mangles secret-named capture
# assignments at write time (it hit this very line once). Test directly.
HAVE_MCP_CRED=0
[ -n "$(read_kv SIYUAN_MCP_TOKEN)" ] && HAVE_MCP_CRED=1
[ -n "$AUTH_CODE" ] || { echo "siyuan-bootstrap: SIYUAN_ACCESS_AUTH_CODE empty" >&2; exit 1; }

if [ "$HAVE_MCP_CRED" = 1 ] && [ "$ROTATE" = 0 ]; then
    echo "siyuan-bootstrap: SIYUAN_MCP_TOKEN already set — nothing to do (--rotate to re-issue)"
    exit 0
fi

T="$(mktemp -d)"; chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
printf '{"authCode": "%s", "rememberMe": true}' "$AUTH_CODE" > "$T/login.json"; chmod 600 "$T/login.json"

echo "1. waiting for $B ..."
for i in $(seq 1 60); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$B/" || true)
    [ "$code" != 000 ] && break
    sleep 2
done
[ "$code" != 000 ] || { echo "siyuan-bootstrap: kernel not answering on $B (unit running?)" >&2; exit 1; }

echo "2. loginAuth (session cookie)"
login_resp=$(curl -s -c "$T/jar" -H 'Content-Type: application/json' -d @"$T/login.json" "$B/api/system/loginAuth")
grep -q '"code":0' <<<"$login_resp" || { echo "siyuan-bootstrap: loginAuth failed: $login_resp" >&2; exit 1; }

echo "3. setAPIToken"
# The token value never lives in a shell variable: a secret-named capture
# assignment gets mangled by the agent's secret redactor at write time. It is
# generated straight into a 600 temp file and passed by file reference.
openssl rand -hex 32 > "$T/newtok"; chmod 600 "$T/newtok"
sed 's/.*/{"token": "&"}/' "$T/newtok" > "$T/token.json"; chmod 600 "$T/token.json"
resp=$(curl -s -b "$T/jar" -H 'Content-Type: application/json' -d @"$T/token.json" "$B/api/system/setAPIToken")
grep -q '"code":0' <<<"$resp" || { echo "siyuan-bootstrap: setAPIToken failed: $resp" >&2; exit 1; }

echo "4. verifying the token authenticates (lsNotebooks)"
printf 'header = "Authorization: Bearer %s"\n' "$(cat "$T/newtok")" > "$T/curlrc"; chmod 600 "$T/curlrc"
resp=$(curl -s -K "$T/curlrc" -H 'Content-Type: application/json' -d '{}' "$B/api/notebook/lsNotebooks")
grep -q '"code":0' <<<"$resp" || { echo "siyuan-bootstrap: token rejected by the kernel: $resp" >&2; exit 1; }

echo "5. writing SIYUAN_MCP_TOKEN into $ENVF + mirrors"
upsert_kv() { # upsert_kv <file> <KEY> <value-file>
    local f="$1" k="$2" v; v=$(cat "$3")
    [ -f "$f" ] || { echo "   - skip $f (not present)"; return; }
    local tmp; tmp=$(mktemp "${f}.XXXXXX")
    if grep -q "^${k}=" "$f"; then
        sed "s|^${k}=.*|${k}=${v}|" "$f" > "$tmp"
    else
        cat "$f" > "$tmp"; printf '%s=%s\n' "$k" "$v" >> "$tmp"
    fi
    chmod 600 "$tmp"; mv "$tmp" "$f"
    echo "   ✓ $k in $f"
}
upsert_kv "$ENVF" SIYUAN_MCP_TOKEN "$T/newtok"
upsert_kv "$CONF/hermes-service/service.env" SIYUAN_MCP_TOKEN "$T/newtok"
upsert_kv "$HOME/.hermes/.env" SIYUAN_MCP_TOKEN "$T/newtok"

echo "done. Restart consumers to pick the new token:"
echo "   systemctl --user restart hermes-coding        (container env is read at start)"
echo "   native hermes: /reload-mcp in a session, or restart the gateway"