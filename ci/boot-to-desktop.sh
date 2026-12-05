#!/usr/bin/env bash
#
# boot-to-desktop.sh
#
# Boots a Windows ISO in QEMU/KVM (UEFI + virtio), lets unattended Setup run,
# and polls the guest framebuffer via the QEMU monitor until it detects the
# desktop (auto-logon) or a timeout elapses.
#
# Usage:
#   bash boot-to-desktop.sh <iso-file> [workdir]
#
# Environment knobs:
#   VM_CPUS             vCPUs for the guest            (default 12)
#   VM_RAM_MB           guest RAM in MB                (default 32768)
#   DISK_GB             virtio disk size in GB         (default 40; 64 for Win11)
#   INTERVAL_SEC        screenshot cadence             (default 60)
#   BOOT_TIMEOUT_MINUTES hard deadline; exceeded = stuck (default 25)
#   WIN11               1 = target Windows 11: adds a swtpm TPM 2.0, boots the
#                       Secure Boot OVMF build with Microsoft keys enrolled and
#                       defaults the disk to 64 GB (all Win11 Setup hard
#                       requirements - without them Setup stops on the
#                       "This PC doesn't meet system requirements" dialog).
#
# Detection strategy
# ------------------
# Pass/fail is deterministic, not visual. The answer file built by mkiso.ps1
# (or a custom -Unattend) runs `echo AUTOBOOT_OK>COM1` from FirstLogonCommands,
# and this script wires QEMU's first serial port to $WORK/serial.log. Seeing the
# token proves that Setup completed, OOBE finished and AutoLogon actually
# reached the desktop.
#
# Screenshots are still captured every INTERVAL_SEC into $WORK/shot-*.png (the
# workflow uploads them as the "boot-evidence" artifact) and their colour
# statistics are logged for humans, but pixels never decide the result - a dark
# strip at the bottom of a Setup or boot screen is far too easy to match. Set
# MARKER_TOKEN to change the token if you supply your own answer file.

set -euo pipefail

ISO="${1:?usage: boot-to-desktop.sh <iso-file> [workdir]}"
WORK="${2:-${TMPDIR:-/tmp}/boottest}"
mkdir -p "$WORK"

VM_CPUS="${VM_CPUS:-12}"
VM_RAM_MB="${VM_RAM_MB:-32768}"
if [ -z "${DISK_GB:-}" ]; then
  if [ "${WIN11:-0}" = "1" ]; then DISK_GB=64; else DISK_GB=40; fi
fi
INTERVAL_SEC="${INTERVAL_SEC:-60}"
BOOT_TIMEOUT_MINUTES="${BOOT_TIMEOUT_MINUTES:-25}"

# Tune these if the heuristic is too loose/tight.
TASKBAR_DIST=900        # squared RGB distance between bottom strip and whole frame
TASKBAR_DARKER=1        # require the strip to be darker than the whole frame

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

# ---- preflight: KVM -------------------------------------------------------
if [ ! -e /dev/kvm ]; then
  die "/dev/kvm is missing - this host has no nested virtualization, so a Windows install test cannot run"
fi
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  die "/dev/kvm is not writable by $(id -un) (perms: $(stat -c '%a %U:%G' /dev/kvm)); run 'sudo chmod 666 /dev/kvm' first"
fi

# ---- locate OVMF (prefer the 4M builds for modern Windows) -----------------
if [ "${WIN11:-0}" = "1" ]; then
  # Windows 11 Setup also enforces Secure Boot, so the firmware must be a
  # Secure Boot build with the Microsoft keys enrolled - the ".ms" variants.
  # Code and VARS images must be the same variant.
  OVMF_CODE=""; OVMF_VARS=""
  for stem in OVMF_CODE_4M.secboot.ms OVMF_CODE_4M.ms OVMF_CODE.secboot.ms OVMF_CODE.ms; do
    code="/usr/share/OVMF/${stem}.fd"
    varsf="/usr/share/OVMF/${stem/OVMF_CODE/OVMF_VARS}.fd"
    if [ -f "$code" ] && [ -f "$varsf" ]; then
      OVMF_CODE="$code"; OVMF_VARS="$varsf"; break
    fi
  done
  if [ -z "$OVMF_CODE" ]; then
    log "Available OVMF files on this runner:"
    ls -1 /usr/share/OVMF /usr/share/ovmf 2>/dev/null || true
    die "No Secure Boot OVMF variant with Microsoft keys found (need OVMF_CODE_4M.secboot.ms.fd or OVMF_CODE_4M.ms.fd)"
  fi
else
  OVMF_CODE=""; OVMF_VARS=""
  for f in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/ovmf/OVMF_CODE.fd; do
    [ -f "$f" ] && { OVMF_CODE="$f"; break; }
  done
  for f in /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd /usr/share/ovmf/OVMF_VARS.fd; do
    [ -f "$f" ] && { OVMF_VARS="$f"; break; }
  done
