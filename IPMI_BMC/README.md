# IPMI / BMC remote control for Minerva

Utilities to remotely power and rescue [Minerva](https://garylvov.com/projects/minerva/),
my workstation (ASUS WRX90 SAGE SE, which has an AMI MegaRAC BMC).

An Intel NUC (**Nudge**) stays powered on and reachable over Tailscale. Nudge sits on a
network switch; so does Minerva's BMC. I usually keep Minerva off when not training,
since it draws far more at idle than the NUC.

Wake-on-LAN was the original plan, but the Intel X70-TL adapters don't appear to honour
magic packets despite BIOS claiming support. Hence the BMC.

## Network layout

The BMC has two NICs, and they are on **different segments**:

| NIC | MAC | Segment | Addressing |
|-----|-----|---------|------------|
| `eth0` | `cc:28:aa:d1:92:56` | isolated switch, shared with Nudge | static `192.168.99.2/24`, **no DHCP server here** |
| `eth1` | `cc:28:aa:d1:92:57` | router LAN | DHCP, currently `192.168.1.162` |

They must hold **different** IPs. They once both held `192.168.1.162`: the BMC answered ARP
on both but completed conversations on only one, so it looked completely dead over IPv4
from the switch while responding normally from the router side. Giving the switch segment
its own subnet (`192.168.99.0/24`) makes that collision impossible.

Note the DHCP reservation referenced by `bmc_net_reset.sh` must target **`eth1`**
(`cc:28:aa:d1:92:57`). A reservation for `eth0` can never take effect, because `eth0` is on
the isolated switch segment where no DHCP server exists.

## Scripts

### `bmc-tunnel.sh` — run on Nudge

```bash
./bmc-tunnel.sh --start     # forward BMC web UI + KVM, print URLs
./bmc-tunnel.sh --stop      # tear down
```

Forwards `443`/`80`/`5900` to local ports `+10000`, bound to Nudge's Tailscale address so
any tailnet peer can reach them.

### `bmc-remote.sh` — run on Nudge

```bash
./bmc-remote.sh status      # power state + draw, and which path reached the BMC
./bmc-remote.sh on | off | cycle
```

### `bmc-ensure.sh` — run on Minerva as root

```bash
sudo ./bmc-ensure.sh                    # dry-run
sudo APPLY=1 ./bmc-ensure.sh            # ensure rescue user, generate password if absent
sudo APPLY=1 ROTATE=1 ./bmc-ensure.sh   # force a new password
```

Uses the **in-band** IPMI interface (`/dev/ipmi0`), which needs no network and no BMC
password. That makes it the bootstrap of last resort: it can recreate credentials after a
firmware update wipes them, which no remote tool can do. Passwords are generated
automatically into `$BMC_PASS_FILE` (default `/root/.bmc-rescue.pswd`, mode 600).

### `bmc_net_reset.sh` — run on Minerva as root

Recovers `eth1` after a firmware update wipes the BMC network back to DHCP `0.0.0.0`,
by forcing a fresh lease and verifying it lands on the reserved address.

## Address discovery, and why link-local comes first

`bmc-tunnel.sh` and `bmc-remote.sh` both try **IPv6 link-local before IPv4**.

The link-local address is derived from the BMC MAC via EUI-64
(`cc:28:aa:d1:92:56` -> `fe80::ce28:aaff:fed1:9256`). It needs no DHCP, survives firmware
resets, and is **interface-scoped**, so a reply physically cannot leave by the wrong NIC.
That makes it the one address that kept working through a duplicate-IP outage, and the
only way in when the switch segment has no DHCP server to hand out anything else.

IPv4 remains the fallback, self-healing via the router reservation that `bmc_net_reset.sh`
depends on:

```
DHCP reservation on 192.168.1.1:  cc:28:aa:d1:92:57 -> 192.168.1.162
```

## Rebuilding from scratch

Run in this order. Steps 1 and 2 are the ones that need physical-access-free bootstrapping;
everything after is just usage.

1. **On Nudge, as root:** `./nudge-net-setup.sh`
   Static-addresses the switch-side NIC and verifies it can see the BMC. The switch segment
   has no DHCP server, so nothing works until this runs.

2. **On Minerva, as root:** `sudo APPLY=1 ./bmc-ensure.sh`
   Only needed if BMC credentials were lost or wiped. Works in-band over `/dev/ipmi0`, so it
   needs no BMC password and no BMC network.

3. **On Nudge:** `./bmc-tunnel.sh --start` for the web UI and KVM, or `./bmc-remote.sh status`
   for power control.

If Minerva is powered off or wedged, step 2 is unavailable - which is exactly why step 1 and
the link-local path matter. They do not depend on Minerva running at all.

## Hard-won notes

**Credentials do not belong in git.** An earlier version of this README published a live BMC
administrator password. A BMC grants power control, KVM, and virtual media — i.e.
boot-any-ISO, which is unrestricted access to every disk in the machine. That password has
been rotated. Never hardcode one here; `.gitignore` blocks the password files.

**socat silently drops the IPv6 zone index.** `TCP6:[fe80::...%eno1]:443` connects without
the `%eno1` and fails with `Network is unreachable`. Use `so-bindtodevice=eno1`, or a
numeric scope. `ssh -L` handles the zone index correctly.

**ipmitool 1.8.18 has no usable IPv6 support.** If the BMC has no working IPv4, ipmitool is
unavailable and Redfish over HTTPS is the only way in.

**Keep the pidfile out of `/tmp`.** One `sudo` run leaves a root-owned file that blocks every
later unprivileged invocation.

**Never send `Gateway: 0.0.0.0` to this BMC.** Renumbering `eth0` with a zero gateway was
accepted (`HTTP 202`) and the interface then reported `InterfaceEnabled: True`,
`LinkStatus: LinkUp`, `Health: OK` with the correct address and link-local - while silently
answering nothing at all, not even `ff02::1` all-nodes multicast. Re-PATCHing with a real
gateway restored it immediately. The status fields cannot be trusted to reflect whether the
interface is actually serving.

**`IPv4Addresses` is read-only here**; PATCH `IPv4StaticAddresses` instead. PATCH also needs
an `If-Match` ETag or it returns `428 PreconditionHeaderMissing`, and returns `202` with a
task reference rather than applying synchronously - so poll before concluding anything.

**NTP is disabled on this BMC**, so its clock reads 1980 and the SEL is useless for
forensics. Worth enabling.

## Troubleshooting: BMC network config reset

After BIOS/firmware updates the BMC config may revert to DHCP or `0.0.0.0`. From Minerva:

```bash
sudo ipmitool lan print 1
sudo ipmitool lan set 1 ipsrc static
sudo ipmitool lan set 1 ipaddr 192.168.1.162
sudo ipmitool lan set 1 netmask 255.255.255.0
sudo ipmitool lan set 1 defgw ipaddr 192.168.1.1
```

If Minerva is **down**, this is unavailable — which is exactly when you need the BMC most.
Use `bmc-tunnel.sh` over link-local from Nudge instead; it does not depend on Minerva being
up at all.
