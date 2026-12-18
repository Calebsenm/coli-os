#!/usr/bin/env bash
# ColiOS track R - ensamblar initramfs ColiOS + ISO GRUB (en el servidor).
# Reutiliza el flujo de hk (busybox-root.sh + dyn-root.sh + grub.cfg) sin
# modificar fuentes de hk: solo copia artefactos y nuestro overlay.
#
# Uso:
#   COLI_PID1=boot_tester ./02-make-init-and-iso.sh   # B1: init stock + overlay
#   COLI_PID1=coli-init ./02-make-init-and-iso.sh  # B2: nuestro init -> Horust
#   COLI_PID1=horust ./02-make-init-and-iso.sh         # B2b: Horust directo
# Salidas: work/images/coli-initramfs.cpio, work/images/coli.iso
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

[[ -f "$BUILD_ENV" ]] || die "Falta $BUILD_ENV: corre primero ./01-fetch-and-build.sh"
# shellcheck source=/dev/null
. "$BUILD_ENV"
: "${HK_DIR:?HK_DIR no definido en build.env}"

KERNEL="$ART_DIR/hk/kernel"
[[ -f "$KERNEL" ]] || die "Falta artefacto hk/kernel; corre 01 primero."
for f in "$ART_DIR/coreutils/bin/coreutils" "$ART_DIR/coli-init/coli-init" "$ART_DIR/horust/horust"; do
    [[ -f "$f" ]] || die "Falta artefacto: $f (corre 01 primero)"
done
case "$MODE" in
    boot_tester|coli-init|horust) ;;
    *) die "COLI_PID1 debe ser boot_tester|coli-init|horust (recibido: $MODE)" ;;
esac

mkdir -p "$IMG_DIR" "$LOG_DIR"
STAGE="$WORK_DIR/initrd-root-coli"
ISO_STAGE="$WORK_DIR/iso-root"
# La corrida previa puede dejar archivos root-owned (sudo setuid, security/, shadow):
# limpiar con sudo si rm normal no puede.
for _old in "$STAGE" "$ISO_STAGE"; do
    if [[ -e "$_old" ]]; then
        rm -rf "$_old" 2>/dev/null || sudo rm -rf "$_old"
    fi
done
unset _old
mkdir -p "$STAGE/bin" "$STAGE/mnt" "$STAGE/proc" "$STAGE/sys" "$STAGE/dev" \
         "$STAGE/run" "$STAGE/var/run/horust" "$STAGE/boot/grub" "$ISO_STAGE/boot/grub"

log "Staging initramfs (modo PID1=$MODE) en $STAGE ..."
# Base identica a hk/user/Makefile: busybox + rootfs /etc + glibc/bash/coreutils.
"$HK_DIR/tools/busybox-root.sh" "$STAGE" x86_64
"$HK_DIR/tools/dyn-root.sh" "$STAGE" x86_64
cp "$HK_DIR/user/target/x86_64-unknown-linux-gnu/release/boot_tester" "$STAGE/bin/boot_tester"
cp "$HK_DIR/user/target/x86_64-unknown-linux-gnu/release/boot_tester2" "$STAGE/bin/boot_tester2"

# --- Overlay ColiOS (sin tocar fuentes de hk) --------------------------------
cp -a "$ART_DIR/coreutils/bin/." "$STAGE/bin/"
cp "$ART_DIR/coli-init/coli-init" "$STAGE/bin/coli-init"
cp "$ART_DIR/horust/horust" "$STAGE/bin/horust"
if [[ -f "$ART_DIR/coli-fetch/coli-info" ]]; then install -m 0755 "$ART_DIR/coli-fetch/coli-info" "$STAGE/usr/bin/coli-info"; fi
mkdir -p "$STAGE/usr/bin"
if [[ -f "$ART_DIR/tools/bin/rg" ]]; then install -m 0755 "$ART_DIR/tools/bin/rg" "$STAGE/usr/bin/rg"; fi
if [[ -f "$ART_DIR/tools/bin/fd" ]]; then install -m 0755 "$ART_DIR/tools/bin/fd" "$STAGE/usr/bin/fd"; fi

