#!/usr/bin/env bash
#
# The Windows test machine for Typed Up: Windows 11 Arm64 in UTM on this Mac, installed with no
# questions, reachable over SSH with a key of its own.
#
#   bash windows/vm/make-vm.sh ~/Downloads/Windows11_Client_arm64_en-us_*.iso
#
# Needs UTM (brew install --cask utm). The ISO is Microsoft's (microsoft.com/software-download/
# windows11arm64). What is made here stays out of the repository, in ~/.typedup-vm: the SSH key, the
# account's password (autologon). The answer disc goes to ~/Downloads/TypedUp VM: UTM is sandboxed
# and reads Downloads, not a hidden folder. The machine is "TypedUp Windows" in UTM; then
#
#   bash windows/vm/vm.sh ssh            # a shell in it      (vm.sh: start, stop, ip, screen, …)
#
# Unactivated Windows works for this (a watermark, no personalisation).
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISO="$(cd "$(dirname "${1:?the Windows 11 Arm64 ISO}")" && pwd)/$(basename "$1")"
[[ -f "$ISO" ]] || { echo "no such file: $ISO" >&2; exit 1; }
NAME="TypedUp Windows"
STATE="$HOME/.typedup-vm"
mkdir -p "$STATE" && chmod 700 "$STATE"
die() { echo "error: $*" >&2; exit 1; }

osascript -e "tell application \"UTM\" to get name of every virtual machine" 2>/dev/null | grep -q "$NAME" \
    && die "UTM has \"$NAME\" already — delete it in UTM first to make it again"

[[ -f "$STATE/id_ed25519" ]] || ssh-keygen -q -t ed25519 -N "" -C typedup-vm -f "$STATE/id_ed25519"
[[ -f "$STATE/password" ]] || ( umask 077; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20 > "$STATE/password" )

# The answer disc: Windows Setup reads autounattend.xml from the root of any removable drive.
DISC="$(mktemp -d)"
trap 'rm -rf "${DISC:?}"' EXIT
# The password goes in through the environment of one process, not through its arguments.
PW="$(cat "$STATE/password")" python3 -I -c 'import os, sys
sys.stdout.write(open(sys.argv[1]).read().replace("@PASSWORD@", os.environ["PW"]))' "$HERE/autounattend.xml" > "$DISC/autounattend.xml"
cp "$HERE/setup-guest.ps1" "$HERE/install.cmd" "$DISC/"
cp "$STATE/id_ed25519.pub" "$DISC/authorized_keys"
DROP="$HOME/Downloads/TypedUp VM"
mkdir -p "$DROP" && chmod 700 "$DROP"
ANSWERS="$DROP/answers.iso"
rm -f "$ANSWERS"
hdiutil makehybrid -quiet -iso -joliet -default-volume-name TYPEDUP -o "$ANSWERS" "$DISC"

echo "==> making \"$NAME\" in UTM (8 GB, 6 cores, 80 GB disk, TPM, UEFI)"
osascript <<EOF
tell application "UTM"
    set vm to make new virtual machine with properties {backend:qemu, configuration:{name:"$NAME", architecture:"aarch64", memory:8192, cpu cores:6, uefi:true, tpm:true, hypervisor:true, drives:{{removable:true, interface:USB, source:POSIX file "$ISO"}, {interface:NVMe, guest size:81920}, {removable:true, interface:USB, source:POSIX file "$ANSWERS"}, {removable:true, interface:USB}}, network interfaces:{{hardware:"virtio-net-pci", mode:shared}}, displays:{{hardware:"virtio-ramfb"}}}}
    -- The guest tools go into the empty removable drive; UTM downloads them if it has none.
    with timeout of 1800 seconds
        install guest tools vm
    end timeout
    start vm
    -- Keys sent at start come too early or too late for "Press any key to boot from CD or DVD",
    -- so none are: the empty disk and the unanswered CD drop the machine into the UEFI shell, and
    -- from there the CD's own loader is started by hand and answered at once. FS0 is the first USB
    -- drive, the Windows ISO.
    delay 45
    input keystroke vm text "FS0:\\\\efi\\\\boot\\\\BOOTAA64.EFI"
    input scan code vm codes {28, 156}
    repeat 10 times
        delay 0.5
        input scan code vm codes {57, 185}
    end repeat
end tell
EOF

# Setup's own window comes up; its command prompt (Shift+F10) runs install.cmd from the answer disc.
echo "==> waiting for Windows Setup"
SHOT="$(mktemp -t typedup-vm).png"
for _ in $(seq 1 60); do
    sleep 5
    osascript -e "tell application \"UTM\" to capture screen virtual machine named \"$NAME\" to POSIX file \"$SHOT\"" 2>/dev/null || continue
    # The boot logo is a large picture, a black screen a tiny one; Setup's white window lies between.
    size="$(stat -f %z "$SHOT")"; (( size > 20000 && size < 60000 )) && break
done
sleep 10
osascript <<EOF
tell application "UTM"
    set vm to virtual machine named "$NAME"
    input scan code vm codes {42, 68, 196, 170}
    delay 4
    -- \\\\ here: the shell makes it \\, AppleScript makes it one backslash typed into the guest.
    input keystroke vm text "for %d in (D E F G H I J K) do @if exist %d:\\\\install.cmd %d:\\\\install.cmd"
    input scan code vm codes {28, 156}
end tell
EOF
rm -f "$SHOT"
echo "==> Windows is being applied (10–20 minutes), then it restarts, logs in and sets up SSH."
echo "    watch it: bash \"$HERE/vm.sh\" screen   ·   ready when: bash \"$HERE/vm.sh\" ssh hostname"
