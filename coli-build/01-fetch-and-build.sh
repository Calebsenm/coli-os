#!/usr/bin/env bash
# ColiOS track R - Server phase: get pins and compile artifacts.
# Compiles ONLY on the Linux server: hk kernel, stock boot_tester/initramfs,
# coreutils (musl), Horust (musl), coli-init (musl), coli-info (musl),
# coli-getty (musl), coli (musl), sudo-rs (glibc + PAM), shadow login
# (glibc + PAM), and unix_chkpwd (glibc, repos/coli-utils). Also downloads
# prebuilt musl binaries for ripgrep, fd, kibi, xh, and brush.
# Does not modify repo sources (only their target/ build directories and the
# checkout pin).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$ROOT_DIR/pins.env"

WORK_DIR="${COLI_WORK:-$ROOT_DIR/work}"
REPOS_DIR="${COLI_REPOS:-$WORK_DIR/repos}"
ART_DIR="${COLI_ARTIFACTS:-$WORK_DIR/artifacts}"
LOG_DIR="${COLI_LOGS:-$WORK_DIR/logs}"
TARGET="${COLI_TARGET:-x86_64-unknown-linux-musl}"
JOBS="${CARGO_BUILD_JOBS:-2}"
export CARGO_BUILD_JOBS="$JOBS"

mkdir -p "$REPOS_DIR" "$ART_DIR" "$LOG_DIR"
BUILD_ENV="$WORK_DIR/build.env"

log() { echo "[01] $*"; }
die() { echo "[01][ERROR] $*" >&2; exit 1; }

# --- Get a repo at the exact pin ---------------------------------------
# Prefers an existing clone (../repos in the workspace copied to the server,
# or $COLI_REPOS); if it does not exist, clone depth-1 and adjust to the pin.
ensure_repo() {
    local name="$1" url="$2" pin="$3"
    local dest="$REPOS_DIR/$name"
    local -a candidates=()
    [[ -n "${COLI_REPOS:-}" ]] && candidates+=("$COLI_REPOS/$name")
    candidates+=("$ROOT_DIR/../repos/$name" "$dest")
    local cand=""
    local c
    for c in "${candidates[@]}"; do
        if [[ -d "$c/.git" ]]; then cand="$c"; break; fi
    done
    if [[ -z "$cand" ]]; then
        log "Cloning $name (depth 1) into $dest ..."
        git clone --depth 1 --single-branch "$url" "$dest"
        cand="$dest"
    else
        log "Using existing repo: $cand"
    fi
    local head
    head="$(git -C "$cand" rev-parse HEAD)"
    if [[ "$head" != "$pin" ]]; then
        log "$name is at $head; adjusting to pin $pin ..."
        git -C "$cand" fetch --depth 1 origin "$pin"
        git -C "$cand" checkout -f FETCH_HEAD
        head="$(git -C "$cand" rev-parse HEAD)"
    fi
    [[ "$head" == "$pin" ]] || die "$name: HEAD $head != pin $pin"
    case "$name" in
        hk) HK_DIR="$cand" ;;
        coreutils) COREUTILS_DIR="$cand" ;;
        Horust) HORUST_DIR="$cand" ;;
        sudo-rs) SUDO_DIR="$cand" ;;
        shadow) SHADOW_DIR="$cand" ;;
    esac
    log "$name OK at $pin"
}

check_static() {
    local f="$1"
    [[ -f "$f" ]] || die "Missing artifact: $f"
    local desc
    desc="$(file "$f")"
    # Musl produces "static-pie linked" (no PT_INTERP): it is static for the
    # rootfs. The unacceptable case is a dynamic interpreter.
    if grep -qE "statically linked|static-pie linked" <<<"$desc" && ! grep -q "interpreter" <<<"$desc"; then
        log "static OK: $f"
    elif [[ "${STRICT_STATIC:-1}" == "1" ]]; then
        die "Not static: $f ($desc). Check the musl target."
    else
        log "WARNING: not static: $f ($desc)"
    fi
}

ensure_repo hk "$HK_REPO" "$HK_PIN"
ensure_repo coreutils "$COREUTILS_REPO" "$COREUTILS_PIN"
ensure_repo Horust "$HORUST_REPO" "$HORUST_PIN"
ensure_repo sudo-rs "$SUDO_RS_REPO" "$SUDO_RS_PIN"
ensure_repo shadow "$SHADOW_REPO" "$SHADOW_PIN"

