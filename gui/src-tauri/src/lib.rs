//! Zeos Installer — Tauri backend.
//!
//! Each Tauri command shells out to `zeos-installer.sh` in the parent
//! directory. The bash script is the engine; this is just a typed UI
//! shell over it. Means the same logic runs whether you use the GUI
//! or the CLI.

use serde::Serialize;
use std::path::PathBuf;
use std::process::Command;

// ── shared types ────────────────────────────────────────────────────

#[derive(Serialize)]
pub struct CheckItem {
    level: String,   // "ok" | "warn" | "bad"
    text: String,
    detail: Option<String>,
}

#[derive(Serialize)]
pub struct CheckResult {
    items: Vec<CheckItem>,
}

#[derive(Serialize)]
pub struct UsbDevice {
    path: String,
    size: String,
    model: Option<String>,
}

#[derive(Serialize)]
pub struct EfiPartition {
    path: String,
    size: String,
    mountpoint: Option<String>,
}

// ── locate the bash engine ──────────────────────────────────────────

fn engine_path() -> PathBuf {
    // 1) sibling to the binary (release install)
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let p = dir.join("zeos-installer.sh");
            if p.exists() {
                return p;
            }
        }
    }
    // 2) repo dev path
    let dev = PathBuf::from("/home/z13/zeos-installer/zeos-installer.sh");
    if dev.exists() {
        return dev;
    }
    // 3) PATH lookup
    PathBuf::from("zeos-installer.sh")
}

fn run_engine(args: &[&str]) -> Result<String, String> {
    let mut cmd = Command::new("bash");
    cmd.arg(engine_path()).args(args);
    let out = cmd.output().map_err(|e| format!("spawn failed: {}", e))?;
    let stdout = String::from_utf8_lossy(&out.stdout).to_string();
    let stderr = String::from_utf8_lossy(&out.stderr).to_string();
    if !out.status.success() {
        return Err(format!(
            "exit {}: {}",
            out.status.code().unwrap_or(-1),
            if stderr.is_empty() { stdout } else { stderr },
        ));
    }
    Ok(stdout + &stderr)
}

// ── commands ────────────────────────────────────────────────────────

#[tauri::command]
fn check_compat() -> Result<CheckResult, String> {
    let mut items = Vec::new();

    // UEFI
    if std::path::Path::new("/sys/firmware/efi").exists() {
        items.push(CheckItem {
            level: "ok".into(),
            text: "Booted via UEFI".into(),
            detail: Some("Required for Zeos.".into()),
        });
    } else {
        items.push(CheckItem {
            level: "bad".into(),
            text: "Not UEFI".into(),
            detail: Some(
                "Zeos requires UEFI. Check your BIOS settings to enable it."
                    .into(),
            ),
        });
    }

    // Architecture
    let arch = std::env::consts::ARCH;
    if arch == "x86_64" {
        items.push(CheckItem {
            level: "ok".into(),
            text: format!("Architecture: {}", arch),
            detail: None,
        });
    } else {
        items.push(CheckItem {
            level: "bad".into(),
            text: format!("Architecture: {}", arch),
            detail: Some("Only x86_64 is supported in this release.".into()),
        });
    }

    // Memory
    if let Ok(meminfo) = std::fs::read_to_string("/proc/meminfo") {
        let mem_kb: u64 = meminfo
            .lines()
            .find(|l| l.starts_with("MemTotal:"))
            .and_then(|l| l.split_whitespace().nth(1))
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        let mem_gb = mem_kb / 1024 / 1024;
        if mem_gb >= 4 {
            items.push(CheckItem {
                level: "ok".into(),
                text: format!("Memory: {} GB", mem_gb),
                detail: None,
            });
        } else if mem_gb >= 2 {
            items.push(CheckItem {
                level: "warn".into(),
                text: format!("Memory: {} GB", mem_gb),
                detail: Some("Under 4 GB; will boot but slow.".into()),
            });
        } else {
            items.push(CheckItem {
                level: "bad".into(),
                text: format!("Memory: {} GB", mem_gb),
                detail: Some("Under 2 GB; not recommended.".into()),
            });
        }
    }

    // Disk free on /
    if let Ok(out) = Command::new("df").args(["-BG", "/"]).output() {
        let s = String::from_utf8_lossy(&out.stdout);
        if let Some(line) = s.lines().nth(1) {
            let cols: Vec<&str> = line.split_whitespace().collect();
            if cols.len() >= 4 {
                let avail = cols[3].trim_end_matches('G');
                let avail_gb: u64 = avail.parse().unwrap_or(0);
                if avail_gb >= 16 {
                    items.push(CheckItem {
                        level: "ok".into(),
                        text: format!("Disk free: {} GB", avail_gb),
                        detail: None,
                    });
                } else if avail_gb >= 8 {
                    items.push(CheckItem {
                        level: "warn".into(),
                        text: format!("Disk free: {} GB", avail_gb),
                        detail: Some("Tight; data tier will be small.".into()),
                    });
                } else {
                    items.push(CheckItem {
                        level: "bad".into(),
                        text: format!("Disk free: {} GB", avail_gb),
                        detail: Some(
                            "Not enough free space for dual-boot.".into(),
                        ),
                    });
                }
            }
        }
    }

    Ok(CheckResult { items })
}

