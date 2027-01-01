#!/usr/bin/env bash
# ColiOS track R - assemble the ColiOS initramfs + GRUB ISO (on the server).
# Reuses the hk flow (busybox-root.sh + dyn-root.sh + grub.cfg) without
# modifying hk sources: only copies artifacts and our overlay.
#
# Usage:
#   COLI_PID1=boot_tester ./02-make-init-and-iso.sh   # B1: init stock + overlay
#   COLI_PID1=coli-init ./02-make-init-and-iso.sh     # B2: our init -> Horust
#   COLI_PID1=horust ./02-make-init-and-iso.sh        # B2b: Horust direct
# Optional env:
#   COLI_DISK_MODE=bios|uefi|hybrid   (default: hybrid if x86_64-efi GRUB exists, else bios)
#   COLI_DISK_CONSOLE=serial|vga|both (default: serial, preserves QEMU --disk log gate)
# Outputs: work/images/coli-initramfs.cpio, coli.iso, coli-vbox.iso, coli-disk.img
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$ROOT_DIR/pins.env"

WORK_DIR="${COLI_WORK:-$ROOT_DIR/work}"
ART_DIR="${COLI_ARTIFACTS:-$WORK_DIR/artifacts}"
IMG_DIR="${COLI_IMAGES:-$WORK_DIR/images}"
LOG_DIR="${COLI_LOGS:-$WORK_DIR/logs}"
BUILD_ENV="$WORK_DIR/build.env"
MODE="${COLI_PID1:-boot_tester}"

die() { echo "[02][ERROR] $*" >&2; exit 1; }
log() { echo "[02] $*"; }

[[ -f "$BUILD_ENV" ]] || die "Missing $BUILD_ENV: run ./01-fetch-and-build.sh first."
# shellcheck source=/dev/null
. "$BUILD_ENV"
: "${HK_DIR:?HK_DIR not defined in build.env}"

KERNEL="$ART_DIR/hk/kernel"
[[ -f "$KERNEL" ]] || die "Missing hk/kernel artifact; run 01 first."
for f in "$ART_DIR/coreutils/bin/coreutils" "$ART_DIR/coli-init/coli-init" "$ART_DIR/horust/horust"; do
    [[ -f "$f" ]] || die "Missing artifact: $f (run 01 first)"
done
case "$MODE" in
    boot_tester|coli-init|horust) ;;
    *) die "COLI_PID1 must be boot_tester|coli-init|horust (received: $MODE)" ;;
esac

mkdir -p "$IMG_DIR" "$LOG_DIR"
STAGE="$WORK_DIR/initrd-root-coli"
ISO_STAGE="$WORK_DIR/iso-root"
# A previous run may leave root-owned files (sudo setuid, security/, shadow):
# clean them with sudo if a plain rm cannot.
for _old in "$STAGE" "$ISO_STAGE"; do
    if [[ -e "$_old" ]]; then
        rm -rf "$_old" 2>/dev/null || sudo rm -rf "$_old"
    fi
done
unset _old
mkdir -p "$STAGE/bin" "$STAGE/mnt" "$STAGE/proc" "$STAGE/sys" "$STAGE/dev" \
         "$STAGE/run" "$STAGE/run/log" "$STAGE/var/run/horust" "$STAGE/boot/grub" "$ISO_STAGE/boot/grub"

log "Staging initramfs (mode PID1=$MODE) in $STAGE ..."
# Base identical to hk/user/Makefile: busybox + rootfs /etc + glibc/bash/coreutils.
"$HK_DIR/tools/busybox-root.sh" "$STAGE" x86_64
"$HK_DIR/tools/dyn-root.sh" "$STAGE" x86_64
cp "$HK_DIR/target/user/x86_64-unknown-linux-gnu/release/boot_tester" "$STAGE/bin/boot_tester"
cp "$HK_DIR/target/user/x86_64-unknown-linux-gnu/release/boot_tester2" "$STAGE/bin/boot_tester2"