# --- hk: kernel + userspace stock (boot_tester, initramfs of hk) -------------
log "Building hk kernel ($HK_TARGET)..."
make -C "$HK_DIR" build >"$LOG_DIR/hk-build.log" 2>&1 || { tail -50 "$LOG_DIR/hk-build.log"; die "make -C hk build failed (see $LOG_DIR/hk-build.log)"; }
log "Building stock userspace/initramfs of hk..."
make -C "$HK_DIR/user" >>"$LOG_DIR/hk-build.log" 2>&1 || { tail -50 "$LOG_DIR/hk-build.log"; die "make -C hk/user failed (see $LOG_DIR/hk-build.log)"; }

mkdir -p "$ART_DIR/hk"
cp "$HK_DIR/target/$HK_TARGET/release/kernel" "$ART_DIR/hk/kernel"
cp "$HK_DIR/target/user/initramfs-x86_64.cpio" "$ART_DIR/hk/initramfs-stock-x86_64.cpio"
log "hk: $(file "$ART_DIR/hk/kernel")"

# --- coreutils uutils (multicall musl) ---------------------------------------
log "Building coreutils for $TARGET ..."
(cd "$COREUTILS_DIR" && cargo build --release --locked --target "$TARGET" --features feat_os_unix_musl)
mkdir -p "$ART_DIR/coreutils/bin"
cp "$COREUTILS_DIR/target/$TARGET/release/coreutils" "$ART_DIR/coreutils/bin/coreutils"
check_static "$ART_DIR/coreutils/bin/coreutils"
# Startup/operation symlinks for frequent use (argv[0] selects the utility).
for u in ls cat echo cp mv rm mkdir rmdir pwd id uname sleep ln chmod chown mount umount; do
    ln -sf coreutils "$ART_DIR/coreutils/bin/$u"
done

# --- Horust (supervisor/PID 1 final) -----------------------------------------
log "Building Horust for $TARGET (requires protoc)..."
(cd "$HORUST_DIR" && cargo build --release --locked --target "$TARGET")
mkdir -p "$ART_DIR/horust"
cp "$HORUST_DIR/target/$TARGET/release/horust" "$ART_DIR/horust/horust"
check_static "$ART_DIR/horust/horust"

# --- sudo-rs (sudo/su/visudo glibc, PAM; not Musl static) -------------------
# sudo links libpam directly, so it is built for the server's glibc with
# pam-login (sudo-i service) and its library closure and PAM modules are
# copied to the rootfs.
log "Building sudo-rs (glibc + PAM, pam-login feature)..."
(cd "$SUDO_DIR" && cargo build --release --locked --features pam-login --target x86_64-unknown-linux-gnu)
mkdir -p "$ART_DIR/sudo/bin" "$ART_DIR/sudo/libs/security" "$ART_DIR/sudo/loader"
for b in sudo su visudo; do
    cp "$SUDO_DIR/target/x86_64-unknown-linux-gnu/release/$b" "$ART_DIR/sudo/bin/$b"
    chmod +x "$ART_DIR/sudo/bin/$b"
done
ldd "$ART_DIR/sudo/bin/sudo" > "$ART_DIR/sudo/ldd-sudo.txt" 2>/dev/null || true
grep -q "libpam.so" "$ART_DIR/sudo/ldd-sudo.txt" || die "sudo does not link libpam.so (install libpam0g-dev with 00)"
copy_lib_closure() {
    local bin="$1" lib
    ldd "$bin" 2>/dev/null | awk '/=> \//{print $3}' | while read -r lib; do
        cp -L "$lib" "$ART_DIR/sudo/libs/" 2>/dev/null || true
    done
}
copy_lib_closure "$ART_DIR/sudo/bin/sudo"
copy_lib_closure "$ART_DIR/sudo/bin/su"
copy_lib_closure "$ART_DIR/sudo/bin/visudo"
for mod in pam_unix.so pam_deny.so pam_permit.so pam_env.so pam_rootok.so; do
    src="/usr/lib/x86_64-linux-gnu/security/$mod"
    if [[ -f "$src" ]]; then
        cp -L "$src" "$ART_DIR/sudo/libs/security/$mod"
        copy_lib_closure "$src"
    fi
done
# pam_unix needs the file-backed NSS backend (getspnam) to read
# /etc/shadow; it does not appear in sudo's ldd (loaded by dlopen at runtime).
# The unix_chkpwd helper is ours (Rust, below): the C helper from the host
# is no longer copied. Stale output from previous runs is removed from artifacts.
for nss in libnss_files.so.2 libnss_compat.so.2; do
    src="/usr/lib/x86_64-linux-gnu/$nss"
    if [[ -f "$src" ]]; then cp -L "$src" "$ART_DIR/sudo/libs/$nss"; fi