if [[ -f "$ART_DIR/tools/bin/xh" ]]; then
    install -m 0755 "$ART_DIR/tools/bin/xh" "$STAGE/usr/bin/xh"
fi
# Certificados raíz para HTTPS
if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    mkdir -p "$STAGE/etc/ssl/certs"
    cp -L /etc/ssl/certs/ca-certificates.crt "$STAGE/etc/ssl/certs/"
fi


if [[ -f "$ART_DIR/brush/bin/brush" ]]; then install -m 0755 "$ART_DIR/brush/bin/brush" "$STAGE/usr/bin/brush"; fi
if [[ -f "$ART_DIR/tools/bin/kibi" ]]; then
    # Editor preinstalado y registrado en la DB de coli (prefijo
    # /usr/local): en la VM se puede quitar con `coli remove kibi`.
    mkdir -p "$STAGE/usr/local/bin" "$STAGE/usr/local/lib/coli/installed"
    install -m 0755 "$ART_DIR/tools/bin/kibi" "$STAGE/usr/local/bin/kibi"
    printf 'name=kibi\nversion=%s\nsource=github:ilai-deutel/kibi@v%s\nsha256=%s\nbinary=kibi\n' "$KIBI_VERSION" "$KIBI_VERSION" "$KIBI_SHA256" > "$STAGE/usr/local/lib/coli/installed/kibi.txt"
fi
if [[ -f "$ART_DIR/coli-utils/coli-getty" ]]; then
    # Getty propio: se instala ya, pero el servicio de consola sigue siendo
    # Brush hasta integrar /usr/bin/login + PAM.
    install -m 0755 "$ART_DIR/coli-utils/coli-getty" "$STAGE/usr/bin/coli-getty"
fi
if [[ -f "$ART_DIR/coli-utils/coli" ]]; then
    install -m 0755 "$ART_DIR/coli-utils/coli" "$STAGE/usr/bin/coli"
fi
# Cierre PAM/NSS + helper de contraseñas: lo necesitan sudo y login
# (los dos acaban en pam_unix). Se instala si hay cualquiera de los dos
# artefactos, no solo cuando esta sudo.
if [[ -x "$ART_DIR/sudo/bin/sudo" || -x "$ART_DIR/shadow/bin/login" ]]; then
    log "Copiando cierre PAM/NSS (glibc: libpam, pam_unix, libnss, loader)..."
    mkdir -p "$STAGE/usr/lib/x86_64-linux-gnu/security" "$STAGE/lib64"
    [[ -d "$ART_DIR/sudo/libs" ]] \
        || die "Falta $ART_DIR/sudo/libs (cierre PAM/NSS de 01); corre 01 primero."
    cp -a "$ART_DIR/sudo/libs/." "$STAGE/usr/lib/x86_64-linux-gnu/"
    # Helper de contraseñas: el nuestro (Rust, artefacto
    # coli-utils/unix_chkpwd de 01). Sin el, pam_unix devolveria 9
    # siempre: se para aqui en vez de empaquetar un login roto.
    [[ -f "$ART_DIR/coli-utils/unix_chkpwd" ]] \
        || die "Falta $ART_DIR/coli-utils/unix_chkpwd (corre 01 primero); sin helper no hay autenticacion."
    log "Usando unix_chkpwd de ColiOS (coli-chkpwd, Rust)..."
    mkdir -p "$STAGE/sbin" "$STAGE/usr/sbin"
    install -m 0755 "$ART_DIR/coli-utils/unix_chkpwd" "$STAGE/sbin/unix_chkpwd"
    # pam_unix de Ubuntu trae compilada la ruta /usr/sbin/unix_chkpwd
    # (verificable con `strings pam_unix.so`); en el host /sbin es symlink
    # a usr/sbin, pero en este rootfs /sbin es un directorio real: sin el
    # archivo en /usr/sbin el execve del helper falla (ENOENT) y pam_unix
    # devuelve PAM_AUTHINFO_UNAVAIL sin comparar la contrasena.
    install -m 0755 "$ART_DIR/coli-utils/unix_chkpwd" "$STAGE/usr/sbin/unix_chkpwd"
    cp -a "$ART_DIR/sudo/loader/." "$STAGE/lib64/" 2>/dev/null || true
