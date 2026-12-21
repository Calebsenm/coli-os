# ColiOS


An experimental operating system, made in Rust, designed for servers.
The idea is simple: join open source projects under the same OS. 
Coli refers to colibri

![Colibrí Logo](logo.png)



## Currently 

- Boots on QEMU: GRUB → kernel `hk` → `coli-init` → Horust.
- Console login with password: user `coli`, key `coli`.
- `sudo id` and `sudo -s` work. Your shell is Brush.
- Everything lives in RAM; it is wiped on shutdown.


## How to try it

The build guide is in [docs/build.md](docs/build.md). The rest of the project documentation lives in [`docs/`](docs/).
Already built, you can try it with: 

```bash
QEMU_SMP=1 ./03-run-qemu.sh --interactive
# login: coli  Password: coli
```

## Notes

- `hk` still has no devpts: use `sudo -s`, not `sudo su`.
- Exact versions of each piece: `coli-build/pins.env`.



