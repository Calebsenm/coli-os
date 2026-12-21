#!/usr/bin/env bash
# ColiOS track R - build server check (Linux x86_64).
# Does not compile the project. Only checks prerequisites.
# Usage: ./00-check-server.sh [--install-deps]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DEPS=0
if [[ "${1:-}" == "--install-deps" ]]; then
    INSTALL_DEPS=1
elif [[ -n "${1:-}" ]]; then
    echo "Usage: $0 [--install-deps]" >&2
    exit 2
fi

fail=0
note() { echo "[check] $*"; }
missing() { echo "[MISSING] $*" >&2; fail=1; }

note "System: $(uname -s) $(uname -m)"
if [[ "$(uname -s)" != "Linux" ]]; then
    echo "This package is for a Linux x86_64 build server (not for this Windows design host)." >&2
    exit 1
fi
if [[ "$(uname -m)" != "x86_64" ]]; then
    echo "x86_64 is required; detected: $(uname -m)" >&2
    exit 1
fi

# Debian/Ubuntu packages that hk (DEVELOPMENT.md) and this pipeline need.
APT_PACKAGES=(
    git curl file cpio gzip python3 binutils dpkg-dev
    build-essential pkg-config musl-tools protobuf-compiler libpam0g-dev libcrypt-dev
    qemu-system-x86 grub-pc-bin grub-common grub2-common mtools xorriso
    dosfstools fdisk util-linux e2fsprogs gpgv xz-utils ubuntu-keyring zstd
)
COMMANDS=(
    git cargo rustc rustup make gcc protoc file cpio gzip
    qemu-system-x86_64 grub-mkrescue mkfs.vfat mcopy dpkg-deb readelf
    grub-install mkfs.ext4 sfdisk losetup
)

check_commands() {
    local cmd
    for cmd in "${COMMANDS[@]}"; do
        command -v "$cmd" >/dev/null 2>&1 || missing "command: $cmd"
    done
    if command -v cargo >/dev/null 2>&1; then
        note "rustc: $(rustc --version 2>/dev/null || echo '?')"
    fi
}

check_commands

if [[ "$fail" -ne 0 && "$INSTALL_DEPS" -eq 1 ]]; then
    if ! command -v apt-get >/dev/null 2>&1; then
        echo "No apt-get: install manually: ${APT_PACKAGES[*]}" >&2
        exit 1
    fi
    SUDO=""
    [[ $EUID -ne 0 ]] && SUDO=sudo
    note "Installing dependencies with apt (only once on the server)..."
    $SUDO apt-get update
    # shellcheck disable=SC2086
    $SUDO apt-get install -y "${APT_PACKAGES[@]}"
    fail=0
    # Rust (rustup) does not come from apt in this flow: install it if missing.
    if ! command -v cargo >/dev/null 2>&1; then
        note "Installing stable Rust via rustup (current user)..."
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
            note "Adding Rust target: $target"
            rustup target add "$target"
        else
            missing "target Rust: $target  ->  rustup target add $target"
        fi
    done
fi

note "Memory:"
free -h 2>/dev/null || true
note "Space in $ROOT_DIR:"
df -h "$ROOT_DIR" 2>/dev/null || true
note "Network (ls-remote to hk, optional if local repos are already present):"
git ls-remote "$ROOT_DIR/../repos/hk" HEAD >/dev/null 2>&1 || \
  git ls-remote https://github.com/jgarzik/hk.git HEAD >/dev/null 2>&1 || \
  note "no network or no local repo: 01 will clone it when network is available"

if [[ "$fail" -ne 0 ]]; then
    echo "[check] Missing things. On Debian/Ubuntu: ./00-check-server.sh --install-deps" >&2
    exit 1
fi
echo "[check] Server ready for 01-fetch-and-build.sh"