fi
if [[ -x "$ART_DIR/sudo/bin/sudo" ]]; then
    log "Copiando sudo-rs (glibc)..."
    install -m 0755 "$ART_DIR/sudo/bin/visudo" "$STAGE/usr/bin/visudo"
    install -m 0755 "$ART_DIR/sudo/bin/sudo" "$STAGE/usr/bin/sudo"
    install -m 0755 "$ART_DIR/sudo/bin/su" "$STAGE/usr/bin/su"
    # sudo/su deben ser propiedad de root y setuid para poder elevaarse.
    if command -v sudo >/dev/null 2>&1; then
        sudo chown root:root "$STAGE/usr/bin/sudo" "$STAGE/usr/bin/su" "$STAGE/usr/bin/visudo"
        sudo chmod 4755 "$STAGE/usr/bin/sudo" "$STAGE/usr/bin/su"
        sudo chown -R root:root "$STAGE/usr/lib/x86_64-linux-gnu/security" 2>/dev/null || true
    else
        echo "[02][AVISO] Sin sudo en el host: sudo/su NO quedaran setuid root; instálalo o corre el chown a mano." >&2
    fi
fi
if [[ -x "$ART_DIR/shadow/bin/login" ]]; then
    log "Copiando login (shadow uu_login)..."
    install -m 0755 "$ART_DIR/shadow/bin/login" "$STAGE/usr/bin/login"
    # login NO es setuid: lo ejecuta el getty ya como root. Aun asi debe ser
    # root:root 0755 en el rootfs.
    if command -v sudo >/dev/null 2>&1; then
        sudo chown root:root "$STAGE/usr/bin/login"
    else
        echo "[02][AVISO] Sin sudo en el host: /usr/bin/login no quedara root:root." >&2
    fi
fi
cp -a "$ROOT_DIR/overlay/." "$STAGE/"
# El home de coli va DESPUES del overlay: cp -a restaura modo/dueno desde
# overlay/home/coli y pisaria un chown hecho antes.
mkdir -p "$STAGE/home/coli"
if command -v sudo >/dev/null 2>&1; then
    sudo chown 1000:1000 "$STAGE/home/coli"
    sudo chmod 0755 "$STAGE/home/coli"
fi
if [[ -x "$ART_DIR/sudo/bin/sudo" && -f "$STAGE/etc/shadow" ]]; then
    # pam_unix lee /etc/shadow y usa el helper setgid shadow para verificar.
    if command -v sudo >/dev/null 2>&1; then
        sudo chown root:shadow "$STAGE/etc/shadow" 2>/dev/null || true
        sudo chmod 0640 "$STAGE/etc/shadow" || true
    fi
fi
# Permisos setgid del helper: no dependen de sudo ni de que el stage
# tenga /etc/shadow, y un fallo aqui NO se traga: sin root:shadow 2755
# el helper no puede leer shadow y toda autenticacion daria 9.
for helper_path in "$STAGE/sbin/unix_chkpwd" "$STAGE/usr/sbin/unix_chkpwd"; do
    if [[ -f "$helper_path" ]]; then
        if command -v sudo >/dev/null 2>&1; then
            sudo chown root:shadow "$helper_path"
            sudo chmod 2755 "$helper_path"
        else
            echo "[02][AVISO] Sin sudo en el host: $helper_path no quedara root:shadow 2755; instálalo o corre el chown a mano." >&2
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
    sudo chown -R root:root "$STAGE/etc/pam.d" "$STAGE/etc/horust" 2>/dev/null || true
