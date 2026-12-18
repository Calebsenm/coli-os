//! coli-init - PID 1 provisional de ColiOS (track R, kernel hk).
//!
//! Responsabilidades (DESIGN.md seccion 4):
//! 1. Anunciar el arranque en consola: "coli-init: start".
//! 2. Montar proc/sysfs/devtmpfs/tmpfs(run); avisar si algo falla, sin morir.
//! 3. Si existe /bin/horust, exec: Horust pasa a ser PID 1 (mismo proceso).
//! 4. Si Horust no existe/no ejecuta, abrir shell de rescate (/bin/sh).
//! 5. No salir nunca sin shell: un PID 1 que termina dispara kernel panic.
//!
//! hk selecciona este binario con `rdinit=/bin/coli-init`; si exec falla,
//! hk cae a /bin/init (boot_tester) automaticamente (hk main.rs run_init).

use std::ffi::CString;
use std::io::{self, Write};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::Command;
use std::thread;
use std::time::Duration;

fn log(msg: &str) {
    let _ = writeln!(io::stdout(), "coli-init: {msg}");
    let _ = io::stdout().flush();
}

fn log_err(msg: &str) {
    let _ = writeln!(io::stderr(), "coli-init: {msg}");
    let _ = io::stderr().flush();
}

fn mount(source: &str, target: &str, fstype: &str, data: &str) {
    let c_source = CString::new(source).unwrap_or_default();
    let c_target = CString::new(target).unwrap_or_default();
    let c_fstype = CString::new(fstype).unwrap_or_default();
    let c_data = CString::new(data).unwrap_or_default();
    let rc = unsafe {
        libc::mount(
            c_source.as_ptr(),
            c_target.as_ptr(),
            c_fstype.as_ptr(),
            0,
            c_data.as_ptr() as *const libc::c_void,
        )
    };
    if rc == 0 {
        log(&format!("mounted {fstype} on {target}"));
    } else {
        // EBUSY/EINVAL si el kernel ya lo monto: avisar y seguir.
        log_err(&format!(
            "could not mount {fstype} on {target}: {}",
            io::Error::last_os_error()
        ));
    }
}

fn main() {
    log("start");
    // Hostname por defecto: /etc/hostname si existe; si no, "coli".
    let hostname = std::fs::read_to_string("/etc/hostname")
        .ok()
        .and_then(|s| s.lines().next().map(|s| s.trim().to_string()))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "coli".to_string());
    if let Ok(c_name) = CString::new(hostname.clone()) {
        let rc = unsafe { libc::sethostname(c_name.as_ptr(), hostname.len()) };
        if rc == 0 {
            log(&format!("hostname: {hostname}"));
        } else {
            log_err(&format!(
                "sethostname({hostname}) fallo: {}",
                io::Error::last_os_error()
            ));
        }
    }
    unsafe {
        libc::umask(0o022);
    }
    std::env::set_var("PATH", "/bin:/usr/bin:/sbin:/usr/sbin");
    std::env::set_var("HOME", "/root");

    for dir in ["/proc", "/sys", "/dev", "/run"] {
        if let Err(e) = std::fs::create_dir_all(dir) {
            log_err(&format!("mkdir {dir}: {e}"));
        }
    }
    // Horust busca su UDS en /var/run/horust por defecto; /var/run -> /run si
    // el rootfs aun no trae ese directorio (si ya existe como directorio real,
    // se respeta y Horust usa esa ruta igualmente).
    match std::os::unix::fs::symlink("/run", "/var/run") {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
        Err(e) => log_err(&format!("symlink /var/run -> /run: {e}")),
    }

    mount("proc", "/proc", "proc", "");
    mount("sysfs", "/sys", "sysfs", "");
    mount("devtmpfs", "/dev", "devtmpfs", "");
    mount("tmpfs", "/run", "tmpfs", "mode=755");

    for dir in ["/run/horust", "/var/run/horust"] {
        if let Err(e) = std::fs::create_dir_all(dir) {
            log_err(&format!("mkdir {dir}: {e}"));
        }
    }

    loop {
        if Path::new("/bin/horust").exists() {
            log("exec /bin/horust (Horust pasa a PID 1)");
            let err = Command::new("/bin/horust").exec();
            log_err(&format!("exec /bin/horust regreso: {err}"));
            // Si exec volvio, Horust no pudo siquiera cargar: no insistir en bucle cerrado.
            thread::sleep(Duration::from_secs(1));
        }

        log("abriendo shell de rescate /bin/sh");
        match Command::new("/bin/sh").arg("-i").status() {
            Ok(status) => log_err(&format!("shell de rescate termino: {status}")),
            Err(e) => log_err(&format!("no se pudo lanzar /bin/sh: {e}")),
        }
        thread::sleep(Duration::from_secs(1));
    }
}