# --- ColiOS overlay (without touching hk sources) --------------------------------
cp -a "$ART_DIR/coreutils/bin/." "$STAGE/bin/"
cp "$ART_DIR/coli-init/coli-init" "$STAGE/bin/coli-init"
cp "$ART_DIR/horust/horust" "$STAGE/bin/horust"
mkdir -p "$STAGE/usr/bin"
if [[ -f "$ART_DIR/coli-sshd/colios-sshd" ]]; then
    install -m 0755 "$ART_DIR/coli-sshd/colios-sshd" "$STAGE/usr/bin/colios-sshd"
fi
if [[ -f "$ART_DIR/coli-fetch/coli-info" ]]; then install -m 0755 "$ART_DIR/coli-fetch/coli-info" "$STAGE/usr/bin/coli-info"; fi
if [[ -f "$ART_DIR/tools/bin/rg" ]]; then install -m 0755 "$ART_DIR/tools/bin/rg" "$STAGE/usr/bin/rg"; fi
if [[ -f "$ART_DIR/tools/bin/fd" ]]; then install -m 0755 "$ART_DIR/tools/bin/fd" "$STAGE/usr/bin/fd"; fi

if [[ -f "$ART_DIR/tools/bin/xh" ]]; then
    install -m 0755 "$ART_DIR/tools/bin/xh" "$STAGE/usr/bin/xh"
fi
# Root certificates for HTTPS
if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    mkdir -p "$STAGE/etc/ssl/certs"
    cp -L /etc/ssl/certs/ca-certificates.crt "$STAGE/etc/ssl/certs/"
fi

if [[ -f "$ART_DIR/brush/bin/brush" ]]; then install -m 0755 "$ART_DIR/brush/bin/brush" "$STAGE/usr/bin/brush"; fi
if [[ -f "$ART_DIR/tools/bin/kibi" ]]; then
    # Preinstalled editor, registered in the coli DB (prefix
    # /usr/local): it can be removed in the VM with `coli remove kibi`.
    mkdir -p "$STAGE/usr/local/bin" "$STAGE/usr/local/lib/coli/installed"
    install -m 0755 "$ART_DIR/tools/bin/kibi" "$STAGE/usr/local/bin/kibi"
    printf 'name=kibi\nversion=%s\nsource=github:ilai-deutel/kibi@v%s\nsha256=%s\nbinary=kibi\n' "$KIBI_VERSION" "$KIBI_VERSION" "$KIBI_SHA256" > "$STAGE/usr/local/lib/coli/installed/kibi.txt"
fi
if [[ -f "$ART_DIR/coli-utils/coli-getty" ]]; then
    # Our own getty, invoked by Horust's console-getty service with /usr/bin/login.
    install -m 0755 "$ART_DIR/coli-utils/coli-getty" "$STAGE/usr/bin/coli-getty"
fi
if [[ -f "$ART_DIR/coli-utils/coli" ]]; then
    install -m 0755 "$ART_DIR/coli-utils/coli" "$STAGE/usr/bin/coli"
