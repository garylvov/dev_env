#!/usr/bin/env bash
# nudge-net-setup.sh - run ON NUDGE as root.
#
# Configures Nudge's switch-side NIC so it can reach Minerva's BMC. Without
# this, bmc-tunnel.sh and bmc-remote.sh have no path to the BMC at all, so
# this is the first thing to run when rebuilding Nudge from scratch.
#
# The switch segment has NO DHCP server, so the address must be static.
#
# Why /32 plus an explicit host route, rather than a /24:
#   Nudge is also on the router LAN over wifi, which owns the 192.168.1.0/24
#   subnet route. Giving eno1 a /24 creates a second, competing route for that
#   same subnet and traffic to the BMC can leave via wifi instead of the switch.
#   A /32 claims no subnet, and the explicit host route pins exactly one
#   address to eno1. If the BMC is moved to its own subnet (recommended, so
#   BMC eth0 and eth1 stop sharing an address), this still works unchanged.
set -Eeuo pipefail

IFACE="${IFACE:-eno1}"
CON="${CON:-Wired connection 1}"
# BMC eth0 now has its own subnet, so a normal /24 is correct here and no
# host-route trick is needed: 192.168.99.0/24 does not collide with the router
# LAN, so traffic cannot leak out over wifi.
# For the old single-subnet layout: NUDGE_IP=192.168.1.250/32 BMC_IP=192.168.1.162
NUDGE_IP="${NUDGE_IP:-192.168.99.1/24}"
BMC_IP="${BMC_IP:-192.168.99.2}"
BMC_MAC="${BMC_MAC:-cc:28:aa:d1:92:56}"

log(){ echo "[nudge-net] $*"; }
die(){ echo "[nudge-net] error: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "must run as root"
command -v nmcli >/dev/null || die "nmcli not found"
command -v socat >/dev/null || log "WARNING: socat missing - bmc-tunnel.sh needs it (apt install socat)"
command -v curl  >/dev/null || log "WARNING: curl missing - needed by all BMC scripts"

nmcli -g connection.id con show "$CON" >/dev/null 2>&1 || die "no NM profile named: $CON"

log "configuring $CON on $IFACE -> $NUDGE_IP, host route to $BMC_IP"
# never-default: this segment has no gateway, so it must never become the
# default route or it will blackhole Nudge's internet (and its Tailscale link).
nmcli con mod "$CON" \
  ipv4.method manual \
  ipv4.addresses "$NUDGE_IP" \
  ipv4.routes "${BMC_IP}/32" \
  ipv4.never-default yes \
  ipv6.method link-local \
  ipv6.never-default yes \
  connection.autoconnect yes

nmcli con up "$CON" ifname "$IFACE" >/dev/null && log "profile applied"

sleep 2
log "live state:"
ip -br addr show "$IFACE" | sed "s/^/    /"
ip route get "$BMC_IP" 2>/dev/null | head -1 | sed "s/^/    /" || true

# IPv6 link-local from the BMC MAC (EUI-64). This is the dependable path: it
# needs no DHCP and is interface-scoped, so replies cannot exit the wrong NIC.
ll(){ local m="${1//-/:}"; IFS=: read -r a b c d e f <<<"${m,,}"
      printf "fe80::%02x%s:%sff:fe%s:%s%s" $(( 0x$a ^ 2 )) "$b" "$c" "$d" "$e" "$f"; }
LL="$(ll "$BMC_MAC")"

log "verifying BMC reachability"
if curl -6 -ks --connect-timeout 4 "https://[${LL}%${IFACE}]/redfish/v1/" >/dev/null 2>&1; then
  log "  OK  link-local  ${LL}%${IFACE}"
else
  log "  FAIL link-local ${LL}%${IFACE} - check the cable to the switch"
fi
if curl -ks --connect-timeout 4 "https://${BMC_IP}/redfish/v1/" >/dev/null 2>&1; then
  log "  OK  IPv4        ${BMC_IP}"
else
  log "  FAIL IPv4       ${BMC_IP} - expected if BMC eth0/eth1 still share an address"
fi

log "done. Next: ./bmc-tunnel.sh --start"
