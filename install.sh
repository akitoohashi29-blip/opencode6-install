#!/usr/bin/env bash
# install.sh — opencode6: one line, from zero to ready.
#
# This installs everything that runs on *this* machine:
#
#   opencode          the official CLI (installed if missing)
#   ~/.local/bin/opencode           launcher: routes opencode through the tunnel
#   ~/.local/bin/warp-hop           rotate the server's IPv6 exit (~3s)
#   ~/.local/bin/warp-ip            show the current exit IP
#   ~/.local/bin/opencode6-doctor   health check
#   ~/.local/share/opencode6/       SSH tunnel, HTTP proxy, and quota guard
#   ~/.config/opencode6/guard.env   SSH target, ports, log path
#   systemd user units              keep the tunnel, proxy, and guard running
#
# The exit server must already be set up. Nothing is installed there; the
# client only uses SSH (a read-only probe plus the existing warp-hop/warp-ip).
#
# One line:
#   bash <(curl -fsSL https://cdn.jsdelivr.net/gh/akitoohashi29-blip/opencode6-install@v1/install.sh)
set -euo pipefail

SERVER="${OUC_SSH_TARGET:-${SERVER:-}}"
SSH_CFG="${OC6_SSH_CONFIG:-}"
SSH_KEY="${OC6_SSH_KEY:-}"
LOG_FILE="${OUC_LOG_FILE:-}"
HTTP_PORT="${OC6_HTTP_PORT:-20809}"
FAST_PORT="${OC6_FAST_PORT:-20810}"
DYN_PORT="${OC6_DYN_PORT:-20808}"
REMOTE_PORT="${OC6_REMOTE_SOCKS_PORT:-10810}"
DO_ENABLE=1
DO_OPENCODE=1
DO_VERIFY=1
UNINSTALL=0

usage() {
  cat <<'EOF'
opencode6 installer — one line, from zero to ready

Options:
  --server USER@HOST   SSH target of the exit server (or an ssh alias)
  --ssh-config FILE    ssh -F file to use (e.g. ~/.ssh/config)
  --ssh-key FILE       ssh -i key to use
  --log-file PATH      opencode log to watch
                       (default ~/.local/share/opencode/log/opencode.log)
  --no-opencode        do not install the official opencode CLI if missing
  --no-verify          skip the end-to-end check after installing
  --no-enable          install files but do not start/enable the services
  --uninstall          stop everything and remove the installed files
  -h, --help           show this help

Environment: OUC_SSH_TARGET, OC6_SSH_CONFIG, OC6_SSH_KEY, OUC_LOG_FILE,
OC6_HTTP_PORT (20809), OC6_FAST_PORT (20810), OC6_DYN_PORT (20808),
OC6_REMOTE_SOCKS_PORT (10810).
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --server) SERVER=$2; shift 2 ;;
    --ssh-config) SSH_CFG=$2; shift 2 ;;
    --ssh-key) SSH_KEY=$2; shift 2 ;;
    --log-file) LOG_FILE=$2; shift 2 ;;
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
LOCAL_SHARE="$HOME/.local/share/opencode6"
LOCAL_CONF="$HOME/.config/opencode6"
UNIT_DIR="$HOME/.config/systemd/user"
GUARD_UNIT="$UNIT_DIR/opencode6-guard.service"
TUNNEL_UNIT="$UNIT_DIR/opencode6-tunnel.service"
PROXY_UNIT="$UNIT_DIR/opencode6-proxy.service"
LAUNCHER="$LOCAL_BIN/opencode"
GUARD_ENV="$LOCAL_CONF/guard.env"

# --- uninstall -------------------------------------------------------------