fi
# PAM/NSS closure + password helper: sudo and login need it
# (both end up in pam_unix). It is installed if either of the two
# artifacts is present, not only when sudo is.
if [[ -x "$ART_DIR/sudo/bin/sudo" || -x "$ART_DIR/shadow/bin/login" ]]; then
    log "Copying PAM/NSS closure (glibc: libpam, pam_unix, libnss, loader)..."
    mkdir -p "$STAGE/usr/lib/x86_64-linux-gnu/security" "$STAGE/lib64"
    [[ -d "$ART_DIR/sudo/libs" ]] \
        || die "Missing $ART_DIR/sudo/libs (PAM/NSS closure from 01); run 01 first."
    cp -a "$ART_DIR/sudo/libs/." "$STAGE/usr/lib/x86_64-linux-gnu/"
    # Password helper: ours (Rust, artifact
    # coli-utils/unix_chkpwd from 01). Without it, pam_unix would
    # return 9 always: it is skipped here instead of packaging a broken login.
    [[ -f "$ART_DIR/coli-utils/unix_chkpwd" ]] \
        || die "Missing $ART_DIR/coli-utils/unix_chkpwd (run 01 first); without the helper there is no authentication."
    log "Using ColiOS unix_chkpwd (coli-chkpwd, Rust)..."
    mkdir -p "$STAGE/sbin" "$STAGE/usr/sbin"
    install -m 0755 "$ART_DIR/coli-utils/unix_chkpwd" "$STAGE/sbin/unix_chkpwd"
    # pam_unix from Ubuntu ships the compiled path /usr/sbin/unix_chkpwd
    # (verifiable with `strings pam_unix.so`); in the host /sbin is a symlink
    # to usr/sbin, but in this rootfs /sbin is a real directory: without the
    # file in /usr/sbin the helper's execve fails (ENOENT) and pam_unix
    # returns PAM_AUTHINFO_UNAVAIL without comparing the password.
    install -m 0755 "$ART_DIR/coli-utils/unix_chkpwd" "$STAGE/usr/sbin/unix_chkpwd"
    cp -a "$ART_DIR/sudo/loader/." "$STAGE/lib64/" 2>/dev/null || true
fi
if [[ -x "$ART_DIR/sudo/bin/sudo" ]]; then
    log "Copying sudo-rs (glibc)..."
    install -m 0755 "$ART_DIR/sudo/bin/visudo" "$STAGE/usr/bin/visudo"
    install -m 0755 "$ART_DIR/sudo/bin/sudo" "$STAGE/usr/bin/sudo"
    install -m 0755 "$ART_DIR/sudo/bin/su" "$STAGE/usr/bin/su"
    # sudo/su must be owned by root and setuid to be able to elevate.
    if command -v sudo >/dev/null 2>&1; then
        sudo chown root:root "$STAGE/usr/bin/sudo" "$STAGE/usr/bin/su" "$STAGE/usr/bin/visudo"
        sudo chmod 4755 "$STAGE/usr/bin/sudo" "$STAGE/usr/bin/su"
        sudo chown -R root:root "$STAGE/usr/lib/x86_64-linux-gnu/security" 2>/dev/null || true
    else
        echo "[02][WARNING] No sudo on the host: sudo/su will not become setuid root; install it or run the chown manually." >&2
    fi
fi
if [[ -x "$ART_DIR/shadow/bin/login" ]]; then
    log "Copying login (shadow uu_login)..."
    install -m 0755 "$ART_DIR/shadow/bin/login" "$STAGE/usr/bin/login"
    # login is not setuid: the getty already runs it as root. Even so it must
    # be root:root 0755 in the rootfs.
    if command -v sudo >/dev/null 2>&1; then
        sudo chown root:root "$STAGE/usr/bin/login"
    else
        echo "[02][WARNING] No sudo on the host: /usr/bin/login will not become root:root." >&2
    fi
fi
cp -a "$ROOT_DIR/overlay/." "$STAGE/"
# Ensure executable bits on overlay scripts (Git on Windows may omit +x).
chmod 0755 "$STAGE/usr/lib/coli/network.sh" 2>/dev/null || true
if [[ -d "$STAGE/usr/sbin" ]]; then
    for s in "$STAGE/usr/sbin/poweroff" "$STAGE/usr/sbin/reboot" "$STAGE/usr/sbin/halt" \
             "$STAGE/usr/sbin/coli-setup-user" "$STAGE/usr/sbin/coli-install" \
             "$STAGE/usr/sbin/coli-ssh"; do
        [[ -f "$s" ]] && chmod 0755 "$s"
    done
fi
# Empty SSH host key directory (mode 0700); keys are generated per machine,
# never baked into the ISO.
mkdir -p "$STAGE/var/lib/ssh"
chmod 0700 "$STAGE/var/lib/ssh"
# Convenience BusyBox symlinks (do not override existing coreutils/tools).
for util in dmesg clear free df less sync vi; do
    if [[ ! -e "$STAGE/bin/$util" && ! -e "$STAGE/usr/bin/$util" ]]; then
        ln -sf /bin/busybox "$STAGE/usr/bin/$util"
    fi
