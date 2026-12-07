#!/usr/bin/env bash
# install.sh — opencode-unlimited client: one line, from zero to ready.
#
# This is the same architecture as the working client on the main PC:
#
#   opencode ──► local xray (HTTP 10809 / SOCKS 10808)
#                    │
#                    ▼
#            VLESS + WS + TLS to the x-ui entry
#                    │
#                    ▼
#         server rotates the IPv6 exit on a quota wall
#
# It installs, on *this* machine only:
#
#   opencode                       the official CLI (installed if missing)
#   ~/.local/bin/opencode          launcher (sets the xray proxy, execs the CLI)
#   ~/.local/bin/warp-hop          rotate the server's IPv6 exit now
#   ~/.local/bin/warp-ip           show the current exit IP
#   ~/.local/bin/opencode-unlimited-hop
#   ~/.local/bin/opencode-unlimited-doctor
#   ~/.opencode-proxy/xray/        xray binary + client config (mode 600)
#   ~/.local/share/opencode-unlimited/scripts/
#                                  guard that rotates on "QuotaExceeded"
#   ~/.config/opencode-unlimited/guard.env
#                                  SSH target, ports, log path (mode 600)
#   systemd user units             xray-proxy + opencode-unlimited-guard
#
# The xray client profile is read from the server's x-ui database at install
# time over SSH. The public installer contains no UUIDs, keys, or server
# addresses.
#
# One line:
#   bash <(curl -fsSL https://cdn.jsdelivr.net/gh/akitoohashi29-blip/opencode6-install@v2/install.sh) \
#     --server root@YOUR_SERVER_IP --panel-client YOUR_PANEL_CLIENT_EMAIL
set -euo pipefail

SERVER="${OUC_SSH_TARGET:-${SERVER:-}}"
SSH_CFG="${OC6_SSH_CONFIG:-}"
SSH_KEY="${OC6_SSH_KEY:-}"
PANEL_CLIENT="${OC6_PANEL_CLIENT:-}"
PANEL_UUID="${OC6_PANEL_UUID:-}"
LOG_FILE="${OUC_LOG_FILE:-}"
SOCKS_PORT="${OC6_SOCKS_PORT:-10808}"
HTTP_PORT="${OC6_HTTP_PORT:-10809}"
DO_ENABLE=1
DO_OPENCODE=1
DO_VERIFY=1
UNINSTALL=0

usage() {
  cat <<'EOF'
opencode-unlimited client installer — one line, from zero to ready

Options:
  --server USER@HOST     SSH target of the exit server (or an ssh alias)
  --ssh-config FILE      ssh -F file to use (e.g. ~/.ssh/config)
  --ssh-key FILE         ssh -i key to use
  --panel-client EMAIL   x-ui client to copy into the local xray profile
  --panel-uuid UUID      select the x-ui client by UUID instead
  --log-file PATH        opencode log to watch
                         (default ~/.local/share/opencode/log/opencode.log)
  --socks-port PORT      local SOCKS port (default 10808)
  --http-port PORT       local HTTP proxy port (default 10809)
  --no-opencode          do not install the official opencode CLI if missing
  --no-verify            skip the end-to-end check after installing
  --no-enable            install files but do not start/enable the services
  --uninstall            stop everything and remove the installed files
  -h, --help             show this help

Environment: OUC_SSH_TARGET, OC6_SSH_CONFIG, OC6_SSH_KEY, OC6_PANEL_CLIENT,
OC6_PANEL_UUID, OUC_LOG_FILE, OC6_SOCKS_PORT, OC6_HTTP_PORT.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --server) SERVER=$2; shift 2 ;;
    --ssh-config) SSH_CFG=$2; shift 2 ;;
    --ssh-key) SSH_KEY=$2; shift 2 ;;
    --panel-client) PANEL_CLIENT=$2; shift 2 ;;
    --panel-uuid) PANEL_UUID=$2; shift 2 ;;
    --log-file) LOG_FILE=$2; shift 2 ;;
    --socks-port) SOCKS_PORT=$2; shift 2 ;;
    --http-port) HTTP_PORT=$2; shift 2 ;;
    --no-opencode) DO_OPENCODE=0; shift ;;
    --no-verify) DO_VERIFY=0; shift ;;
    --no-enable) DO_ENABLE=0; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { echo "error: $*" >&2; exit 1; }
note() { echo "==> $*"; }
warn() { echo "==> warning: $*" >&2; }

LOCAL_BIN="$HOME/.local/bin"
XRAY_DIR="$HOME/.opencode-proxy/xray"
SHARE_DIR="$HOME/.local/share/opencode-unlimited"
SCRIPTS_DIR="$SHARE_DIR/scripts"
STATE_DIR="$SHARE_DIR/guard"
CONF_DIR="$HOME/.config/opencode-unlimited"
UNIT_DIR="$HOME/.config/systemd/user"
GUARD_ENV="$CONF_DIR/guard.env"
LAUNCHER="$LOCAL_BIN/opencode"
GUARD_UNIT="$UNIT_DIR/opencode-unlimited-guard.service"
XRAY_UNIT="$UNIT_DIR/xray-proxy.service"

# --- uninstall -------------------------------------------------------------

