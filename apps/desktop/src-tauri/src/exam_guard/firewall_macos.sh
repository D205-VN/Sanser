#!/bin/sh
# Sanser exam internet block for macOS (pf sub-anchor under com.apple/*).
# Launched elevated once per exam by exam_guard.rs with:
#   $1 = state dir, $2 = Sanser PID, $3 = deadline unix seconds, $4.. = allowed hosts
set -u
DIR="$1"
SANSER_PID="$2"
DEADLINE="$3"
shift 3
ANCHOR="com.apple/250.SanserExam"
ALIVE="$DIR/firewall-alive"
ON_FILE="$DIR/firewall-on"
STOP_FILE="$DIR/firewall-stop"
PF_TOKEN=""

mkdir -p "$DIR"
rm -f "$STOP_FILE"

cleanup() {
  /sbin/pfctl -a "$ANCHOR" -F all >/dev/null 2>&1 || true
  if [ -n "$PF_TOKEN" ]; then
    /sbin/pfctl -X "$PF_TOKEN" >/dev/null 2>&1 || true
  fi
  rm -f "$ALIVE" "$ON_FILE" "$STOP_FILE"
}
trap cleanup EXIT INT TERM HUP

resolve_ips() {
  for host in "$@"; do
    case "$host" in
      *[0-9].[0-9]*|*:* ) printf '%s\n' "$host" ;;
    esac
    /usr/bin/dscacheutil -q host -a name "$host" 2>/dev/null | /usr/bin/awk '/^(ip_address|ipv6_address):/ { print $2 }'
  done | /usr/bin/awk 'NF && !seen[$0]++'
}

TOKEN_OUT="$(/sbin/pfctl -E 2>&1 || true)"
PF_TOKEN="$(printf '%s\n' "$TOKEN_OUT" | /usr/bin/awk -F'Token : ' '/Token : / { print $2; exit }')"

CURRENT=""
TICK=0
while :; do
  if ! /bin/kill -0 "$SANSER_PID" 2>/dev/null; then
    break
  fi
  if [ -f "$STOP_FILE" ]; then
    break
  fi
  NOW="$(/bin/date +%s)"
  if [ "$NOW" -ge "$DEADLINE" ]; then
    break
  fi
  if [ $((TICK % 15)) -eq 0 ]; then
    IPS="$(resolve_ips "$@")"
    if [ -n "$IPS" ]; then
      LIST="$(printf '%s' "$IPS" | /usr/bin/tr '\n' ' ' | /usr/bin/sed 's/ *$//')"
      if [ "$LIST" != "$CURRENT" ]; then
        RULES="pass out quick on lo0 all
pass out quick proto { tcp, udp } from any to any port 53
pass out quick proto udp from any to any port { 67, 68, 546, 547 }
pass out quick to { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 127.0.0.0/8, 224.0.0.0/4, fe80::/10, ff00::/8, $LIST }
block return out quick all
"
        if printf '%s' "$RULES" | /sbin/pfctl -a "$ANCHOR" -f - >/dev/null 2>&1; then
          CURRENT="$LIST"
          printf '%s\n' "$CURRENT" > "$ON_FILE"
        fi
      fi
    fi
  fi
  if [ -n "$CURRENT" ]; then
    printf 'ok\n' > "$ALIVE"
  else
    printf 'waiting\n' > "$ALIVE"
  fi
  TICK=$((TICK + 1))
  /bin/sleep 2
done
