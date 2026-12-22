//! coli-info: basic info about ColiOS.
//! Reads /etc/os-release and /proc/sys/kernel/*, /proc/meminfo, /proc/uptime.
//! Where /proc is incomplete (hk does not yet expose sys/kernel/*,
//! cpuinfo nor uptime), uses uname(2) as fallback for host/kernel,
//! sysinfo(2) for uptime and CPUID for the CPU brand.

use std::collections::HashMap;
use std::env;
use std::fs;

fn read_trim(path: &str) -> Option<String> {
    let s = fs::read_to_string(path).ok()?;
    let s = s.trim().to_string();
    if s.is_empty() { None } else { Some(s) }
}

/// uname(2) data: fallback when /proc/sys/kernel/* are missing.
struct UnameInfo {
    sysname: String,
    nodename: String,
    release: String,
    version: String,
    machine: String,
}

fn c_string_field<const N: usize>(field: &[libc::c_char; N]) -> String {
    // SAFETY: the utsname field is a C array terminated by NUL
    // (or fully initialized); the pointer points to that valid memory.
    unsafe { std::ffi::CStr::from_ptr(field.as_ptr()) }
        .to_string_lossy()
        .trim()
        .to_string()
}

fn uname_info() -> Option<UnameInfo> {
    let mut uts: libc::utsname = unsafe { std::mem::zeroed() };
    // SAFETY: uts is valid memory for the kernel to write the struct.
    if unsafe { libc::uname(&mut uts) } != 0 {
        return None;
    }
    Some(UnameInfo {
        sysname: c_string_field(&uts.sysname),
        nodename: c_string_field(&uts.nodename),
        release: c_string_field(&uts.release),
        version: c_string_field(&uts.version),
        machine: c_string_field(&uts.machine),
    })
}

fn sysinfo_uptime_secs() -> Option<u64> {
    let mut info: libc::sysinfo = unsafe { std::mem::zeroed() };
    // SAFETY: info is valid memory; sysinfo(2) fills it on success.
    let rc = unsafe { libc::syscall(libc::SYS_sysinfo, &mut info as *mut libc::sysinfo) };
    if rc != 0 || info.uptime < 0 {
        return None;
    }
    Some(info.uptime as u64)
}

/// CPU commercial brand via CPUID (leafs 0x80000002..=4), when
/// /proc/cpuinfo does not exist.
#[cfg(target_arch = "x86_64")]
fn cpuid_brand() -> Option<String> {
    use std::arch::x86_64::__cpuid_count;
    // SAFETY: CPUID only reads registers; the brand leafs are defined
    // by the architecture in x86_64.
    unsafe {
        if __cpuid_count(0x8000_0000, 0).eax < 0x8000_0004 {
            return None;
        }
        let mut bytes = [0u8; 48];
        for (i, leaf) in [0x8000_0002u32, 0x8000_0003, 0x8000_0004]
            .iter()
            .enumerate()
        {
            let r = __cpuid_count(*leaf, 0);
            for (j, v) in [r.eax, r.ebx, r.ecx, r.edx].iter().enumerate() {
                let off = i * 16 + j * 4;
                bytes[off..off + 4].copy_from_slice(&v.to_le_bytes());
            }
        }
        let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
        let s = String::from_utf8_lossy(&bytes[..end]).trim().to_string();
        if s.is_empty() {
            None
        } else {
            Some(s)
        }
    }
}

#[cfg(not(target_arch = "x86_64"))]
fn cpuid_brand() -> Option<String> {
    None
}

fn parse_os_release() -> HashMap<String, String> {
    let mut map = HashMap::new();
    if let Ok(text) = fs::read_to_string("/etc/os-release") {
        for line in text.lines() {
            if let Some((k, v)) = line.split_once('=') {
                map.insert(
                    k.trim().to_string(),
                    v.trim().trim_matches('"').to_string(),
                );
            }
        }
    }
    map
}

fn first_value_after(path: &str, prefix: &str) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix(prefix) {
            let value = rest.trim().trim_start_matches(':').trim().to_string();
            if !value.is_empty() {
                return Some(value);
            }
        }
    }
    None
}