done
# The coli home goes AFTER the overlay: cp -a restores mode/owner from
# overlay/home/coli and would overwrite a chown done before.
mkdir -p "$STAGE/home/coli"
if command -v sudo >/dev/null 2>&1; then
    sudo chown 1000:1000 "$STAGE/home/coli"
    sudo chmod 0755 "$STAGE/home/coli"
fi
if [[ -x "$ART_DIR/sudo/bin/sudo" && -f "$STAGE/etc/shadow" ]]; then
    # pam_unix reads /etc/shadow and uses the shadow setgid helper to verify.
    if command -v sudo >/dev/null 2>&1; then
        sudo chown root:shadow "$STAGE/etc/shadow" 2>/dev/null || true
        sudo chmod 0640 "$STAGE/etc/shadow" || true
    fi
fi
# The helper's setgid permissions: they do not depend on sudo nor on the
# stage having /etc/shadow, and a failure here is not swallowed:
# without root:shadow 2755 the helper cannot read shadow and all authentication would return 9.
for helper_path in "$STAGE/sbin/unix_chkpwd" "$STAGE/usr/sbin/unix_chkpwd"; do
    if [[ -f "$helper_path" ]]; then
        if command -v sudo >/dev/null 2>&1; then
            sudo chown root:shadow "$helper_path"
            sudo chmod 2755 "$helper_path"
        else
            echo "[02][WARNING] No sudo on the host: $helper_path will not become root:shadow 2755; install it or run the chown manually." >&2
        fi
    fi
done
printf 'ColiOS track R (kernel hk %s, coreutils %s, Horust %s)\n' \
       "$HK_PIN" "$COREUTILS_PIN" "$HORUST_PIN" > "$STAGE/etc/coli-release"
# sudo-rs refuses to run unless /etc (and sudoers) belong to root; the
# stage is built as the invoking user, so hand the config tree over
# after writing our own file into /etc
if command -v sudo >/dev/null 2>&1; then
    sudo chown root:root "$STAGE/etc"
    sudo chown root:root "$STAGE/etc/sudoers" "$STAGE/etc/passwd" "$STAGE/etc/group" \
        "$STAGE/etc/nsswitch.conf" "$STAGE/etc/hostname" "$STAGE/etc/os-release" \
        "$STAGE/etc/coli-release" 2>/dev/null || true
    sudo chmod 0440 "$STAGE/etc/sudoers" 2>/dev/null || true
    sudo chown -R root:root "$STAGE/etc/pam.d" "$STAGE/etc/horust" "$STAGE/etc/ssh" "$STAGE/var/lib/ssh" 2>/dev/null || true
    sudo chmod 0700 "$STAGE/var/lib/ssh" 2>/dev/null || true
    sudo chmod 0644 "$STAGE/etc/ssh/sshd_config" 2>/dev/null || true
fi

# PID 1 visible by default + cmdline (hk: rdinit= has a fallback to /bin/init;
# main.rs run_init). In B1 it is boot_tester; in B2 it sends rdinit=.
case "$MODE" in
    boot_tester)  ln -sf boot_tester "$STAGE/bin/init"; RDINIT="" ;;
    coli-init) ln -sf coli-init "$STAGE/bin/init"; RDINIT="rdinit=/bin/coli-init" ;;
    horust)       ln -sf horust "$STAGE/bin/init"; RDINIT="rdinit=/bin/horust" ;;
esac
# BusyBox switch_root requires /init regular in the current initramfs
# (stat("/init") hardcoded) before changing root.
cp "$STAGE/bin/$MODE" "$STAGE/init"