done
rm -f "$ART_DIR/sudo/helper/unix_chkpwd"
loader="$(ldd "$ART_DIR/sudo/bin/sudo" 2>/dev/null | awk '/ld-linux/{print $1}' | head -n1)"
if [[ -n "$loader" && -f "$loader" ]]; then cp -L "$loader" "$ART_DIR/sudo/loader/"; fi
log "sudo-rs OK: $($ART_DIR/sudo/bin/sudo --version 2>/dev/null | head -n1)"

# --- shadow login (uu_login glibc + PAM; not static) -------------------------
# login is the console program: it must link libpam from the system
# (pam feature). Its library closure goes to the same directory as
# sudo (02 already copies sudo/libs/.* to /usr/lib/x86_64-linux-gnu/).
log "Building login (uu_login, glibc + PAM)..."
(cd "$SHADOW_DIR" && cargo build --release --locked -p uu_login --features pam --target x86_64-unknown-linux-gnu)
mkdir -p "$ART_DIR/shadow/bin"
cp "$SHADOW_DIR/target/x86_64-unknown-linux-gnu/release/login" "$ART_DIR/shadow/bin/login"
chmod +x "$ART_DIR/shadow/bin/login"
ldd "$ART_DIR/shadow/bin/login" > "$ART_DIR/shadow/ldd-login.txt" 2>/dev/null || true
grep -q "libpam.so" "$ART_DIR/shadow/ldd-login.txt" || die "login does not link libpam.so (install libpam0g-dev with 00)"
copy_lib_closure "$ART_DIR/shadow/bin/login"
log "login OK: $($ART_DIR/shadow/bin/login --version 2>/dev/null | head -n1)"

# --- coli-init (PID 1 provisional of ColiOS) -----------------------------
log "Building coli-init for $TARGET ..."
(cd "$ROOT_DIR/coli-init" && cargo build --release --target "$TARGET")
mkdir -p "$ART_DIR/coli-init"
cp "$ROOT_DIR/coli-init/target/$TARGET/release/coli-init" "$ART_DIR/coli-init/coli-init"
check_static "$ART_DIR/coli-init/coli-init"

# --- coli-sshd (ColiOS SSH server powered by russh, musl static) -------------
log "Building colios-sshd for $TARGET ..."
(cd "$ROOT_DIR/coli-sshd" && cargo build --release --target "$TARGET")
mkdir -p "$ART_DIR/coli-sshd"
cp "$ROOT_DIR/coli-sshd/target/$TARGET/release/colios-sshd" "$ART_DIR/coli-sshd/colios-sshd"
check_static "$ART_DIR/coli-sshd/colios-sshd"

# --- coli-info (system info in Rust, no external dependencies) -----
log "Building coli-info for $TARGET ..."
(cd "$ROOT_DIR/coli-fetch" && cargo build --release --target "$TARGET")
mkdir -p "$ART_DIR/coli-fetch"
cp "$ROOT_DIR/coli-fetch/target/$TARGET/release/coli-fetch" "$ART_DIR/coli-fetch/coli-info"
check_static "$ART_DIR/coli-fetch/coli-info"
"$ART_DIR/coli-fetch/coli-info" >/dev/null

# --- coli-utils (getty and future own utilities) ----------------------
# Local repo, no remote: it must be copied into ../repos/coli-utils (or into
# COLI_UTILS_DIR) and at the commit pinned in pins.env.
COLI_UTILS_DIR="${COLI_UTILS_DIR:-$ROOT_DIR/../repos/coli-utils}"
git -C "$COLI_UTILS_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || die "Missing local repo $COLI_UTILS_DIR; copy repos/coli-utils to the server."
utils_head="$(git -C "$COLI_UTILS_DIR" rev-parse HEAD)"
[[ "$utils_head" == "$COLI_UTILS_PIN" ]] || die "coli-utils is at $utils_head; expected $COLI_UTILS_PIN"
if [[ -n "$(git -C "$COLI_UTILS_DIR" status --porcelain --untracked-files=no)" ]]; then
    log "WARNING: coli-utils has local changes; the binary does not match the pin exactly."
fi
log "Building coli-getty for $TARGET ..."
if [[ -f "$COLI_UTILS_DIR/Cargo.lock" ]]; then
    (cd "$COLI_UTILS_DIR" && cargo build --release --locked --target "$TARGET" -p coli-getty)
else
    log "WARNING: coli-utils does not have Cargo.lock yet; it will be generated in this build (commit it afterwards)."
    (cd "$COLI_UTILS_DIR" && cargo build --release --target "$TARGET" -p coli-getty)
