#!/usr/bin/env bash
# bmc-remote.sh - control Minerva's BMC from Nudge.
#
# Works even when the BMC has no usable IPv4, by falling back to the IPv6
# link-local address derived from its MAC. That address cannot go stale:
# it needs no DHCP, survives firmware resets, and is interface-scoped so it
# is immune to the duplicate-IP/asymmetric-routing failure that breaks IPv4.
#
# No secrets in this file. Password comes from $BMC_PASS or $BMC_PASS_FILE.
set -Eeuo pipefail

BMC_IPV4="${BMC_IPV4:-192.168.1.162}"
BMC_MAC="${BMC_MAC:-CC:28:AA:D1:92:56}"        # eth0 (switch side)
BMC_IFACE="${BMC_IFACE:-eno1}"                 # Nudge NIC on the switch
BMC_USER="${BMC_USER:-admin}"
BMC_PASS_FILE="${BMC_PASS_FILE:-$HOME/pswd.txt}"
TUNNEL_BIND="${TUNNEL_BIND:-127.0.0.1}"

die(){ echo "error: $*" >&2; exit 1; }

load_pass(){
  if [[ -n "${BMC_PASS:-}" ]]; then printf "%s" "$BMC_PASS"; return; fi
  [[ -r "$BMC_PASS_FILE" ]] || die "no password: set BMC_PASS or create $BMC_PASS_FILE"
  tr -d "\r\n" < "$BMC_PASS_FILE"
}

# MAC -> IPv6 link-local (EUI-64: flip universal/local bit, insert ff:fe)
mac_to_ll(){
  local m="${1//-/:}" o
  IFS=: read -r a b c d e f <<<"${m,,}"
  o=$(printf "%02x" $(( 0x$a ^ 2 )))
  printf "fe80::%s%s:%sff:fe%s:%s%s" "$o" "$b" "$c" "$d" "$e" "$f"
}

# Pick a working base URL.
# Link-local FIRST: it is interface-scoped, needs no DHCP, and is immune to the
# duplicate-IP/asymmetric-routing failure that can make IPv4 answer ARP but
# never complete a conversation. IPv4 is the fallback.
discover(){
  local ll
  ll="$(mac_to_ll "$BMC_MAC")"
  if curl -6 -ks --connect-timeout 3 "https://[${ll}%${BMC_IFACE}]/redfish/v1/" >/dev/null 2>&1; then
    echo "https://[${ll}%${BMC_IFACE}]"; return
  fi
  if curl -ks --connect-timeout 3 "https://${BMC_IPV4}/redfish/v1/" >/dev/null 2>&1; then
    echo "https://${BMC_IPV4}"; return
  fi
  die "BMC unreachable at ${ll}%${BMC_IFACE} and ${BMC_IPV4}"
}

# Host:port for socat/ssh targets, plus whether to bind to the interface.
raw_target(){
  local base="$1"
  if [[ "$base" == *"["* ]]; then
    echo "$(mac_to_ll "$BMC_MAC")"
  else
    echo "$BMC_IPV4"
  fi
}

rf(){ # rf <base> <method> <path> [data]
  local base="$1" method="$2" path="$3" data="${4:-}" pass
  pass="$(load_pass)"
  if [[ -n "$data" ]]; then
    curl -ksS -u "${BMC_USER}:${pass}" -X "$method" \
      -H "Content-Type: application/json" -d "$data" "${base}${path}"
  else
    curl -ksS -u "${BMC_USER}:${pass}" -X "$method" "${base}${path}"
  fi
}

power_state(){
  rf "$1" GET /redfish/v1/Systems/Self 2>/dev/null \
    | python3 -c "import json,sys; print(json.load(sys.stdin).get(\"PowerState\",\"unknown\"))" 2>/dev/null \
    || echo unknown
}

do_reset(){ # do_reset <base> <ResetType>
  rf "$1" POST /redfish/v1/Systems/Self/Actions/ComputerSystem.Reset "{\"ResetType\":\"$2\"}" >/dev/null
  echo "sent: $2"
}

usage(){ cat <<EOF
usage: $(basename "$0") <command>

  status           show power state, draw and where the BMC was found
  on               power on
  off              graceful shutdown
  forceoff         hard power off
  cycle            force restart (use when the host is wedged)
  tunnel [ports]   forward BMC ports over SSH-reachable localhost
                   default ports: 443 5900   (web UI, KVM)
  stop-tunnel      tear down forwards started by this script

env: BMC_IPV4 BMC_MAC BMC_IFACE BMC_USER BMC_PASS BMC_PASS_FILE TUNNEL_BIND
EOF
}

main(){
  local cmd="${1:-status}" base
  case "$cmd" in
    -h|--help|help) usage; exit 0;;
    stop-tunnel) pkill -f "socat .*bmc-remote" 2>/dev/null || true; echo "tunnels stopped"; exit 0;;
  esac

  base="$(discover)"
  case "$cmd" in
    status)
      echo "bmc:   $base"
      echo "power: $(power_state "$base")"
      rf "$base" GET /redfish/v1/Chassis/Self/Power 2>/dev/null \
        | python3 -c "import json,sys; print(\"watts:\", json.load(sys.stdin)[\"PowerControl\"][0].get(\"PowerConsumedWatts\"))" 2>/dev/null || true
      ;;
    on)       do_reset "$base" On ;;
    off)      do_reset "$base" GracefulShutdown ;;
    forceoff) do_reset "$base" ForceOff ;;
    cycle)    do_reset "$base" ForceRestart ;;
    tunnel)
      shift || true
      local ports=("${@:-443 5900}"); [[ $# -eq 0 ]] && ports=(443 5900)
      local host; host="$(raw_target "$base")"
      for p in "${ports[@]}"; do
        local lp=$((p + 10000))
        if [[ "$base" == *"["* ]]; then
          # link-local: socat drops the zone index, so bind to the device instead
          setsid socat "TCP-LISTEN:${lp},fork,reuseaddr,bind=${TUNNEL_BIND}" \
            "TCP6:[${host}]:${p},so-bindtodevice=${BMC_IFACE}" \
            </dev/null >/dev/null 2>&1 &
        else
          setsid socat "TCP-LISTEN:${lp},fork,reuseaddr,bind=${TUNNEL_BIND}" \
            "TCP:${host}:${p}" </dev/null >/dev/null 2>&1 &
        fi
        echo "  ${TUNNEL_BIND}:${lp} -> bmc:${p}"
      done
      echo "web UI: https://${TUNNEL_BIND}:10443"
      ;;
    *) usage; exit 1;;
  esac
}
main "$@"
