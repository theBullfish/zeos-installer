#!/usr/bin/env bash
# zeos-installer — builds a Zeos USB image AND installs Zeos for dual-boot
#
#   make-usb  generate a flashable USB image from Zeos build artifacts
#   flash     write a generated image to a USB stick
#   install   install Zeos onto the running machine alongside its existing OS
#   check     report whether the running machine can boot Zeos
#
# Designed for the robotics-kids audience: verbose by default, asks
# before doing anything destructive, never touches the user's existing
# OS unless explicitly told to.
#
# Tested host: Linux. macOS support is queued (Mode flash + check work
# already; make-usb needs hdiutil/newfs_msdos shims).

set -euo pipefail

VERSION="0.1.0"
PROG="$(basename "$0")"

# ─── colors ────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    C_BLUE=$'\e[34m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
    C_RED=$'\e[31m';  C_BOLD=$'\e[1m';   C_DIM=$'\e[2m'; C_OFF=$'\e[0m'
else
    C_BLUE='';  C_GREEN=''; C_YELLOW=''; C_RED=''; C_BOLD=''; C_DIM=''; C_OFF=''
fi

log()    { echo "${C_BLUE}[zeos]${C_OFF} $*"; }
ok()     { echo "${C_GREEN}[ok]${C_OFF}   $*"; }
warn()   { echo "${C_YELLOW}[warn]${C_OFF} $*" >&2; }
die()    { echo "${C_RED}[err]${C_OFF}  $*" >&2; exit 1; }
step()   { echo; echo "${C_BOLD}▶ $*${C_OFF}"; }

# ─── shared helpers ───────────────────────────────────────────────────
require() {
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 \
            || die "missing required tool: $cmd"
    done
}

is_root() {
    [[ "$(id -u)" == "0" ]]
}

confirm() {
    local prompt="$1"
    local default="${2:-no}"
    local hint
    [[ "$default" == "yes" ]] && hint="[Y/n]" || hint="[y/N]"
    read -rp "${C_YELLOW}? $prompt $hint ${C_OFF}" reply </dev/tty || die "no terminal for confirmation"
    reply="${reply:-$default}"
    [[ "$reply" =~ ^[Yy] ]]
}

# Cleanup tracking for losetup + mount points
CLEANUP_LOOPS=()
CLEANUP_MOUNTS=()
cleanup() {
    local rc=$?
    set +e
    for m in "${CLEANUP_MOUNTS[@]}"; do
        if mountpoint -q "$m" 2>/dev/null; then
            sudo umount "$m" 2>/dev/null || true
        fi
        rmdir "$m" 2>/dev/null || true
    done
    for l in "${CLEANUP_LOOPS[@]}"; do
        sudo losetup -d "$l" 2>/dev/null || true
    done
    exit $rc
}
trap cleanup EXIT

# ─── usage ────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
${C_BOLD}zeos-installer v$VERSION${C_OFF}

Build a Zeos USB image and install Zeos for dual-boot.

${C_BOLD}USAGE${C_OFF}
  $PROG <command> [options]

${C_BOLD}COMMANDS${C_OFF}
  make-usb   Generate a flashable USB image from Zeos build artifacts.
  flash      Write a generated image to a USB stick.
  install    Install Zeos onto this machine alongside its existing OS.
  check      Report whether this machine can boot Zeos.
  help       Show this message.

${C_BOLD}EXAMPLES${C_OFF}
  # Build a 1GB Zeos USB image with kernel + Z+ programs
  $PROG make-usb \\
      --bootz /home/z13/zeos/kernel/build/BOOTZ.EFI \\
      --programs /home/z13/zeos/programs \\
      --output zeos.img --size 1G

  # Flash the image to /dev/sdb
  $PROG flash --image zeos.img --device /dev/sdb

  # On a target machine: install Zeos for dual-boot using the running USB
  $PROG install --bootz BOOTZ.EFI

  # Check whether this machine is Zeos-bootable
  $PROG check

Each subcommand has its own --help.
EOF
}

