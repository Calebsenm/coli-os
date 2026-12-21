# ColiOS


An experimental operating system, made in Rust, designed for servers.
The idea is simple: join open source projects under the same OS. 
Coli refers to colibri

![Colibrí Logo](logo.png)



## Currently 

- Boots on QEMU: GRUB → kernel `hk` → `coli-init` → Horust.
- Console login with password: user `coli`, key `coli`.
- `sudo id` and `sudo -s` work. Your shell is Brush.
- Live ISO: everything lives in RAM; it is wiped on shutdown.
- Disk image (`coli-disk.img`): `coli-init` finds the `COLIROOT`
  partition, switch_roots to it and Horust runs from disk
  (verified in QEMU on 2026-12-21, including persistence across reboot).


## How to try it

The build guide is in [docs/build.md](docs/build.md). The rest of the project documentation lives in [`docs/`](docs/).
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
- The disk image console is serial only (`ttyS0`): in VirtualBox enable
  the serial port (COM1), or you will not see GRUB or the login.
- Exact versions of each piece: `coli-build/pins.env`.



