//! coli-init - provisional PID 1 for ColiOS (track R, kernel hk).
//!
//! Responsibilities:
//! 1. Announce the startup on console: "coli-init: start".
//! 2. Mount proc/sysfs/devtmpfs/tmpfs(run); warn if something fails, without dying.
//! 3. If /bin/horust exists, exec: Horust becomes PID 1 (same process).
//! 4. If Horust does not exist/does not execute, open a rescue shell (/bin/sh).
//! 5. Never exit without a shell: a PID 1 that terminates triggers a kernel panic.
//!
//! hk selects this binary with `rdinit=/bin/coli-init`; if exec fails,
//! hk falls back to /bin/init (boot_tester) automatically (hk main.rs run_init).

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

fn mount(source: &str, target: &str, fstype: &str, data: &str) -> bool {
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
        true
    } else {
        // EBUSY/EINVAL if the kernel already has it mounted: warn and continue.
        log_err(&format!(
            "could not mount {fstype} on {target}: {}",
            io::Error::last_os_error()
        ));
        false
    }
}

/// Move an already-mounted filesystem to a new path (`mount --move`).
/// It is the standard initramfs handoff: the installed root inherits
/// /dev, /proc and /sys before Horust starts from the disk.
fn move_mount(source: &str, target: &str) -> bool {
    let c_source = CString::new(source).unwrap_or_default();
    let c_target = CString::new(target).unwrap_or_default();
    let rc = unsafe {
        libc::mount(
            c_source.as_ptr(),
            c_target.as_ptr(),
            std::ptr::null(),
            libc::MS_MOVE,
            std::ptr::null(),
        )
    };
    if rc == 0 {
        log(&format!("moved {source} -> {target}"));
        true
    } else {
        log_err(&format!(
            "could not move {source} -> {target}: {}",
            io::Error::last_os_error()
        ));
        false
    }
}

/// Recursively copy `src` into `dst` (files and directories), preserving
/// permissions with fs::copy.
fn copy_tree(src: &Path, dst: &Path) -> io::Result<()> {
    let meta = std::fs::metadata(src)?;
    if meta.is_dir() {
        std::fs::create_dir_all(dst)?;
        for entry in std::fs::read_dir(src)? {
            let entry = entry?;
            copy_tree(&entry.path(), &dst.join(entry.file_name()))?;
        }
        Ok(())
    } else {
        if let Some(parent) = dst.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::copy(src, dst)?;
        Ok(())
    }
}

/// Give the installed root access to the kernel modules: /lib/modules
/// only exists in the initramfs. Same handoff as hk's debian/boot.sh
/// (tmpfs + copy), so modprobe still works after switch_root
/// (network drivers, firmware, ...).
fn handoff_modules() {
    let Ok(entries) = std::fs::read_dir("/lib/modules") else {
        log_err("no /lib/modules to hand off");
        return;
    };
    let releases: Vec<_> = entries.flatten().map(|e| e.file_name()).collect();
    if releases.is_empty() {
        return;
    }
    if std::fs::create_dir_all("/newroot/lib/modules").is_err() {
        log_err("could not create /newroot/lib/modules");
        return;
    }
    if !mount("tmpfs", "/newroot/lib/modules", "tmpfs", "mode=0755") {
        return;
    }
    for rel in releases {
        let src = Path::new("/lib/modules").join(&rel);
        let dst = Path::new("/newroot/lib/modules").join(&rel);
        match copy_tree(&src, &dst) {
            Ok(()) => log(&format!(
                "modules handed off: /lib/modules/{}",
                rel.to_string_lossy()
            )),
            Err(e) => log_err(&format!(
                "could not copy modules {}: {e}",
                rel.to_string_lossy()
            )),
        }
    }
}

/// Load the modules needed to find/mount the installed root and accept
/// PS/2 keyboard input (the .ko files from hk are already in the initramfs).
/// Network and USB are loaded later, already with the root mounted: enumerating
/// them here interrupts the boot for several minutes under TCG
/// (xHCI/USB probing is slow).
fn load_modules() {
    for module in ["ahci", "nvme", "ext4", "virtio_blk", "atkbd"] {
        match Command::new("/sbin/modprobe").arg("-q").arg(module).status() {
            Ok(st) if st.success() => log(&format!("module {module}: ok")),
            Ok(st) => log_err(&format!("module {module}: rc {st} (continues)")),
            Err(e) => log_err(&format!("module {module}: could not execute modprobe: {e}")),
        }
    }
}