if [ "$UNINSTALL" = "1" ]; then
  # keep the recorded real binary so we can clear the service env we set
  [ -r "$GUARD_ENV" ] && . "$GUARD_ENV" || true
  note "stopping the opencode-unlimited services"
  if [ -n "${OC6_REAL_OPENCODE:-}" ] && [ -x "$OC6_REAL_OPENCODE" ]; then
    for key in HTTPS_PROXY HTTP_PROXY ALL_PROXY NO_PROXY no_proxy; do
      "$OC6_REAL_OPENCODE" service unset env "$key" >/dev/null 2>&1 || true
    done
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user disable --now \
      xray-proxy.service opencode-unlimited-guard.service >/dev/null 2>&1 || true
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  if [ -f "$LAUNCHER" ] && grep -q 'opencode-unlimited launcher' "$LAUNCHER" 2>/dev/null; then
    if [ -f "$LAUNCHER.pre-opencode-unlimited" ]; then
      mv -f "$LAUNCHER.pre-opencode-unlimited" "$LAUNCHER"
      note "restored the previous opencode launcher"
    else
      rm -f "$LAUNCHER"
    fi
  fi
  rm -f "$GUARD_UNIT" "$XRAY_UNIT"
  rm -f "$LOCAL_BIN/warp-hop" "$LOCAL_BIN/warp-ip" \
        "$LOCAL_BIN/opencode-unlimited-hop" "$LOCAL_BIN/opencode-unlimited-doctor"
  rm -rf "$SCRIPTS_DIR" "$XRAY_DIR" "$STATE_DIR"
  note "kept $GUARD_ENV (delete it manually if you want)"
  exit 0
fi

# --- requirements ----------------------------------------------------------

for tool in ssh python3; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done
command -v curl >/dev/null 2>&1 || warn "curl not found; xray download and --verify may fail"

[ "$SOCKS_PORT" != "$HTTP_PORT" ] || die "SOCKS and HTTP ports must differ"

# expand ~ in paths passed through the environment
for var in SSH_CFG SSH_KEY LOG_FILE; do
  eval "value=\$$var"
  case "$value" in
    "~/") eval $var= ;;
    "~/"*) eval "$var=\"\$HOME/${value#\~/}\"" ;;
  esac
done

if [ -z "$SERVER" ]; then
  [ -t 0 ] || die "--server is required (or set OUC_SSH_TARGET)"
  read -r -p "Exit server SSH target (user@host or ssh alias): " SERVER
  [ -n "$SERVER" ] || die "server is required"
fi

# Catch documentation placeholders before they turn into a stuck prompt.
case "$SERVER" in
  *203.0.113.*|*198.51.100.*|*192.0.2.*|*2001:db8:*|*example.com*|*example.net*|*example.org*)
    die "'$SERVER' looks like a documentation placeholder, not a real server.
Pass the SSH target of your exit server, for example:
  --server root@YOUR_SERVER_IP
  --server YOUR_SSH_ALIAS"
    ;;
esac

case "$PANEL_CLIENT" in
  *[!A-Za-z0-9._@-]*) die "invalid --panel-client value" ;;
esac
case "$PANEL_UUID" in
  *[!A-Za-z0-9._-]*) die "invalid --panel-uuid value" ;;
esac

# --- ssh -------------------------------------------------------------------

SSH_OPTS=(-o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new
          -o LogLevel=ERROR -o ControlMaster=auto
          -o ControlPath=/tmp/ocu-ssh-%C -o ControlPersist=120)
[ -n "$SSH_CFG" ] && SSH_OPTS+=(-F "$SSH_CFG")
[ -n "$SSH_KEY" ] && SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)

PROBE_CMD='printf "OCU_HOST=%s\n" "$(hostname 2>/dev/null)"; if command -v warp-ip >/dev/null 2>&1; then echo OCU_WARPIP=1; else echo OCU_WARPIP=0; fi; printf "OCU_CUR=%s\n" "$(cat /var/lib/opencode6/current 2>/dev/null)"'

if ! PROBE=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SERVER" "$PROBE_CMD" 2>/dev/null); then
  echo
  echo "Key-based SSH to $SERVER is not working (the guard needs it to run unattended)."
  if [ -t 0 ] && command -v ssh-keygen >/dev/null 2>&1 && command -v ssh-copy-id >/dev/null 2>&1; then
    read -r -p "Create ~/.ssh/opencode_unlimited and install it now? [Y/n] " REPLY
    case "$REPLY" in
      ""|y|Y|yes|YES)
        SSH_KEY="$HOME/.ssh/opencode_unlimited"
        [ -f "$SSH_KEY" ] || ssh-keygen -q -t ed25519 -N '' -C opencode-unlimited -f "$SSH_KEY"
        ssh-copy-id -i "$SSH_KEY.pub" "$SERVER" || die "ssh-copy-id failed"
        SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
        PROBE=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SERVER" "$PROBE_CMD") \
          || die "still cannot SSH to $SERVER"
        ;;
      *) die "set up key auth first: ssh-copy-id $SERVER" ;;
    esac
  else
    echo "Set up key auth first, for example:"
    echo "  ssh-keygen -t ed25519 -f ~/.ssh/opencode_unlimited -N ''"
    echo "  ssh-copy-id -i ~/.ssh/opencode_unlimited.pub $SERVER"
    die "no unattended SSH access"
  fi
fi

HOST=$(printf '%s\n' "$PROBE" | sed -n 's/^OCU_HOST=//p' | head -n1)
HAS_WARPIP=$(printf '%s\n' "$PROBE" | sed -n 's/^OCU_WARPIP=//p' | head -n1)
CURRENT=$(printf '%s\n' "$PROBE" | sed -n 's/^OCU_CUR=//p' | head -n1)