fn kib_to_mib(kib: u64) -> String {
    format!("{} MiB", kib / 1024)
}

fn uptime_secs() -> u64 {
    if let Some(secs) = read_trim("/proc/uptime")
        .and_then(|raw| raw.split_whitespace().next()?.parse::<f64>().ok())
        .filter(|s| *s > 0.0)
    {
        return secs as u64;
    }
    sysinfo_uptime_secs().unwrap_or(0)
}

fn format_uptime() -> String {
    let total = uptime_secs();
    let d = total / 86400;
    let h = (total % 86400) / 3600;
    let m = (total % 3600) / 60;
    let s = total % 60;
    if d > 0 {
        format!("{d}d {h}h {m}m")
    } else if h > 0 {
        format!("{h}h {m}m {s}s")
    } else {
        format!("{m}m {s}s")
    }
}

/// ColiOS mark: the colibri in flight (15 rows, plain ASCII).
const LOGO: &str = r":::...                              .
 .::::::..                         ::.
  .:::::-:::-:                    :::.
    :::::::--::--.               .::::.
    .:::--:::::-----:           .::::::
     .::::::---:::=--=+:        .:::::--
       .::::::::--::====+=.    .::::-:-+
       ..::::::::::--=====+=:  .:::::-=+.
         .:::::::------=====++-.::::-==+:
           ..:::::::::-========++-:-====-
            .::::::::::--========++=====
              ':::::::---========+++==='
                ':::::::-==========-'
                  '-::::::-=====--'
                     '--------''";

/// RGB of each logo character (palette of the reference drawing):
/// teal outline, cyan wing lines, greens for the bright edge.
fn logo_rgb(ch: char) -> Option<(u8, u8, u8)> {
    match ch {
        '.' | '\'' => Some((0x2a, 0x7f, 0x8f)),
        ':' => Some((0x34, 0xb7, 0xc9)),
        '-' => Some((0x5f, 0xe0, 0xe8)),
        '=' => Some((0x4f, 0xd0, 0x7a)),
        '+' => Some((0xa6, 0xf0, 0x7a)),
        _ => None,
    }
}

/// Color one logo line with 24-bit ANSI colors, switching only when the
/// character's color changes; anything else stays plain.
fn paint_logo(line: &str, color: bool) -> String {
    if !color {
        return line.to_string();
    }
    let mut out = String::new();
    let mut current: Option<(u8, u8, u8)> = None;
    for ch in line.chars() {
        let rgb = logo_rgb(ch);
        if rgb != current {
            if current.is_some() {
                out.push_str("\u{1b}[0m");
            }
            if let Some((r, g, b)) = rgb {
                out.push_str(&format!("\u{1b}[38;2;{r};{g};{b}m"));
            }
            current = rgb;
        }
        out.push(ch);
    }
    if current.is_some() {
        out.push_str("\u{1b}[0m");
    }
    out
}

