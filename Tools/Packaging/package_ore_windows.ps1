#requires -Version 7.0
<#
.SYNOPSIS
Package and verify a Windows x64 ORE release build made by build_ore_windows.ps1.
.DESCRIPTION
Sample and ExpectedOutput default to the source tree's Examples/Academy/TA002_IR_Swap.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$BuildDir,
    [string]$OutDir = "$PWD/packages",
    [Parameter(Mandatory)][string]$Version,
    [string]$Sample,
    [string]$ExpectedOutput,
    [double]$Rtol = 1e-6
)
$ErrorActionPreference = 'Stop'
$source = (Get-Content (Join-Path $BuildDir 'CMakeCache.txt') | Where-Object { $_ -like 'CMAKE_HOME_DIRECTORY:INTERNAL=*' }) -replace '^[^=]*=', ''
if (!$Sample) { $Sample = Join-Path $source 'Examples/Academy/TA002_IR_Swap' }
if (!$ExpectedOutput) { $ExpectedOutput = Join-Path $Sample 'ExpectedOutput' }
if (!(Get-Command dumpbin.exe -ErrorAction SilentlyContinue)) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (!$vs) { throw 'Visual Studio C++ tools are required for dependency inspection.' }
    & "$vs/Common7/Tools/Launch-VsDevShell.ps1" -Arch amd64 -HostArch amd64 -SkipAutomaticLocation
}
& python -X utf8 "$PSScriptRoot/package_ore_windows.py" --build-dir $BuildDir --out-dir $OutDir --version $Version --sample $Sample --expected-output $ExpectedOutput --rtol $Rtol
if ($LASTEXITCODE -ne 0) { throw "Windows package verification failed ($LASTEXITCODE)." }
