#!/usr/bin/env bash
# ColiOS track R - Fase servidor: obtener pines y compilar artefactos.
# Compila SOLO en el servidor Linux: kernel hk, boot_tester/initramfs stock,
# coreutils (musl), Horust (musl), coli-init (musl), coli-getty (musl),
# coli (musl), login de shadow (glibc + PAM, no estatico) y unix_chkpwd de ColiOS
# (glibc en repos/coli-utils; sin helper de C en el build).
# No modifica fuentes de los repos (solo sus directorios target/ de build y el
# pin de checkout).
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

# --- Obtener un repo en el pin exacto ---------------------------------------
# Prefiere un clon ya presente (../repos en el workspace copiado al servidor,
# o $COLI_REPOS); si no existe, clona depth-1 y ajusta al pin.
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
        log "Clonando $name (depth 1) en $dest ..."
        git clone --depth 1 --single-branch "$url" "$dest"
        cand="$dest"
    else
        log "Usando repo existente: $cand"
    fi
    local head
    head="$(git -C "$cand" rev-parse HEAD)"
    if [[ "$head" != "$pin" ]]; then
        log "$name esta en $head; ajustando al pin $pin ..."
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
    log "$name OK en $pin"
}

check_static() {
    local f="$1"
    [[ -f "$f" ]] || die "No existe artefacto: $f"
    local desc
    desc="$(file "$f")"
    # Musl produce "static-pie linked" (sin PT_INTERP): es estatico a efectos
    # del rootfs. Lo inaceptable es que tenga interprete dinamico.
    if grep -qE "statically linked|static-pie linked" <<<"$desc" && ! grep -q "interpreter" <<<"$desc"; then
        log "estatico OK: $f"
    elif [[ "${STRICT_STATIC:-1}" == "1" ]]; then
        die "No es estatico: $f ($desc). Revisa el target musl."
    else
        log "AVISO no estatico: $f ($desc)"
    fi
}

ensure_repo hk "$HK_REPO" "$HK_PIN"
ensure_repo coreutils "$COREUTILS_REPO" "$COREUTILS_PIN"
ensure_repo Horust "$HORUST_REPO" "$HORUST_PIN"
ensure_repo sudo-rs "$SUDO_RS_REPO" "$SUDO_RS_PIN"
ensure_repo shadow "$SHADOW_REPO" "$SHADOW_PIN"

# --- hk: kernel + userspace stock (boot_tester, initramfs de hk) -------------
log "Compilando kernel hk ($HK_TARGET)..."
make -C "$HK_DIR" build >"$LOG_DIR/hk-build.log" 2>&1 || { tail -50 "$LOG_DIR/hk-build.log"; die "make -C hk build fallo (ver $LOG_DIR/hk-build.log)"; }
log "Compilando userspace/initramfs stock de hk..."
make -C "$HK_DIR/user" >>"$LOG_DIR/hk-build.log" 2>&1 || { tail -50 "$LOG_DIR/hk-build.log"; die "make -C hk/user fallo (ver $LOG_DIR/hk-build.log)"; }

mkdir -p "$ART_DIR/hk"
cp "$HK_DIR/target/$HK_TARGET/release/kernel" "$ART_DIR/hk/kernel"
cp "$HK_DIR/user/initramfs-x86_64.cpio" "$ART_DIR/hk/initramfs-stock-x86_64.cpio"
log "hk: $(file "$ART_DIR/hk/kernel")"

# --- coreutils uutils (multicall musl) ---------------------------------------
log "Compilando coreutils para $TARGET ..."
(cd "$COREUTILS_DIR" && cargo build --release --locked --target "$TARGET" --features feat_os_unix_musl)
mkdir -p "$ART_DIR/coreutils/bin"
cp "$COREUTILS_DIR/target/$TARGET/release/coreutils" "$ART_DIR/coreutils/bin/coreutils"
check_static "$ART_DIR/coreutils/bin/coreutils"
# Symlinks de arranque/operacion frecuente (argv[0] selecciona la utilidad).
for u in ls cat echo cp mv rm mkdir rmdir pwd id uname sleep ln chmod chown mount umount; do
    ln -sf coreutils "$ART_DIR/coreutils/bin/$u"
done

# --- Horust (supervisor/PID 1 final) -----------------------------------------
log "Compilando Horust para $TARGET (requiere protoc)..."
(cd "$HORUST_DIR" && cargo build --release --locked --target "$TARGET")
mkdir -p "$ART_DIR/horust"
cp "$HORUST_DIR/target/$TARGET/release/horust" "$ART_DIR/horust/horust"
check_static "$ART_DIR/horust/horust"

