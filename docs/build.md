# Build ColiOS

## Requirements

- Linux Debian/Ubuntu x86_64 with `sudo` for apt (first time).
- Internet the first time: the `01` script clones third-party pins and
  downloads fixed Musl releases (ripgrep/fd/Brush).
- Optional KVM: without `/dev/kvm`, QEMU runs in TCG (slow but valid).

## Expected layout on the server

```text
~/coli-build/                 scripts 00-03, pins.env, overlay,
                                 coli-init/, coli-fetch/
                              
~/repos/coli-utils/           own repo (getty + chkpwd);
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

# 4) Interactive VM (exit with Ctrl-A and then X)
QEMU_SMP=1 ./03-run-qemu.sh --interactive
```

During the `01`, the kernel build is silent on the terminal
(its output goes to `work/logs/hk-build.log`): several minutes without new lines
new lines is normal. At the end, `[01] Artifacts in …/work/artifacts` should be visible.

Outputs:

```text
coli-build/work/artifacts/   compiled/downloaded binaries
coli-build/work/images/coli.iso            Development ISO (serial)
coli-build/work/images/coli-vbox.iso       screen/keyboard variant
coli-build/work/logs/        build logs and serial boot log
```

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