fi
[ -n "$OVMF_CODE" ] && [ -n "$OVMF_VARS" ] || die "OVMF firmware not found (install the 'ovmf' package)"
log "Using OVMF code: $OVMF_CODE"
cp -f "$OVMF_VARS" "$WORK/OVMF_VARS.fd"

# ---- TPM 2.0 (Windows 11 hard requirement) ---------------------------------
TPM_ARGS=()
SWTPM_PID=""
if [ "${WIN11:-0}" = "1" ]; then
  command -v swtpm >/dev/null 2>&1 || die "swtpm is required for Windows 11 (apt-get install -y swtpm)"
  mkdir -p "$WORK/tpm"
  log "Starting swtpm (software TPM 2.0)"
  swtpm socket --tpm2 --tpmstate dir="$WORK/tpm" \
    --ctrl type=unixio,path="$WORK/swtpm.sock" \
    --log file="$WORK/swtpm.log",level=20 &
  SWTPM_PID=$!
  for _ in $(seq 1 20); do [ -S "$WORK/swtpm.sock" ] && break; sleep 1; done
  [ -S "$WORK/swtpm.sock" ] || die "swtpm control socket did not appear (see $WORK/swtpm.log)"
  TPM_ARGS=(-chardev "socket,id=chrtpm,path=$WORK/swtpm.sock" \
            -tpmdev emulator,id=tpm0,chardev=chrtpm \
            -device tpm-tis,tpmdev=tpm0)
fi
trap 'if [ -n "$SWTPM_PID" ]; then kill "$SWTPM_PID" 2>/dev/null || true; fi' EXIT

# ---- create the target disk and boot --------------------------------------
log "Creating ${DISK_GB}G virtio disk"
qemu-img create -f qcow2 -o preallocation=metadata "$WORK/disk.qcow2" "${DISK_GB}G" >/dev/null

# Boot order: DISK first, DVD second. On the first power-on the disk is empty,
# so the firmware falls through to the DVD and Setup starts. After Setup's first
# reboot the disk carries the Windows boot loader, so every later boot goes to
# the disk and the install finishes. (With a DVD-first order and the no-prompt
# EFI boot image the DVD would boot again after the first reboot and restart
# Setup from scratch in an endless loop.) Explicit bootindex properties are
# used because OVMF only reliably honours those, not the legacy -boot letters.
log "Booting ISO (UEFI/KVM, ${VM_CPUS} vCPU, ${VM_RAM_MB} MB RAM)"
qemu-system-x86_64 \
  -machine q35,accel=kvm \
  -cpu host,hv_relaxed,hv_spinlocks=0x1fff,hv_vapic,hv_time,hv_vpindex,hv_synic,hv_stimer,hv_reset,hv_frequencies,hv_reenlightenment,hv_tlbflush \
  -smp "$VM_CPUS",sockets=1,cores="$VM_CPUS",threads=1 -m "$VM_RAM_MB" \
  -blockdev driver=file,filename="$WORK/disk.qcow2",node-name=disk_file \
  -blockdev driver=qcow2,file=disk_file,node-name=disk_img \
  -device virtio-blk-pci,drive=disk_img,bootindex=0 \
  -blockdev driver=file,filename="$ISO",node-name=iso_file,read-only=on \
  -blockdev driver=raw,file=iso_file,node-name=iso_img,read-only=on \
  -device ide-cd,drive=iso_img,bootindex=1 \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$WORK/OVMF_VARS.fd" \
  "${TPM_ARGS[@]}" \
  -netdev user,id=n0 \
  -device virtio-net-pci,netdev=n0 \
  -vga std \
  -serial "file:$WORK/serial.log" \
  -display none \
  -monitor unix:"$WORK/mon.sock",server,nowait \
  -pidfile "$WORK/qemu.pid" \
  -daemonize

for _ in $(seq 1 30); do [ -S "$WORK/mon.sock" ] && break; sleep 1; done
[ -S "$WORK/mon.sock" ] || die "QEMU monitor socket did not appear"

# The mkiso step builds with efisys_noprompt.bin (no "press any key to boot from
# CD/DVD" prompt), so normally no keypress is needed at all; it only falls back
# to efisys.bin - which does prompt - when noprompt is unavailable. Keep a brief
# nudge to cover that fallback, but keep it inside the first ~10s: once Windows
# Setup paints its "Installing" screen the Cancel button holds keyboard focus,
# and an Enter arriving then opens a modal "Are you sure you want to quit?"
# dialog that silently stalls the whole install until the run times out.
log "Nudging the bootloader (brief, early) in case a 'press any key' prompt appears"
for _ in $(seq 1 6); do
  echo 'sendkey ret' | socat - "UNIX-CONNECT:$WORK/mon.sock" >/dev/null 2>&1 || true
  sleep 2
done

# Safety net: if a stray Enter did open Setup's quit-confirm dialog (only
# possible if Setup painted unusually fast), Escape dismisses it - the same as
# clicking "No" - while doing nothing on the "Installing" screen itself.
sleep 8
for _ in $(seq 1 2); do
  echo 'sendkey esc' | socat - "UNIX-CONNECT:$WORK/mon.sock" >/dev/null 2>&1 || true
  sleep 2