note "server: ${HOST:-$SERVER}"
[ "$HAS_WARPIP" = "1" ] || warn "warp-ip not found on $SERVER — is the server side installed?"
[ -n "$CURRENT" ] && note "current exit: $CURRENT"

# --- x-ui client profile ---------------------------------------------------

note "reading the xray client profile from the server's x-ui database"
set +e
PANEL_JSON=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SERVER" \
  "python3 - '$PANEL_CLIENT' '$PANEL_UUID'" <<'OCU_PANEL_FETCH'
#!/usr/bin/env python3
"""Read one client profile from the x-ui database on the exit server.

Run on the server (the installer pipes this file over SSH). It prints a
single JSON object with everything the local xray client needs:

  {"email":..., "uuid":..., "address":..., "port":..., "sni":...,
   "host":..., "path":..., "network":"ws", "security":"tls", "flow":...}

Arguments:
  [email] [uuid]   pick a specific panel client; if both are empty the
                   script only succeeds when exactly one client is enabled.

The UUID is written to stdout and captured by the installer; nothing is
printed to the terminal unless selection fails. Read-only on the database.
"""
import json
import os
import sqlite3
import sys
import time

DB = os.environ.get("OC6_XUI_DB", "/etc/x-ui/x-ui.db")
TAG = "opencode-unlimited"


def fail(message):
    print(f"{TAG}: {message}", file=sys.stderr)
    sys.exit(1)


def read_json(value):
    try:
        return json.loads(value or "{}")
    except (TypeError, ValueError):
        return {}


def settings_clients(inbound_id, conn):
    """Old x-ui stores clients inside the inbound settings JSON."""
    row = conn.execute(
        "select settings from inbounds where id=?", (inbound_id,)
    ).fetchone()
    if not row:
        return []
    clients = read_json(row[0]).get("clients", [])
    return [
        {
            "uuid": item.get("id"),
            "email": item.get("email", ""),
            "flow": item.get("flow", ""),
            "enable": item.get("enable", True),
            "expiry": item.get("expiryTime", 0),
        }
        for item in clients
    ]


def table_clients(inbound_id, conn):
    """New x-ui / s-ui normalises clients into clients + client_inbounds."""
    try:
        rows = conn.execute(
            "select c.uuid, c.email, c.flow, c.enable, c.expiry_time "
            "from clients c join client_inbounds ci on ci.client_id = c.id "
            "where ci.inbound_id = ?",
            (inbound_id,),
        ).fetchall()
    except sqlite3.Error:
        return None
    return [
        {
            "uuid": row[0],
            "email": row[1] or "",
            "flow": row[2] or "",
            "enable": bool(row[3]),
            "expiry": row[4] or 0,
        }
        for row in rows
    ]


