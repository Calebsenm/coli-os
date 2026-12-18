#!/usr/bin/env bash
# ColiOS track R - chequeo del servidor de build (Linux x86_64).
# NO compila el proyecto. Solo verifica prerequisitos.
# Uso: ./00-check-server.sh [--install-deps]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DEPS=0
if [[ "${1:-}" == "--install-deps" ]]; then
    INSTALL_DEPS=1
elif [[ -n "${1:-}" ]]; then
    echo "Uso: $0 [--install-deps]" >&2
    exit 2
fi

fail=0
note() { echo "[check] $*"; }
missing() { echo "[FALTA] $*" >&2; fail=1; }

note "Sistema: $(uname -s) $(uname -m)"
if [[ "$(uname -s)" != "Linux" ]]; then
    echo "Este paquete es para un servidor Linux x86_64 (no para este host Windows de diseno)." >&2
    exit 1
fi
if [[ "$(uname -m)" != "x86_64" ]]; then
    echo "Se requiere x86_64; detectado: $(uname -m)" >&2
    exit 1
fi

# Paquetes Debian/Ubuntu que hk (DEVELOPMENT.md) y este pipeline necesitan.
APT_PACKAGES=(
    git curl file cpio gzip python3 binutils dpkg-dev
    build-essential pkg-config musl-tools protobuf-compiler libpam0g-dev libcrypt-dev
    qemu-system-x86 grub-pc-bin grub-common mtools xorriso
    dosfstools fdisk util-linux gpgv xz-utils ubuntu-keyring zstd
)
COMMANDS=(
    git cargo rustc rustup make gcc protoc file cpio gzip
    qemu-system-x86_64 grub-mkrescue mkfs.vfat mcopy dpkg-deb readelf
)

check_commands() {
    local cmd
    for cmd in "${COMMANDS[@]}"; do
        command -v "$cmd" >/dev/null 2>&1 || missing "comando: $cmd"
    done
    if command -v cargo >/dev/null 2>&1; then
        note "rustc: $(rustc --version 2>/dev/null || echo '?')"
    fi
}

check_commands

if [[ "$fail" -ne 0 && "$INSTALL_DEPS" -eq 1 ]]; then
    if ! command -v apt-get >/dev/null 2>&1; then
        echo "No hay apt-get: instala manualmente: ${APT_PACKAGES[*]}" >&2
        exit 1
    fi
    SUDO=""
    [[ $EUID -ne 0 ]] && SUDO=sudo
    note "Instalando dependencias con apt (una sola vez en el servidor)..."
    $SUDO apt-get update
    # shellcheck disable=SC2086
    $SUDO apt-get install -y "${APT_PACKAGES[@]}"
    fail=0
    # Rust (rustup) no viene de apt en este flujo: instalarlo si falta.
    if ! command -v cargo >/dev/null 2>&1; then
        note "Instalando Rust estable via rustup (usuario actual)..."
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
            | sh -s -- -y --profile minimal --default-toolchain stable
    fi
    export PATH="$HOME/.cargo/bin:$PATH"
    check_commands
fi

if command -v rustup >/dev/null 2>&1; then
    for target in x86_64-unknown-linux-musl x86_64-unknown-none; do
        if rustup target list --installed 2>/dev/null | grep -qx "$target"; then
            note "target Rust OK: $target"
        elif [[ "$INSTALL_DEPS" -eq 1 ]]; then
            note "Agregando target Rust: $target"
            rustup target add "$target"
        else
            missing "target Rust: $target  ->  rustup target add $target"
        fi
    done
fi

note "Memoria:"
free -h 2>/dev/null || true
note "Espacio en $ROOT_DIR:"
df -h "$ROOT_DIR" 2>/dev/null || true
note "Red (ls-remote a hk, opcional si ya hay repos locales):"
git ls-remote "$ROOT_DIR/../repos/hk" HEAD >/dev/null 2>&1 || \
  git ls-remote https://github.com/jgarzik/hk.git HEAD >/dev/null 2>&1 || \
  note "sin red o sin repo local: 01 lo clonara cuando haya red"

if [[ "$fail" -ne 0 ]]; then
    echo "[check] FALTAN cosas. En Debian/Ubuntu: ./00-check-server.sh --install-deps" >&2
    exit 1
fi
echo "[check] Servidor listo para 01-fetch-and-build.sh"