if [ "$UNINSTALL" = "1" ]; then
  note "stopping the opencode6 services"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user disable --now \
      opencode6-guard.service opencode6-proxy.service opencode6-tunnel.service \
      >/dev/null 2>&1 || true
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  if [ -f "$LAUNCHER" ] && grep -q 'opencode6 launcher' "$LAUNCHER" 2>/dev/null; then
    if [ -f "$LAUNCHER.pre-opencode6" ]; then
      mv -f "$LAUNCHER.pre-opencode6" "$LAUNCHER"
      note "restored the previous opencode launcher"
    else
      rm -f "$LAUNCHER"
    fi
  fi
  rm -f "$GUARD_UNIT" "$TUNNEL_UNIT" "$PROXY_UNIT"
  rm -f "$LOCAL_BIN/warp-hop" "$LOCAL_BIN/warp-ip" \
        "$LOCAL_BIN/opencode6-hop" "$LOCAL_BIN/opencode6-doctor" \
        "$LOCAL_BIN/opencode6-ip"
  rm -rf "$LOCAL_SHARE"
  note "kept $GUARD_ENV (delete it manually if you want)"
  exit 0
fi

# --- requirements ----------------------------------------------------------

for tool in ssh python3; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done
command -v curl >/dev/null 2>&1 || warn "curl not found; opencode install and --verify will be skipped"

# expand ~ in paths passed through the environment
for var in SSH_CFG SSH_KEY LOG_FILE; do
  eval "value=\$$var"
  case "$value" in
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

# --- ssh -------------------------------------------------------------------

SSH_OPTS=(-o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new
          -o LogLevel=ERROR -o ControlMaster=auto
          -o ControlPath=/tmp/oc6-ssh-%C -o ControlPersist=120)
[ -n "$SSH_CFG" ] && SSH_OPTS+=(-F "$SSH_CFG")
[ -n "$SSH_KEY" ] && SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)

PROBE_CMD='printf "OC6_HOST=%s\n" "$(hostname 2>/dev/null)"; if command -v warp-ip >/dev/null 2>&1; then echo OC6_WARPIP=1; else echo OC6_WARPIP=0; fi; printf "OC6_CUR=%s\n" "$(cat /var/lib/opencode6/current 2>/dev/null)"'

if ! PROBE=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SERVER" "$PROBE_CMD" 2>/dev/null); then
  echo
  echo "Key-based SSH to $SERVER is not working (the tunnel and guard need it to run unattended)."
  if [ -t 0 ] && command -v ssh-keygen >/dev/null 2>&1 && command -v ssh-copy-id >/dev/null 2>&1; then
    read -r -p "Create ~/.ssh/opencode6_exit and install it now? [Y/n] " REPLY
    case "$REPLY" in
      ""|y|Y|yes|YES)
        SSH_KEY="$HOME/.ssh/opencode6_exit"
        [ -f "$SSH_KEY" ] || ssh-keygen -q -t ed25519 -N '' -C opencode6-client -f "$SSH_KEY"
        ssh-copy-id -i "$SSH_KEY.pub" "$SERVER" || die "ssh-copy-id failed"
        SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
        PROBE=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SERVER" "$PROBE_CMD") \
          || die "still cannot SSH to $SERVER"
        ;;
      *) die "set up key auth first: ssh-copy-id $SERVER" ;;
    esac
  else
    echo "Set up key auth first, for example:"
    echo "  ssh-keygen -t ed25519 -f ~/.ssh/opencode6_exit -N ''"
    echo "  ssh-copy-id -i ~/.ssh/opencode6_exit.pub $SERVER"
    die "no unattended SSH access"
  fi
fi

HOST=$(printf '%s\n' "$PROBE" | sed -n 's/^OC6_HOST=//p' | head -n1)
HAS_WARPIP=$(printf '%s\n' "$PROBE" | sed -n 's/^OC6_WARPIP=//p' | head -n1)
CURRENT=$(printf '%s\n' "$PROBE" | sed -n 's/^OC6_CUR=//p' | head -n1)

note "server: ${HOST:-$SERVER}"
[ "$HAS_WARPIP" = "1" ] || warn "warp-ip not found on $SERVER — is the server side installed?"
[ -n "$CURRENT" ] && note "current exit: $CURRENT"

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

# --- install files ---------------------------------------------------------

note "installing client files"
mkdir -p "$LOCAL_BIN" "$LOCAL_SHARE" "$LOCAL_CONF" "$UNIT_DIR"

