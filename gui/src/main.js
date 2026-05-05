// Zeos Installer — frontend (vanilla JS, no build step).
// Calls Tauri commands defined in src-tauri/src/lib.rs.

import { invoke } from "@tauri-apps/api/core";
import { open as openDialog } from "@tauri-apps/plugin-dialog";

// ── screen routing ────────────────────────────────────────────────
const screens = document.querySelectorAll(".screen");
function show(id) {
  screens.forEach((s) => s.classList.toggle("active", s.id === id));
  // Trigger per-screen entry hooks
  if (id === "check") runCheck();
  if (id === "make-usb") refreshUsbDevices();
  if (id === "install") refreshPartitions();
}
document.querySelectorAll("[data-go]").forEach((b) => {
  b.addEventListener("click", () => show(b.dataset.go));
});

// ── compatibility check ───────────────────────────────────────────
async function runCheck() {
  const ul = document.getElementById("check-results");
  const cont = document.getElementById("check-continue");
  ul.innerHTML = '<li class="ok"><span class="icon"></span><div class="text">Running checks…</div></li>';
  cont.disabled = true;

  try {
    const res = await invoke("check_compat");
    ul.innerHTML = "";
    let anyHardFail = false;
    for (const r of res.items) {
      const li = document.createElement("li");
      li.className = r.level; // ok | warn | bad
      li.innerHTML = `<span class="icon"></span>
                      <div class="text">${r.text}
                      ${r.detail ? `<div class="detail">${r.detail}</div>` : ""}</div>`;
      ul.appendChild(li);
      if (r.level === "bad") anyHardFail = true;
    }
    cont.disabled = anyHardFail;
    if (anyHardFail) {
      const li = document.createElement("li");
      li.className = "bad";
      li.innerHTML = `<span class="icon"></span><div class="text">Some checks failed; can't continue.</div>`;
      ul.appendChild(li);
    }
  } catch (e) {
    ul.innerHTML = `<li class="bad"><span class="icon"></span><div class="text">Check failed: ${e}</div></li>`;
  }
}

// ── make-usb screen ───────────────────────────────────────────────
const usbBootz = document.getElementById("usb-bootz");
const usbPrograms = document.getElementById("usb-programs");
const usbDevice = document.getElementById("usb-device");
const usbGo = document.getElementById("usb-go");

document.getElementById("usb-bootz-pick").addEventListener("click", async () => {
  const path = await openDialog({
    title: "Pick BOOTZ.EFI",
    filters: [{ name: "EFI binary", extensions: ["efi", "EFI"] }, { name: "All", extensions: ["*"] }],
  });
  if (path) usbBootz.value = path;
  validateUsbForm();
});

document.getElementById("usb-programs-pick").addEventListener("click", async () => {
  const path = await openDialog({ title: "Pick programs/ folder", directory: true });
  if (path) usbPrograms.value = path;
});

document.getElementById("usb-device-refresh").addEventListener("click", refreshUsbDevices);

async function refreshUsbDevices() {
  usbDevice.innerHTML = '<option value="">scanning…</option>';
  try {
    const devices = await invoke("list_usb_devices");
    usbDevice.innerHTML = '<option value="">— choose a USB stick —</option>';
    for (const d of devices) {
      const opt = document.createElement("option");
      opt.value = d.path;
      opt.textContent = `${d.path}  ${d.size}  ${d.model || "(unknown model)"}`;
      usbDevice.appendChild(opt);
    }
    if (devices.length === 0) {
      usbDevice.innerHTML = '<option value="">no USB sticks detected — plug one in and refresh</option>';
    }
  } catch (e) {
    usbDevice.innerHTML = `<option value="">error: ${e}</option>`;
  }
  validateUsbForm();
}

[usbBootz, usbDevice].forEach((el) =>
  el.addEventListener("input", validateUsbForm),
);
usbDevice.addEventListener("change", validateUsbForm);

function validateUsbForm() {
  usbGo.disabled = !(usbBootz.value && usbDevice.value);
}