/// Search for the installed root partition by its label (COLIROOT),
/// without fixed paths: serves SATA (/dev/sda2) and NVMe
/// (/dev/nvme0n1p2). Does not depend on busybox's `blkid` (its -L
/// does not traverse USB disks well): reads the ext4 superblock label
/// directly. Waits a few seconds for the disk to appear (async drivers).
fn find_root_device() -> Option<String> {
    use std::collections::BTreeMap;
    use std::io::{Read, Seek, SeekFrom};
    for attempt in 0..50 {
        let debug = attempt == 0;
        let Ok(blocks) = std::fs::read_dir("/sys/block") else {
            thread::sleep(Duration::from_millis(200));
            continue;
        };
        // Candidates: partitions at a single level (/sys/block/sda2)
        // and nested under the disk (/sys/block/sda/sda2), as exposed
        // by hk's sysfs. Name -> sysfs path.
        let mut candidates: BTreeMap<String, String> = BTreeMap::new();
        for entry in blocks.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if entry.path().join("partition").exists() {
                candidates.insert(name.clone(), entry.path().to_string_lossy().into_owned());
            }
            if let Ok(parts) = std::fs::read_dir(entry.path()) {
                for part in parts.flatten() {
                    if part.path().join("partition").exists() {
                        candidates.insert(
                            part.file_name().to_string_lossy().into_owned(),
                            part.path().to_string_lossy().into_owned(),
                        );
                    }
                }
            }
        }
        if debug {
            log(&format!(
                "scan candidates: {}",
                candidates.keys().cloned().collect::<Vec<_>>().join(",")
            ));
        }
        for (name, syspath) in &candidates {
            let dev = format!("/dev/{name}");
            // If devtmpfs did not create the node, create it from
            // major:minor in sysfs (what udev would do), before opening.
            if !Path::new(&dev).exists() {
                if let Ok(mm) = std::fs::read_to_string(format!("{syspath}/dev")) {
                    let mut it = mm.trim().split(':');
                    if let (Some(maj), Some(min)) = (it.next(), it.next()) {
                        if let (Ok(maj), Ok(min)) = (maj.parse::<u32>(), min.parse::<u32>()) {
                            // SAFETY: mknod with mode S_IFBLK and a valid
                            // device read from sysfs; if it already exists, it is ignored.
                            let rc = unsafe {
                                libc::mknod(
                                    CString::new(dev.clone())
                                        .unwrap_or_default()
                                        .as_ptr(),
                                    libc::S_IFBLK | 0o600,
                                    libc::makedev(maj, min),
                                )
                            };
                            if debug {
                                log(&format!("scan mknod {dev} {maj}:{min} rc={rc}"));
                            }
                        }
                    }
                }
            }
            let Ok(mut f) = std::fs::File::open(&dev) else {
                if debug {
                    log(&format!("scan {dev}: cannot open"));
                }
                continue;
            };
            // ext4 superblock: magic at offset 1024+56, label at 1024+120.
            let mut magic = [0u8; 2];
            let mut label = [0u8; 16];
            if f.seek(SeekFrom::Start(1024 + 56)).is_err()
                || f.read_exact(&mut magic).is_err()
                || magic != [0x53, 0xEF]
            {
                if debug {
                    log(&format!("scan {dev}: no ext magic ({:02x}{:02x})", magic[0], magic[1]));
                }
                continue;
            }
            if f.seek(SeekFrom::Start(1024 + 120)).is_err()
                || f.read_exact(&mut label).is_err()
            {
                continue;
            }
            let label = String::from_utf8_lossy(&label);
            let label = label.trim_end_matches('\0').trim();
            log(&format!("scan {dev} label={label}"));
            if label == "COLIROOT" {
                return Some(dev.clone());
            }
        }
        thread::sleep(Duration::from_millis(200));
    }
    None
}

fn cmdline_has_quiet() -> bool {
    std::fs::read_to_string("/proc/cmdline")
        .map(|s| s.split_whitespace().any(|tok| tok == "quiet"))
        .unwrap_or(false)
}