if [[ "$MODE" == "boot_tester" ]]; then
    # Stock suite fixtures of hk (user/Makefile + tools/cpio-test.sh):
    # without /test.txt and without /cpio_test, tests like CLOEXEC_* and GEN_DUP
    # fail due to ENOENT in the Coli stage but pass in the hk initramfs.
    "$HK_DIR/tools/cpio-test.sh" tree "$STAGE"
    printf 'Hello from ramfs!' > "$STAGE/test.txt"
fi

log "Packing the initramfs (newc, uncompressed: so GRUB loads it in hk)..."
INITRD="$IMG_DIR/coli-initramfs.cpio"
( cd "$STAGE" && find . -print0 | LC_ALL=C sort -z | sudo cpio --null -o -H newc ) > "$INITRD" 2>"$LOG_DIR/cpio.log"
log "initramfs: $INITRD ($(du -h "$INITRD" | cut -f1))"
if [[ "$MODE" == "boot_tester" ]]; then
    # Second cpio file (device/hardlinks of CPIO_*), as in hk:
    "$HK_DIR/tools/cpio-test.sh" append "$INITRD"
fi

# --- .ko modules of hk (ahci, nvme, r8169, xhci, virtio, ...): same
# appending as `make iso` of hk (cat initramfs + modules.cpio), so
# /sbin/modprobe (busybox) and boot_tester find /lib/modules/<release>.
# Incremental: reuses target/ if the modules are already compiled.
make -C "$HK_DIR" modules >"$LOG_DIR/hk-modules.log" 2>&1 \
    || { tail -30 "$LOG_DIR/hk-modules.log"; die "make -C hk modules failed (see $LOG_DIR/hk-modules.log)"; }
cat "$INITRD" "$HK_DIR/target/modules/x86_64/modules.cpio" > "$INITRD.with-modules"
mv "$INITRD.with-modules" "$INITRD"
log "initramfs with hk modules: $INITRD ($(du -h "$INITRD" | cut -f1))"

# --- Helper to write clean GRUB configs for ISO and disk -------------------
write_grub_cfg() {
    local dest="$1" term_out="$2" console_args="$3" timeout="$4" disk_search="$5"
    local search_block=""
    if [[ "$disk_search" == "1" ]]; then
        search_block=$'search --no-floppy --label COLIBOOT --set=root\nset prefix=($root)/boot/grub'
    fi
    cat <<EOF | tee "$dest" >/dev/null
serial --unit=0 --speed=115200
$term_out

set timeout=$timeout
set default=0

insmod multiboot2
$search_block

if [ "\$grub_platform" = efi ]; then
    insmod all_video
    set payload=1024x768x32,auto
else
    set payload=text
fi

menuentry "ColiOS (kernel hk)" {
    echo "Loading kernel..."
    multiboot2 /boot/kernel $console_args root=/dev/ram0${RDINIT:+ $RDINIT}
    module2 /boot/initramfs.cpio initramfs
    set gfxpayload=\$payload
    echo "Booting..."
    boot
}
EOF
}

HAS_GRUB_EFI=0
[[ -d /usr/lib/grub/x86_64-efi ]] && HAS_GRUB_EFI=1
if [[ "$HAS_GRUB_EFI" -eq 1 ]]; then
    log "UEFI GRUB modules found (/usr/lib/grub/x86_64-efi): ISOs will be BIOS+UEFI hybrid."
else
    log "WARNING: /usr/lib/grub/x86_64-efi not found; ISOs will be BIOS-only (install grub-efi-amd64-bin)."
fi

# --- ISO: serial console (automated QEMU gate) -----------------------------
log "Generating GRUB ISO in $IMG_DIR/coli.iso ..."
# Strip the copies that go into the images: the hk kernel artifact ships
# with debug info (~108 MB -> ~7 MB), and GRUB's BIOS reads of the huge
# unstripped kernel through emulated storage are the flaky part.
cp "$KERNEL" "$ISO_STAGE/boot/kernel"
strip "$ISO_STAGE/boot/kernel"
cp "$INITRD" "$ISO_STAGE/boot/initramfs.cpio"
if [[ -f "$HK_DIR/target/vfat.img" ]]; then
    cp "$HK_DIR/target/vfat.img" "$ISO_STAGE/boot/vfat.img"