fi
mkdir -p "$ART_DIR/coli-utils"
cp "$COLI_UTILS_DIR/target/$TARGET/release/coli-getty" "$ART_DIR/coli-utils/coli-getty"
check_static "$ART_DIR/coli-utils/coli-getty"

# --- coli-chkpwd (unix_chkpwd glibc+NSS in Rust; not musl) ------------------
# Same local repo and same pin as the getty. It needs NSS (getspnam loads
# libnss_files via dlopen) and libcrypt: static musl would break the login.
log "Building unix_chkpwd for x86_64-unknown-linux-gnu ..."
if [[ -f "$COLI_UTILS_DIR/Cargo.lock" ]]; then
    (cd "$COLI_UTILS_DIR" && cargo build --release --locked --target x86_64-unknown-linux-gnu -p coli-chkpwd)
else
    log "WARNING: coli-utils does not have Cargo.lock yet; it will be generated in this build (commit it afterwards)."
    (cd "$COLI_UTILS_DIR" && cargo build --release --target x86_64-unknown-linux-gnu -p coli-chkpwd)
fi
# Publish only after validating libcrypt: first the rest of a previous
# run is removed and the new binary enters via mv from a temporary.
# Thus a failed 01 never publishes a binary without validating.
rm -f "$ART_DIR/coli-utils/unix_chkpwd"
cp "$COLI_UTILS_DIR/target/x86_64-unknown-linux-gnu/release/unix_chkpwd" "$ART_DIR/coli-utils/.unix_chkpwd.tmp"
chmod +x "$ART_DIR/coli-utils/.unix_chkpwd.tmp"
ldd "$ART_DIR/coli-utils/.unix_chkpwd.tmp" > "$ART_DIR/coli-utils/ldd-unix_chkpwd.txt" 2>/dev/null || true
grep -q "libcrypt.so" "$ART_DIR/coli-utils/ldd-unix_chkpwd.txt" \
    || die "unix_chkpwd does not link libcrypt.so (install libcrypt-dev with 00)"
mv "$ART_DIR/coli-utils/.unix_chkpwd.tmp" "$ART_DIR/coli-utils/unix_chkpwd"
# Its library closure (libcrypt and similar) goes to the same directory as sudo's: 02 already copies it.
copy_lib_closure "$ART_DIR/coli-utils/unix_chkpwd"
log "unix_chkpwd OK: $(ldd "$ART_DIR/coli-utils/unix_chkpwd" | grep -E 'libcrypt|libpam' | head -n2 | tr '\n' ' ')"

# --- coli-pkg (coli musl static) -----------------------------------
# Same local repo and same pin. Static musl by design: the image has no
# system OpenSSL (ureq uses rustls) and the binary must run without a
# library closure. No catalog: install GitHub releases by spec.
log "Building coli (coli-pkg) for $TARGET ..."
if [[ -f "$COLI_UTILS_DIR/Cargo.lock" ]]; then
    (cd "$COLI_UTILS_DIR" && cargo build --release --locked --target "$TARGET" -p coli-pkg)
else
    log "WARNING: coli-utils does not have Cargo.lock yet; it will be generated in this build (commit it afterwards)."
    (cd "$COLI_UTILS_DIR" && cargo build --release --target "$TARGET" -p coli-pkg)
fi
cp "$COLI_UTILS_DIR/target/$TARGET/release/coli" "$ART_DIR/coli-utils/coli"
check_static "$ART_DIR/coli-utils/coli"

