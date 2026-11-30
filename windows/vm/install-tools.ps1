# What the Windows test machine needs to build and test Typed Up (run in it, as tester, over SSH):
#
#   bash windows/vm/vm.sh put windows/vm/install-tools.ps1
#   bash windows/vm/vm.sh ssh 'powershell -ExecutionPolicy Bypass -File install-tools.ps1'
#
# VB-CABLE (virtual speakers + microphone: the machine's own sound is unreliable on Arm64), the
# Visual Studio C++ Build Tools (MSVC for Arm64 and x64, the Windows SDK, clang), CMake and Ninja
# (whisper.cpp), Rust, and the Tauri CLI. Everything from its maker's site. Takes 20–40 minutes; safe to run again.
# A log is left in C:\typedup-tools.log.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Start-Transcript -Path C:\typedup-tools.log -Append
$work = Join-Path $env:TEMP 'typedup-tools'
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Get-File($url, $name) {
    $path = Join-Path $work $name
    if (-not (Test-Path $path)) { Invoke-WebRequest -Uri $url -OutFile $path -UseBasicParsing }
    Get-Item $path
}

# 1. VB-CABLE. The setup asks Windows Security about the publisher; trusting VB-Audio's certificate
#    first (taken from the driver's own catalog) lets the silent install through.
if (-not (Get-PnpDevice -FriendlyName 'CABLE*' -ErrorAction SilentlyContinue)) {
    $zip = Get-File 'https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack45.zip' 'vbcable.zip'
    $dir = Join-Path $work 'vbcable'
    Expand-Archive -Path $zip -DestinationPath $dir -Force
    # Only VB-Audio's own, validly signed: some catalogs are signed by Microsoft's driver publisher,
    # and trusting that one would let any such driver in without asking.
    Get-ChildItem $dir -Filter *.cat -Recurse | ForEach-Object {
        $sig = Get-AuthenticodeSignature $_.FullName
        $cert = $sig.SignerCertificate
        if ($sig.Status -eq 'Valid' -and $cert.Subject -like 'CN=Vincent Burel,*') {
            $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('TrustedPublisher', 'LocalMachine')
            $store.Open('ReadWrite'); $store.Add($cert); $store.Close()
        }
    }
    # One setup for both: on Arm64 the x64 one runs emulated and puts in the Arm64 driver
    # (vbaudio_cable64arm_win10.sys) that comes in the same pack.
    Start-Process -FilePath (Join-Path $dir 'VBCABLE_Setup_x64.exe') -ArgumentList '-i', '-h' -Wait
    Write-Output "VB-CABLE: $((Get-PnpDevice -FriendlyName 'CABLE*' -ErrorAction SilentlyContinue).FriendlyName -join ', ')"
} else { Write-Output 'VB-CABLE: there' }

# 2. C++ Build Tools: MSVC for Arm64 and x64, Windows 11 SDK, CMake + Ninja, clang (libclang for bindgen).
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$haveVC = (Test-Path $vswhere) -and (& $vswhere -products * -requires Microsoft.VisualStudio.Component.VC.Tools.ARM64 -property installationPath)
if (-not $haveVC) {
    $bt = Get-File 'https://aka.ms/vs/17/release/vs_BuildTools.exe' 'vs_BuildTools.exe'
    $components = @(
        'Microsoft.VisualStudio.Workload.VCTools',
        'Microsoft.VisualStudio.Component.VC.Tools.ARM64',
        'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
        'Microsoft.VisualStudio.Component.Windows11SDK.26100',
        'Microsoft.VisualStudio.Component.VC.CMake.Project',
        'Microsoft.VisualStudio.Component.VC.Llvm.Clang'
    )
    $args = @('--quiet', '--wait', '--norestart', '--nocache') + ($components | ForEach-Object { '--add', $_ })
    $p = Start-Process -FilePath $bt -ArgumentList $args -Wait -PassThru
    # 3010: done, a restart is wanted (not needed for building).
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "Build Tools: exit $($p.ExitCode)" }
    Write-Output "Build Tools: exit $($p.ExitCode)"
} else { Write-Output 'Build Tools: there' }