def main():
    email = (sys.argv[1] if len(sys.argv) > 1 else "").strip()
    uuid = (sys.argv[2] if len(sys.argv) > 2 else "").strip()

    if not os.path.exists(DB):
        fail(f"{DB} not found (is x-ui installed on this server?)")

    try:
        conn = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
        inbounds = conn.execute(
            "select id, port, protocol, stream_settings, enable, share_addr "
            "from inbounds"
        ).fetchall()
    except sqlite3.Error as exc:
        fail(f"cannot read {DB}: {exc}")

    candidates = []
    for inbound_id, port, protocol, stream_raw, enable, share_addr in inbounds:
        if not enable or protocol != "vless":
            continue
        stream = read_json(stream_raw)
        if stream.get("network") != "ws" or stream.get("security") != "tls":
            continue
        tls = stream.get("tlsSettings") or {}
        ws = stream.get("wsSettings") or {}
        sni = (tls.get("serverName") or ws.get("host") or share_addr or "").strip()
        if not sni:
            continue
        candidates.append(
            {
                "id": inbound_id,
                "port": int(port),
                "sni": sni,
                "host": (ws.get("host") or sni).strip(),
                "path": ws.get("path") or "/",
                "network": "ws",
                "security": "tls",
            }
        )

    if not candidates:
        fail("no enabled VLESS + WebSocket + TLS inbound found in x-ui")

    now = int(time.time() * 1000)
    matches = []
    for inbound in candidates:
        clients = table_clients(inbound["id"], conn)
        if clients is None:
            clients = settings_clients(inbound["id"], conn)
        for client in clients:
            if not client.get("enable", True) or not client.get("uuid"):
                continue
            if client.get("expiry") and int(client["expiry"]) < now:
                continue
            if email and client.get("email", "").lower() != email.lower():
                continue
            if uuid and str(client["uuid"]).lower() != uuid.lower():
                continue
            matches.append((inbound, client))

    if not matches:
        if email or uuid:
            fail("no enabled client matched the requested email/uuid")
        fail(
            "more than one panel client is available; pick one with "
            "--panel-client EMAIL (or --panel-uuid UUID)"
        )

    if not email and not uuid and len(matches) > 1:
        names = sorted({c.get("email", "") for _, c in matches if c.get("email")})
        shown = ", ".join(names[:12])
        fail(
            "several enabled clients found; pick one with --panel-client EMAIL"
            + (f" (examples: {shown})" if shown else "")
        )

    inbound, client = matches[0]
    result = {
        "email": client.get("email", ""),
        "uuid": client["uuid"],
        "address": inbound["sni"],
        "port": inbound["port"],
        "sni": inbound["sni"],
        "host": inbound["host"],
        "path": inbound["path"],
        "network": inbound["network"],
        "security": inbound["security"],
        "flow": client.get("flow", ""),
    }
    print(json.dumps(result, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
OCU_PANEL_FETCH
)
PANEL_RC=$?
set -e
[ "$PANEL_RC" = "0" ] && [ -n "$PANEL_JSON" ] || die "could not read a client profile from x-ui (pass --panel-client EMAIL)"

PANEL_TMP=$(mktemp "${TMPDIR:-/tmp}/ocu-panel.XXXXXX")
trap 'rm -f "$PANEL_TMP"' EXIT
chmod 600 "$PANEL_TMP"
printf '%s' "$PANEL_JSON" > "$PANEL_TMP"

PANEL_SUMMARY=$(python3 - "$PANEL_TMP" <<'PY'
import json, sys
p = json.load(open(sys.argv[1]))
print(f"{p['email'] or 'client'} -> {p['address']}:{p['port']} {p['path']}")
PY
)
note "panel client: $PANEL_SUMMARY"

# --- opencode --------------------------------------------------------------

find_opencode() {
  for candidate in "$HOME/.opencode/bin/opencode" /usr/local/bin/opencode /usr/bin/opencode; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  local found
  found=$(command -v opencode 2>/dev/null || true)
  if [ -n "$found" ] && [ "$found" != "$LAUNCHER" ]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

OC_REAL="${OC6_REAL_OPENCODE:-}"
if [ -z "$OC_REAL" ] || [ ! -x "$OC_REAL" ]; then
  OC_REAL=$(find_opencode || true)
fi
if [ -n "$OC_REAL" ]; then
  note "opencode: $OC_REAL"
elif [ "$DO_OPENCODE" = "1" ] && command -v curl >/dev/null 2>&1; then
  note "opencode CLI not found — installing the official CLI"
  curl -fsSL https://opencode.ai/install | bash \
    || die "opencode install failed; install it from https://opencode.ai/install then re-run"
  OC_REAL=$(find_opencode || true)
  [ -n "$OC_REAL" ] || die "opencode installed but the binary was not found"
  note "opencode: $OC_REAL"
else
  warn "opencode CLI not found; the launcher will look for it at runtime"
fi

# --- xray ------------------------------------------------------------------

note "installing xray"
mkdir -p "$LOCAL_BIN" "$XRAY_DIR" "$SCRIPTS_DIR" "$CONF_DIR" "$UNIT_DIR" "$STATE_DIR"

copy_xray_from_server() {
  local remote
  remote=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SERVER" \
    'for p in /usr/local/x-ui/bin/xray-linux-amd64 /usr/local/bin/xray /usr/bin/xray; do [ -x "$p" ] && { echo "$p"; break; }; done' 2>/dev/null || true)
  [ -n "$remote" ] || return 1
  note "using xray from the server: $remote"
  ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SERVER" "cat '$remote'" > "$XRAY_DIR/xray" || return 1
  chmod 755 "$XRAY_DIR/xray"
}

install_xray() {
  if [ -x "$XRAY_DIR/xray" ]; then
    note "xray already present: $XRAY_DIR/xray"
    return 0
  fi
  local system_xray
  system_xray=$(command -v xray 2>/dev/null || true)
  if [ -n "$system_xray" ] && [ -x "$system_xray" ]; then
    install -m 755 "$system_xray" "$XRAY_DIR/xray"
    note "copied xray from $system_xray"
    return 0
  fi
  if command -v curl >/dev/null 2>&1; then
    local arch zip tmp
    arch=$(uname -m)
    case "$arch" in
      x86_64|amd64) zip="Xray-linux-64.zip" ;;
      aarch64|arm64) zip="Xray-linux-arm64-v8a.zip" ;;
      armv7l|armv7*) zip="Xray-linux-arm32-v7a.zip" ;;
      *) zip="" ;;
    esac
    if [ -n "$zip" ]; then
      tmp=$(mktemp -d "${TMPDIR:-/tmp}/ocu-xray.XXXXXX")
      if curl -fsSL --max-time 120 \
        "https://github.com/XTLS/Xray-core/releases/latest/download/$zip" \
        -o "$tmp/xray.zip"; then
        if python3 - "$tmp/xray.zip" "$tmp/xray" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    with archive.open("xray") as src, open(sys.argv[2], "wb") as dst:
        dst.write(src.read())
PY
        then
          install -m 755 "$tmp/xray" "$XRAY_DIR/xray"
          rm -rf "$tmp"
          note "downloaded xray"
          return 0
        fi
      fi
      rm -rf "$tmp"
    fi
  fi
  copy_xray_from_server || die "could not install xray (no download, no copy from the server)"
  note "installed xray from the server"
}

install_xray

note "writing the xray client config"
python3 - "$PANEL_TMP" "$XRAY_DIR" "$SOCKS_PORT" "$HTTP_PORT" <<'PY'
import json
import os
import sys

