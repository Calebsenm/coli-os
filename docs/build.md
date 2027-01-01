# Build ColiOS

## Requirements

- Linux Debian/Ubuntu x86_64 with `sudo` for apt (first time). `02` also
  needs `sudo`: it uses loop devices, `chown` and `cpio` to build the disk image.
- Internet the first time: the `01` script clones third-party pins and
  downloads fixed Musl releases (ripgrep/fd/Brush).
- Optional KVM: without `/dev/kvm`, QEMU runs in TCG (slow but valid).

## Expected layout on the server

```text
~/coli-build/                 scripts 00-03, pins.env, overlay,
                              coli-init/, coli-fetch/
~/repos/coli-utils/           own repo (getty, chkpwd, pkg);
                              its HEAD must match
                              COLI_UTILS_PIN in pins.env
```


## Sequence

```bash
cd ~/coli-build
chmod +x 00-check-server.sh 01-fetch-and-build.sh 02-make-init-and-iso.sh 03-run-qemu.sh

# 0) System dependencies + Rust + targets (only once; asks for sudo)
./00-check-server.sh --install-deps

# 1) Fetch pins and build artifacts (kernel hk, userland Musl,
#    Horust, sudo-rs/su glibc+PAM, shadow login glibc+PAM,
#    coli-getty Musl, coli-chkpwd glibc)
export PATH="$HOME/.cargo/bin:$PATH"
./01-fetch-and-build.sh

# 2) Package initramfs + ISO with ColiOS PID 1
COLI_PID1=coli-init ./02-make-init-and-iso.sh

# 3) Automatic startup gate (searches for markers in the serial log)
QEMU_SMP=1 ./03-run-qemu.sh --coli

# 4) Disk image as a SATA/AHCI disk (no ISO): serial log in
#    work/logs/coli-disk-serial.log
QEMU_SMP=1 ./03-run-qemu.sh --disk

# 5) Interactive disk (login coli/coli; writes persist in the image;
#    exit with Ctrl-A and then X)
QEMU_SMP=1 ./03-run-qemu.sh --disk-interactive

# 6) Interactive VM with the ISO (exit with Ctrl-A and then X)
QEMU_SMP=1 ./03-run-qemu.sh --interactive
```

During `01`, the kernel build is silent on the terminal
(its output goes to `work/logs/hk-build.log`): several minutes without
new lines is normal. At the end, `[01] Artifacts in …/work/artifacts` should be visible.

Outputs:

```text
coli-build/work/artifacts/                 compiled/downloaded binaries
coli-build/work/images/coli.iso            Development ISO (serial)
coli-build/work/images/coli-vbox.iso       Screen + serial ISO (BIOS+UEFI hybrid when grub-efi-amd64-bin is installed)
coli-build/work/images/coli-disk.img       Installable disk (2G; hybrid GPT by default when UEFI GRUB is installed, else BIOS/MBR)
coli-build/work/logs/                      build logs and serial boot log
```

## Disk image and VirtualBox

`02` also creates `coli-disk.img` (2G): a 256M FAT32 boot partition
(`COLIBOOT`: GRUB, kernel, initramfs) and an ext4 root (`COLIROOT`: the whole
stage). It needs `sudo` (loop devices, chown, cpio).

- `COLI_DISK_MODE=hybrid|bios|uefi`: defaults to `hybrid` (GPT with 1M BIOS Boot +
  256M FAT32 ESP + ext4 root) when `grub-efi-amd64-bin` is installed, otherwise
  `bios` (MBR).
- `COLI_DISK_CONSOLE=serial|vga|both`: defaults to `serial` so `./03-run-qemu.sh --disk`
  keeps capturing `coli-service-ok` on `ttyS0`.
- Horust runs `coli-getty` on both `/dev/ttyS0` and `/dev/tty1`, and `coli-init`
  loads `atkbd` for PS/2 keyboards.

See [docs/virtualbox.md](virtualbox.md) for VirtualBox VM settings, `.vdi`
conversion, and `coli-install` / `coli-setup-user` / `poweroff` / `reboot`.

Verified in QEMU on 2026-12-21: GRUB from disk -> hk -> `coli-init` ->
`switch_root` to `/dev/sda2` -> Horust + heartbeat.

## Post-boot verification

On boot, `coli-init: start`, the mounts, `exec /bin/horust`
and `coli-service-ok`. In the interactive VM:

```text
ColiOS
System console
------------------
login: coli
Password: coli
```

> Laboratory credentials (public on purpose): `coli` / `coli`,
> with `sudo` without a password for that user. See limitations in the README.

On the disk image, Horust also starts the network service. After login:

```text
ip addr show eth0     # 10.0.2.15/24 with QEMU slirp
ip route              # default via 10.0.2.2
printf 'hola\n' | nc 10.0.2.100 7   # echo peer of 03 (replies "hola")
```

All three were observed working in QEMU (virtio, live ISO) on 2026-12-21;
on the disk image it still depends on the intermittent hk EIO/GPF.