else
    make -C "$HK_DIR" vfat-image >/dev/null
    cp "$HK_DIR/target/vfat.img" "$ISO_STAGE/boot/vfat.img"
fi
write_grub_cfg "$ISO_STAGE/boot/grub/grub.cfg" "terminal_output serial" "console=ttyS0" "0" "0"
grub-mkrescue -o "$IMG_DIR/coli.iso" "$ISO_STAGE" >"$LOG_DIR/grub-mkrescue.log" 2>&1 \
    || { tail -30 "$LOG_DIR/grub-mkrescue.log"; die "grub-mkrescue failed (see log)"; }

# --- Friendly VirtualBox variant: graphical screen + serial console --------
# No serial port required: GRUB shows on screen and the kernel sets tty0
# as the preferred console (ttyS0 stays enabled).
log "Generating VirtualBox variant in $IMG_DIR/coli-vbox.iso ..."
write_grub_cfg "$ISO_STAGE/boot/grub/grub.cfg" "terminal_output console serial" "console=ttyS0 console=tty0 quiet" "2" "0"
grub-mkrescue -o "$IMG_DIR/coli-vbox.iso" "$ISO_STAGE" >"$LOG_DIR/grub-mkrescue-vbox.log" 2>&1 \
    || { tail -30 "$LOG_DIR/grub-mkrescue-vbox.log"; die "grub-mkrescue (vbox) failed (see log)"; }

# --- Installable disk image (VirtualBox / real disk) -----------------------
# COLI_DISK_MODE=hybrid (GPT: BIOS Boot + FAT32 ESP COLIBOOT + ext4 COLIROOT)
# when grub-efi-amd64-bin is installed, or bios (MBR) / uefi (GPT).
DISK_MODE="${COLI_DISK_MODE:-}"
if [[ -z "$DISK_MODE" ]]; then
    if [[ "$HAS_GRUB_EFI" -eq 1 ]]; then DISK_MODE="hybrid"; else DISK_MODE="bios"; fi
fi
case "$DISK_MODE" in
    bios) ;;
    uefi|hybrid)
        [[ "$HAS_GRUB_EFI" -eq 1 ]] || die "COLI_DISK_MODE=$DISK_MODE requires grub-efi-amd64-bin"
        ;;
    *) die "COLI_DISK_MODE must be bios|uefi|hybrid (received: $DISK_MODE)" ;;
esac

DISK_CONSOLE="${COLI_DISK_CONSOLE:-serial}"
case "$DISK_CONSOLE" in
    serial)
        DISK_TERM_OUT="terminal_output serial"
        DISK_CONSOLE_ARGS="console=ttyS0"
        ;;
    vga)
        DISK_TERM_OUT="terminal_output console serial"
        DISK_CONSOLE_ARGS="console=tty0 quiet"
        ;;
    both)
        DISK_TERM_OUT="terminal_output console serial"
        DISK_CONSOLE_ARGS="console=ttyS0 console=tty0 quiet"
        ;;
    *) die "COLI_DISK_CONSOLE must be serial|vga|both (received: $DISK_CONSOLE)" ;;
esac