# --- sudo-rs (sudo/su/visudo glibc, PAM; no Musl estatico) -------------------
# sudo enlaza libpam de forma directa, asi que se compila para el glibc del
# servidor con pam-login (servicio sudo-i) y se copia su cierre de librerias
# y modulos PAM para el rootfs.
log "Compilando sudo-rs (glibc + PAM, feature pam-login)..."
(cd "$SUDO_DIR" && cargo build --release --locked --features pam-login --target x86_64-unknown-linux-gnu)
mkdir -p "$ART_DIR/sudo/bin" "$ART_DIR/sudo/libs/security" "$ART_DIR/sudo/loader"
for b in sudo su visudo; do
    cp "$SUDO_DIR/target/x86_64-unknown-linux-gnu/release/$b" "$ART_DIR/sudo/bin/$b"
    chmod +x "$ART_DIR/sudo/bin/$b"
done
ldd "$ART_DIR/sudo/bin/sudo" > "$ART_DIR/sudo/ldd-sudo.txt" 2>/dev/null || true
grep -q "libpam.so" "$ART_DIR/sudo/ldd-sudo.txt" || die "sudo no enlazo libpam.so (instala libpam0g-dev con 00)"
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
# pam_unix necesita el backend NSS de archivos (getspnam) para leer
# /etc/shadow; no sale en el ldd de sudo (se carga por dlopen en runtime).
# El helper unix_chkpwd es el nuestro (Rust, mas abajo): ya no se copia
# el de C del host. Se borra el resto de corridas anteriores en artifacts.
for nss in libnss_files.so.2 libnss_compat.so.2; do
    src="/usr/lib/x86_64-linux-gnu/$nss"
    if [[ -f "$src" ]]; then cp -L "$src" "$ART_DIR/sudo/libs/$nss"; fi
done
rm -f "$ART_DIR/sudo/helper/unix_chkpwd"
loader="$(ldd "$ART_DIR/sudo/bin/sudo" 2>/dev/null | awk '/ld-linux/{print $1}' | head -n1)"
if [[ -n "$loader" && -f "$loader" ]]; then cp -L "$loader" "$ART_DIR/sudo/loader/"; fi
log "sudo-rs OK: $($ART_DIR/sudo/bin/sudo --version 2>/dev/null | head -n1)"

# --- shadow login (uu_login glibc + PAM; NO estatico) -------------------------
# login es el programa de autenticacion de consola: debe enlazar libpam del
# sistema (feature pam). Su cierre de librerias va al mismo directorio que
# sudo (02 ya copia sudo/libs/.* a /usr/lib/x86_64-linux-gnu/).
log "Compilando login (uu_login, glibc + PAM)..."
(cd "$SHADOW_DIR" && cargo build --release --locked -p uu_login --features pam --target x86_64-unknown-linux-gnu)
mkdir -p "$ART_DIR/shadow/bin"
cp "$SHADOW_DIR/target/x86_64-unknown-linux-gnu/release/login" "$ART_DIR/shadow/bin/login"
chmod +x "$ART_DIR/shadow/bin/login"
ldd "$ART_DIR/shadow/bin/login" > "$ART_DIR/shadow/ldd-login.txt" 2>/dev/null || true
grep -q "libpam.so" "$ART_DIR/shadow/ldd-login.txt" || die "login no enlazo libpam.so (instala libpam0g-dev con 00)"
copy_lib_closure "$ART_DIR/shadow/bin/login"
log "login OK: $($ART_DIR/shadow/bin/login --version 2>/dev/null | head -n1)"

# --- coli-init (PID 1 provisional de ColiOS) -----------------------------
log "Compilando coli-init para $TARGET ..."
(cd "$ROOT_DIR/coli-init" && cargo build --release --target "$TARGET")
mkdir -p "$ART_DIR/coli-init"
cp "$ROOT_DIR/coli-init/target/$TARGET/release/coli-init" "$ART_DIR/coli-init/coli-init"
check_static "$ART_DIR/coli-init/coli-init"

