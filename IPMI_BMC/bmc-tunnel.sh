#!/usr/bin/env bash
# bmc-tunnel.sh - forward Minerva's BMC web UI / KVM over Tailscale, from Nudge.
#
# Why this exists in this form:
#   * The BMC IPv4 address is not dependable. It has been DHCP, static, and at one
#     point duplicated across two BMC NICs - which made it answer ARP but never
#     complete a conversation from the switch side.
#   * IPv6 link-local is derived from the BMC MAC (EUI-64). It needs no DHCP, is
#     immune to that duplicate-IP failure, and survives firmware resets.
#     So we try link-local FIRST and fall back to IPv4.
#   * socat silently DROPS the %iface zone index on link-local targets and then
#     fails with "Network is unreachable". Hence so-bindtodevice=.
#
# No credentials are needed or stored: this only forwards TCP.
set -Eeuo pipefail

BMC_MAC="${BMC_MAC:-CC:28:AA:D1:92:56}"   # eth0, the NIC on the switch
BMC_IFACE="${BMC_IFACE:-eno1}"            # Nudge NIC on that same switch
BMC_IPV4="${BMC_IPV4:-192.168.1.162}"
if [[ -z "${PORTS+x}" ]]; then PORTS=(443 80 5900); fi
PIDFILE="${PIDFILE:-${XDG_RUNTIME_DIR:-$HOME}/.bmc-tunnel.pids}"

die(){ echo "error: $*" >&2; exit 1; }
have(){ command -v "$1" >/dev/null 2>&1; }

mac_to_ll(){
  local m="${1//-/:}"
  IFS=: read -r a b c d e f <<<"${m,,}"
  printf "fe80::%02x%s:%sff:fe%s:%s%s" $(( 0x$a ^ 2 )) "$b" "$c" "$d" "$e" "$f"
}

ts_ip(){ tailscale ip -4 2>/dev/null | head -1; }

usage(){ cat <<EOF
usage: $(basename "$0") [--start|--stop] [-b IPV4] [-m MAC] [-i IFACE]

  --start   (default) forward BMC ports and print URLs
  --stop    tear down forwards started by this script

Local ports are the BMC port + 10000: 443 -> 10443, 80 -> 10080, 5900 -> 15900.
Reachable from any Tailscale peer at the printed address.
EOF
exit 0; }

STOP=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --start) STOP=0; shift;;
    --stop)  STOP=1; shift;;
    -b|--bmc)   BMC_IPV4="$2"; shift 2;;
    -m|--mac)   BMC_MAC="$2";  shift 2;;
    -i|--iface) BMC_IFACE="$2"; shift 2;;
    -h|--help) usage;;
    *) die "unknown argument: $1";;
  esac
done

if [[ "$STOP" == "1" ]]; then
  if [[ -f "$PIDFILE" ]]; then
    while read -r pid; do [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true; done < "$PIDFILE"
    rm -f "$PIDFILE"
  fi
  pkill -f "socat TCP-LISTEN:1[05][049][08]0*" 2>/dev/null || true
  echo "tunnels stopped"; exit 0
fi

have socat || die "socat not installed (apt install socat)"

LL="$(mac_to_ll "$BMC_MAC")"
MODE=""
if curl -6 -ks --connect-timeout 3 "https://[${LL}%${BMC_IFACE}]/redfish/v1/" >/dev/null 2>&1; then
  MODE="ll";   echo "BMC found via IPv6 link-local: ${LL}%${BMC_IFACE}"
elif curl -ks --connect-timeout 3 "https://${BMC_IPV4}/redfish/v1/" >/dev/null 2>&1; then
  MODE="v4";   echo "BMC found via IPv4: ${BMC_IPV4}"
else
  die "BMC unreachable via ${LL}%${BMC_IFACE} or ${BMC_IPV4}"
fi

BIND="$(ts_ip)"; [[ -n "$BIND" ]] || BIND="127.0.0.1"
: > "$PIDFILE"

for p in "${PORTS[@]}"; do
  lp=$((p + 10000))
  if [[ "$MODE" == "ll" ]]; then
    # so-bindtodevice is required: socat discards the %iface zone index
    setsid socat "TCP-LISTEN:${lp},fork,reuseaddr,bind=${BIND}" \
      "TCP6:[${LL}]:${p},so-bindtodevice=${BMC_IFACE}" </dev/null >/dev/null 2>&1 &
  else
    setsid socat "TCP-LISTEN:${lp},fork,reuseaddr,bind=${BIND}" \
      "TCP:${BMC_IPV4}:${p}" </dev/null >/dev/null 2>&1 &
  fi
  echo "$!" >> "$PIDFILE"
  echo "  ${BIND}:${lp}  ->  bmc:${p}"
done

cat <<EOF

  web UI : https://${BIND}:10443
  KVM    : ${BIND}:15900
  stop   : $(basename "$0") --stop
EOF
