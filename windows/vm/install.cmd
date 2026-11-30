@echo off
rem Typed Up test machine: Windows put on the disk by DISM, from Setup's command prompt (Shift+F10).
rem Windows 11's new Setup ignores autounattend.xml on another disc, so it is not used at all:
rem the disk is partitioned here, the image applied, the boot files written, and the answer file
rem goes to Panther, where the first boot reads it (account, autologon, setup-guest.ps1).
setlocal
set SRC=
set ME=
for %%d in (C D E F G H I J K) do if exist %%d:\sources\install.wim set SRC=%%d:\sources\install.wim
for %%d in (C D E F G H I J K) do if exist %%d:\install.cmd set ME=%%d:
if "%SRC%"=="" (echo no install.wim on any drive & exit /b 1)
echo image: %SRC%   answers: %ME%

(
echo select disk 0
echo clean
echo convert gpt
echo create partition efi size=260
echo format quick fs=fat32 label=System
echo assign letter=S
echo create partition msr size=16
echo create partition primary
echo format quick fs=ntfs label=Windows
echo assign letter=W
) > X:\typedup-parts.txt
diskpart /s X:\typedup-parts.txt || (echo diskpart failed & exit /b 1)

dism /Apply-Image /ImageFile:%SRC% /Name:"Windows 11 Pro" /ApplyDir:W:\ || (echo dism failed & exit /b 1)
bcdboot W:\Windows /s S: /f UEFI || (echo bcdboot failed & exit /b 1)
mkdir W:\Windows\Panther 2>nul
copy /y %ME%\autounattend.xml W:\Windows\Panther\unattend.xml || (echo copy failed & exit /b 1)
echo applied; restarting into Windows
wpeutil reboot