fi

# PID 1 visible por defecto + cmdline (hk: rdinit= tiene fallback a /bin/init;
# main.rs run_init). En B1 queda boot_tester; en B2 manda rdinit=.
case "$MODE" in
    boot_tester)  ln -sf boot_tester "$STAGE/bin/init"; RDINIT="" ;;
    coli-init) ln -sf coli-init "$STAGE/bin/init"; RDINIT="rdinit=/bin/coli-init" ;;
    horust)       ln -sf horust "$STAGE/bin/init"; RDINIT="rdinit=/bin/horust" ;;
esac

log "Empaquetando initramfs (newc, sin comprimir: asi lo carga GRUB en hk)..."
INITRD="$IMG_DIR/coli-initramfs.cpio"
( cd "$STAGE" && find . -print0 | LC_ALL=C sort -z | sudo cpio --null -o -H newc ) > "$INITRD" 2>"$LOG_DIR/cpio.log"
log "initramfs: $INITRD ($(du -h "$INITRD" | cut -f1))"

# --- ISO: mismo layout que `make iso` de hk, con nuestro initramfs/cmdline -----
log "Generando ISO GRUB en $IMG_DIR/coli.iso ..."
cp "$KERNEL" "$ISO_STAGE/boot/kernel"
cp "$INITRD" "$ISO_STAGE/boot/initramfs.cpio"
if [[ -f "$HK_DIR/target/vfat.img" ]]; then
    cp "$HK_DIR/target/vfat.img" "$ISO_STAGE/boot/vfat.img"
else
    make -C "$HK_DIR" vfat-image >/dev/null
    cp "$HK_DIR/target/vfat.img" "$ISO_STAGE/boot/vfat.img"
fi
cp "$HK_DIR/boot/grub.cfg" "$ISO_STAGE/boot/grub/grub.cfg"
# Menu/coline ColiOS: renombra entrada y agrega rdinit solo en modo B2.
sed -i 's/menuentry "hk kernel"/menuentry "ColiOS (kernel hk)"/' "$ISO_STAGE/boot/grub/grub.cfg"
if [[ -n "$RDINIT" ]]; then
    sed -i "s|multiboot2 /boot/kernel .*|& $RDINIT|" "$ISO_STAGE/boot/grub/grub.cfg"
fi
grub-mkrescue -o "$IMG_DIR/coli.iso" "$ISO_STAGE" >"$LOG_DIR/grub-mkrescue.log" 2>&1 \
    || { tail -30 "$LOG_DIR/grub-mkrescue.log"; die "grub-mkrescue fallo (ver log)"; }

# --- Variante VirtualBox amigable: misma ISO, consola grafica por defecto ----
# Sin puerto serie configurado: GRUB muestra en pantalla y el kernel deja
# tty0 como consola preferida (ttyS0 sigue recibiendo printk).
log "Generando variante VirtualBox en $IMG_DIR/coli-vbox.iso ..."
sed -i 's/terminal_output serial/terminal_output console serial/' "$ISO_STAGE/boot/grub/grub.cfg"
sed -i 's|multiboot2 /boot/kernel .*|& console=tty0|' "$ISO_STAGE/boot/grub/grub.cfg"
grub-mkrescue -o "$IMG_DIR/coli-vbox.iso" "$ISO_STAGE" >"$LOG_DIR/grub-mkrescue-vbox.log" 2>&1 \
    || { tail -30 "$LOG_DIR/grub-mkrescue-vbox.log"; die "grub-mkrescue (vbox) fallo (ver log)"; }
( cd "$IMG_DIR" && sha256sum coli.iso coli-vbox.iso coli-initramfs.cpio > SHA256SUMS.txt )

echo "[02] Listo (PID1=$MODE):"
echo "  $INITRD"
echo "  $IMG_DIR/coli.iso"
echo "  $IMG_DIR/coli-vbox.iso"
echo "[02] Siguiente paso (en el servidor): ./03-run-qemu.sh --coli"