# clang from the Build Tools on PATH (for good, for the user): on Arm64 some crates (ring) build
# their C with clang, and bindgen (whisper.cpp's bindings) needs libclang.
$vs = & $vswhere -products * -latest -property installationPath
$llvm = Join-Path $vs ("VC\Tools\Llvm\{0}\bin" -f $(if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'ARM64' } else { 'x64' }))
if (-not (Test-Path (Join-Path $llvm 'clang.exe'))) { throw "no clang in $llvm" }
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if ($userPath -notlike "*$llvm*") { [Environment]::SetEnvironmentVariable('Path', "$llvm;$userPath", 'User') }
[Environment]::SetEnvironmentVariable('LIBCLANG_PATH', $llvm, 'User')
$env:Path = "$llvm;$env:Path"; $env:LIBCLANG_PATH = $llvm
Write-Output "clang: $llvm"

# CMake (whisper.cpp is built with it): the Build Tools' own is not put in on Arm64. Kitware's zip,
# checked against the hash Kitware publishes with that release.
$cmakeDir = Join-Path $env:LOCALAPPDATA 'cmake'
if (-not (Test-Path (Join-Path $cmakeDir 'bin\cmake.exe'))) {
    $arch, $hash = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64', '01a3c1c619b882973feade8a4fcd2c798269827bf4f7cf6d9b12fc200bb41bfa' }
                   else { 'x86_64', 'd33720a4e03114ae7c964c184e88f68a640be419f973bf4fb685f0900d1864ee' }
    $zip = Get-File "https://github.com/Kitware/CMake/releases/download/v4.2.8/cmake-4.2.8-windows-$arch.zip" 'cmake.zip'
    if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $hash) { Remove-Item $zip; throw 'CMake: the download does not match its hash' }
    Expand-Archive -Path $zip -DestinationPath $work -Force
    Move-Item (Join-Path $work "cmake-4.2.8-windows-$arch") $cmakeDir
}
# Ninja: whisper.cpp for Arm64 is built by clang-cl under Ninja (windows/.cargo/config.toml).
$ninjaDir = Join-Path $env:LOCALAPPDATA 'ninja'
if (-not (Test-Path (Join-Path $ninjaDir 'ninja.exe'))) {
    $name, $hash = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'ninja-winarm64.zip', 'e52f0bdef9dfb1003229dbd6508a508c4073fd017247002adc66e5e806cb0391' }
                   else { 'ninja-win.zip', '07fc8261b42b20e71d1720b39068c2e14ffcee6396b76fb7a795fb460b78dc65' }
    $zip = Get-File "https://github.com/ninja-build/ninja/releases/download/v1.13.2/$name" $name
    if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $hash) { Remove-Item $zip; throw 'Ninja: the download does not match its hash' }
    Expand-Archive -Path $zip -DestinationPath $ninjaDir -Force
}
$cmakeBin = Join-Path $cmakeDir 'bin'
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
foreach ($dir in $cmakeBin, $ninjaDir) {
    if ($userPath -notlike "*$dir*") { $userPath = "$dir;$userPath" }
    $env:Path = "$dir;$env:Path"
}
[Environment]::SetEnvironmentVariable('Path', $userPath, 'User')
& cmake --version | Select-Object -First 1
& ninja --version

# 3. Rust, for this machine (aarch64) and for colleagues' (x86_64).
$cargo = Join-Path $env:USERPROFILE '.cargo\bin'
if (-not (Test-Path (Join-Path $cargo 'cargo.exe'))) {
    $rustup = Get-File 'https://win.rustup.rs/aarch64' 'rustup-init.exe'
    Start-Process -FilePath $rustup -ArgumentList '-y', '--default-toolchain', 'stable', '--profile', 'minimal' -Wait
}
$env:Path = "$cargo;$env:Path"
& rustup target add x86_64-pc-windows-msvc aarch64-pc-windows-msvc
& rustc --version

# 4. Tauri CLI (cargo tauri …): built from source, a few minutes.
if (-not (Test-Path (Join-Path $cargo 'cargo-tauri.exe'))) { & cargo install tauri-cli --version '^2' --locked }
& cargo tauri --version

New-Item -Path C:\typedup-tools.done -ItemType File -Force | Out-Null
Stop-Transcript
