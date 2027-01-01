#!/usr/bin/env bash
# ColiOS track R - test boot in QEMU, on the server.
#   --stock            : B0 gate of hk (make check in repos/hk: build+boot test)
#   --coli             : boot test of our ISO (timeout + serial log + markers)
#   --disk             : boot test of coli-disk.img as a SATA/AHCI disk (no ISO)
#   --disk-interactive : interactive QEMU with the disk (login/persistence)
#   --interactive      : interactive QEMU with the ColiOS ISO (Ctrl-A X to exit)
# Variables: QEMU_MEM (512M), QEMU_SMP (4), BOOT_TIMEOUT (600), NIC (virtio)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${COLI_WORK:-$ROOT_DIR/work}"
IMG_DIR="${COLI_IMAGES:-$WORK_DIR/images}"
LOG_DIR="${COLI_LOGS:-$WORK_DIR/logs}"
BUILD_ENV="$WORK_DIR/build.env"
ISO="$IMG_DIR/coli.iso"
SERIAL_LOG="$LOG_DIR/coli-serial.log"
TIMEOUT="${BOOT_TIMEOUT:-600}"
MEM="${QEMU_MEM:-512M}"
SMP="${QEMU_SMP:-4}"

die() { echo "[03][ERROR] $*" >&2; exit 1; }
mkdir -p "$LOG_DIR"

MODE="${1:---coli}"
case "$MODE" in
    --stock|--coli|--disk|--disk-interactive|--interactive) ;;
    *) echo "Usage: $0 [--stock|--coli|--disk|--disk-interactive|--interactive]" >&2; exit 2 ;;
esac

if [[ "$MODE" == "--stock" ]]; then
    [[ -f "$BUILD_ENV" ]] || die "Missing $BUILD_ENV: run 01 first."
    # shellcheck source=/dev/null
    . "$BUILD_ENV"
    echo "[03] Gate B0: hk stock (make check in $HK_DIR)..."
    # -t limits the boot to BOOT_TEST_TIMEOUT and leaves the log in target/qemu/serial.log
    make -C "$HK_DIR" check BOOT_TEST_TIMEOUT="$TIMEOUT"
    echo "[03] B0 OK: hk stock boots and passes its boot tests."
    exit 0
fi

DISK_IMG="$IMG_DIR/coli-disk.img"
[[ "$MODE" == "--disk" || "$MODE" == "--disk-interactive" ]] || [[ -f "$ISO" ]] || die "Missing $ISO: run ./02-make-init-and-iso.sh first."

# Boot: ISO from CD, or installable disk via AHCI (SATA) without ISO.
BOOT_ARGS=()
if [[ "$MODE" == "--disk" || "$MODE" == "--disk-interactive" ]]; then
    [[ -f "$DISK_IMG" ]] || die "Missing $DISK_IMG: run ./02-make-init-and-iso.sh first."
    SERIAL_LOG="$LOG_DIR/coli-disk-serial.log"
    BOOT_ARGS=(-boot c -device ich9-ahci,id=ahci0
        -drive id=disk0,if=none,format=raw,file="$DISK_IMG"
        -device ide-hd,drive=disk0,bus=ahci0.0)
    # Test fixtures of hk (run-qemu.sh): without them, the SYSFS/USB/SCSI/NVMe
    # suites fail with "no device" instead of testing the kernel.
    # Built by hk's stock `make check`.
    [[ -f "$BUILD_ENV" ]] && . "$BUILD_ENV"
    if [[ -n "${HK_DIR:-}" && -f "$HK_DIR/target/vfat.img" ]]; then
        BOOT_ARGS+=(-device qemu-xhci,id=xhci -device ich9-usb-ehci1,id=ehci
            -device qemu-xhci,id=xhci2 -device usb-hub,id=hub0,bus=xhci2.0,port=1
            -drive id=usbdisk,if=none,format=raw,file="$HK_DIR/target/vfat.img",snapshot=on
            -device usb-storage,drive=usbdisk,bus=xhci.0
            -drive id=usbdisk2,if=none,format=raw,file="$HK_DIR/target/vfat.img",snapshot=on
            -device usb-storage,drive=usbdisk2,bus=xhci2.0,port=1.1,removable=on
            -drive id=ahcidisk,if=none,format=raw,file="$HK_DIR/target/vfat.img",snapshot=on
            -device ide-hd,drive=ahcidisk,bus=ahci0.1
            -drive id=nvme0,if=none,format=raw,file="$HK_DIR/target/vfat.img",snapshot=on
            -device nvme,drive=nvme0,serial=hknvme0)
    fi
    if [[ -n "${HK_DIR:-}" && -f "$HK_DIR/target/disk.img" ]]; then
        BOOT_ARGS+=(-drive file="$HK_DIR/target/disk.img",if=none,id=vd0,format=raw,snapshot=on
            -device virtio-blk-pci,drive=vd0,num-queues=2,serial=hk0,disable-legacy=on)
    fi
else
    BOOT_ARGS=(-cdrom "$ISO" -boot d)
fi

