# Zeos Installer

Click-through installer that does two things:

1. **Make a Zeos USB stick** from a built `BOOTZ.EFI` (and optionally the
   `programs/` corpus) — you get a flashable USB image with a real GPT
   table + EFI System Partition that boots on any UEFI x86_64 machine.
2. **Install Zeos for dual-boot** on the running computer — adds a
   `Zeos` entry to the firmware boot menu next to the existing OS,
   without touching the existing bootloader or partitions.

Built for the robotics-kids audience: verbose by default, asks before
doing anything destructive, never touches an existing OS unless you say
so. Reversible — remove the `Zeos` UEFI entry with `efibootmgr -B -b
XXXX` whenever you want.

## Two interfaces, one engine

The actual work is a single bash script (`zeos-installer.sh`). The GUI
(in `gui/`) is a Tauri 2 wrapper that calls that same script. CLI users
get the bash script; everyone else gets the GUI. Both produce identical
results because they're the same code path.

## CLI — `zeos-installer.sh`

```bash
# Check whether this machine can boot Zeos
./zeos-installer.sh check

# Build a Zeos USB image
./zeos-installer.sh make-usb \
    --bootz /path/to/BOOTZ.EFI \
    --programs /path/to/programs \
    --output zeos.img --size 1G

# Flash the image to a USB stick (lsblk first to confirm the device!)
./zeos-installer.sh flash --image zeos.img --device /dev/sdb

# Install Zeos for dual-boot on the current machine
sudo ./zeos-installer.sh install --bootz /path/to/BOOTZ.EFI
```

Each subcommand has `--help`.

## GUI

A Tauri 2 app that walks the user through five screens:

1. **Welcome** — "this won't touch your existing OS unless you say so"
2. **Compatibility check** — UEFI? Architecture? Memory? Disk? Cores? GPU?
3. **Mode selector** — Make a USB stick OR Install dual-boot
4. **Make USB / Install** — pick the kernel, pick the target, watch
   progress
5. **Done** — reboot prompt or eject prompt

Build:

```bash
cd gui
pnpm install
pnpm tauri build
```

Output bundles in `gui/src-tauri/target/release/bundle/`:

- `deb/Zeos Installer_*_amd64.deb` — Debian/Ubuntu
- `appimage/zeos-installer_*_amd64.AppImage` — single-file run-anywhere

## What the USB image looks like

```
/EFI/BOOT/BOOTX64.EFI    ← BOOTZ.EFI (default UEFI search path)
/EFI/ZEOS/BOOTZ.EFI      ← also kept under its own path
/EFI/ZEOS/manifest.json  ← release manifest (kernel SHA-256, build host, version)
/zeos/programs/*.zp      ← Z+ corpus (if --programs was given)
/EFI/ZEOS/extras/...     ← anything passed via --extra (repeatable)
```

GPT partition table, single FAT32 EFI System Partition labeled `ZEOS`.

## What the install does

1. Locates the existing UEFI EFI System Partition (the one used by
   Windows/Linux/macOS).
2. Copies `BOOTZ.EFI` to `/EFI/ZEOS/BOOTZ.EFI` on that partition.
3. Adds a UEFI boot entry called `Zeos` via `efibootmgr` pointing at
   `\EFI\ZEOS\BOOTZ.EFI`.
4. Leaves every existing entry untouched.

After a reboot, your firmware boot menu (usually F12 / F9 / Esc at
power-on) shows `Zeos` alongside whatever was there before. Picking it
boots Zeos. Picking your old OS still boots your old OS. To uninstall:

```bash
sudo efibootmgr           # find the Zeos entry's number, e.g. Boot0008
sudo efibootmgr -B -b 0008
```

That's the whole "uninstall" — no leftover state.

## Platform support

|             | check | make-usb | flash | install |
|-------------|:-----:|:--------:|:-----:|:-------:|
| Linux       |  ✓    |    ✓     |   ✓   |    ✓    |
| macOS       |  ✓    |    —     |   ✓   |    —    |
| Windows     |  —    |    —     |   —   |    —    |

macOS and Windows shims are queued. Linux v1 is the canonical path
because that's what the robotics-kids host machines mostly are (Pi,
Chromebook in dev mode, old laptop running Mint).

## Layout

```
zeos-installer/
  zeos-installer.sh        — the engine (bash, multi-subcommand)
  README.md                — you are here
  gui/                     — Tauri 2 click-through UI
    package.json
    vite.config.js
    src/
      index.html           — single-page app, 5 screens
      styles.css           — kid-friendly dark mode
      main.js              — vanilla JS, no build framework
    src-tauri/
      Cargo.toml
      tauri.conf.json
      src/
        main.rs            — entry point
        lib.rs             — Tauri commands → bash engine
      icons/               — app icons (placeholder for now)
      capabilities/
        default.json       — frontend permissions
```

## Safety

- Never flashes a partition (`/dev/sdb1`) — only whole disks (`/dev/sdb`).
- Refuses to flash the system disk.
- Refuses to flash without explicit confirmation (or `--force`).
- `install` only adds a UEFI entry; it never modifies the existing
  bootloader or repartitions disks.

## License

MIT (or whatever zeos main repo uses — TBD).