# --- ripgrep/fd prebuilt Musl (operator tools; do not compile) --------
log "Downloading ripgrep/fd Musl prebuilt..."
DOWN_DIR="$WORK_DIR/downloads"
mkdir -p "$DOWN_DIR" "$ART_DIR/tools/bin" "$ART_DIR/tools/extracted"
curl --fail -L -o "$DOWN_DIR/ripgrep.tar.gz" "$RIPGREP_URL"
curl --fail -L -o "$DOWN_DIR/fd.tar.gz" "$FD_URL"
tar xzf "$DOWN_DIR/ripgrep.tar.gz" -C "$ART_DIR/tools/extracted"
tar xzf "$DOWN_DIR/fd.tar.gz" -C "$ART_DIR/tools/extracted"
cp "$(find "$ART_DIR/tools/extracted" -type f -name rg | head -n1)" "$ART_DIR/tools/bin/rg"
cp "$(find "$ART_DIR/tools/extracted" -type f -name fd | head -n1)" "$ART_DIR/tools/bin/fd"
chmod +x "$ART_DIR/tools/bin/rg" "$ART_DIR/tools/bin/fd"
check_static "$ART_DIR/tools/bin/rg"
check_static "$ART_DIR/tools/bin/fd"
"$ART_DIR/tools/bin/rg" --version >/dev/null
"$ART_DIR/tools/bin/fd" --version >/dev/null
# kibi: a nano-like editor in Rust, prebuilt Musl. The pinned sha256 is
# verified before extracting; 02 registers it in the coli DB
# so it can be removed in the VM with `coli remove kibi`.
curl --fail -L -o "$DOWN_DIR/kibi.tar.gz" "$KIBI_URL"
echo "$KIBI_SHA256  $DOWN_DIR/kibi.tar.gz" | sha256sum -c - >/dev/null
tar xzf "$DOWN_DIR/kibi.tar.gz" -C "$ART_DIR/tools/extracted"
cp "$(find "$ART_DIR/tools/extracted" -type f -name kibi | head -n1)" "$ART_DIR/tools/bin/kibi"
chmod +x "$ART_DIR/tools/bin/kibi"
check_static "$ART_DIR/tools/bin/kibi"
"$ART_DIR/tools/bin/kibi" --version >/dev/null

# xh: HTTP client, prebuilt Musl with pinned sha256
log "Downloading xh Musl prebuilt..."
curl --fail -L -o "$DOWN_DIR/xh.tar.gz" "$XH_URL"
echo "$XH_SHA256  $DOWN_DIR/xh.tar.gz" | sha256sum -c - >/dev/null
rm -rf "$ART_DIR/tools/extracted/xh"
mkdir -p "$ART_DIR/tools/extracted/xh"
tar xzf "$DOWN_DIR/xh.tar.gz" -C "$ART_DIR/tools/extracted/xh"
xh_bin="$(find "$ART_DIR/tools/extracted/xh" -type f -name xh -print -quit)"
[[ -n "$xh_bin" ]] || die "The tarball does not contain the xh binary"
install -m 0755 "$xh_bin" "$ART_DIR/tools/bin/xh"
check_static "$ART_DIR/tools/bin/xh"
"$ART_DIR/tools/bin/xh" --version >/dev/null

# --- Brush prebuilt Musl (Bash/POSIX shell in Rust; replaces BusyBox sh) --
log "Downloading Brush Musl prebuilt..."
mkdir -p "$ART_DIR/brush/bin" "$ART_DIR/brush/extracted"
curl --fail -L -o "$DOWN_DIR/brush.tar.gz" "$BRUSH_URL"
tar xzf "$DOWN_DIR/brush.tar.gz" -C "$ART_DIR/brush/extracted"
cp "$(find "$ART_DIR/brush/extracted" -type f -name brush | head -n1)" "$ART_DIR/brush/bin/brush"
chmod +x "$ART_DIR/brush/bin/brush"
check_static "$ART_DIR/brush/bin/brush"
"$ART_DIR/brush/bin/brush" --version >/dev/null

# --- Manifest for 02/03 ----------------------------------------------------
{
    echo "HK_DIR=$HK_DIR"
    echo "COREUTILS_DIR=$COREUTILS_DIR"
    echo "HORUST_DIR=$HORUST_DIR"
    echo "HK_PIN=$HK_PIN"
    echo "COREUTILS_PIN=$COREUTILS_PIN"
    echo "HORUST_PIN=$HORUST_PIN"
    echo "COLI_UTILS_DIR=$COLI_UTILS_DIR"
} > "$BUILD_ENV"
{ echo "$HK_PIN  hk/kernel"; echo "$COREUTILS_PIN  coreutils/bin/coreutils";
  echo "$HORUST_PIN  horust/horust";
  echo "$COLI_UTILS_PIN  coli-utils/coli-getty";
  echo "$COLI_UTILS_PIN  coli-utils/unix_chkpwd (glibc, coli-chkpwd)";
  echo "$COLI_UTILS_PIN  coli-utils/coli (musl, coli-pkg)";
  echo "$SHADOW_PIN  shadow/bin/login (uu_login, pin HEAD)";
  echo "$RUSSH_VERSION  coli-sshd/colios-sshd (russh, musl)"; } > "$ART_DIR/PINS.txt"
( cd "$ART_DIR" && find . -type f -exec sha256sum {} + ) > "$ART_DIR/SHA256SUMS.txt" || true

echo "[01] Artifacts in $ART_DIR"
find "$ART_DIR" -maxdepth 3 -type f | sort
echo "[01] Next step (on the server): ./02-make-init-and-iso.sh"