# hk requires modern CPU features (RDTSCP/SMAP/SMEP): with the qemu64
# default model it enters panic. Same as run-qemu.sh in hk: host with KVM, max in TCG.
CPU_MODEL="${QEMU_CPU:-}"
if [[ -z "$CPU_MODEL" ]]; then
    if [[ -w /dev/kvm ]]; then CPU_MODEL=host; else CPU_MODEL=max; fi
fi

NET_ARGS=()
# Same slirp network as hk's tools/qemu-net.sh, plus a TCP echo peer at
# 10.0.2.100:7 to verify the lease from the guest (`nc 10.0.2.100 7`).
NET_BASE="user,id=net0,ipv6=off,guestfwd=tcp:10.0.2.100:7-cmd:cat"
case "${NIC:-virtio}" in
    virtio) NET_ARGS=(-netdev "$NET_BASE" -device virtio-net-pci,disable-legacy=on,netdev=net0) ;;
    e1000)  NET_ARGS=(-netdev "$NET_BASE" -device e1000,netdev=net0) ;;
    none)   NET_ARGS=() ;;
    *) die "NIC must be virtio|e1000|none" ;;
esac

if [[ "$MODE" == "--interactive" ]]; then
    echo "[03] Interactive QEMU (Ctrl-A X to exit). ISO: $ISO"
    exec qemu-system-x86_64 \
        -cpu "$CPU_MODEL" \
        -cdrom "$ISO" -boot d -nographic \
        -m "$MEM" -smp "$SMP" \
        -serial mon:stdio -serial null \
        "${NET_ARGS[@]}"
fi

if [[ "$MODE" == "--disk-interactive" ]]; then
    echo "[03] Interactive QEMU (Ctrl-A X to exit). Disk: $DISK_IMG"
    echo "     login: coli  password: coli   (writes persist in the image)"
    exec qemu-system-x86_64 \
        -cpu "$CPU_MODEL" \
        "${BOOT_ARGS[@]}" -nographic \
        -m "$MEM" -smp "$SMP" \
        -serial mon:stdio -serial null \
        "${NET_ARGS[@]}"
fi

# --- Boot test ColiOS: serial log to file, timeout, markers ------------------
rm -f "$SERIAL_LOG"
echo "[03] Boot test ColiOS (timeout ${TIMEOUT}s, log: $SERIAL_LOG)..."
# ColiOS/Horust do not shut down by themselves on boot: without this, the test
# would wait for the full timeout. Watch the log and stop QEMU when the
# success marker is seen.
set +e
timeout "$TIMEOUT" qemu-system-x86_64 \
    -cpu "$CPU_MODEL" \
    "${BOOT_ARGS[@]}" -nographic \
    -m "$MEM" -smp "$SMP" \
    -serial file:"$SERIAL_LOG" -serial null \
    -no-reboot \
    "${NET_ARGS[@]}" </dev/null &
QEMU_WRAPPER_PID=$!
deadline=$((SECONDS + TIMEOUT))
while (( SECONDS < deadline )); do
    if [[ -f "$SERIAL_LOG" ]] && grep -a -qE "coli-service-ok|BOOT_COMPLETE|KERNEL PANIC" "$SERIAL_LOG"; then
        echo "[03] Marker detected in the log; stopping QEMU..."
        pkill -f '[q]emu-system-x86_64' 2>/dev/null || true
        break
    fi
    kill -0 "$QEMU_WRAPPER_PID" 2>/dev/null || break
    sleep 2
done
wait "$QEMU_WRAPPER_PID" 2>/dev/null
set -e
sync 2>/dev/null || true

[[ -f "$SERIAL_LOG" ]] || die "QEMU did not create the serial log ($SERIAL_LOG)"
echo "--- last 40 lines of the serial log ---"
tail -40 "$SERIAL_LOG" || true
echo "---------------------------------------"

fail=0
# Hard failures of any kernel: panic or FAIL of boot_tester.
if grep -qE "KERNEL PANIC|BOOT_FAIL|FAIL:" "$SERIAL_LOG"; then
    echo "[03][FAILURE] Failure marker in the serial log." >&2
    grep -E "KERNEL PANIC|BOOT_FAIL|FAIL:" "$SERIAL_LOG" | head -20 >&2 || true
    fail=1
fi
# The ColiOS boot must reach, at minimum, the init it touches:
#  - B1 (boot_tester): BOOT_COMPLETE / Powering off
#  - B2 (coli-init/Horust): banner + ColiOS heartbeat service
if grep -q "coli-init: start" "$SERIAL_LOG"; then
    grep -q "coli-service-ok" "$SERIAL_LOG" \
        || { echo "[03][FAILURE] coli-init started but the Horust service did not report OK." >&2; fail=1; }
elif grep -q "BOOT_COMPLETE" "$SERIAL_LOG"; then
    echo "[03] B1/stock boot type detected (boot_tester)."
else
    echo "[03][FAILURE] No valid boot marker (neither coli-init nor BOOT_COMPLETE)." >&2
    fail=1
fi

[[ "$fail" -eq 0 ]] || exit 1
echo "[03] BOOT COLI OK (see the full log in $SERIAL_LOG)"
