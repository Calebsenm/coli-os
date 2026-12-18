# Compilar ColiOS

## Requisitos

- Linux Debian/Ubuntu x86_64 con `sudo` para apt (primera vez).
- Internet la primera vez: el script `01` clona pines de terceros y
  descarga releases Musl fijados (ripgrep/fd/Brush).
- KVM opcional: sin `/dev/kvm`, QEMU corre en TCG (lento pero válido).

## Layout esperado en el servidor

```text
~/coli-build/                 scripts 00-03, pins.env, overlay,
                                 coli-init/, coli-fetch/
                              
~/repos/coli-utils/           repo propio (getty + chkpwd);
                                 su HEAD debe coincidir con
                                 COLI_UTILS_PIN en pins.env
                                 
```


## Secuencia

```bash
cd ~/coli-build
chmod +x 00-check-server.sh 01-fetch-and-build.sh 02-make-init-and-iso.sh 03-run-qemu.sh

# 0) Dependencias del sistema + Rust + targets (una sola vez; pide sudo)
./00-check-server.sh --install-deps

# 1) Obtener pines y compilar artefactos (kernel hk, userland Musl,
#    Horust, sudo-rs/su glibc+PAM, login de shadow glibc+PAM,
#    coli-getty Musl, coli-chkpwd glibc)
export PATH="$HOME/.cargo/bin:$PATH"
./01-fetch-and-build.sh

# 2) Empaquetar initramfs + ISO con PID 1 de ColiOS
COLI_PID1=coli-init ./02-make-init-and-iso.sh

# 3) Gate automático de arranque (busca marcadores en el log serie)
QEMU_SMP=1 ./03-run-qemu.sh --coli

# 4) VM interactiva (salir con Ctrl-A y luego X)
QEMU_SMP=1 ./03-run-qemu.sh --interactive
```

Durante el `01`, la compilación del kernel es silenciosa en terminal
(su salida va a `work/logs/hk-build.log`): varios minutos sin líneas
nuevas es normal. Al final debe verse `[01] Artefactos en …/work/artifacts`.

Salidas:

```text
coli-build/work/artifacts/   binarios compilados/descargados
coli-build/work/images/coli.iso            ISO de desarrollo (serie)
coli-build/work/images/coli-vbox.iso       variante pantalla/teclado
coli-build/work/logs/        logs de build y del arranque serie
```

## Verificación tras el boot

Al arrancar debe verse `coli-init: start`, los mounts, `exec /bin/horust`
y `coli-service-ok`. En la VM interactiva:

```text
ColiOS
Consola de sistema
------------------
login: coli
Password: coli
```

> Credenciales de laboratorio (públicas a propósito): `coli` / `coli`,
> con `sudo` sin contraseña para ese usuario. Ver limitaciones en el README.
