# SSH in ColiOS (`colios-sshd`)

ColiOS ships an SSH server powered by [`russh`](https://github.com/Eugeny/russh)
(static musl binary), **installed by default but disabled on boot**.

## Layout

```text
/usr/bin/colios-sshd                          SSH server (russh 0.65, musl static)
/usr/sbin/coli-ssh                            Enable/disable/start/stop/status/keygen helper
/etc/ssh/sshd_config                          Server configuration
/etc/horust/services-available/40-sshd.toml   Horust service unit (disabled by default)
/etc/horust/services/40-sshd.toml             Symlink created by `coli-ssh enable`
/var/lib/ssh/ssh_host_ed25519_key             Host key generated per machine (never in ISO)
/run/log/sshd.log, /run/log/sshd.err          Runtime logs
```

## Managing the service

Horust's `horustctl` currently implements only `status`, so ColiOS provides
`coli-ssh`:

```sh
sudo coli-ssh status      # boot state, runtime PID, host key state
sudo coli-ssh enable      # symlink unit into /etc/horust/services/ for boot
sudo coli-ssh disable     # remove boot symlink
sudo coli-ssh start       # start immediately in the background
sudo coli-ssh stop        # stop running PID
sudo coli-ssh keygen      # pre-generate /var/lib/ssh/ssh_host_ed25519_key
```

## Security defaults

In `/etc/ssh/sshd_config`:

- `PermitRootLogin no` — remote root login is disabled.
- `PubkeyAuthentication yes` — reads `~/.ssh/authorized_keys`.
- `PasswordAuthentication no` — set to `yes` only on trusted lab LANs (uses `/usr/sbin/unix_chkpwd` for non-root users).
- Host keys are generated on first start (or `sudo coli-ssh keygen`) with directory mode `0700` and file mode `0600`.

## Connecting from the host

The server is disabled on boot. On the guest console first:

```sh
sudo coli-ssh enable    # start on boot (Horust reads it next boot)
sudo coli-ssh start     # or start right now
mkdir -p ~/.ssh && chmod 700 ~/.ssh
# install your public key, then:
chmod 600 ~/.ssh/authorized_keys
```

### VirtualBox

The VM **must use the ICH9 chipset** (`VBoxManage modifyvm <vm> --chipset ich9`).
With the default PIIX3 chipset, hk's e1000 driver receives no interrupts in
VirtualBox: `eth0` stays `NO-CARRIER` at probe and no DHCP/traffic passes,
even though the e1000 link-wait fix in the hk fork branch
(`fix/e1000-poll-link-check`) raises the carrier (`LOWER_UP`). With ICH9 the
guest gets a DHCP lease (`10.0.2.15` on NAT) and ping works.

Forward a host port to guest port 22 (NAT):

```sh
VBoxManage modifyvm <vm> --natpf1 "ssh,tcp,,2223,,22"
```

Then from the host (Windows PowerShell or cmd):

```powershell
ssh -T -i C:\Users\<user>\.ssh\coli-vm -p 2223 coli@127.0.0.1
```

Notes:

- In **cmd.exe**, `$HOME` does not expand — use the full key path.
- Interactive sessions allocate a PTY in the guest and can hang; `-T`
  (no PTY) or one-shot commands (`ssh ... coli@127.0.0.1 "ip a"`) work
  reliably. This was verified end-to-end (VirtualBox + QEMU).
- The guest is a live RAM system: rebooting loses `authorized_keys`, the
  generated host key, and the running sshd. Persistent disk boots keep them.
  A changed host fingerprint after reboot is expected:
  `ssh-keygen -R "[127.0.0.1]:2223"`.

### QEMU on a server

Add a host forward to the QEMU command line, e.g.
`-netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22` with
`-device virtio-net-pci,...`, start the service in the guest as above, then
connect from the QEMU host or through an SSH tunnel to that host:

```sh
ssh -N -L 2222:127.0.0.1:2222 <server>   # on your PC, leave running
ssh -T -i ~/.ssh/coli-vm -p 2222 coli@127.0.0.1
```

## PTY support (`devpts`)

`hk` includes `devpts` and `/dev/ptmx`. `coli-init` mounts `devpts` on
`/dev/pts` at boot (`gid=5,mode=620,ptmxmode=666`), and `colios-sshd` allocates
a Unix98 PTY for interactive sessions (falling back to pipes if PTY allocation
fails).

## Current scope and next steps

- **Included now:** `colios-sshd` server, `sshd_config`, Horust unit (`services-available/`), `coli-ssh` control script, `devpts` mount in `coli-init`.
- **Planned next:** `/usr/bin/ssh` client (reusing `russh`), optional SFTP subsystem, and packaging integration with `coli` (`coli-pkg`) for minimal vs server vs development profiles.
