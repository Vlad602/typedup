#!/usr/bin/env bash
#
# The Windows test machine made by make-vm.sh, from the Mac:
#
#   bash windows/vm/vm.sh start | stop | ip
#   bash windows/vm/vm.sh ssh [command…]        # PowerShell in the machine (a shell without a command)
#   bash windows/vm/vm.sh sync                  # the repository's windows/ to C:\Users\tester\typedup\windows
#   bash windows/vm/vm.sh run <path> [args]     # start a program on the user's desktop (after sync)
#   bash windows/vm/vm.sh put <file> [dest]     # copy to the machine (default: C:\Users\tester\)
#   bash windows/vm/vm.sh get <path> [dest]     # copy from it
#   bash windows/vm/vm.sh screen [file.png]     # what is on its screen now (default: /tmp/typedup-vm.png)
#   bash windows/vm/vm.sh click X Y             # a click at X,Y of that picture (rclick: the right button)
#   bash windows/vm/vm.sh type "text"           # keystrokes
#
set -euo pipefail
NAME="TypedUp Windows"
STATE="$HOME/.typedup-vm"
utm() { osascript -e "tell application \"UTM\" to $1"; }
vm="virtual machine named \"$NAME\""

ip() {
    # The guest agent knows the address once the guest tools are in; IPv4 comes first.
    utm "query ip $vm" 2>/dev/null | tr ',' '\n' | sed 's/^ *//' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1
}
ssh_() {
    local host; host="$(ip)"
    [[ -n "$host" ]] || { echo "no address yet: is the machine up, with its guest tools?" >&2; exit 1; }
    ssh -i "$STATE/id_ed25519" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$STATE/known_hosts" \
        -o ConnectTimeout=10 "tester@$host" "$@"
}

case "${1:-}" in
    start)  utm "start $vm" ;;
    stop)   utm "stop $vm by request" ;;
    ip)     ip ;;
    ssh)    shift; ssh_ "$@" ;;
    sync)   # tar both ends (Windows has tar.exe); build output stays behind on either side
            ssh_ 'New-Item -ItemType Directory -Force -Path C:\Users\tester\typedup | Out-Null'
            COPYFILE_DISABLE=1 tar -C "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)" --exclude 'windows/target' \
                --exclude 'windows/app/src-tauri/gen' -czf - windows | ssh_ 'tar -xzf - -C C:\Users\tester\typedup' ;;
    run)    shift; q="'"; path="${1//$q/$q$q}"; args="${2:-}"; args="${args//$q/$q$q}" # PowerShell: '' inside '…'
            ssh_ "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\Users\\tester\\typedup\\windows\\vm\\run-on-desktop.ps1 -Path '$path'${args:+ -Arguments '$args'}" ;;
    put)    host="$(ip)"; scp -i "$STATE/id_ed25519" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$STATE/known_hosts" "$2" "tester@$host:${3:-}" ;;
    get)    host="$(ip)"; scp -i "$STATE/id_ed25519" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$STATE/known_hosts" "tester@$host:$2" "${3:-.}" ;;
    screen) out="${2:-/tmp/typedup-vm.png}"; utm "capture screen $vm to POSIX file \"$out\""; echo "$out" ;;
    click)  utm "input mouse click $vm at {$2, $3}" ;;
    rclick) utm "input mouse click $vm at {$2, $3} with mouse button right" ;;
    type)   utm "input keystroke $vm text \"$2\"" ;;
    *)      sed -n '3,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