panel_path, xray_dir, socks_port, http_port = sys.argv[1:5]
panel = json.load(open(panel_path, encoding="utf-8"))
config = {
    "log": {
        "loglevel": "warning",
        "access": os.path.join(xray_dir, "access.log"),
        "error": os.path.join(xray_dir, "error.log"),
    },
    "inbounds": [
        {
            "tag": "socks-in",
            "listen": "127.0.0.1",
            "port": int(socks_port),
            "protocol": "socks",
            "settings": {"udp": True, "auth": "noauth"},
            "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]},
        },
        {
            "tag": "http-in",
            "listen": "127.0.0.1",
            "port": int(http_port),
            "protocol": "http",
            "settings": {},
        },
    ],
    "outbounds": [
        {
            "tag": "proxy",
            "protocol": "vless",
            "settings": {
                "vnext": [
                    {
                        "address": panel["address"],
                        "port": int(panel["port"]),
                        "users": [
                            {
                                "id": panel["uuid"],
                                "encryption": "none",
                                "flow": panel.get("flow") or "",
                                "level": 0,
                            }
                        ],
                    }
                ]
            },
            "streamSettings": {
                "network": panel.get("network") or "ws",
                "security": panel.get("security") or "tls",
                "tlsSettings": {
                    "serverName": panel["sni"],
                    "fingerprint": "chrome",
                    "alpn": ["http/1.1"],
                },
                "wsSettings": {
                    "path": panel["path"],
                    "host": panel["host"],
                    "heartbeatPeriod": 25,
                },
            },
        }
    ],
    "routing": {"domainStrategy": "AsIs", "rules": []},
}
path = os.path.join(xray_dir, "config.json")
with open(path, "w", encoding="utf-8") as handle:
    json.dump(config, handle, indent=2)
    handle.write("\n")
os.chmod(path, 0o600)
PY

# --- client files ----------------------------------------------------------

note "installing client files"

cat > "$LOCAL_BIN/warp-hop" <<'OCU_WARP_HOP'
#!/bin/bash
# warp-hop (local) — rotate the opencode exit IP on the France server.
# Reads the SSH target from ~/.config/opencode-unlimited/guard.env.
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode-unlimited/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi
: "${OUC_SSH_TARGET:?set OUC_SSH_TARGET in $GUARD_ENV}"

ARGS=(-o BatchMode=yes -o ConnectTimeout=25 -o StrictHostKeyChecking=accept-new)
[ -n "${OUC_SSH_CFG:-}" ] && ARGS+=(-F "$OUC_SSH_CFG")
[ -n "${OUC_SSH_KEY:-}" ] && ARGS+=(-i "$OUC_SSH_KEY" -o IdentitiesOnly=yes)

exec ssh "${ARGS[@]}" "$OUC_SSH_TARGET" warp-hop "$@"
OCU_WARP_HOP
chmod 755 "$LOCAL_BIN/warp-hop"

cat > "$LOCAL_BIN/warp-ip" <<'OCU_WARP_IP'
#!/bin/bash
# warp-ip (local) — show the current opencode exit IP (IPv6 fast path or WARP).
# Reads the SSH target from ~/.config/opencode-unlimited/guard.env.
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode-unlimited/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi
: "${OUC_SSH_TARGET:?set OUC_SSH_TARGET in $GUARD_ENV}"

ARGS=(-o BatchMode=yes -o ConnectTimeout=25 -o StrictHostKeyChecking=accept-new)
[ -n "${OUC_SSH_CFG:-}" ] && ARGS+=(-F "$OUC_SSH_CFG")
[ -n "${OUC_SSH_KEY:-}" ] && ARGS+=(-i "$OUC_SSH_KEY" -o IdentitiesOnly=yes)

exec ssh "${ARGS[@]}" "$OUC_SSH_TARGET" warp-ip "$@"
OCU_WARP_IP
chmod 755 "$LOCAL_BIN/warp-ip"

cat > "$SCRIPTS_DIR/zen-guard-server.sh" <<'OCU_GUARD'
#!/bin/bash
# opencode-unlimited guard — watches opencode's log for the free-usage wall
# ("QuotaExceeded") and rotates the exit IP on the France server.
#
# Fast path: rotates the IPv6 exit address (instant, no re-registration).
# After 4 consecutive walls it falls back to rotating the Cloudflare WARP
# identity (slow, new /64 + device ID) and switches the helper to WARP mode.
#
# Cooldown per wall: 10s -> 60s (IPv6 path), 300s for the WARP fallback.
#
# Configuration (optional): ~/.config/opencode-unlimited/guard.env
#   OUC_SSH_TARGET       SSH target of the France exit (root@host or alias)
#   OUC_SSH_KEY          private key for that target
#   OUC_SSH_CFG          ssh config file to use (-F)
#   OUC_LOG_FILE         opencode log to watch
#   OUC_STATE_DIR        guard state directory
#   OUC_REMOTE_HOP       remote fast-hop command   (default /usr/local/bin/warp-hop)
#   OUC_REMOTE_WARP_HOP  remote WARP-hop command   (default /usr/local/bin/warp-hop-warp)
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode-unlimited/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi

: "${OUC_SSH_TARGET:=vpn-exit}"
: "${OUC_SSH_KEY:=}"
: "${OUC_SSH_CFG:=}"
: "${OUC_LOG_FILE:=$HOME/.local/share/opencode/log/opencode.log}"
: "${OUC_STATE_DIR:=$HOME/.local/share/opencode-unlimited/guard}"
: "${OUC_REMOTE_HOP:=/usr/local/bin/warp-hop}"
: "${OUC_REMOTE_WARP_HOP:=/usr/local/bin/warp-hop-warp}"

LOGF=$OUC_LOG_FILE
STATE_DIR=$OUC_STATE_DIR
STATE="$STATE_DIR/state.json"
GUARD_LOG="$STATE_DIR/guard.log"
SSH_BIN="/usr/bin/ssh"
BASE_COOLDOWN=10
MAX_COOLDOWN=60
RESET_AFTER=180
IPV6_FALLBACK_AFTER=4
WARP_COOLDOWN=300

