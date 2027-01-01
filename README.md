# ColiOS


An experimental operating system, made in Rust, designed for servers.
The idea is simple: join open source projects under the same OS.
Coli refers to colibri.

```
:::...                              .
 .::::::..                         ::.
  .:::::-:::-:                    :::.     coli@coli
    :::::::--::--.               .::::.    ---------
    .:::--:::::-----:           .::::::    OS:     ColiOS 0.1.0 (Track R) 0.1.0-track-r x86_64
     .::::::---:::=--=+:        .:::::--   Kernel: Linux 6.12.0-hk #1 SMP
       .::::::::--::====+=.    .::::-:-+   Uptime: 2m 41s
       ..::::::::::--=====+=:  .:::::-=+.  Init:   Horust
         .:::::::------=====++-.::::-==+:  Shell:  Brush
           ..:::::::::-========++-:-====-  Utils:  uutils
            .::::::::::--========++=====   RAM:    94 / 494 MiB
              ':::::::---========+++==='   CPU:    QEMU TCG CPU version 2.5+
                ':::::::-==========-'
                  '-::::::-=====--'
                     '--------''

```

## Currently

- Boots on QEMU: GRUB → kernel `hk` → `coli-init` → Horust.
- Console login with password: user `coli`, password `coli`.
- `sudo id` and `sudo -s` work. Your shell is Brush.
- Network in the live ISO: virtio-net, `eth0` up with DHCP
  (QEMU slirp gives `10.0.2.15`, gateway `10.0.2.2`).
- Live ISO: everything lives in RAM; it is wiped on shutdown.
- Disk image (`coli-disk.img`): `coli-init` finds the `COLIROOT`
  partition, switch_roots to it and Horust runs from disk
  (verified in QEMU on 2026-12-21, including persistence across reboot).


## How to try it

The build guide is in [docs/build.md](docs/build.md), and the VirtualBox guide is in [docs/virtualbox.md](docs/virtualbox.md). The rest of the project documentation lives in [`docs/`](docs/).
Already built, you can try it with:

```bash
QEMU_SMP=1 ./03-run-qemu.sh --interactive
# login: coli  Password: coli
# Disk image instead of the ISO (SATA/AHCI):
QEMU_SMP=1 ./03-run-qemu.sh --disk
# Interactive shell on the disk (login coli/coli; files persist):
QEMU_SMP=1 ./03-run-qemu.sh --disk-interactive
```

## Notes

- `hk` still has no devpts: use `sudo -s`, not `sudo su`.
- `hk` under TCG showed intermittent kernel-side failures: an early
  GPF in `boot_scheduler` right after enabling interrupts, and reads
  failing during boot. Reproduced on disk boot (2026-12-28): after
  `switch_root`, `stat`/`mkdir` on the ext4 `/var/run` returned EIO,
  which killed Horust (PID 1) at startup. Workaround in `coli-init`:
  move the initramfs `/run` tmpfs to the installed root and run Horust
  with `--uds-folder-path /run/horust`, so its socket never touches
  ext4. The kernel copy in the images is also stripped (108 MB ->
  ~7 MB) after GRUB BIOS reads of the unstripped kernel through
  emulated storage failed intermittently.
- In VirtualBox the VM must use the **ICH9** chipset: with the default
  PIIX3, hk's e1000 never receives interrupts (`NO-CARRIER`, no DHCP).
  VirtualBox boots also hit the hk TSC calibration panic
  (`no undisturbed calibration against the PIT`, since 2026-12-26)
  intermittently — reset the VM and retry. SSH from the host works over
  the NAT forward to guest port 22; see `docs/ssh.md`.
- The disk image console is serial only (`ttyS0`): in VirtualBox enable
  the serial port (COM1), or you will not see GRUB or the login.
- Exact versions of each piece: [`coli-build/pins.env`](coli-build/pins.env).