cat > "$LOCAL_BIN/warp-hop" <<'OC6_WARP_HOP'
#!/bin/bash
# warp-hop (local) — rotate the opencode exit IP on the France server.
# Reads the SSH target from ~/.config/opencode6/guard.env.
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode6/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi
: "${OUC_SSH_TARGET:?set OUC_SSH_TARGET in $GUARD_ENV}"

ARGS=(-o BatchMode=yes -o ConnectTimeout=25 -o StrictHostKeyChecking=accept-new)
[ -n "${OUC_SSH_CFG:-}" ] && ARGS+=(-F "$OUC_SSH_CFG")
[ -n "${OUC_SSH_KEY:-}" ] && ARGS+=(-i "$OUC_SSH_KEY" -o IdentitiesOnly=yes)

exec ssh "${ARGS[@]}" "$OUC_SSH_TARGET" warp-hop "$@"
OC6_WARP_HOP
chmod 755 "$LOCAL_BIN/warp-hop"

cat > "$LOCAL_BIN/warp-ip" <<'OC6_WARP_IP'
#!/bin/bash
# warp-ip (local) — show the current opencode exit IP (IPv6 fast path or WARP).
# Reads the SSH target from ~/.config/opencode6/guard.env.
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode6/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi
: "${OUC_SSH_TARGET:?set OUC_SSH_TARGET in $GUARD_ENV}"

ARGS=(-o BatchMode=yes -o ConnectTimeout=25 -o StrictHostKeyChecking=accept-new)
[ -n "${OUC_SSH_CFG:-}" ] && ARGS+=(-F "$OUC_SSH_CFG")
[ -n "${OUC_SSH_KEY:-}" ] && ARGS+=(-i "$OUC_SSH_KEY" -o IdentitiesOnly=yes)

exec ssh "${ARGS[@]}" "$OUC_SSH_TARGET" warp-ip "$@"
OC6_WARP_IP
chmod 755 "$LOCAL_BIN/warp-ip"

cat > "$LOCAL_SHARE/zen-guard-server.sh" <<'OC6_GUARD'
#!/bin/bash
# opencode6 guard — watches opencode's log for the free-usage wall
# ("QuotaExceeded") and rotates the exit IP on the France server.
#
# Fast path: rotates the IPv6 exit address (instant, no re-registration).
# After 4 consecutive walls it falls back to rotating the Cloudflare WARP
# identity (slow, new /64 + device ID) and switches the helper to WARP mode.
#
# Cooldown per wall: 10s -> 60s (IPv6 path), 300s for the WARP fallback.
#
# Configuration (optional): ~/.config/opencode6/guard.env
#   OUC_SSH_TARGET       SSH target of the France exit (root@host or alias)
#   OUC_SSH_KEY          private key for that target
#   OUC_SSH_CFG          ssh config file to use (-F)
#   OUC_LOG_FILE         opencode log to watch
#   OUC_STATE_DIR        guard state directory
#   OUC_REMOTE_HOP       remote fast-hop command   (default /usr/local/bin/warp-hop)
#   OUC_REMOTE_WARP_HOP  remote WARP-hop command   (default /usr/local/bin/warp-hop-warp)
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode6/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi

: "${OUC_SSH_TARGET:=vpn-exit}"
: "${OUC_SSH_KEY:=}"
: "${OUC_SSH_CFG:=}"
: "${OUC_LOG_FILE:=$HOME/.local/share/opencode/log/opencode.log}"
: "${OUC_STATE_DIR:=$HOME/.local/share/opencode6/guard}"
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

glog "opencode6 guard up — target=$OUC_SSH_TARGET, IPv6 fast path, WARP fallback after ${IPV6_FALLBACK_AFTER} hops"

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
OC6_GUARD
chmod 755 "$LOCAL_SHARE/zen-guard-server.sh"

cat > "$LOCAL_SHARE/opencode6-tunnel.sh" <<'OC6_TUNNEL'
#!/usr/bin/env bash
# opencode6 tunnel — keeps the SSH forwards that carry opencode traffic.
#
#   local 20810 -> server 127.0.0.1:10810   opencode6 SOCKS (rotating IPv6)
#   local 20808 -> dynamic SOCKS            server normal egress
#
# The HTTP proxy (opencode6-http-bridge.py) decides which one to use per host.
# Configuration: ~/.config/opencode6/guard.env
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode6/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi
: "${OUC_SSH_TARGET:?set OUC_SSH_TARGET in $GUARD_ENV}"