# --- coli-info (ficha del sistema en Rust, sin dependencias externas) -----
log "Compilando coli-info para $TARGET ..."
(cd "$ROOT_DIR/coli-fetch" && cargo build --release --target "$TARGET")
mkdir -p "$ART_DIR/coli-fetch"
cp "$ROOT_DIR/coli-fetch/target/$TARGET/release/coli-fetch" "$ART_DIR/coli-fetch/coli-info"
check_static "$ART_DIR/coli-fetch/coli-info"
"$ART_DIR/coli-fetch/coli-info" >/dev/null

# --- coli-utils (getty y futuras utilidades propias) ----------------------
# Repo local, sin remoto: debe estar copiado en ../repos/coli-utils (o en
# COLI_UTILS_DIR) y en el commit fijado por pins.env.
COLI_UTILS_DIR="${COLI_UTILS_DIR:-$ROOT_DIR/../repos/coli-utils}"
git -C "$COLI_UTILS_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || die "Falta el repo local $COLI_UTILS_DIR; copia repos/coli-utils al servidor."
utils_head="$(git -C "$COLI_UTILS_DIR" rev-parse HEAD)"
[[ "$utils_head" == "$COLI_UTILS_PIN" ]] || die "coli-utils esta en $utils_head; esperado $COLI_UTILS_PIN"
if [[ -n "$(git -C "$COLI_UTILS_DIR" status --porcelain --untracked-files=no)" ]]; then
    log "AVISO: coli-utils tiene cambios locales; el binario no coincide exactamente con el pin."
fi
log "Compilando coli-getty para $TARGET ..."
if [[ -f "$COLI_UTILS_DIR/Cargo.lock" ]]; then
    (cd "$COLI_UTILS_DIR" && cargo build --release --locked --target "$TARGET" -p coli-getty)
else
    log "AVISO: coli-utils aun no tiene Cargo.lock; se generara en este build (commitearlo despues)."
    (cd "$COLI_UTILS_DIR" && cargo build --release --target "$TARGET" -p coli-getty)
fi
mkdir -p "$ART_DIR/coli-utils"
cp "$COLI_UTILS_DIR/target/$TARGET/release/coli-getty" "$ART_DIR/coli-utils/coli-getty"
check_static "$ART_DIR/coli-utils/coli-getty"

# --- coli-chkpwd (unix_chkpwd glibc+NSS en Rust; NO musl) ------------------
# Mismo repo local y mismo pin que el getty. Necesita NSS (getspnam carga
# libnss_files por dlopen) y libcrypt: estatico musl rompería el login.
log "Compilando unix_chkpwd para x86_64-unknown-linux-gnu ..."
if [[ -f "$COLI_UTILS_DIR/Cargo.lock" ]]; then
    (cd "$COLI_UTILS_DIR" && cargo build --release --locked --target x86_64-unknown-linux-gnu -p coli-chkpwd)
else
    log "AVISO: coli-utils aun no tiene Cargo.lock; se generara en este build (commitearlo despues)."
    (cd "$COLI_UTILS_DIR" && cargo build --release --target x86_64-unknown-linux-gnu -p coli-chkpwd)
fi
# Publicar solo tras validar libcrypt: primero se borra el resto de una
# corrida anterior y el binario nuevo entra con mv desde un temporal.
# Asi un 01 fallido nunca publica un binario sin validar.
rm -f "$ART_DIR/coli-utils/unix_chkpwd"
cp "$COLI_UTILS_DIR/target/x86_64-unknown-linux-gnu/release/unix_chkpwd" "$ART_DIR/coli-utils/.unix_chkpwd.tmp"
chmod +x "$ART_DIR/coli-utils/.unix_chkpwd.tmp"
ldd "$ART_DIR/coli-utils/.unix_chkpwd.tmp" > "$ART_DIR/coli-utils/ldd-unix_chkpwd.txt" 2>/dev/null || true
grep -q "libcrypt.so" "$ART_DIR/coli-utils/ldd-unix_chkpwd.txt" \
    || die "unix_chkpwd no enlazo libcrypt.so (instala libcrypt-dev con 00)"
mv "$ART_DIR/coli-utils/.unix_chkpwd.tmp" "$ART_DIR/coli-utils/unix_chkpwd"
# Su cierre (libcrypt y cia) va al mismo dir que el de sudo: 02 ya lo copia.
copy_lib_closure "$ART_DIR/coli-utils/unix_chkpwd"
log "unix_chkpwd OK: $(ldd "$ART_DIR/coli-utils/unix_chkpwd" | grep -E 'libcrypt|libpam' | head -n2 | tr '\n' ' ')"