/// If there is a readable installed root, switch to it with
/// switch_root and Horust becomes PID 1 from the disk. If not (live
/// ISO), returns false and the flow continues from the initramfs as before.
fn switch_to_installed_root() -> bool {
    let Some(dev) = find_root_device() else {
        log("root COLIROOT not found (live mode, continues in RAM)");
        return false;
    };
    if std::fs::create_dir_all("/newroot").is_err() {
        log_err("could not create /newroot");
        return false;
    }
    // Installed root on rw: real persistence (files that survive).
    if !mount(&dev, "/newroot", "ext4", "") {
        log_err(&format!("{dev} not mounted as ext4; continues in RAM"));
        return false;
    }
    // In the installed root, Horust lives in /bin/horust (same stage).
    if !Path::new("/newroot/bin/horust").exists() {
        log_err("the installed root does not have /bin/horust; continues in RAM");
        return false;
    }
    log(&format!("switch_root -> {dev} (Horust from disk)"));
    // The installed root must be able to modprobe (network, firmware...).
    handoff_modules();
    // /run must be tmpfs on the installed root too, like in live mode:
    // Horust creates /var/run/horust at startup and a bare ext4 I/O
    // error there is fatal to PID 1 (observed EIO under QEMU). The
    // installed root ships /var/run as a real directory; replace it
    // with the FHS symlink to /run so that folder lands on the tmpfs
    // moved below (which already contains horust/).
    let var_run = Path::new("/newroot/var/run");
    match std::fs::symlink_metadata(var_run) {
        Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() => {
            if std::fs::remove_dir_all(var_run).is_ok()
                && std::os::unix::fs::symlink("/run", var_run).is_ok()
            {
                log("linked /var/run -> /run on new root");
            } else {
                log_err("could not link /var/run -> /run on new root (continues)");
            }
        }
        Ok(_) => {}
        Err(e) => {
            log_err(&format!(
                "stat /newroot/var/run failed: {e} (continues; Horust uses /run/horust)"
            ));
        }
    }
    // Hand the virtual filesystems over to the new root: busybox
    // switch_root does not move them, and without /dev the getty cannot
    // open /dev/ttyS0, /dev/tty1 or /dev/console.
    for (src, dst) in [
        ("/dev", "/newroot/dev"),
        ("/proc", "/newroot/proc"),
        ("/sys", "/newroot/sys"),
        ("/run", "/newroot/run"),
    ] {
        move_mount(src, dst);
    }
    // If MS_MOVE did not carry /dev/pts along, move it explicitly.
    if Path::new("/dev/pts/ptmx").exists() {
        move_mount("/dev/pts", "/newroot/dev/pts");
    }
    let mut cmd = Command::new("/sbin/switch_root");
    cmd.arg("/newroot").arg("/bin/horust");
    if !cmdline_has_quiet() {
        cmd.arg("-v");
    }
    // Bypass /var/run on ext4 entirely (see the /run note above):
    // the UDS folder lives on the moved tmpfs.
    let err = cmd
        .arg("--uds-folder-path")
        .arg("/run/horust")
        .exec();
    // exec only returns if switch_root could not even start: recover the
    // mounts so the RAM fallback keeps a working /dev.
    for (src, dst) in [
        ("/newroot/sys", "/sys"),
        ("/newroot/proc", "/proc"),
        ("/newroot/dev", "/dev"),
        ("/newroot/run", "/run"),
    ] {
        move_mount(src, dst);
    }
    log_err(&format!("switch_root returned: {err}"));
    false
}

fn main() {
    log("start");
    // Default hostname: /etc/hostname if it exists; otherwise "coli".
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
                "sethostname({hostname}) failed: {}",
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
    // Horust looks for its UDS in /var/run/horust by default; /var/run
    // -> /run if the rootfs does not yet have that directory (if it
    // already exists as a real directory, it is respected and Horust
    // uses that path likewise).
    match std::os::unix::fs::symlink("/run", "/var/run") {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
        Err(e) => log_err(&format!("symlink /var/run -> /run: {e}")),
    }

    mount("proc", "/proc", "proc", "");
    mount("sysfs", "/sys", "sysfs", "");
    mount("devtmpfs", "/dev", "devtmpfs", "");
    if let Err(e) = std::fs::create_dir_all("/dev/pts") {
        log_err(&format!("mkdir /dev/pts: {e}"));
    }
    mount("devpts", "/dev/pts", "devpts", "gid=5,mode=620,ptmxmode=666");
    mount("tmpfs", "/run", "tmpfs", "mode=755");

    for dir in ["/run/horust", "/run/log", "/var/run/horust"] {
        if let Err(e) = std::fs::create_dir_all(dir) {
            log_err(&format!("mkdir {dir}: {e}"));
        }
    }

    // Installed root (disk) if it exists; otherwise live mode in RAM.
    load_modules();
    let _ = switch_to_installed_root();

    loop {
        if Path::new("/bin/horust").exists() {
            log("exec /bin/horust (Horust becomes PID 1)");
            let mut cmd = Command::new("/bin/horust");
            if !cmdline_has_quiet() {
                cmd.arg("-v");
            }
            let err = cmd.exec();
            log_err(&format!("exec /bin/horust returned: {err}"));
            // If exec returned, Horust could not even load: do not insist on a closed loop.
            thread::sleep(Duration::from_secs(1));
        }

        log("opening rescue shell /bin/sh");
        match Command::new("/bin/sh").arg("-i").status() {
            Ok(status) => log_err(&format!("rescue shell terminated: {status}")),
            Err(e) => log_err(&format!("could not launch /bin/sh: {e}")),
        }
        thread::sleep(Duration::from_secs(1));
    }
}