FAST_PORT="${OC6_FAST_PORT:-20810}"
DYN_PORT="${OC6_DYN_PORT:-20808}"
REMOTE_PORT="${OC6_REMOTE_SOCKS_PORT:-10810}"

ARGS=(-N -o BatchMode=yes -o ConnectTimeout=15 -o ExitOnForwardFailure=yes
      -o ServerAliveInterval=15 -o ServerAliveCountMax=3
      -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
[ -n "${OUC_SSH_CFG:-}" ] && ARGS+=(-F "$OUC_SSH_CFG")
[ -n "${OUC_SSH_KEY:-}" ] && ARGS+=(-i "$OUC_SSH_KEY" -o IdentitiesOnly=yes)

exec ssh "${ARGS[@]}" \
  -L "127.0.0.1:${FAST_PORT}:127.0.0.1:${REMOTE_PORT}" \
  -D "127.0.0.1:${DYN_PORT}" \
  "$OUC_SSH_TARGET"
OC6_TUNNEL
chmod 755 "$LOCAL_SHARE/opencode6-tunnel.sh"

cat > "$LOCAL_SHARE/opencode6-http-bridge.py" <<'OC6_BRIDGE'
#!/usr/bin/env python3
"""opencode6 HTTP proxy — one local proxy in front of opencode.

Two upstreams, both opened by the opencode6 SSH tunnel:

  * opencode.ai / models.dev -> the server's opencode6 SOCKS helper
    (127.0.0.1:20810 -> exit 127.0.0.1:10810). Every connection is bound to
    the server's current rotating IPv6 address.
  * everything else          -> the tunnel's dynamic SOCKS (127.0.0.1:20808),
    i.e. the server's normal egress, so other opencode traffic still works.

Only the rotating domains hit the quota-keyed IPv6 path. The proxy speaks
HTTP CONNECT (and plain HTTP) so Bun/opencode can use it via HTTPS_PROXY.

Env (set in ~/.config/opencode6/guard.env):
  OC6_HTTP_BIND     default 127.0.0.1:20809
  OC6_FAST_SOCKS    default 127.0.0.1:20810
  OC6_SLOW_SOCKS    default 127.0.0.1:20808
  OC6_FAST_DOMAINS  default opencode.ai,models.dev
"""
import os
import select
import socket
import struct
import sys
import threading
import time
from urllib.parse import urlsplit

BUFSIZE = 65536
TIMEOUT = 30


def pair(name, default):
    value = os.environ.get(name, default).strip()
    host, _, port = value.rpartition(":")
    if not host:
        host, port = "127.0.0.1", value
    return host, int(port)


BIND_HOST, BIND_PORT = pair("OC6_HTTP_BIND", "127.0.0.1:20809")
FAST_HOST, FAST_PORT = pair("OC6_FAST_SOCKS", "127.0.0.1:20810")
SLOW_HOST, SLOW_PORT = pair("OC6_SLOW_SOCKS", "127.0.0.1:20808")
FAST_DOMAINS = tuple(
    d.strip().lower().rstrip(".")
    for d in os.environ.get("OC6_FAST_DOMAINS", "opencode.ai,models.dev").split(",")
    if d.strip()
)

LOGF = sys.stdout
LOGLOCK = threading.Lock()
DEBUG = bool(os.environ.get("OC6_DEBUG"))


def log(msg):
    with LOGLOCK:
        print(f"{time.strftime('%H:%M:%S')} {msg}", file=LOGF, flush=True)


def recvn(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise OSError("short SOCKS reply")
        data += chunk
    return data


def is_ipv4(host):
    try:
        socket.inet_pton(socket.AF_INET, host)
        return True
    except OSError:
        return False


def is_ipv6(host):
    try:
        socket.inet_pton(socket.AF_INET6, host)
        return True
    except OSError:
        return False


def socks5_connect(proxy_host, proxy_port, host, port):
    s = socket.create_connection((proxy_host, proxy_port), timeout=TIMEOUT)
    s.settimeout(TIMEOUT)
    s.sendall(b"\x05\x01\x00")
    if recvn(s, 2) != b"\x05\x00":
        raise OSError("SOCKS auth rejected")
    if is_ipv4(host):
        addr = b"\x01" + socket.inet_aton(host)
    elif is_ipv6(host):
        addr = b"\x04" + socket.inet_pton(socket.AF_INET6, host)
    else:
        name = host.encode("idna")
        if len(name) > 255:
            raise OSError("host name too long")
        addr = b"\x03" + bytes([len(name)]) + name
    s.sendall(b"\x05\x01\x00" + addr + struct.pack("!H", port))
    reply = recvn(s, 4)
    if reply[1] != 0:
        raise OSError(f"SOCKS connect failed (code {reply[1]})")
    atyp = reply[3]
    if atyp == 1:
        recvn(s, 4)
    elif atyp == 4:
        recvn(s, 16)
    elif atyp == 3:
        recvn(s, recvn(s, 1)[0])
    else:
        raise OSError("bad SOCKS address type")
    recvn(s, 2)  # bound port
    s.settimeout(None)
    return s


def fast_path(host):
    h = host.lower().rstrip(".")
    return any(h == d or h.endswith("." + d) for d in FAST_DOMAINS)


def split_authority(authority, default_port):
    authority = authority.strip()
    if authority.startswith("["):
        end = authority.find("]")
        if end < 0:
            raise ValueError("bad IPv6 authority")
        host = authority[1:end]
        rest = authority[end + 1 :]
        port = int(rest[1:]) if rest.startswith(":") and rest[1:] else default_port
        return host, port
    if authority.count(":") == 1:
        host, port = authority.rsplit(":", 1)
        return host, int(port)
    return authority, default_port


def read_headers(client):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = client.recv(4096)
        if not chunk:
            return None, None
        data += chunk
        if len(data) > 65536:
            raise ValueError("headers too large")
    head, _, rest = data.partition(b"\r\n\r\n")
    return head, rest


def relay(a, b):
    sockets = [a, b]
    try:
        while True:
            readable, _, errored = select.select(sockets, [], sockets, 120)
            if errored:
                break
            if not readable:
                break
            for src in readable:
                dst = b if src is a else a
                chunk = src.recv(BUFSIZE)
                if not chunk:
                    return
                dst.sendall(chunk)
    except OSError:
        pass


def handle(client, peer):
    client.settimeout(TIMEOUT)
    try:
        head, rest = read_headers(client)
        if head is None:
            return
        lines = head.split(b"\r\n")
        try:
            method, target, version = lines[0].decode("latin-1").split(" ", 2)
        except ValueError:
            client.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
            return

        if method.upper() == "CONNECT":
            host, port = split_authority(target, 443)
            kind = "CONNECT"
            path = ""
        else:
            parts = urlsplit(target)
            if not parts.hostname:
                client.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
                return
            host = parts.hostname
            port = parts.port or (443 if parts.scheme == "https" else 80)
            kind = method
            path = parts.path or "/"
            if parts.query:
                path += "?" + parts.query

        fast = fast_path(host)
        proxy_host, proxy_port = (FAST_HOST, FAST_PORT) if fast else (SLOW_HOST, SLOW_PORT)
        upstream = socks5_connect(proxy_host, proxy_port, host, port)
        log(f"{peer[0]}:{peer[1]} {kind} {host}:{port} -> {'fast' if fast else 'slow'}")
        if DEBUG:
            log(f"  rest={len(rest or b'')} {rest[:12].hex() if rest else ''}")

        if method.upper() == "CONNECT":
            client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            if rest:
                upstream.sendall(rest)
        else:
            keep = []
            for line in lines[1:]:
                low = line.lower()
                if low.startswith((b"proxy-connection:", b"connection:", b"keep-alive:")):
                    continue
                keep.append(line)
            keep.append(b"Connection: close")
            out = (
                f"{method} {path} {version}\r\n".encode("latin-1")
                + b"\r\n".join(keep)
                + b"\r\n\r\n"
            )
            upstream.sendall(out + (rest or b""))
        relay(client, upstream)
        upstream.close()
    except Exception as exc:  # noqa: BLE001 - one bad client must not stop the proxy
        log(f"{peer[0]}:{peer[1]} error: {exc}")
    finally:
        try:
            client.close()
        except OSError:
            pass


def main():
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((BIND_HOST, BIND_PORT))
    server.listen(128)
    log(
        f"opencode6 proxy on {BIND_HOST}:{BIND_PORT} "
        f"fast={FAST_HOST}:{FAST_PORT} slow={SLOW_HOST}:{SLOW_PORT} "
        f"domains={','.join(FAST_DOMAINS)}"
    )
    while True:
        client, peer = server.accept()
        threading.Thread(target=handle, args=(client, peer), daemon=True).start()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
OC6_BRIDGE
chmod 755 "$LOCAL_SHARE/opencode6-http-bridge.py"

cat > "$LOCAL_SHARE/opencode6-doctor.sh" <<'OC6_DOCTOR'
#!/usr/bin/env bash
# opencode6 doctor — one screen telling you what is alive.
set -u

GUARD_ENV="${XDG_CONFIG_HOME:-$HOME/.config}/opencode6/guard.env"
if [ -r "$GUARD_ENV" ]; then
  # shellcheck disable=SC1090
  . "$GUARD_ENV"
fi

TARGET="${OUC_SSH_TARGET:-}"
HTTP_PORT="${OC6_HTTP_PORT:-20809}"
FAST_PORT="${OC6_FAST_PORT:-20810}"
DYN_PORT="${OC6_DYN_PORT:-20808}"

ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; }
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
echo "  opencode6 doctor"
echo "  ---------------"

[ -n "$TARGET" ] && ok "target: $TARGET" || bad "OUC_SSH_TARGET is not set in $GUARD_ENV"

if [ -n "$TARGET" ] && ssh "${SSH_ARGS[@]}" "$TARGET" true >/dev/null 2>&1; then
  ok "SSH: key auth works"
  cur=$(ssh "${SSH_ARGS[@]}" "$TARGET" 'cat /var/lib/opencode6/current 2>/dev/null' 2>/dev/null)
  [ -n "$cur" ] && ok "exit IPv6: $cur" || say "no /var/lib/opencode6/current on the server"
else
  bad "SSH: key auth failed (run: ssh-copy-id $TARGET)"
fi

active opencode6-tunnel.service && ok "tunnel service: active" || bad "tunnel service: not active"
active opencode6-proxy.service && ok "proxy service: active" || bad "proxy service: not active"
active opencode6-guard.service && ok "guard service: active" || bad "guard service: not active"

port_up "$FAST_PORT" && ok "fast SOCKS :$FAST_PORT listening" || bad "fast SOCKS :$FAST_PORT down"
port_up "$DYN_PORT" && ok "dynamic SOCKS :$DYN_PORT listening" || bad "dynamic SOCKS :$DYN_PORT down"
port_up "$HTTP_PORT" && ok "HTTP proxy :$HTTP_PORT listening" || bad "HTTP proxy :$HTTP_PORT down"

real="${OC6_REAL_OPENCODE:-}"
[ -x "$real" ] && ok "opencode: $real" || bad "opencode binary not found"

if command -v curl >/dev/null 2>&1 && port_up "$HTTP_PORT"; then
  v4=$(curl -fsS --max-time 15 -x "http://127.0.0.1:$HTTP_PORT" https://api64.ipify.org 2>/dev/null)
  [ -n "$v4" ] && ok "proxy egress: $v4" || bad "proxy egress: no answer"
  code=$(curl -sS -o /dev/null --max-time 20 -w '%{http_code}' \
    -x "http://127.0.0.1:$HTTP_PORT" https://opencode.ai/ 2>/dev/null)
  [ "$code" = "200" ] && ok "opencode.ai via rotating IPv6: HTTP $code" \
    || bad "opencode.ai via rotating IPv6: HTTP ${code:-000}"
fi

last=$(tail -n 1 "${OC6_STATE_DIR:-$HOME/.local/share/opencode6/guard}/guard.log" 2>/dev/null)
[ -n "$last" ] && say "guard: $last"

echo
OC6_DOCTOR
chmod 755 "$LOCAL_SHARE/opencode6-doctor.sh"

cat > "$GUARD_UNIT" <<'OC6_UNIT'
[Unit]
Description=opencode6 guard — rotate the exit IP on the free-usage wall
After=network-online.target

[Service]
Type=simple
ExecStart=/bin/bash %h/.local/share/opencode6/zen-guard-server.sh
Restart=always
RestartSec=15

[Install]
WantedBy=default.target
OC6_UNIT
chmod 644 "$GUARD_UNIT"

cat > "$TUNNEL_UNIT" <<'OC6_TUNNEL_UNIT'
[Unit]
Description=opencode6 tunnel — SSH forwards to the exit server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/bin/bash %h/.local/share/opencode6/opencode6-tunnel.sh
Restart=always
RestartSec=5
KillMode=mixed

[Install]
WantedBy=default.target
OC6_TUNNEL_UNIT
chmod 644 "$TUNNEL_UNIT"

cat > "$PROXY_UNIT" <<'OC6_PROXY_UNIT'
[Unit]
Description=opencode6 proxy — rotating IPv6 for opencode.ai / models.dev
After=network-online.target opencode6-tunnel.service
Wants=opencode6-tunnel.service

[Service]
Type=simple
EnvironmentFile=-%h/.config/opencode6/guard.env
ExecStart=/usr/bin/env python3 %h/.local/share/opencode6/opencode6-http-bridge.py
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
OC6_PROXY_UNIT
chmod 644 "$PROXY_UNIT"

ln -sf "$LOCAL_BIN/warp-hop" "$LOCAL_BIN/opencode6-hop"
ln -sf "$LOCAL_BIN/warp-ip" "$LOCAL_BIN/opencode6-ip"
ln -sf "$LOCAL_SHARE/opencode6-doctor.sh" "$LOCAL_BIN/opencode6-doctor"

{
  echo "# generated by install.sh on $(date -u +%FT%TZ)"
  echo "OUC_SSH_TARGET=\"$SERVER\""
  echo "OUC_SSH_KEY=\"$SSH_KEY\""
  echo "OUC_SSH_CFG=\"$SSH_CFG\""
  echo "OUC_LOG_FILE=\"$LOG_FILE\""
  echo "OC6_HTTP_PORT=\"$HTTP_PORT\""
  echo "OC6_FAST_PORT=\"$FAST_PORT\""
  echo "OC6_DYN_PORT=\"$DYN_PORT\""
  echo "OC6_REMOTE_SOCKS_PORT=\"$REMOTE_PORT\""
  echo "OC6_REAL_OPENCODE=\"$OC_REAL\""
} > "$GUARD_ENV"
chmod 600 "$GUARD_ENV"

# --- launcher --------------------------------------------------------------

if [ -e "$LAUNCHER" ] && ! grep -q 'opencode6 launcher' "$LAUNCHER" 2>/dev/null; then
  cp -p "$LAUNCHER" "$LAUNCHER.pre-opencode6"
  note "backed up the existing launcher to $(basename "$LAUNCHER").pre-opencode6"
fi

cat > "$LAUNCHER" <<OC6_LAUNCHER
#!/usr/bin/env bash
# opencode6 launcher — send opencode through the tunnel.
# opencode.ai / models.dev exit the rotating IPv6; everything else uses the
# server's normal egress. Commands: warp-ip, warp-hop, opencode6-doctor.
GUARD_ENV="\$HOME/.config/opencode6/guard.env"
[ -r "\$GUARD_ENV" ] && . "\$GUARD_ENV"
PORT="\${OC6_HTTP_PORT:-$HTTP_PORT}"
export HTTPS_PROXY="http://127.0.0.1:\$PORT"
export HTTP_PROXY="\$HTTPS_PROXY"
export ALL_PROXY="socks5h://127.0.0.1:\${OC6_DYN_PORT:-$DYN_PORT}"
export NO_PROXY="localhost,127.0.0.1,::1"
export no_proxy="\$NO_PROXY"
REAL="\${OC6_REAL_OPENCODE:-}"
if [ -z "\$REAL" ] || [ ! -x "\$REAL" ]; then
  for candidate in "\$HOME/.opencode/bin/opencode" /usr/local/bin/opencode /usr/bin/opencode; do
    if [ -x "\$candidate" ]; then REAL="\$candidate"; break; fi
  done
fi
if [ -z "\$REAL" ]; then
  echo "opencode6: opencode binary not found; re-run the installer" >&2
  exit 127
fi
exec "\$REAL" "\$@"
OC6_LAUNCHER
chmod 755 "$LAUNCHER"

# --- services --------------------------------------------------------------

if [ "$DO_ENABLE" = "1" ]; then
  if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user daemon-reload
    systemctl --user enable --now opencode6-tunnel.service opencode6-proxy.service opencode6-guard.service >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      systemctl --user is-active --quiet opencode6-tunnel.service \
        && systemctl --user is-active --quiet opencode6-proxy.service \
        && systemctl --user is-active --quiet opencode6-guard.service && break
      sleep 1
    done
    note "tunnel: $(systemctl --user is-active opencode6-tunnel.service 2>/dev/null || echo failed)"
    note "proxy : $(systemctl --user is-active opencode6-proxy.service 2>/dev/null || echo failed)"
    note "guard : $(systemctl --user is-active opencode6-guard.service 2>/dev/null || echo failed)"
  else
    note "no user systemd manager; starting the services in the background"
    mkdir -p "$LOCAL_SHARE/logs"
    nohup bash "$LOCAL_SHARE/opencode6-tunnel.sh" >"$LOCAL_SHARE/logs/tunnel.log" 2>&1 &
    nohup python3 "$LOCAL_SHARE/opencode6-http-bridge.py" >"$LOCAL_SHARE/logs/proxy.log" 2>&1 &
    nohup bash "$LOCAL_SHARE/zen-guard-server.sh" >"$LOCAL_SHARE/logs/guard.log" 2>&1 &
    disown -a 2>/dev/null || true
    sleep 2
    note "started tunnel, proxy, and guard (logs in $LOCAL_SHARE/logs)"
  fi
else
  note "services not started (--no-enable)"
fi

# --- verify ----------------------------------------------------------------

if [ "$DO_VERIFY" = "1" ] && [ "$DO_ENABLE" = "1" ] && command -v curl >/dev/null 2>&1; then
  note "verifying the tunnel"
  sleep 1
  v4=$(curl -fsS --max-time 15 -x "http://127.0.0.1:$HTTP_PORT" https://api64.ipify.org 2>/dev/null || true)
  [ -n "$v4" ] && note "proxy egress: $v4" || warn "proxy did not answer yet; run opencode6-doctor"
  code=$(curl -sS -o /dev/null --max-time 20 -w '%{http_code}' \
    -x "http://127.0.0.1:$HTTP_PORT" https://opencode.ai/ 2>/dev/null || true)
  if [ "$code" = "200" ]; then
    note "opencode.ai via the rotating IPv6: HTTP 200"
  else
    warn "opencode.ai check returned ${code:-no answer}; run opencode6-doctor"
  fi
fi

case ":$PATH:" in
  *":$LOCAL_BIN:"*) ;;
  *) warn "add $LOCAL_BIN to PATH, then reopen the terminal:
    export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
esac

note "ready"
echo
echo "  opencode            # launch (tunnel + rotating exit)"
echo "  warp-ip             # show the current exit IP"
echo "  warp-hop            # rotate the exit now (~3s)"
echo "  opencode6-doctor    # health check"
echo
echo "The guard watches ${LOG_FILE:-~/.local/share/opencode/log/opencode.log}"
echo "and rotates automatically when opencode reports a quota wall."
echo
echo "First launch: if opencode asks you to log in, do it once."