SSH_ARGS=(-o BatchMode=yes -o ConnectTimeout=25 -o StrictHostKeyChecking=accept-new)
[ -n "$OUC_SSH_CFG" ] && SSH_ARGS+=(-F "$OUC_SSH_CFG")
[ -n "$OUC_SSH_KEY" ] && SSH_ARGS+=(-i "$OUC_SSH_KEY" -o IdentitiesOnly=yes)

mkdir -p "$STATE_DIR"
glog() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$GUARD_LOG"; }

state_get() {
  python3 -c "
import json
try: d=json.load(open('$STATE'))
except: d={'offset':0,'last_hop':0,'hops':0,'consec':0,'current':'','device':''}
print(d.get('$1',''))" 2>/dev/null
}

state_set() {
  python3 -c "
import json,sys
try: d=json.load(open('$STATE'))
except: d={'offset':0,'last_hop':0,'hops':0,'consec':0,'current':'','device':''}
d['$1']=sys.argv[1]
json.dump(d,open('$STATE','w'))" "$2" 2>/dev/null
}

if [ ! -f "$STATE" ]; then
  OFF=0
  [ -f "$LOGF" ] && OFF=$(wc -c < "$LOGF")
  printf '{"offset":%s,"last_hop":0,"hops":0,"consec":0,"current":"","device":""}' "$OFF" > "$STATE"
fi

glog "opencode-unlimited guard up — target=$OUC_SSH_TARGET, IPv6 fast path, WARP fallback after ${IPV6_FALLBACK_AFTER} hops"

while true; do
  sleep 5

  [ -f "$LOGF" ] || continue
  SIZE=$(wc -c < "$LOGF" 2>/dev/null || echo 0)
  OFF=$(state_get offset)
  OFF=${OFF:-0}
  NEWBYTES=$((SIZE - OFF))
  WALL=0
  if [ "$NEWBYTES" -gt 0 ] && [ "$NEWBYTES" -lt 50000000 ]; then
    if tail -c +"$((OFF + 1))" "$LOGF" 2>/dev/null | grep -aq "QuotaExceeded"; then
      WALL=1
    fi
  fi
  state_set offset "$SIZE"

  NOW=$(date +%s)
  LASTHOP=$(state_get last_hop)
  LASTHOP=${LASTHOP:-0}
  AGE=$((NOW - LASTHOP))
  CONSEC=$(state_get consec)
  CONSEC=${CONSEC:-0}

  # a hop that survives RESET_AFTER seconds is considered successful
  if [ "$LASTHOP" -gt 0 ] && [ "$AGE" -gt "$RESET_AFTER" ] && [ "$CONSEC" -gt 0 ]; then
    CONSEC=0
    state_set consec 0
  fi

  if [ "$CONSEC" -ge "$IPV6_FALLBACK_AFTER" ]; then
    COOLDOWN=$WARP_COOLDOWN
    HOPCMD="$OUC_REMOTE_WARP_HOP --force"
    LABEL="WARP identity (fallback)"
  else
    COOLDOWN=$(( BASE_COOLDOWN * (4 ** CONSEC) ))
    [ "$COOLDOWN" -gt "$MAX_COOLDOWN" ] && COOLDOWN=$MAX_COOLDOWN
    HOPCMD="$OUC_REMOTE_HOP"
    LABEL="IPv6 exit"
  fi

  if [ "$WALL" = 1 ] && [ "$AGE" -ge "$COOLDOWN" ]; then
    glog "wall detected — rotating $LABEL on $OUC_SSH_TARGET (hop #$((CONSEC + 1)), cooldown ${COOLDOWN}s)"
    # shellcheck disable=SC2086
    OUT=$(timeout 300 "$SSH_BIN" "${SSH_ARGS[@]}" "$OUC_SSH_TARGET" $HOPCMD 2>&1)
    RC=$?
    glog "hop rc=$RC :: $(echo "$OUT" | tail -4 | tr '\n' ' | ')"
    state_set last_hop "$NOW"
    state_set consec "$((CONSEC + 1))"
    if [ "$RC" = 0 ]; then
      H=$(state_get hops)
      H=${H:-0}
      state_set hops "$((H + 1))"
      IP6=$(echo "$OUT" | grep -oE 'new IPv6: .*' | head -1)
      IP4=$(echo "$OUT" | grep -oE 'new IPv4: .*' | head -1)
      DEVID=$(echo "$OUT" | grep -oE 'new device ID: .*' | head -1)
      [ -n "$IP6" ] && state_set current "$IP6"
      [ -n "$IP4" ] && state_set current "$IP4"
      [ -n "$DEVID" ] && state_set device "$DEVID"
    fi
  elif [ "$WALL" = 1 ]; then
    glog "wall seen but cooling down (${AGE}s < ${COOLDOWN}s) — re-send your message"
  fi
done
OCU_GUARD
chmod 755 "$SCRIPTS_DIR/zen-guard-server.sh"

cat > "$SCRIPTS_DIR/doctor.sh" <<'OCU_DOCTOR'
#!/usr/bin/env bash
# opencode-unlimited doctor — one screen telling you what is alive.
# Same checks as the working client on the main PC: SSH, exit IP, xray,
# guard, proxy ports, and opencode.ai through the rotating exit.
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode-unlimited/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi

TARGET="${OUC_SSH_TARGET:-}"
SOCKS_PORT="${OC6_SOCKS_PORT:-10808}"
HTTP_PORT="${OC6_HTTP_PORT:-10809}"
XRAY_DIR="${OC6_XRAY_DIR:-$HOME/.opencode-proxy/xray}"

ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
say() { printf '    %s\n' "$*"; }

port_up() {
  ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"
}

active() {
  command -v systemctl >/dev/null 2>&1 \
    && systemctl --user is-active "$1" 2>/dev/null | grep -q '^active$'
}

SSH_ARGS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
[ -n "${OUC_SSH_CFG:-}" ] && SSH_ARGS+=(-F "$OUC_SSH_CFG")
[ -n "${OUC_SSH_KEY:-}" ] && SSH_ARGS+=(-i "$OUC_SSH_KEY" -o IdentitiesOnly=yes)

echo
echo "  opencode-unlimited doctor"
echo "  -------------------------"

[ -n "$TARGET" ] && ok "target: $TARGET" || bad "OUC_SSH_TARGET is not set in $GUARD_ENV"

if [ -n "$TARGET" ] && ssh "${SSH_ARGS[@]}" "$TARGET" true >/dev/null 2>&1; then
  ok "SSH: key auth works"
  cur=$(ssh "${SSH_ARGS[@]}" "$TARGET" 'cat /var/lib/opencode6/current 2>/dev/null' 2>/dev/null)
  [ -n "$cur" ] && ok "exit IPv6: $cur" || say "no /var/lib/opencode6/current on the server"
else
  bad "SSH: key auth failed (run: ssh-copy-id $TARGET)"
fi

active xray-proxy.service && ok "xray service: active" || bad "xray service: not active"
active opencode-unlimited-guard.service && ok "guard service: active" || bad "guard service: not active"

port_up "$SOCKS_PORT" && ok "SOCKS :$SOCKS_PORT listening" || bad "SOCKS :$SOCKS_PORT down"
port_up "$HTTP_PORT" && ok "HTTP :$HTTP_PORT listening" || bad "HTTP :$HTTP_PORT down"

[ -x "$XRAY_DIR/xray" ] && ok "xray binary: $XRAY_DIR/xray" || bad "xray binary missing"
[ -x "${OC6_REAL_OPENCODE:-}" ] && ok "opencode: $OC6_REAL_OPENCODE" || warn "opencode binary not recorded"

