#!/usr/bin/env bash
# ColiOS track R - probar arranque en QEMU, en el servidor.
#   --stock      : gate B0 de hk (make check en repos/hk: build+boot test)
#   --coli    : boot test de nuestra ISO (timeout + log serie + marcadores)
#   --interactive: QEMU interactivo con la ISO ColiOS (Ctrl-A X para salir)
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
    --stock|--coli|--interactive) ;;
    *) echo "Uso: $0 [--stock|--coli|--interactive]" >&2; exit 2 ;;
esac

if [[ "$MODE" == "--stock" ]]; then
    [[ -f "$BUILD_ENV" ]] || die "Falta $BUILD_ENV: corre 01 primero."
    # shellcheck source=/dev/null
    . "$BUILD_ENV"
    echo "[03] Gate B0: hk stock (make check en $HK_DIR)..."
    # -t acota el boot a BOOT_TEST_TIMEOUT y deja el log en target/qemu/serial.log
    make -C "$HK_DIR" check BOOT_TEST_TIMEOUT="$TIMEOUT"
    echo "[03] B0 OK: hk stock arranca y pasa sus boot tests."
    exit 0
fi

[[ -f "$ISO" ]] || die "Falta $ISO: corre ./02-make-init-and-iso.sh primero."

# hk exige features de CPU moderna (RDTSCP/SMAP/SMEP): con el modelo qemu64
# por defecto entra en panic. Igual que run-qemu.sh de hk: host con KVM, max en TCG.
CPU_MODEL="${QEMU_CPU:-}"
if [[ -z "$CPU_MODEL" ]]; then
    if [[ -w /dev/kvm ]]; then CPU_MODEL=host; else CPU_MODEL=max; fi
fi

NET_ARGS=()
case "${NIC:-virtio}" in
    virtio) NET_ARGS=(-netdev user,id=net0 -device virtio-net-pci,netdev=net0) ;;
    e1000)  NET_ARGS=(-netdev user,id=net0 -device e1000,netdev=net0) ;;
    none)   NET_ARGS=() ;;
    *) die "NIC debe ser virtio|e1000|none" ;;
esac

if [[ "$MODE" == "--interactive" ]]; then
    echo "[03] QEMU interactivo (Ctrl-A X para salir). ISO: $ISO"
    exec qemu-system-x86_64 \
        -cpu "$CPU_MODEL" \
        -cdrom "$ISO" -boot d -nographic \
        -m "$MEM" -smp "$SMP" \
        -serial mon:stdio -serial null \
        "${NET_ARGS[@]}"
fi

# --- Boot test ColiOS: serie a archivo, timeout, marcadores ------------------
rm -f "$SERIAL_LOG"
echo "[03] Boot test ColiOS (timeout ${TIMEOUT}s, log: $SERIAL_LOG)..."
# ColiOS/Horust no se apaga solo al arrancar: sin esto, el test esperaria el
# timeout completo. Vigila el log y corta QEMU al ver el marcador de exito.
set +e
timeout "$TIMEOUT" qemu-system-x86_64 \
    -cpu "$CPU_MODEL" \
    -cdrom "$ISO" -boot d -nographic \
    -m "$MEM" -smp "$SMP" \
    -serial file:"$SERIAL_LOG" -serial null \
    -no-reboot \
    "${NET_ARGS[@]}" </dev/null &
QEMU_WRAPPER_PID=$!
deadline=$((SECONDS + TIMEOUT))
while (( SECONDS < deadline )); do
    if [[ -f "$SERIAL_LOG" ]] && grep -a -qE "coli-service-ok|BOOT_COMPLETE|KERNEL PANIC" "$SERIAL_LOG"; then
        echo "[03] Marcador detectado en el log; deteniendo QEMU..."
        pkill -f '[q]emu-system-x86_64' 2>/dev/null || true
        break
    fi
    kill -0 "$QEMU_WRAPPER_PID" 2>/dev/null || break
    sleep 2
done
wait "$QEMU_WRAPPER_PID" 2>/dev/null
set -e
sync 2>/dev/null || true

[[ -f "$SERIAL_LOG" ]] || die "QEMU no creo log serie ($SERIAL_LOG)"
echo "--- ultimas 40 lineas del log serie ---"
tail -40 "$SERIAL_LOG" || true
echo "---------------------------------------"

fail=0
# Fallos duros de cualquier kernel: panic o FAIL de boot_tester.
if grep -qE "KERNEL PANIC|BOOT_FAIL|FAIL:" "$SERIAL_LOG"; then
    echo "[03][FALLO] Marcador de fallo en el log serie." >&2
    grep -E "KERNEL PANIC|BOOT_FAIL|FAIL:" "$SERIAL_LOG" | head -20 >&2 || true
    fail=1
fi
# El boot ColiOS debe llegar, como minimo, al init que toque:
#  - B1 (boot_tester): BOOT_COMPLETE / Powering off
#  - B2 (coli-init/Horust): banner + servicio heartbeat de ColiOS
if grep -q "coli-init: start" "$SERIAL_LOG"; then
    grep -q "coli-service-ok" "$SERIAL_LOG" \
        || { echo "[03][FALLO] coli-init arranco pero el servicio Horust no reporto OK." >&2; fail=1; }
elif grep -q "BOOT_COMPLETE" "$SERIAL_LOG"; then
    echo "[03] Boot tipo B1/stock detectado (boot_tester)."
else
    echo "[03][FALLO] Sin marcador de arranque valido (ni coli-init ni BOOT_COMPLETE)." >&2
    fail=1
fi

[[ "$fail" -eq 0 ]] || exit 1
echo "[03] BOOT COLI OK (ver log completo en $SERIAL_LOG)"