#[tauri::command]
fn list_usb_devices() -> Result<Vec<UsbDevice>, String> {
    // lsblk -J -d -o NAME,SIZE,MODEL,TRAN,RM,TYPE
    let out = Command::new("lsblk")
        .args(["-J", "-d", "-o", "NAME,SIZE,MODEL,TRAN,RM,TYPE,HOTPLUG"])
        .output()
        .map_err(|e| format!("lsblk failed: {}", e))?;
    let s = String::from_utf8_lossy(&out.stdout);
    let v: serde_json::Value = serde_json::from_str(&s)
        .map_err(|e| format!("lsblk JSON parse failed: {}", e))?;
    let mut devices = Vec::new();
    if let Some(arr) = v.get("blockdevices").and_then(|x| x.as_array()) {
        for d in arr {
            // Filter to USB-shaped removable devices
            let tran = d.get("tran").and_then(|x| x.as_str()).unwrap_or("");
            let hotplug = d.get("hotplug").and_then(|x| x.as_str()).unwrap_or("");
            let rm = d.get("rm").and_then(|x| x.as_str()).unwrap_or("");
            let dtype = d.get("type").and_then(|x| x.as_str()).unwrap_or("");
            let is_usb_like = tran == "usb" || hotplug == "1" || rm == "1";
            if !is_usb_like || dtype != "disk" {
                continue;
            }
            let name = d.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
            let size = d.get("size").and_then(|x| x.as_str()).unwrap_or("").to_string();
            let model = d.get("model").and_then(|x| x.as_str()).map(|s| s.trim().to_string());
            devices.push(UsbDevice {
                path: format!("/dev/{}", name),
                size,
                model: model.filter(|m| !m.is_empty()),
            });
        }
    }
    Ok(devices)
}

#[tauri::command]
fn list_efi_partitions() -> Result<Vec<EfiPartition>, String> {
    // lsblk -J -o NAME,SIZE,FSTYPE,PARTTYPE,MOUNTPOINTS,PATH
    let out = Command::new("lsblk")
        .args([
            "-J", "-o",
            "PATH,SIZE,FSTYPE,PARTTYPENAME,PARTLABEL,MOUNTPOINTS",
        ])
        .output()
        .map_err(|e| format!("lsblk failed: {}", e))?;
    let s = String::from_utf8_lossy(&out.stdout);
    let v: serde_json::Value = serde_json::from_str(&s)
        .map_err(|e| format!("lsblk JSON parse failed: {}", e))?;
    let mut parts = Vec::new();

    fn walk(v: &serde_json::Value, parts: &mut Vec<EfiPartition>) {
        if let Some(arr) = v.get("blockdevices").and_then(|x| x.as_array()) {
            for d in arr {
                if let Some(children) = d.get("children").and_then(|x| x.as_array()) {
                    for c in children {
                        let fstype = c.get("fstype").and_then(|x| x.as_str()).unwrap_or("");
                        let parttype = c
                            .get("parttypename")
                            .and_then(|x| x.as_str())
                            .unwrap_or("");
                        let label = c.get("partlabel").and_then(|x| x.as_str()).unwrap_or("");
                        let is_esp = parttype.contains("EFI System")
                            || label.eq_ignore_ascii_case("EFI")
                            || (fstype == "vfat" && parttype.is_empty() && label.is_empty());
                        if !is_esp {
                            continue;
                        }
                        let path = c.get("path").and_then(|x| x.as_str()).unwrap_or("").to_string();
                        let size = c.get("size").and_then(|x| x.as_str()).unwrap_or("").to_string();
                        let mp = c
                            .get("mountpoints")
                            .and_then(|x| x.as_array())
                            .and_then(|a| a.first())
                            .and_then(|m| m.as_str())
                            .filter(|s| !s.is_empty())
                            .map(|s| s.to_string());
                        parts.push(EfiPartition { path, size, mountpoint: mp });
                    }
                }
            }
        }
    }
    walk(&v, &mut parts);
    Ok(parts)
}

#[tauri::command]
fn make_usb(
    bootz: String,
    programs: Option<String>,
    output: String,
    size: String,
) -> Result<String, String> {
    let mut args = vec![
        "make-usb",
        "--bootz", &bootz,
        "--output", &output,
        "--size", &size,
    ];
    if let Some(ref p) = programs {
        args.push("--programs");
        args.push(p);
    }
    run_engine(&args)
}

#[tauri::command]
fn flash_image(image: String, device: String) -> Result<String, String> {
    run_engine(&[
        "flash",
        "--image", &image,
        "--device", &device,
        "--force",
    ])
}

#[tauri::command]
fn install_dualboot(
    bootz: String,
    partition: Option<String>,
) -> Result<String, String> {
    let mut args = vec![
        "install",
        "--bootz", &bootz,
        "--yes",
    ];
    if let Some(ref p) = partition {
        args.push("--partition");
        args.push(p);
    }
    run_engine(&args)
}

#[tauri::command]
fn quit_app(app: tauri::AppHandle) {
    app.exit(0);
}

// ── entry ────────────────────────────────────────────────────────────

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .invoke_handler(tauri::generate_handler![
            check_compat,
            list_usb_devices,
            list_efi_partitions,
            make_usb,
            flash_image,
            install_dualboot,
            quit_app,
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
