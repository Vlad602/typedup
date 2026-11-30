# Starts a program on the signed-in user's desktop (bash windows/vm/vm.sh run <path> [args]).
# Started straight from SSH it would run on no one's desktop, its windows never shown; a scheduled
# task in the user's interactive session shows them — and without administrator rights, as a
# colleague would run it.
param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$Arguments = ''
)
$ErrorActionPreference = 'Stop'
$name = 'TypedUpRunOnDesktop'
$action = if ($Arguments) { New-ScheduledTaskAction -Execute $Path -Argument $Arguments } else { New-ScheduledTaskAction -Execute $Path }
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
# Parallel: the app started last time is still running, and a second launch is what is being checked.
$settings = New-ScheduledTaskSettingsSet -MultipleInstances Parallel
Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $name
Start-Sleep -Seconds 3
$info = Get-ScheduledTaskInfo -TaskName $name
Write-Output "started: $Path (task result $($info.LastTaskResult))"