fn main() {
    let os = parse_os_release();
    let pretty = os
        .get("PRETTY_NAME")
        .or_else(|| os.get("NAME"))
        .cloned()
        .unwrap_or_else(|| "ColiOS".to_string());
    let version = os.get("VERSION_ID").cloned().unwrap_or_default();

    let uts = uname_info();
    let host = uts
        .as_ref()
        .map(|u| u.nodename.clone())
        .filter(|s| !s.is_empty())
        .or_else(|| read_trim("/proc/sys/kernel/hostname"))
        .or_else(|| read_trim("/etc/hostname"))
        .or_else(|| env::var("HOSTNAME").ok())
        .unwrap_or_else(|| "unknown".to_string());
    let kernel = match &uts {
        Some(u) => [u.sysname.as_str(), u.release.as_str(), u.version.as_str()]
            .iter()
            .filter(|s| !s.is_empty())
            .copied()
            .collect::<Vec<_>>()
            .join(" "),
        None => String::new(),
    };
    let kernel = if kernel.is_empty() {
        let osrelease = read_trim("/proc/sys/kernel/osrelease").unwrap_or_default();
        let kernel_version = read_trim("/proc/sys/kernel/version").unwrap_or_default();
        let ostype = read_trim("/proc/sys/kernel/ostype").unwrap_or_default();
        [ostype, osrelease, kernel_version]
            .iter()
            .filter(|s| !s.is_empty())
            .cloned()
            .collect::<Vec<_>>()
            .join(" ")
    } else {
        kernel
    };
    let cpu_base = first_value_after("/proc/cpuinfo", "model name")
        .or_else(|| first_value_after("/proc/cpuinfo", "Model"))
        .or_else(cpuid_brand)
        .unwrap_or_else(|| {
            uts.as_ref()
                .map(|u| u.machine.clone())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "unknown".to_string())
        });
    let cpu_cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1);
    let cpu = if cpu_cores > 1 {
        format!("{cpu_base} ×{cpu_cores}")
    } else {
        cpu_base
    };
    let mem_total = first_value_after("/proc/meminfo", "MemTotal:")
        .and_then(|s| s.split_whitespace().next()?.parse::<u64>().ok());
    let mem_avail = first_value_after("/proc/meminfo", "MemAvailable:")
        .and_then(|s| s.split_whitespace().next()?.parse::<u64>().ok());
    let shell = env::var("SHELL")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "login shell".to_string());
    let machine = uts
        .as_ref()
        .map(|u| u.machine.clone())
        .filter(|s| !s.is_empty());

    // Terminal colors: disabled via NO_COLOR or TERM=dumb.
    let color = env::var_os("NO_COLOR").is_none()
        && env::var("TERM").map(|t| t != "dumb").unwrap_or(true);
    let paint = |rgb: (u8, u8, u8), text: &str| -> String {
        if color {
            format!(
                "\u{1b}[38;2;{};{};{}m{text}\u{1b}[0m",
                rgb.0, rgb.1, rgb.2
            )
        } else {
            text.to_string()
        }
    };
    let row = |name: &str, value: &str| -> String {
        format!(
            "{}{value}",
            paint((0x5f, 0xe0, 0xe8), &format!("{:<8}", format!("{name}:")))
        )
    };

    let user = env::var("USER")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "coli".to_string());
    let shell_name = {
        let base = std::path::Path::new(&shell)
            .file_name()
            .map(|f| f.to_string_lossy().into_owned())
            .unwrap_or_else(|| shell.clone());
        let mut chars = base.chars();
        match chars.next() {
            Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
            None => base,
        }
    };

    let mut info: Vec<String> = vec![String::new(), String::new()];
    let mut os_text = pretty.clone();
    if !version.is_empty() && !pretty.contains(&version) {
        os_text.push(' ');
        os_text.push_str(&version);
    }
    if let Some(m) = &machine {
        os_text.push(' ');
        os_text.push_str(m);
    }
    info.push(paint((0xa6, 0xf0, 0x7a), &format!("{user}@{host}")));
    info.push("-".repeat(user.len() + 1 + host.len()));
    info.push(row("OS", &os_text));
    info.push(row(
        "Kernel",
        if kernel.is_empty() {
            "unknown"
        } else {
            kernel.as_str()
        },
    ));
    info.push(row("Uptime", &format_uptime()));
    info.push(row("Init", "Horust"));
    info.push(row("Shell", &shell_name));
    info.push(row("Utils", "uutils"));
    match (mem_total, mem_avail) {
        (Some(t), Some(a)) => info.push(row(
            "RAM",
            &format!("{} / {} MiB", (t - a.min(t)) / 1024, t / 1024),
        )),
        (Some(t), None) => info.push(row("RAM", &kib_to_mib(t))),
        _ => info.push(row("RAM", "unknown")),
    }
    info.push(row("CPU", &cpu));

    // Logo on the left, info on the right, like a fetch tool.
    let art: Vec<&str> = LOGO.lines().collect();
    for i in 0..art.len().max(info.len()) {
        let left = art.get(i).copied().unwrap_or("");
        let padded = format!("{left:<43}");
        let left = paint_logo(&padded, color);
        match info.get(i) {
            Some(right) => println!("{left}{right}"),
            None => println!("{left}"),
        }
    }
}
