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
#   DISK_GB             virtio disk size in GB         (default 40)
#   INTERVAL_SEC        screenshot cadence             (default 60)
#   BOOT_TIMEOUT_MINUTES hard deadline; exceeded = stuck (default 25)
#
# Detection strategy
# ------------------
# The desktop is detected by looking for a taskbar: a horizontal strip at the
# bottom of the framebuffer whose colour clearly differs from the rest of the
# screen and is darker. This is deliberately heuristic and tunable via the
# TASKBAR_DIST / TASKBAR_DARKER thresholds below. Every screenshot is kept in
# <workdir>/shot-*.png so a human can confirm the result (the workflow uploads
# them as the "boot-evidence" artifact).
#
# For a deterministic signal, add a FirstLogonCommands/RunSynchronous entry to
# the answer file that writes a marker file to a second (FAT32) virtio disk,
# and check for that disk's contents here instead of the screenshot heuristic.
# That is the recommended hardening when this test gates releases.

set -euo pipefail

ISO="${1:?usage: boot-to-desktop.sh <iso-file> [workdir]}"
WORK="${2:-${TMPDIR:-/tmp}/boottest}"
mkdir -p "$WORK"

VM_CPUS="${VM_CPUS:-12}"
VM_RAM_MB="${VM_RAM_MB:-32768}"
DISK_GB="${DISK_GB:-40}"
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
OVMF_CODE=""; OVMF_VARS=""
for f in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/ovmf/OVMF_CODE.fd; do
  [ -f "$f" ] && { OVMF_CODE="$f"; break; }
done
for f in /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd /usr/share/ovmf/OVMF_VARS.fd; do
  [ -f "$f" ] && { OVMF_VARS="$f"; break; }
done
[ -n "$OVMF_CODE" ] && [ -n "$OVMF_VARS" ] || die "OVMF firmware not found (install the 'ovmf' package)"
cp -f "$OVMF_VARS" "$WORK/OVMF_VARS.fd"

# ---- create the target disk and boot --------------------------------------
log "Creating ${DISK_GB}G virtio disk"
qemu-img create -f qcow2 -o preallocation=metadata "$WORK/disk.qcow2" "${DISK_GB}G" >/dev/null

log "Booting ISO (UEFI/KVM, ${VM_CPUS} vCPU, ${VM_RAM_MB} MB RAM)"
qemu-system-x86_64 \
  -machine q35,accel=kvm \
  -cpu host,hv_relaxed,hv_spinlocks=0x1fff,hv_vapic,hv_time,hv_vpindex,hv_synic,hv_stimer,hv_reset,hv_frequencies,hv_reenlightenment,hv_tlbflush \
  -smp "$VM_CPUS",sockets=1,cores="$VM_CPUS",threads=1 -m "$VM_RAM_MB" \
  -drive file="$WORK/disk.qcow2",if=virtio,format=qcow2,cache=writeback \
  -drive file="$ISO",media=cdrom,readonly=on,cache=unsafe \
  -boot d \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$WORK/OVMF_VARS.fd" \
  -netdev user,id=n0 \
  -device virtio-net-pci,netdev=n0 \
  -vga std \
  -display none \
  -monitor unix:"$WORK/mon.sock",server,nowait \
  -pidfile "$WORK/qemu.pid" \
  -daemonize

for _ in $(seq 1 30); do [ -S "$WORK/mon.sock" ] && break; sleep 1; done
[ -S "$WORK/mon.sock" ] || die "QEMU monitor socket did not appear"

# The UUP converter uses efisys.bin, which shows a "press any key to boot from
# CD/DVD" prompt. The mkiso step prefers efisys_noprompt.bin when present, but
# belt-and-suspenders: nudge the bootloader so an unattended run doesn't stall.
log "Dismissing potential EFI 'press any key' prompt"
for _ in $(seq 1 5); do
  echo 'sendkey ret' | socat - "UNIX-CONNECT:$WORK/mon.sock" >/dev/null 2>&1 || true
  sleep 10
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

# ---- poll until desktop or timeout ------------------------------------------
deadline=$(( $(date +%s) + BOOT_TIMEOUT_MINUTES * 60 ))
i=0
desktop=0

while [ "$(date +%s)" -lt "$deadline" ]; do
  i=$((i+1))

  # VM must still be alive.
  if [ -f "$WORK/qemu.pid" ] && ! kill -0 "$(cat "$WORK/qemu.pid")" 2>/dev/null; then
    die "VM exited before reaching the desktop (screenshots in $WORK)"
  fi

  png="$WORK/shot-$i.png"
  if screenshot "$png"; then
    full="$(mean_rgb "$png")"   || true
    strip="$(strip_rgb "$png")" || true

    if [ -n "$full" ] && [ -n "$strip" ]; then
      read -r fr fg fb <<< "$full"
      read -r sr sg sb <<< "$strip"
      d="$(sqdist "$fr" "$fg" "$fb" "$sr" "$sg" "$sb")"
      fl="$(luma "$fr" "$fg" "$fb")"
      sl="$(luma "$sr" "$sg" "$sb")"
      log "shot-$i full=($fr,$fg,$fb) strip=($sr,$sg,$sb) dist=$d lum_full=$fl lum_strip=$sl"

      if [ "$d" -gt "$TASKBAR_DIST" ] && [ "$sl" -lt "$fl" ]; then
        log "Desktop reached (taskbar detected) after ~$(( i * INTERVAL_SEC ))s."
        desktop=1
        break
      fi
    else
      log "shot-$i: could not sample framebuffer"
    fi
  else
    log "shot-$i: screenshot failed"
  fi

  sleep "$INTERVAL_SEC"
done

# ---- result -----------------------------------------------------------------
pkill -F "$WORK/qemu.pid" 2>/dev/null || true

if [ "$desktop" -eq 1 ]; then
  log "PASS: ISO autobooted to desktop."
  exit 0
else
  log "STUCK: AutoLogon did not complete within ${BOOT_TIMEOUT_MINUTES} min - guest never reached the desktop."
  exit 1
fi
