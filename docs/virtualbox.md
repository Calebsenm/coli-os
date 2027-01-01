# Running ColiOS in VirtualBox

Guide for building the VirtualBox-ready ISO/disk images on the Linux build
server and booting them in VirtualBox on any PC.

## 1. Build on the Linux server

```bash
cd ~/coli-build
./00-check-server.sh --install-deps
export PATH="$HOME/.cargo/bin:$PATH"
./01-fetch-and-build.sh
COLI_PID1=coli-init ./02-make-init-and-iso.sh
```

Outputs in `~/coli-build/work/images/`:

| File | Purpose |
| --- | --- |
| `coli.iso` | Serial-only live ISO (automated QEMU gate) |
| `coli-vbox.iso` | Screen + serial live ISO (BIOS+UEFI hybrid when `grub-efi-amd64-bin` is installed) |
| `coli-disk.img` | 2 GiB installable disk image (`COLI_DISK_MODE=hybrid` by default when UEFI GRUB is installed; falls back to `bios`) |
| `SHA256SUMS.txt` | Checksums for all generated images |

To force a screen-first disk image (in addition to `tty1` getty, which is
always enabled):

```bash
COLI_PID1=coli-init COLI_DISK_CONSOLE=both ./02-make-init-and-iso.sh
```

(Keep the default `COLI_DISK_CONSOLE=serial` when running the automated
`./03-run-qemu.sh --disk` log check.)

### Optional: convert `coli-disk.img` to VirtualBox `.vdi`

```bash
VBoxManage convertfromraw coli-disk.img coli-disk.vdi --format VDI
```

## 2. Verify download integrity (on the friend's PC)

Windows PowerShell:

```powershell
Get-FileHash .\coli-vbox.iso -Algorithm SHA256
```

Linux / macOS:

```bash
sha256sum -c SHA256SUMS.txt
```

## 3. Recommended VirtualBox VM settings

- **Type / Version:** Linux → Other Linux (64-bit)
- **Memory:** 1024 MiB (512 MiB works for basic live boot)
- **CPUs:** 1–2
- **System → Firmware:** BIOS by default; EFI also works when built with `grub-efi-amd64-bin`
- **Storage:** SATA (AHCI) controller; attach `coli-vbox.iso` as optical drive (or `coli-disk.vdi` as primary disk for persistence)
- **Display:** Default VMSVGA / VBoxVGA (ColiOS uses VGA text mode in BIOS and GOP framebuffer in UEFI)
- **Network:** NAT with adapter type **Intel PRO/1000 MT Desktop (`e1000`)**
- **Serial Port:** Optional (not required for `coli-vbox.iso`; COM1 still has a login shell on `ttyS0` if enabled)

## 4. First boot and commands

- Login on the screen (`tty1`) or serial (`ttyS0`):
  - **User:** `coli`
  - **Password:** `coli`
- Check network:
  ```sh
  ip addr show eth0
  ip route
  ```
- Create/update a user or change hostname:
  ```sh
  sudo coli-setup-user
  ```
- Power off or reboot cleanly (syncs ext4 before calling `hk`'s `reboot(2)`):
  ```sh
  sudo poweroff
  sudo reboot
  ```
- Interactive disk installer (requires `sfdisk`, `mkfs.vfat`, `mkfs.ext4`, and
  `grub-install` inside the running image; otherwise write `coli-disk.img` from
  the build server):
  ```sh
  sudo coli-install
  ```

## 5. Known experimental limitations

- The live ISO runs in RAM; changes disappear on shutdown/reboot. Use
  `coli-disk.img` / `.vdi` for persistence.
- `hk` still lacks `devpts`/`ptmx`: use `sudo -s`, not `sudo su`. SSH, `tmux`,
  and interactive PTY tools depend on `devpts` being added in `hk`.
- `hk` has shown intermittent `GPF`/`EIO` failures under emulation (see
  [README.md](../README.md)); ColiOS is still experimental and not yet meant
  for production servers.
- `coli-setup-user` requires `openssl` or `busybox mkpasswd` to hash SHA-512
  passwords; `coli-install` requires partitioning/formatting/GRUB tools inside
  the live image. Both fail cleanly with an explicit message if those tools are
  not yet bundled.