done

# ---- helpers ----------------------------------------------------------------
# ImageMagick 6 ships 'convert'; ImageMagick 7 ships 'magick'. Use whichever.
if command -v magick >/dev/null 2>&1; then CONVERT=magick; else CONVERT=convert; fi

sendkey() {
  echo "sendkey $1" | socat - "UNIX-CONNECT:$WORK/mon.sock" >/dev/null 2>&1 || true
}

screenshot() {
  echo "screendump $WORK/shot.ppm" | socat - "UNIX-CONNECT:$WORK/mon.sock" >/dev/null 2>&1 || true
  [ -f "$WORK/shot.ppm" ] || return 1
  "$CONVERT" "$WORK/shot.ppm" "png24:$1" >/dev/null 2>&1 || cp -f "$WORK/shot.ppm" "$1"
}

# mean RGB of an image, printed as "R G B"
mean_rgb()  { "$CONVERT" "$1" -resize 1x1\! -format "%[fx:int(255*mean.r)] %[fx:int(255*mean.g)] %[fx:int(255*mean.b)]" info: 2>/dev/null; }
# mean RGB of the bottom 6% (taskbar region)
strip_rgb() { "$CONVERT" "$1" -gravity south -crop 100%x6% +repage -resize 1x1\! -format "%[fx:int(255*mean.r)] %[fx:int(255*mean.g)] %[fx:int(255*mean.b)]" info: 2>/dev/null; }

sqdist() { local a=$(( (($1-$4)*($1-$4)) + (($2-$5)*($2-$5)) + (($3-$6)*($3-$6)) )); echo "$a"; }
luma()   { echo $(( (299*$1 + 587*$2 + 114*$3) / 1000 )); }

# ---- poll until the guest signals first logon, or timeout -------------------
#
# Pass/fail is driven by a deterministic marker, not by looking at pixels: the
# answer file's FirstLogonCommands runs `echo AUTOBOOT_OK>COM1` at first logon,
# and this QEMU has the first serial port wired to $WORK/serial.log. Seeing the
# marker therefore proves that Setup completed, OOBE finished and AutoLogon
# actually reached the desktop. Screenshots are still captured as evidence, but
# they no longer decide the result (a dark strip is far too easy to match on a
# Setup or boot screen).
MARKER_TOKEN="${MARKER_TOKEN:-AUTOBOOT_OK}"
SERIAL_LOG="$WORK/serial.log"
: > "$SERIAL_LOG" 2>/dev/null || true

start=$(date +%s)
deadline=$(( start + BOOT_TIMEOUT_MINUTES * 60 ))
i=0
next_shot=$start
desktop=0

while [ "$(date +%s)" -lt "$deadline" ]; do
  # VM must still be alive.
  if [ -f "$WORK/qemu.pid" ] && ! kill -0 "$(cat "$WORK/qemu.pid")" 2>/dev/null; then
    die "VM exited before signalling first logon (screenshots in $WORK)"
  fi

  if grep -q "$MARKER_TOKEN" "$SERIAL_LOG" 2>/dev/null; then
    elapsed=$(( $(date +%s) - start ))
    log "Guest signalled first logon (marker '$MARKER_TOKEN' on COM1) after ~${elapsed}s."
    screenshot "$WORK/shot-final.png" || true
    desktop=1
    break
  fi

  # Periodic evidence screenshot with colour stats, for humans debugging a run.
  now=$(date +%s)
  if [ "$now" -ge "$next_shot" ]; then
    i=$((i+1))
    png="$WORK/shot-$i.png"
    if screenshot "$png"; then
      full="$(mean_rgb "$png")"   || true
      strip="$(strip_rgb "$png")" || true
      if [ -n "$full" ] && [ -n "$strip" ]; then
        read -r fr fg fb <<< "$full"
        read -r sr sg sb <<< "$strip"
        log "shot-$i full=($fr,$fg,$fb) strip=($sr,$sg,$sb) dist=$(sqdist "$fr" "$fg" "$fb" "$sr" "$sg" "$sb")"
      else
        log "shot-$i: could not sample framebuffer"
      fi
    else
      log "shot-$i: screenshot failed"
    fi
    next_shot=$(( now + INTERVAL_SEC ))
  fi

  sleep 10
done

# ---- result -----------------------------------------------------------------
pkill -F "$WORK/qemu.pid" 2>/dev/null || true

if [ "$desktop" -eq 1 ]; then
  log "PASS: ISO installed, auto-logged on and reached the desktop."
  exit 0
else
  log "STUCK: no first-logon marker within ${BOOT_TIMEOUT_MINUTES} min - Setup/OOBE/AutoLogon did not complete."
  log "Serial log ($SERIAL_LOG) tail:"
  tail -c 2000 "$SERIAL_LOG" 2>/dev/null || true
  exit 1
fi