# --- coli-pkg (gestor `coli` musl estatico) -----------------------------------
# Mismo repo local y mismo pin. Estatico musl a proposito: en la imagen no
# hay OpenSSL del sistema (ureq va con rustls) y el binario debe correr sin
# cierre de librerias. Sin catalogo: instala releases de GitHub por spec.
log "Compilando coli (coli-pkg) para $TARGET ..."
if [[ -f "$COLI_UTILS_DIR/Cargo.lock" ]]; then
    (cd "$COLI_UTILS_DIR" && cargo build --release --locked --target "$TARGET" -p coli-pkg)
else
    log "AVISO: coli-utils aun no tiene Cargo.lock; se generara en este build (commitearlo despues)."
    (cd "$COLI_UTILS_DIR" && cargo build --release --target "$TARGET" -p coli-pkg)
fi
cp "$COLI_UTILS_DIR/target/$TARGET/release/coli" "$ART_DIR/coli-utils/coli"
check_static "$ART_DIR/coli-utils/coli"

# --- ripgrep/fd prebuilt Musl (herramientas de operador; no compilar) ---------
log "Descargando ripgrep/fd Musl prebuilt..."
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
# kibi: editor tipo nano en Rust, prebuilt Musl. Se verifica el sha256
# pineado antes de extraer; 02 lo deja registrado en la DB de coli
# para poder quitarlo en la VM con `coli remove kibi`.
curl --fail -L -o "$DOWN_DIR/kibi.tar.gz" "$KIBI_URL"
echo "$KIBI_SHA256  $DOWN_DIR/kibi.tar.gz" | sha256sum -c - >/dev/null
tar xzf "$DOWN_DIR/kibi.tar.gz" -C "$ART_DIR/tools/extracted"
cp "$(find "$ART_DIR/tools/extracted" -type f -name kibi | head -n1)" "$ART_DIR/tools/bin/kibi"
chmod +x "$ART_DIR/tools/bin/kibi"
check_static "$ART_DIR/tools/bin/kibi"
"$ART_DIR/tools/bin/kibi" --version >/dev/null


# xh: cliente HTTP, prebuilt Musl con sha256 pineado
log "Descargando xh Musl prebuilt..."
curl --fail -L -o "$DOWN_DIR/xh.tar.gz" "$XH_URL"
echo "$XH_SHA256  $DOWN_DIR/xh.tar.gz" | sha256sum -c - >/dev/null
rm -rf "$ART_DIR/tools/extracted/xh"
mkdir -p "$ART_DIR/tools/extracted/xh"
tar xzf "$DOWN_DIR/xh.tar.gz" -C "$ART_DIR/tools/extracted/xh"
xh_bin="$(find "$ART_DIR/tools/extracted/xh" -type f -name xh -print -quit)"
[[ -n "$xh_bin" ]] || die "El tarball no trae el binario xh"
install -m 0755 "$xh_bin" "$ART_DIR/tools/bin/xh"
check_static "$ART_DIR/tools/bin/xh"
"$ART_DIR/tools/bin/xh" --version >/dev/null


# --- Brush prebuilt Musl (shell Bash/POSIX en Rust; reemplaza a BusyBox sh) --
log "Descargando Brush Musl prebuilt..."
mkdir -p "$ART_DIR/brush/bin" "$ART_DIR/brush/extracted"
curl --fail -L -o "$DOWN_DIR/brush.tar.gz" "$BRUSH_URL"
tar xzf "$DOWN_DIR/brush.tar.gz" -C "$ART_DIR/brush/extracted"
cp "$(find "$ART_DIR/brush/extracted" -type f -name brush | head -n1)" "$ART_DIR/brush/bin/brush"
chmod +x "$ART_DIR/brush/bin/brush"
check_static "$ART_DIR/brush/bin/brush"
"$ART_DIR/brush/bin/brush" --version >/dev/null

# --- Manifiesto para 02/03 ----------------------------------------------------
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
  echo "$SHADOW_PIN  shadow/bin/login (uu_login, tag 0.6.0)"; } > "$ART_DIR/PINS.txt"
( cd "$ART_DIR" && find . -type f -exec sha256sum {} + ) > "$ART_DIR/SHA256SUMS.txt" || true

echo "[01] Artefactos en $ART_DIR"
find "$ART_DIR" -maxdepth 3 -type f | sort
echo "[01] Siguiente paso (en el servidor): ./02-make-init-and-iso.sh"