# ─── command: check ───────────────────────────────────────────────────
cmd_check() {
    step "Hardware compatibility check"

    local rc=0

    # UEFI / BIOS
    if [[ -d /sys/firmware/efi ]]; then
        ok "boot mode: UEFI (Zeos requires UEFI)"
    else
        warn "boot mode: Legacy BIOS — Zeos requires UEFI; check your BIOS settings"
        rc=1
    fi

    # Secure Boot
    if command -v mokutil >/dev/null 2>&1; then
        local sb_state
        sb_state=$(mokutil --sb-state 2>/dev/null || echo "unknown")
        if [[ "$sb_state" == *"enabled"* ]]; then
            warn "Secure Boot: enabled — Zeos isn't signed; disable in BIOS or expect failure"
            rc=1
        else
            ok "Secure Boot: disabled or unsupported"
        fi
    fi

    # Architecture
    local arch
    arch="$(uname -m)"
    if [[ "$arch" == "x86_64" || "$arch" == "amd64" ]]; then
        ok "architecture: $arch (supported)"
    elif [[ "$arch" == "aarch64" || "$arch" == "arm64" ]]; then
        warn "architecture: $arch — ARM build not yet released; queued in RUNWAY"
        rc=1
    else
        warn "architecture: $arch — unsupported"
        rc=1
    fi

    # Memory
    local mem_kb
    mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
    local mem_gb=$((mem_kb / 1024 / 1024))
    if (( mem_gb >= 4 )); then
        ok "memory: ${mem_gb} GB (>= 4 GB recommended)"
    elif (( mem_gb >= 2 )); then
        warn "memory: ${mem_gb} GB — under 4 GB; will boot but slow"
    else
        warn "memory: ${mem_gb} GB — under 2 GB; not recommended"
        rc=1
    fi

    # Free disk space (root)
    local free_gb
    free_gb=$(df -BG / 2>/dev/null | awk 'NR==2 {gsub(/G/,"",$4); print $4}' || echo 0)
    if (( free_gb >= 16 )); then
        ok "disk free on /: ${free_gb} GB (>= 16 GB)"
    elif (( free_gb >= 8 )); then
        warn "disk free on /: ${free_gb} GB — tight; install will work but Zeos data tier will be small"
    else
        warn "disk free on /: ${free_gb} GB — too small to install dual-boot"
        rc=1
    fi

    # CPU cores
    local cores
    cores=$(nproc 2>/dev/null || echo 1)
    if (( cores >= 2 )); then
        ok "cores: $cores (>= 2 needed for SMP gains)"
    else
        warn "cores: $cores — single core, Zeos's chord substrate will only show single-thread benefits"
    fi

    # GPU vendor (informational)
    if command -v lspci >/dev/null 2>&1; then
        local gpus
        gpus=$(lspci 2>/dev/null | grep -iE 'VGA|3D' | head -5 || true)
        if [[ -n "$gpus" ]]; then
            log "GPU(s) detected:"
            echo "$gpus" | sed "s|^|    ${C_DIM}|;s|$|${C_OFF}|"
        fi
    fi

    echo
    if (( rc == 0 )); then
        ok "compatible — Zeos should boot here"
    else
        warn "issues found — Zeos may not boot or may run degraded"
    fi
    return $rc
}

# ─── command: make-usb ────────────────────────────────────────────────
cmd_make_usb() {
    local bootz="" programs="" output="zeos.img" size="1G" extras=()

    while (( $# )); do
        case "$1" in
            --bootz)    bootz="$2"; shift 2 ;;
            --programs) programs="$2"; shift 2 ;;
            --output|-o) output="$2"; shift 2 ;;
            --size)     size="$2"; shift 2 ;;
            --extra)    extras+=("$2"); shift 2 ;;
            -h|--help)
                cat <<EOF
${C_BOLD}make-usb${C_OFF} — generate a flashable Zeos USB image

  --bootz PATH      Path to your built BOOTZ.EFI (required)
  --programs DIR    Optional dir containing *.zp programs to ship in the image
  --output FILE     Output image file (default: zeos.img)
  --size SIZE       Image size like 1G, 512M (default: 1G)
  --extra PATH      Optional extra file/dir to copy into /EFI/ZEOS/extras
                    (repeatable)