if command -v curl >/dev/null 2>&1 && port_up "$HTTP_PORT"; then
  v4=$(curl -fsS --max-time 15 -x "http://127.0.0.1:$HTTP_PORT" https://api64.ipify.org 2>/dev/null)
  [ -n "$v4" ] && ok "proxy egress: $v4" || bad "proxy egress: no answer"
  code=$(curl -sS -o /dev/null --max-time 20 -w '%{http_code}' \
    -x "http://127.0.0.1:$HTTP_PORT" https://opencode.ai/ 2>/dev/null)
  [ "$code" = "200" ] && ok "opencode.ai: HTTP $code" \
    || bad "opencode.ai: HTTP ${code:-000}"
fi

if [ -f "$HOME/.local/bin/opencode" ] && grep -q 'opencode-unlimited launcher' "$HOME/.local/bin/opencode" 2>/dev/null; then
  ok "opencode entry → local proxy"
else
  warn "opencode entry is not the launcher (re-run the installer)"
fi

last=$(tail -n 1 "${OUC_STATE_DIR:-$HOME/.local/share/opencode-unlimited/guard}/guard.log" 2>/dev/null)
[ -n "$last" ] && say "guard: $last"

echo
OCU_DOCTOR
chmod 755 "$SCRIPTS_DIR/doctor.sh"

cat > "$GUARD_UNIT" <<'OCU_GUARD_UNIT'
[Unit]
Description=opencode-unlimited guard — rotate the exit on QuotaExceeded
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=-%h/.config/opencode-unlimited/guard.env
ExecStart=/bin/bash %h/.local/share/opencode-unlimited/scripts/zen-guard-server.sh
Restart=always
RestartSec=15

[Install]
WantedBy=default.target
OCU_GUARD_UNIT
chmod 644 "$GUARD_UNIT"

cat > "$XRAY_UNIT" <<'OCU_XRAY_UNIT'
[Unit]
Description=Xray local proxy for opencode (rotating IPv6 exit)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=%h/.opencode-proxy/xray/xray run -c %h/.opencode-proxy/xray/config.json
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
OCU_XRAY_UNIT
chmod 644 "$XRAY_UNIT"

ln -sf "$LOCAL_BIN/warp-hop" "$LOCAL_BIN/opencode-unlimited-hop"
ln -sf "$SCRIPTS_DIR/doctor.sh" "$LOCAL_BIN/opencode-unlimited-doctor"

cat > "$GUARD_ENV" <<OCU_ENV
# generated by install.sh on $(date -u +%FT%TZ)
OUC_SSH_TARGET="$SERVER"
OUC_SSH_KEY="$SSH_KEY"
OUC_SSH_CFG="$SSH_CFG"
OUC_LOG_FILE="$LOG_FILE"
OUC_STATE_DIR="$STATE_DIR"
OC6_SOCKS_PORT="$SOCKS_PORT"
OC6_HTTP_PORT="$HTTP_PORT"
OC6_XRAY_DIR="$XRAY_DIR"
OC6_REAL_OPENCODE="$OC_REAL"
OCU_ENV
chmod 600 "$GUARD_ENV"

# --- launcher --------------------------------------------------------------

if [ -e "$LAUNCHER" ] && ! grep -q 'opencode-unlimited launcher' "$LAUNCHER" 2>/dev/null; then
  cp -p "$LAUNCHER" "$LAUNCHER.pre-opencode-unlimited"
  note "backed up the existing launcher to $(basename "$LAUNCHER").pre-opencode-unlimited"
fi

cat > "$LAUNCHER" <<OCU_LAUNCHER
#!/usr/bin/env bash
# opencode-unlimited launcher — send opencode through local xray.
# opencode.ai / models.dev reach the server's rotating IPv6 exit; everything
# else uses the server's normal egress.
GUARD_ENV="\$HOME/.config/opencode-unlimited/guard.env"
[ -r "\$GUARD_ENV" ] && . "\$GUARD_ENV"
SOCKS="\${OC6_SOCKS_PORT:-$SOCKS_PORT}"
HTTP="\${OC6_HTTP_PORT:-$HTTP_PORT}"
export HTTPS_PROXY="http://127.0.0.1:\$HTTP"
export HTTP_PROXY="\$HTTPS_PROXY"
export ALL_PROXY="socks5h://127.0.0.1:\$SOCKS"
export NO_PROXY="localhost,127.0.0.1,::1"
export no_proxy="\$NO_PROXY"
REAL="\${OC6_REAL_OPENCODE:-}"
if [ -z "\$REAL" ] || [ ! -x "\$REAL" ]; then
  for candidate in "\$HOME/.opencode/bin/opencode" /usr/local/bin/opencode /usr/bin/opencode; do
    if [ -x "\$candidate" ]; then REAL="\$candidate"; break; fi
  done
fi
if [ -z "\$REAL" ]; then
  echo "opencode-unlimited: opencode binary not found; re-run the installer" >&2
  exit 127
fi
exec "\$REAL" "\$@"
OCU_LAUNCHER
chmod 755 "$LAUNCHER"

# keep the opencode background server on the same lane
if [ -n "$OC_REAL" ] && [ -x "$OC_REAL" ]; then
  "$OC_REAL" service set env HTTPS_PROXY "http://127.0.0.1:$HTTP_PORT" >/dev/null 2>&1 || true
  "$OC_REAL" service set env HTTP_PROXY "http://127.0.0.1:$HTTP_PORT" >/dev/null 2>&1 || true
  "$OC_REAL" service set env ALL_PROXY "socks5h://127.0.0.1:$SOCKS_PORT" >/dev/null 2>&1 || true
  "$OC_REAL" service set env NO_PROXY "localhost,127.0.0.1,::1" >/dev/null 2>&1 || true
  "$OC_REAL" service set env no_proxy "localhost,127.0.0.1,::1" >/dev/null 2>&1 || true
fi

# --- services --------------------------------------------------------------

if [ "$DO_ENABLE" = "1" ]; then
  if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user daemon-reload
    systemctl --user enable --now xray-proxy.service opencode-unlimited-guard.service >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      systemctl --user is-active --quiet xray-proxy.service \
        && systemctl --user is-active --quiet opencode-unlimited-guard.service && break
      sleep 1
    done
    note "xray : $(systemctl --user is-active xray-proxy.service 2>/dev/null || echo failed)"
    note "guard: $(systemctl --user is-active opencode-unlimited-guard.service 2>/dev/null || echo failed)"
  else
    note "no user systemd manager; starting the services in the background"
    mkdir -p "$SHARE_DIR/logs"
    nohup bash "$SCRIPTS_DIR/zen-guard-server.sh" >"$SHARE_DIR/logs/guard.log" 2>&1 &
    nohup "$XRAY_DIR/xray" run -c "$XRAY_DIR/config.json" >"$SHARE_DIR/logs/xray.log" 2>&1 &
    disown -a 2>/dev/null || true
    sleep 2
    note "started xray and the guard (logs in $SHARE_DIR/logs)"
  fi
else
  note "services not started (--no-enable)"
fi

# --- verify ----------------------------------------------------------------

if [ "$DO_VERIFY" = "1" ] && [ "$DO_ENABLE" = "1" ] && command -v curl >/dev/null 2>&1; then
  note "verifying the lane"
  sleep 1
  egress=$(curl -fsS --max-time 15 -x "http://127.0.0.1:$HTTP_PORT" https://api64.ipify.org 2>/dev/null || true)
  [ -n "$egress" ] && note "proxy egress: $egress" || warn "proxy did not answer yet; run opencode-unlimited-doctor"
  code=$(curl -sS -o /dev/null --max-time 20 -w '%{http_code}' \
    -x "http://127.0.0.1:$HTTP_PORT" https://opencode.ai/ 2>/dev/null || true)
  if [ "$code" = "200" ]; then
    note "opencode.ai: HTTP 200"
  else
    warn "opencode.ai check returned ${code:-no answer}; run opencode-unlimited-doctor"
  fi
fi

case ":$PATH:" in
  *":$LOCAL_BIN:"*) ;;
  *) warn "add $LOCAL_BIN to PATH, then reopen the terminal:
    export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
esac

note "ready"
echo
echo "  opencode                   # launch (xray + rotating exit)"
echo "  warp-ip                    # show the current exit IP"
echo "  warp-hop                   # rotate the exit now (~3s)"
echo "  opencode-unlimited-doctor  # health check"
echo
echo "The guard watches ${LOG_FILE:-~/.local/share/opencode/log/opencode.log}"
echo "and rotates automatically when opencode reports a quota wall."
echo
echo "First launch: if opencode asks you to log in, do it once."
