#!/usr/bin/env bash
# bmc-ensure.sh - run ON MINERVA (needs root + /dev/ipmi0).
#
# Idempotently guarantees a rescue account exists on the BMC, using the
# in-band IPMI interface. In-band needs no network and no BMC password, so
# this can rebuild access after a firmware update wipes accounts or resets
# the BMC network config -- the one case remote tools cannot help with.
#
# Passwords are AUTO-GENERATED and stored in $BMC_PASS_FILE (mode 600).
# Nothing secret is ever written to this repo. See .gitignore.
#
#   sudo ./bmc-ensure.sh              # dry-run, shows what it would do
#   sudo APPLY=1 ./bmc-ensure.sh      # create user, generate password if absent
#   sudo APPLY=1 ROTATE=1 ./bmc-ensure.sh   # force a brand new password
set -Eeuo pipefail

RESCUE_USER="${RESCUE_USER:-rescueadmin}"
BMC_PASS_FILE="${BMC_PASS_FILE:-/root/.bmc-rescue.pswd}"
CHANNEL="${CHANNEL:-1}"
APPLY="${APPLY:-0}"
ROTATE="${ROTATE:-0}"

log(){ echo "[bmc-ensure] $*"; }
die(){ echo "[bmc-ensure] error: $*" >&2; exit 1; }
run(){ if [[ "$APPLY" == "1" ]]; then "$@"; else echo "    DRY-RUN: $*"; fi; }

[[ $EUID -eq 0 ]] || die "must run as root"
[[ -c /dev/ipmi0 ]] || die "/dev/ipmi0 missing - try: modprobe ipmi_si ipmi_devintf"
command -v ipmitool >/dev/null || die "ipmitool not installed"
command -v openssl  >/dev/null || die "openssl not installed"

# BMC-safe password: 19 chars with upper, lower, digit and special.
# IPMI 2.0 caps passwords at 20 bytes - do not exceed that.
gen_pass(){ printf "%s_A9" "$(openssl rand -base64 48 | tr -dc "A-Za-z0-9" | head -c 16)"; }

ensure_pass_file(){
  [[ -n "${BMC_PASS:-}" ]] && return 0
  if [[ -s "$BMC_PASS_FILE" && "$ROTATE" != "1" ]]; then
    log "using existing password file $BMC_PASS_FILE"
    return 0
  fi
  local why="file missing"
  [[ "$ROTATE" == "1" ]] && why="ROTATE=1"
  if [[ "$APPLY" != "1" ]]; then
    echo "    DRY-RUN: would generate password ($why) -> $BMC_PASS_FILE"
    return 0
  fi
  umask 077
  mkdir -p "$(dirname "$BMC_PASS_FILE")"
  gen_pass > "$BMC_PASS_FILE"
  chmod 600 "$BMC_PASS_FILE"
  log "generated password ($why) -> $BMC_PASS_FILE (mode 600, value not printed)"
}

load_pass(){
  [[ -n "${BMC_PASS:-}" ]] && { printf "%s" "$BMC_PASS"; return; }
  [[ -r "$BMC_PASS_FILE" ]] || die "no password available at $BMC_PASS_FILE"
  tr -d "\r\n" < "$BMC_PASS_FILE"
}

log "current BMC users:"
ipmitool user list "$CHANNEL" 2>/dev/null | sed "s/^/    /"

SLOT="$(ipmitool user list "$CHANNEL" 2>/dev/null | awk -v u="$RESCUE_USER" "\$2==u {print \$1; exit}")"
if [[ -n "$SLOT" ]]; then
  log "user \"$RESCUE_USER\" exists in slot $SLOT - ensuring enabled and privileged"
else
  SLOT="$(ipmitool user list "$CHANNEL" 2>/dev/null | awk "NR>1 && \$1>2 && (\$2==\"\" || \$2==\"(Empty)\") {print \$1; exit}")"
  [[ -n "$SLOT" ]] || die "no free user slot on channel $CHANNEL"
  log "creating \"$RESCUE_USER\" in free slot $SLOT"
  run ipmitool user set name "$SLOT" "$RESCUE_USER"
fi

ensure_pass_file

if [[ "$APPLY" == "1" ]]; then
  ipmitool user set password "$SLOT" "$(load_pass)"
  log "password applied to slot $SLOT"
else
  echo "    DRY-RUN: ipmitool user set password $SLOT <redacted>"
fi

run ipmitool user enable "$SLOT"
run ipmitool channel setaccess "$CHANNEL" "$SLOT" callin=on ipmi=on link=on privilege=4

log "LAN config for channel $CHANNEL:"
ipmitool lan print "$CHANNEL" 2>/dev/null | grep -iE "IP Address|Subnet|Default Gateway|MAC Address|Source" | sed "s/^/    /"

cat <<NOTE

[bmc-ensure] reminders
  - Each BMC NIC needs a DISTINCT IP. Two interfaces sharing one address makes
    the BMC answer ARP on both but reply out only one, so it looks dead over
    IPv4 on the other segment while IPv6 link-local still works.
  - IPv6 link-local is derived from the MAC and never goes stale. Rescue
    tooling should prefer it - see bmc-remote.sh.
  - Re-run this after BIOS/firmware updates: they can wipe BMC accounts.
  - Default is DRY-RUN. Use APPLY=1 to change anything, ROTATE=1 for a new password.
  - Never commit the password file. See .gitignore in this directory.
NOTE