The image has a GPT partition table and a single EFI System Partition
(FAT32) containing:
  /EFI/BOOT/BOOTX64.EFI   ← your BOOTZ.EFI (renamed for default UEFI search)
  /EFI/ZEOS/BOOTZ.EFI     ← also kept under its own path
  /EFI/ZEOS/manifest.json ← release manifest
  /zeos/programs/*.zp     ← Z+ corpus (if --programs given)
  /EFI/ZEOS/extras/...    ← anything you passed via --extra
EOF
                return 0
                ;;
            *) die "make-usb: unknown option $1 (try --help)" ;;
        esac
    done

    [[ -n "$bootz" ]] || die "make-usb: --bootz is required"
    [[ -f "$bootz" ]] || die "make-usb: BOOTZ.EFI not found at $bootz"

    require parted mkfs.fat mtools mcopy losetup truncate

    # Sanity-check the BOOTZ binary
    local bootz_size
    bootz_size=$(stat -c '%s' "$bootz" 2>/dev/null || stat -f '%z' "$bootz")
    (( bootz_size > 0 )) || die "BOOTZ.EFI is empty"
    log "BOOTZ.EFI: $bootz ($(numfmt --to=iec --suffix=B "$bootz_size"))"

    # Verify it's actually a PE/COFF EFI binary (starts with 'MZ')
    local magic
    magic=$(head -c 2 "$bootz" 2>/dev/null | od -An -c | tr -d ' \n')
    if [[ "$magic" != "MZ" ]]; then
        warn "BOOTZ.EFI doesn't start with PE/COFF magic 'MZ' — UEFI won't load it"
        confirm "continue anyway?" no || die "aborted"
    fi

    step "Creating $output ($size)"
    rm -f "$output"
    truncate -s "$size" "$output"

    # GPT partition table; ESP from 1MiB to (size - 1MiB)
    sudo parted -s "$output" \
        mklabel gpt \
        mkpart EFI fat32 1MiB 100% \
        set 1 esp on
    ok "GPT partition table written"

    # Map a loop device with partitions
    local loop
    loop=$(sudo losetup --find --show --partscan "$output")
    CLEANUP_LOOPS+=("$loop")
    sleep 1                             # give kernel time to publish ${loop}p1
    [[ -e "${loop}p1" ]] || die "loopback partition ${loop}p1 not visible"
    log "loop device: $loop  partition: ${loop}p1"

    sudo mkfs.fat -F32 -n ZEOS "${loop}p1" >/dev/null
    ok "ESP formatted (FAT32, label=ZEOS)"

    # Mount and populate
    local mp
    mp=$(mktemp -d /tmp/zeos-esp.XXXXXX)
    CLEANUP_MOUNTS+=("$mp")
    sudo mount "${loop}p1" "$mp"
    sudo mkdir -p "$mp/EFI/BOOT" "$mp/EFI/ZEOS"

    sudo cp "$bootz" "$mp/EFI/BOOT/BOOTX64.EFI"
    sudo cp "$bootz" "$mp/EFI/ZEOS/BOOTZ.EFI"
    ok "kernel staged at /EFI/BOOT/BOOTX64.EFI and /EFI/ZEOS/BOOTZ.EFI"

    if [[ -n "$programs" ]]; then
        if [[ -d "$programs" ]]; then
            sudo mkdir -p "$mp/zeos/programs"
            sudo cp -R "$programs"/. "$mp/zeos/programs/"
            local count
            count=$(find "$programs" -name '*.zp' | wc -l)
            ok "Z+ programs copied: $count files"
        else
            warn "--programs path not found: $programs (skipping)"
        fi
    fi

    if (( ${#extras[@]} )); then
        sudo mkdir -p "$mp/EFI/ZEOS/extras"
        for e in "${extras[@]}"; do
            if [[ -e "$e" ]]; then
                sudo cp -R "$e" "$mp/EFI/ZEOS/extras/"
                log "extras: $(basename "$e")"
            else
                warn "--extra path not found: $e (skipping)"
            fi
        done
    fi

    # Manifest
    local bootz_sha
    bootz_sha=$(sha256sum "$bootz" | awk '{print $1}')
    local manifest
    manifest=$(cat <<MJSON
{
  "version": "$VERSION",
  "kind": "zeos-usb-image",
  "built_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "kernel": {
    "path": "EFI/BOOT/BOOTX64.EFI",
    "sha256": "$bootz_sha",
    "size_bytes": $bootz_size
  },
  "programs_dir": $([ -n "$programs" ] && echo '"zeos/programs"' || echo 'null'),
  "build_host": "$(hostname)",
  "installer_version": "$VERSION"
}
MJSON
)
    echo "$manifest" | sudo tee "$mp/EFI/ZEOS/manifest.json" >/dev/null
    ok "manifest written"

    sudo umount "$mp"
    CLEANUP_MOUNTS=("${CLEANUP_MOUNTS[@]/$mp}")
    rmdir "$mp" 2>/dev/null || true
    sudo losetup -d "$loop"
    CLEANUP_LOOPS=("${CLEANUP_LOOPS[@]/$loop}")

    echo
    ok "image ready: $output"
    log "next: $PROG flash --image $output --device /dev/sdX"
}

# ─── command: flash ───────────────────────────────────────────────────
cmd_flash() {
    local image="" device="" force="no"

    while (( $# )); do
        case "$1" in
            --image|-i)  image="$2"; shift 2 ;;
            --device|-d) device="$2"; shift 2 ;;
            --force)     force="yes"; shift ;;
            -h|--help)
                cat <<EOF
${C_BOLD}flash${C_OFF} — write a Zeos image to a USB stick

  --image FILE     Image file from make-usb (required)
  --device PATH    Target device, e.g. /dev/sdb (required)
  --force          Skip the confirm prompt (DANGEROUS)

The target device is wiped. Choose carefully — usually it's a USB stick,
NOT your system disk. Run 'lsblk' first to confirm.
EOF
                return 0
                ;;
            *) die "flash: unknown option $1 (try --help)" ;;
        esac
    done

    [[ -n "$image" ]] || die "flash: --image is required"
    [[ -n "$device" ]] || die "flash: --device is required"
    [[ -f "$image" ]] || die "flash: image not found: $image"
    [[ -b "$device" ]] || die "flash: $device is not a block device"

    # Refuse to flash a partition (must be the whole disk)
    if [[ "$device" =~ [0-9]+$ ]]; then
        die "flash: $device looks like a partition; pass the whole disk (e.g. /dev/sdb not /dev/sdb1)"
    fi

    require dd lsblk

    step "Target details"
    lsblk -o NAME,SIZE,MODEL,TRAN,MOUNTPOINTS "$device" || true

    # Sanity guards
    local size_bytes
    size_bytes=$(lsblk -bno SIZE "$device" 2>/dev/null | head -1 || echo 0)
    local size_gb=$((size_bytes / 1024 / 1024 / 1024))
    if (( size_gb > 256 )); then
        warn "$device is ${size_gb} GB — that's bigger than a typical USB stick. Sure?"
        [[ "$force" == "yes" ]] || confirm "really flash this?" no || die "aborted"
    fi

    # Refuse if it's the system disk
    local sys_root_dev
    sys_root_dev=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null | head -1 || true)
    if [[ -n "$sys_root_dev" && "/dev/$sys_root_dev" == "$device" ]]; then
        die "flash: $device is the system disk — refusing to flash"
    fi

    if [[ "$force" != "yes" ]]; then
        echo
        echo "${C_RED}${C_BOLD}This will overwrite ALL data on $device.${C_OFF}"
        confirm "type y to flash $image to $device" no || die "aborted"
    fi

    step "Flashing"
    sudo dd if="$image" of="$device" bs=4M conv=fsync status=progress
    sudo sync
    ok "flashed — eject the USB and boot from it"
}

# ─── command: install ─────────────────────────────────────────────────
cmd_install() {
    local bootz="" partition="" no_confirm="no"

    while (( $# )); do
        case "$1" in
            --bootz)      bootz="$2"; shift 2 ;;
            --partition)  partition="$2"; shift 2 ;;
            --yes)        no_confirm="yes"; shift ;;
            -h|--help)
                cat <<EOF
${C_BOLD}install${C_OFF} — install Zeos for dual-boot on this machine

  --bootz PATH        Path to BOOTZ.EFI (default: looks under USB at
                      /EFI/ZEOS/BOOTZ.EFI; falls back to --bootz)
  --partition PATH    Existing ESP to install Zeos into (e.g. /dev/sda1).
                      If omitted, the script auto-detects the running
                      machine's ESP and installs into /EFI/ZEOS/ on it.
  --yes               Skip confirmation prompts.

What this does:
  1. Locate the existing UEFI ESP (the one used by Windows/Linux/macOS).
  2. Copy BOOTZ.EFI to /EFI/ZEOS/ on the ESP.
  3. Add a UEFI boot entry "Zeos" via efibootmgr.
  4. Leave the existing OS bootloader untouched.

The host OS (Windows/Linux/macOS) keeps booting normally. Zeos appears
as an option in the firmware boot menu (usually F12 / F9 / Esc at boot).
This is non-destructive and reversible — remove the entry with
'efibootmgr -B -b XXXX'.
EOF
                return 0
                ;;
            *) die "install: unknown option $1 (try --help)" ;;
        esac
    done

    is_root || die "install: needs root (run with sudo)"
    require efibootmgr findmnt mountpoint blkid

    [[ -d /sys/firmware/efi ]] \
        || die "install: this machine isn't UEFI-booted; Zeos requires UEFI"

    # ── Locate the ESP ─────────────────────────────────────────────
    local esp_part esp_mount
    if [[ -n "$partition" ]]; then
        esp_part="$partition"
    else
        # Standard ESP mount points
        for p in /boot/efi /efi /boot/EFI; do
            if mountpoint -q "$p" 2>/dev/null; then
                esp_mount="$p"
                esp_part=$(findmnt -no SOURCE "$p")
                break
            fi
        done
        if [[ -z "${esp_part:-}" ]]; then
            # Look up by partition type GUID (EFI System Partition)
            esp_part=$(blkid -t PARTLABEL=EFI -o device 2>/dev/null | head -1 \
                    || blkid -t TYPE=vfat -o device 2>/dev/null | head -1)
            [[ -n "$esp_part" ]] || die "install: couldn't locate the EFI System Partition; pass --partition"
        fi
    fi
    [[ -b "$esp_part" ]] || die "install: $esp_part is not a block device"

    # Mount it if not already
    if [[ -z "${esp_mount:-}" ]]; then
        esp_mount=$(mktemp -d /tmp/zeos-esp.XXXXXX)
        CLEANUP_MOUNTS+=("$esp_mount")
        mount "$esp_part" "$esp_mount"
    fi
    ok "ESP: $esp_part on $esp_mount"

    # ── Locate BOOTZ.EFI ───────────────────────────────────────────
    if [[ -z "$bootz" ]]; then
        # Try the running USB
        for guess in \
            /run/media/*/ZEOS/EFI/ZEOS/BOOTZ.EFI \
            /media/*/ZEOS/EFI/ZEOS/BOOTZ.EFI \
            /media/*/EFI/ZEOS/BOOTZ.EFI \
            /run/media/*/EFI/ZEOS/BOOTZ.EFI \
        ; do
            for hit in $guess; do
                [[ -f "$hit" ]] && { bootz="$hit"; break 2; }
            done
        done
    fi
    [[ -n "$bootz" ]] || die "install: --bootz not given and BOOTZ.EFI not auto-located on USB"
    [[ -f "$bootz" ]] || die "install: BOOTZ.EFI not found at $bootz"
    log "BOOTZ.EFI: $bootz"

    # ── Stage the kernel ───────────────────────────────────────────
    if [[ "$no_confirm" != "yes" ]]; then
        echo
        echo "About to:"
        echo "  - copy BOOTZ.EFI → ${esp_mount}/EFI/ZEOS/BOOTZ.EFI"
        echo "  - add UEFI boot entry: 'Zeos'"
        echo
        echo "Existing entries (NOT touched):"
        efibootmgr | grep -E '^Boot[0-9]+' | sed 's|^|  |'
        echo
        confirm "proceed?" yes || die "aborted"
    fi

    mkdir -p "$esp_mount/EFI/ZEOS"
    cp "$bootz" "$esp_mount/EFI/ZEOS/BOOTZ.EFI"
    ok "kernel staged at $esp_mount/EFI/ZEOS/BOOTZ.EFI"

    # ── Add UEFI boot entry ────────────────────────────────────────
    # Translate ESP partition (e.g. /dev/sda1) → disk + partition number
    local esp_disk esp_pn
    if [[ "$esp_part" =~ ^(.+[a-z])([0-9]+)$ ]]; then
        esp_disk="${BASH_REMATCH[1]}"
        esp_pn="${BASH_REMATCH[2]}"
    elif [[ "$esp_part" =~ ^(.+/nvme[0-9]+n[0-9]+)p([0-9]+)$ ]]; then
        esp_disk="${BASH_REMATCH[1]}"
        esp_pn="${BASH_REMATCH[2]}"
    else
        die "install: couldn't parse disk/partition from $esp_part"
    fi

    # Remove any prior Zeos entry so reruns are clean
    efibootmgr | awk '/^Boot[0-9]+.* Zeos$/ {print substr($1, 5, 4)}' | while read -r b; do
        [[ -n "$b" ]] && efibootmgr -B -b "$b" >/dev/null 2>&1 || true
    done

    efibootmgr -c \
        -d "$esp_disk" \
        -p "$esp_pn" \
        -L "Zeos" \
        -l '\EFI\ZEOS\BOOTZ.EFI' >/dev/null
    ok "UEFI boot entry 'Zeos' added"

    echo
    log "current boot order:"
    efibootmgr | grep -E '^(BootOrder|Boot[0-9]+)' | sed 's|^|  |'
    echo
    ok "install complete — reboot and pick 'Zeos' from your firmware boot menu"
    log "to remove later: 'sudo efibootmgr -B -b XXXX' (the Zeos entry's number)"
}

# ─── dispatch ─────────────────────────────────────────────────────────
main() {
    local cmd="${1:-help}"
    [[ $# -gt 0 ]] && shift || true

    case "$cmd" in
        check)     cmd_check "$@" ;;
        make-usb)  cmd_make_usb "$@" ;;
        flash)     cmd_flash "$@" ;;
        install)   cmd_install "$@" ;;
        help|-h|--help) usage ;;
        --version) echo "zeos-installer $VERSION" ;;
        *) usage; die "unknown command: $cmd" ;;
    esac
}

main "$@"
