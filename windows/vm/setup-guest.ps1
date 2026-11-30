# First logon of the Typed Up test machine (windows/vm/make-vm.sh): the UTM guest tools (network
# driver, guest agent), the OpenSSH server with the Mac's key, and a machine that never sleeps.
# A log is left in C:\typedup-setup.log, and C:\typedup-setup.done when it is all through.
$ErrorActionPreference = 'Continue'
Start-Transcript -Path C:\typedup-setup.log -Append
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

# 1. The guest tools, from the drive UTM put them in: virtio drivers (the network among them),
#    the QEMU guest agent (UTM's "query ip", "execute") and SPICE.
$tools = Get-PSDrive -PSProvider FileSystem |
    ForEach-Object { Get-ChildItem -Path $_.Root -Filter 'utm-guest-tools*.exe' -ErrorAction SilentlyContinue } |
    Select-Object -First 1
if ($tools) {
    Write-Output "guest tools: $($tools.FullName)"
    Start-Process -FilePath $tools.FullName -ArgumentList '/S' -Wait
} else {
    Write-Output 'guest tools: not found on any drive'
}

# 2. Network, before anything that needs it.
for ($i = 0; $i -lt 60; $i++) {
    if (Test-Connection -ComputerName 1.1.1.1 -Count 1 -Quiet) { break }
    Start-Sleep -Seconds 5
}

# 3. OpenSSH server: the Mac drives this machine over SSH with its own key (no password over the wire).
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
if (-not (Get-NetFirewallRule -Name sshd -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name sshd -DisplayName 'OpenSSH Server' -Protocol TCP -LocalPort 22 -Direction Inbound -Action Allow
}
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -PropertyType String -Force `
    -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
Copy-Item -Path (Join-Path $here 'authorized_keys') -Destination $keys -Force
icacls $keys /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F'
# Key only: the first value wins in sshd_config, so these lines go on top.
$conf = 'C:\ProgramData\ssh\sshd_config'
Set-Content -Path $conf -Value (@('PasswordAuthentication no', 'KbdInteractiveAuthentication no') + (Get-Content $conf)) -Encoding ascii
Restart-Service sshd

# 4. A test machine never sleeps, never locks.
powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0
reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Personalization' /v NoLockScreen /t REG_DWORD /d 1 /f

# The answer file Windows was set up from carries the account's password.
Remove-Item -Path C:\Windows\Panther\unattend.xml -Force -ErrorAction SilentlyContinue

New-Item -Path C:\typedup-setup.done -ItemType File -Force | Out-Null
Stop-Transcript