usbGo.addEventListener("click", async () => {
  const prog = document.getElementById("usb-progress");
  const log = document.getElementById("usb-log");
  const fill = prog.querySelector(".bar-fill");
  prog.classList.remove("hidden");
  log.textContent = "";
  fill.style.width = "0%";
  usbGo.disabled = true;

  try {
    appendLog(log, "Building USB image…\n");
    fill.style.width = "20%";
    const tmpImg = "/tmp/zeos-build.img";
    const buildOut = await invoke("make_usb", {
      bootz: usbBootz.value,
      programs: usbPrograms.value || null,
      output: tmpImg,
      size: "1G",
    });
    appendLog(log, buildOut + "\n");
    fill.style.width = "60%";

    appendLog(log, `Flashing to ${usbDevice.value}…\n`);
    const flashOut = await invoke("flash_image", {
      image: tmpImg,
      device: usbDevice.value,
    });
    appendLog(log, flashOut + "\n");
    fill.style.width = "100%";

    setDoneSuccess(
      "USB ready",
      `Eject the stick, plug it into the target machine, and pick it from the firmware boot menu (often F12 / F9 / Esc at boot).`,
    );
    show("done");
  } catch (e) {
    appendLog(log, `\nERROR: ${e}\n`);
    usbGo.disabled = false;
  }
});

// ── install screen ────────────────────────────────────────────────
const installBootz = document.getElementById("install-bootz");
const installPart = document.getElementById("install-partition");
const installGo = document.getElementById("install-go");

document.getElementById("install-bootz-pick").addEventListener("click", async () => {
  const path = await openDialog({
    title: "Pick BOOTZ.EFI",
    filters: [{ name: "EFI binary", extensions: ["efi", "EFI"] }, { name: "All", extensions: ["*"] }],
  });
  if (path) installBootz.value = path;
  validateInstallForm();
});

document.getElementById("install-partition-refresh").addEventListener("click", refreshPartitions);

async function refreshPartitions() {
  installPart.innerHTML = '<option value="">scanning…</option>';
  try {
    const parts = await invoke("list_efi_partitions");
    installPart.innerHTML = '<option value="">auto-detect</option>';
    for (const p of parts) {
      const opt = document.createElement("option");
      opt.value = p.path;
      opt.textContent = `${p.path}  ${p.size}  ${p.mountpoint || "(unmounted)"}`;
      installPart.appendChild(opt);
    }
  } catch (e) {
    installPart.innerHTML = `<option value="">error: ${e}</option>`;
  }
  validateInstallForm();
}

[installBootz, installPart].forEach((el) =>
  el.addEventListener("change", validateInstallForm),
);
installBootz.addEventListener("input", validateInstallForm);

function validateInstallForm() {
  installGo.disabled = !installBootz.value;
}

installGo.addEventListener("click", async () => {
  const prog = document.getElementById("install-progress");
  const log = document.getElementById("install-log");
  const fill = prog.querySelector(".bar-fill");
  prog.classList.remove("hidden");
  log.textContent = "";
  fill.style.width = "20%";
  installGo.disabled = true;

  try {
    appendLog(log, "Installing Zeos for dual-boot…\n");
    const out = await invoke("install_dualboot", {
      bootz: installBootz.value,
      partition: installPart.value || null,
    });
    appendLog(log, out + "\n");
    fill.style.width = "100%";

    setDoneSuccess(
      "Installed",
      "Reboot and pick 'Zeos' from your firmware boot menu. Your existing OS is unchanged.",
    );
    show("done");
  } catch (e) {
    appendLog(log, `\nERROR: ${e}\n`);
    installGo.disabled = false;
  }
});

// ── done screen ───────────────────────────────────────────────────
function setDoneSuccess(title, message) {
  document.getElementById("done-title").textContent = title;
  document.getElementById("done-message").textContent = message;
}

document.getElementById("quit").addEventListener("click", async () => {
  await invoke("quit_app");
});

// ── helpers ───────────────────────────────────────────────────────
function appendLog(el, line) {
  el.textContent += line;
  el.scrollTop = el.scrollHeight;
}