log "Generating disk image $IMG_DIR/coli-disk.img (mode=$DISK_MODE, console=$DISK_CONSOLE)..."
DISK_IMG="$IMG_DIR/coli-disk.img"
DISK_MNT="$WORK_DIR/disk-boot"
LOOP_DEV=""
disk_cleanup() {
    sudo umount "$DISK_MNT" 2>/dev/null || true
    [[ -n "${LOOP_DEV:-}" ]] && sudo losetup -d "$LOOP_DEV" 2>/dev/null || true
}
trap disk_cleanup EXIT
rm -f "$DISK_IMG"; truncate -s 2G "$DISK_IMG"
case "$DISK_MODE" in
    bios)
        printf 'label: dos\nlabel-id: 0xC0110001\n,256M,c,*\n,,83\n' | sfdisk "$DISK_IMG" >/dev/null
        BOOT_PART_NUM=1
        ROOT_PART_NUM=2
        ;;
    uefi)
        printf 'label: gpt\n,256M,U\n,,L\n' | sfdisk "$DISK_IMG" >/dev/null
        BOOT_PART_NUM=1
        ROOT_PART_NUM=2
        ;;
    hybrid)
        # p1: 1M BIOS Boot (ef02), p2: 256M FAT32 ESP (COLIBOOT), p3: ext4 root (COLIROOT).
        printf 'label: gpt\n,1M,21686148-6449-6E6F-744E-656564454649\n,256M,U\n,,L\n' | sfdisk "$DISK_IMG" >/dev/null
        BOOT_PART_NUM=2
        ROOT_PART_NUM=3
        ;;
esac
LOOP_DEV="$(sudo losetup -f --show -P "$DISK_IMG")"
sudo mkfs.vfat -F 32 -n COLIBOOT "${LOOP_DEV}p${BOOT_PART_NUM}" >/dev/null
sudo mkfs.ext4 -q -L COLIROOT -d "$STAGE" "${LOOP_DEV}p${ROOT_PART_NUM}"
mkdir -p "$DISK_MNT"
sudo mount "${LOOP_DEV}p${BOOT_PART_NUM}" "$DISK_MNT"
sudo mkdir -p "$DISK_MNT/boot/grub"
sudo cp "$KERNEL" "$DISK_MNT/boot/kernel"
sudo strip "$DISK_MNT/boot/kernel"
sudo cp "$INITRD" "$DISK_MNT/boot/initramfs.cpio"
DISK_GRUB_TMP="$(mktemp)"
write_grub_cfg "$DISK_GRUB_TMP" "$DISK_TERM_OUT" "$DISK_CONSOLE_ARGS" "2" "1"
sudo cp "$DISK_GRUB_TMP" "$DISK_MNT/boot/grub/grub.cfg"
rm -f "$DISK_GRUB_TMP"
if [[ "$DISK_MODE" == "bios" || "$DISK_MODE" == "hybrid" ]]; then
    sudo grub-install --target=i386-pc --boot-directory="$DISK_MNT/boot" \
        --modules="part_msdos part_gpt fat multiboot2 normal configfile ext2 search" \
        "$LOOP_DEV" >"$LOG_DIR/grub-disk.log" 2>&1 \
        || { tail -30 "$LOG_DIR/grub-disk.log"; die "grub-install (BIOS) failed on disk (see $LOG_DIR/grub-disk.log)"; }
fi
if [[ "$DISK_MODE" == "uefi" || "$DISK_MODE" == "hybrid" ]]; then
    sudo grub-install --target=x86_64-efi --efi-directory="$DISK_MNT" \
        --boot-directory="$DISK_MNT/boot" --removable --no-nvram \
        --modules="part_gpt fat multiboot2 normal configfile ext2 search all_video" \
        >"$LOG_DIR/grub-disk-efi.log" 2>&1 \
        || { tail -30 "$LOG_DIR/grub-disk-efi.log"; die "grub-install (UEFI) failed on disk (see $LOG_DIR/grub-disk-efi.log)"; }
fi
disk_cleanup; trap - EXIT
log "Disk ready: $DISK_IMG ($(du -h "$DISK_IMG" | cut -f1))"

( cd "$IMG_DIR" && sha256sum coli.iso coli-vbox.iso coli-initramfs.cpio coli-disk.img > SHA256SUMS.txt )

echo "[02] Done (PID1=$MODE):"
echo "  $INITRD"
echo "  $IMG_DIR/coli.iso"
echo "  $IMG_DIR/coli-vbox.iso"
echo "  $IMG_DIR/coli-disk.img"
echo "[02] Next step (on the server): ./03-run-qemu.sh --coli"
