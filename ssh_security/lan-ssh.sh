#!/usr/bin/env bash
# lan-ssh.sh - enable OpenSSH for the LOCAL SUBNET ONLY, alongside Tailscale SSH.
#
# setup.sh disables OpenSSH entirely so nothing is exposed to the public internet
# (see README). This re-enables it for same-network hosts only, without giving
# any of that exposure back and without disturbing Tailscale SSH.
#
# Three independent restrictions, so no single mistake opens the machine:
#   1. ListenAddress  - sshd binds ONLY the LAN address, never 0.0.0.0, so it is
#                       not reachable on a public IP or over IPv6 at all.
#   2. AllowUsers     - sshd rejects any source outside the local subnet.
#   3. ufw            - the subnet is the only thing allowed to reach port 22.
#
# Why ssh.service and NOT ssh.socket: socket activation binds 0.0.0.0:22 and
# ignores ListenAddress. That would also shadow Tailscale SSH on the tailnet
# address, and since AllowUsers excludes tailnet sources you would be locked out
# remotely. The socket is deliberately left disabled.
#
#   sudo ./lan-ssh.sh             # dry-run, shows every change
#   sudo APPLY=1 ./lan-ssh.sh     # apply
#   sudo APPLY=1 ./lan-ssh.sh --disable   # undo, back to Tailscale-only
set -Eeuo pipefail

DROPIN="/etc/ssh/sshd_config.d/10-lan-only.conf"
SSH_USER="${SSH_USER:-${SUDO_USER:-$USER}}"
APPLY="${APPLY:-0}"
# No SSH keys are installed for most fresh setups, so password auth is on by
# default or LAN login is impossible. Set ALLOW_PASSWORD=0 once keys are in place.
ALLOW_PASSWORD="${ALLOW_PASSWORD:-1}"
DISABLE=0
[[ "${1:-}" == "--disable" ]] && DISABLE=1

log(){ echo "[lan-ssh] $*"; }
die(){ echo "[lan-ssh] error: $*" >&2; exit 1; }
run(){ if [[ "$APPLY" == "1" ]]; then "$@"; else echo "    DRY-RUN: $*"; fi; }

[[ $EUID -eq 0 ]] || die "must run as root"

if [[ "$DISABLE" == "1" ]]; then
  log "reverting to Tailscale-only SSH"
  run rm -f "$DROPIN"
  run systemctl disable --now ssh.service
  run systemctl disable --now ssh.socket
  command -v ufw >/dev/null && run ufw --force delete allow from "${LAN_CIDR:-192.168.1.0/24}" to any port 22 proto tcp || true
  log "done. Tailscale SSH is unaffected and still your way in."
  exit 0
fi

# --- discover the LAN interface, ignoring tailscale/docker ---
LAN_IF="${LAN_IF:-$(ip -4 route show default 2>/dev/null \
  | grep -vE "tailscale|docker" | awk "{print \$5}" | head -1)}"
[[ -n "$LAN_IF" ]] || die "could not determine LAN interface (set LAN_IF=)"

LAN_CIDR_RAW="$(ip -4 -o addr show "$LAN_IF" scope global 2>/dev/null | awk "{print \$4}" | head -1)"
[[ -n "$LAN_CIDR_RAW" ]] || die "no global IPv4 on $LAN_IF"
LAN_IP="${LAN_CIDR_RAW%%/*}"
PREFIX="${LAN_CIDR_RAW##*/}"
# network address for the ufw/AllowUsers rule
IFS=. read -r o1 o2 o3 o4 <<<"$LAN_IP"
case "$PREFIX" in
  24) LAN_CIDR="${o1}.${o2}.${o3}.0/24";;
  16) LAN_CIDR="${o1}.${o2}.0.0/16";;
  *)  LAN_CIDR="${LAN_CIDR_RAW}";;
esac

log "interface : $LAN_IF"
log "address   : $LAN_IP/$PREFIX   (DHCP-assigned addresses can change; see note at end)"
log "subnet    : $LAN_CIDR"
log "user      : $SSH_USER"
log "password auth: $([[ "$ALLOW_PASSWORD" == "1" ]] && echo yes || echo "no (keys only)")"

if [[ "$ALLOW_PASSWORD" != "1" ]] && [[ ! -s "/home/${SSH_USER}/.ssh/authorized_keys" ]]; then
  die "ALLOW_PASSWORD=0 but ~${SSH_USER}/.ssh/authorized_keys is empty - you would be unable to log in"
fi

CONTENT="# Managed by dev_env/ssh_security/lan-ssh.sh - LAN-only OpenSSH.
# Tailscale SSH stays the remote path; this is for same-network hosts only.
ListenAddress ${LAN_IP}
AllowUsers ${SSH_USER}@${LAN_CIDR}
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication $([[ "$ALLOW_PASSWORD" == "1" ]] && echo yes || echo no)
KbdInteractiveAuthentication no
X11Forwarding no
"

log "writing $DROPIN:"
echo "$CONTENT" | sed "s/^/    | /"
if [[ "$APPLY" == "1" ]]; then
  install -d -m 755 /etc/ssh/sshd_config.d
  printf "%s" "$CONTENT" > "$DROPIN"
  chmod 644 "$DROPIN"
  # Validate BEFORE touching the running service. A bad config must never start.
  sshd -t || { rm -f "$DROPIN"; die "sshd config test FAILED - drop-in removed, nothing changed"; }
  log "sshd -t passed"
else
  echo "    DRY-RUN: would validate with sshd -t before restarting"
fi

# ssh.socket must stay disabled: it binds 0.0.0.0:22 and ignores ListenAddress.
run systemctl disable --now ssh.socket
run systemctl enable --now ssh.service
[[ "$APPLY" == "1" ]] && systemctl restart ssh.service || true

if command -v ufw >/dev/null; then
  log "ufw: allowing port 22 from $LAN_CIDR only"
  run ufw allow from "$LAN_CIDR" to any port 22 proto tcp
fi

if [[ "$APPLY" == "1" ]]; then
  sleep 1
  log "listening sockets on :22 (expect ONLY ${LAN_IP}:22):"
  ss -lntp 2>/dev/null | grep ":22 " | sed "s/^/    /" || echo "    (none - check: systemctl status ssh.service)"
  log "tailscale ssh still enabled: $(tailscale debug prefs 2>/dev/null | grep -o "\"RunSSH\": [a-z]*" || echo unknown)"
fi

cat <<NOTE

[lan-ssh] notes
  - sshd is bound to ${LAN_IP} ONLY. It is not reachable from the public
    internet or over IPv6, which is the point of this directory.
  - Tailscale SSH is untouched and remains the remote path in. Verify with
    'tailscale debug prefs | grep RunSSH'.
  - ${LAN_IP} is DHCP-assigned. If the lease changes, sshd will fail to bind
    and LAN SSH stops until this script is re-run. Tailscale SSH keeps working,
    so this is recoverable, not a lockout. A DHCP reservation avoids it.
  - Password auth is $([[ "$ALLOW_PASSWORD" == "1" ]] && echo "ENABLED because no keys were present" || echo disabled). Once you have installed a key, re-run with
    ALLOW_PASSWORD=0 for key-only LAN access.
  - Undo with: sudo APPLY=1 ./lan-ssh.sh --disable
NOTE
