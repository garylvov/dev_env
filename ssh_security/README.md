# SSH Security with Tailscale

I wanted to reduce my attack surface by not having my machines exposed to arbitrary SSH connections from the public internet, especially over IPv6 (which is globally routable by default). This guide covers how I lock down SSH to only be accessible via [Tailscale](https://tailscale.com/).

## What is Tailscale?

[Tailscale](https://tailscale.com/) is a mesh VPN built on WireGuard that makes it dead simple to connect your devices securely. The free plan supports up to 100 personal devices. I tried to use WireGuard alone once and quickly retreated to the comfort of Tailscale.

Key benefits:
- Zero-config mesh networking between your devices
- No need to open ports or deal with NAT traversal
- Built-in SSH server that only accepts connections from your Tailnet

## The Problem

If you have a public IPv6 address (check with `ip addr show | grep "inet6.*scope global"`), anyone on the internet can attempt to SSH into your machine. Even with strong passwords or key-only auth, I'd rather not have that attack surface exposed at all.

## The Solution: Tailscale SSH

Tailscale has a built-in SSH server that only accepts connections from your Tailnet. This means:
- No exposed ports on your public IP
- Authentication handled by Tailscale (uses your identity provider)
- No need to manage SSH keys across machines

## Prerequisites

Make sure Tailscale is installed and connected:
```
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up
```

Verify your Tailscale IPs:
```
tailscale ip -4
tailscale ip -6
```

## Setup

Enable Tailscale SSH:
```
sudo tailscale set --ssh
```

Then disable OpenSSH entirely (most secure). Note: Ubuntu uses socket activation, so you need to disable both:
```
sudo systemctl disable --now ssh.service ssh.socket
```

Or run the script:
```
./setup.sh
```

## What About Outbound SSH?

This setup only affects **incoming** SSH connections to your machine. You can still:
- `ssh user@remote-server.com` - works normally
- `scp file.txt user@remote-server.com:~/` - works normally
- `rsync` to remote servers - works normally

If you need to push files from a remote server to your machine (instead of pulling), just initiate the transfer from your local machine instead:
```
# Instead of running this on the remote:
#   scp file.txt user@your-machine:~/

# Run this from your local machine:
scp user@remote-server.com:~/file.txt ./
```

## Connecting to Your Machine

From any device on your Tailnet:
```
ssh your-machine-name
# or
ssh your-tailscale-ip
```

No need to specify a user if you're using Tailscale SSH - it maps your Tailscale identity to local users via ACLs.

## Troubleshooting

### Can't SSH after enabling Tailscale SSH

Check that Tailscale SSH is actually enabled:
```
tailscale status
```

Look for `; ssh` in the output for your machine.

### Want to keep OpenSSH for local access

If you want OpenSSH available on localhost only (for local scripts, etc):
```
sudo tee /etc/ssh/sshd_config.d/localhost-only.conf << 'EOF'
ListenAddress 127.0.0.1
ListenAddress ::1
EOF
sudo systemctl restart ssh
```

### Need to re-enable OpenSSH temporarily

```
sudo systemctl start ssh
# Do your thing, then:
sudo systemctl stop ssh
```

### Tailscale ACLs blocking SSH

If SSH still doesn't work, check your Tailscale ACL policy at https://login.tailscale.com/admin/acls. You need to allow SSH access, something like:
```json
{
  "ssh": [
    {
      "action": "accept",
      "src": ["autogroup:members"],
      "dst": ["autogroup:self"],
      "users": ["autogroup:nonroot"]
    }
  ]
}
```

## Reverting

To go back to normal OpenSSH:
```
sudo tailscale set --ssh=false
sudo systemctl enable --now ssh.service ssh.socket
```

Or run:
```
./revert.sh
```

## Allowing SSH from the local network only

`setup.sh` closes OpenSSH completely. If you also want to reach the machine from another
host on the *same physical network* (without giving any public exposure back):

```bash
sudo ./lan-ssh.sh             # dry-run, prints every change
sudo APPLY=1 ./lan-ssh.sh     # apply
sudo APPLY=1 ./lan-ssh.sh --disable   # revert to Tailscale-only
```

It applies three independent restrictions, so no single mistake opens the machine:

1. **`ListenAddress <LAN ip>`** — sshd binds only the LAN address, never `0.0.0.0`, so it is
   not reachable on a public IPv4 or IPv6 address at all.
2. **`AllowUsers user@<subnet>`** — sshd rejects any source outside the local subnet.
3. **ufw** — the local subnet is the only thing allowed to reach port 22.

### Why it uses `ssh.service` and leaves `ssh.socket` disabled

Socket activation binds `0.0.0.0:22` and **ignores `ListenAddress`**. That would undo
restriction 1, and it would also shadow Tailscale SSH on the tailnet address — and since
`AllowUsers` excludes tailnet sources, that combination locks you out remotely. The socket
is deliberately kept disabled.

Tailscale SSH is untouched by all of this and remains the remote path in. Confirm with:

```bash
tailscale debug prefs | grep RunSSH
```

### Caveats

- The LAN address is usually DHCP-assigned. If the lease changes, sshd fails to bind and
  LAN SSH stops until the script is re-run. Tailscale SSH keeps working, so this is
  recoverable rather than a lockout; a DHCP reservation avoids it entirely.
- Password auth is enabled by default, because a fresh machine has no `authorized_keys` and
  LAN login would otherwise be impossible. Once a key is installed, re-run with
  `ALLOW_PASSWORD=0` for key-only access.
