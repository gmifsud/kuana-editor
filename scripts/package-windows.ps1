<#
.SYNOPSIS
  Builds Kuana for Windows and packages it as a portable .zip and an Inno Setup installer.

.DESCRIPTION
  Does locally what the `windows` job in .github/workflows/release.yml does:
    1. cargo build for the chosen target (default: this machine's architecture)
    2. dist\kuana-<version>-windows-<arch>.zip          (kuana.exe + licenses)
    3. dist\Kuana-<version>-windows-<arch>-setup.exe    (scripts\kuana.iss, per-user, no admin prompt)

  Prerequisites: Rust 1.94 with the MSVC toolchain, cmake (wasmtime needs it) and, for the installer,
  Inno Setup 6 (https://jrsoftware.org/isinfo.php, or `winget install JRSoftware.InnoSetup`).

.PARAMETER Profile
  Cargo profile: "dist" (release's settings plus thin LTO, what releases use; slow) or "release" (quicker).

.PARAMETER Arch
  "x86_64" or "aarch64". Defaults to the architecture of this machine.

.PARAMETER Version
  Version stamped on the file names and the installer. Defaults to the one in Cargo.toml.

.PARAMETER SkipBuild
  Package the binary already in target\ without running cargo.

.PARAMETER SkipInstaller
  Make only the zip (no Inno Setup needed).

.PARAMETER IsccPath
  Full path to ISCC.exe when Inno Setup isn't in a standard place (e.g. installed on another drive).
  The ISCC_PATH environment variable does the same.

.EXAMPLE
  .\scripts\package-windows.ps1
  .\scripts\package-windows.ps1 -Profile release -SkipInstaller
#>
[CmdletBinding()]
param(
    [ValidateSet("dist", "release")][string]$Profile = "dist",
    [ValidateSet("x86_64", "aarch64")][string]$Arch,
    [string]$Version,
    [switch]$SkipBuild,
    [switch]$SkipInstaller,
    [string]$IsccPath
)

$ErrorActionPreference = "Stop"

# Runs a native command and stops on a non-zero exit, which $ErrorActionPreference doesn't catch.
function Invoke-Native {
    param([string]$Program, [string[]]$Arguments)
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program failed with exit code $LASTEXITCODE" }
}

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

if (-not $Arch) {
    $Arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "aarch64" } else { "x86_64" }
}
$target = "$Arch-pc-windows-msvc"
# Inno Setup's name for the architecture (kuana.iss: ArchitecturesAllowed).
$installerArch = if ($Arch -eq "aarch64") { "arm64" } else { "x64compatible" }

if (-not $Version) {
    $line = Select-String -Path "Cargo.toml" -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1
    if (-not $line) { throw "No version found in Cargo.toml; pass -Version." }
    $Version = $line.Matches[0].Groups[1].Value
}

Write-Host "Kuana $Version for $target ($Profile profile)" -ForegroundColor Cyan

# 1. Build ------------------------------------------------------------------------------------
if (-not $SkipBuild) {
    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) { throw "cargo isn't on PATH; install Rust from https://rustup.rs." }
    if (-not (Get-Command cmake -ErrorAction SilentlyContinue)) { throw "cmake isn't on PATH; wasmtime's build needs it." }
    # `rustup target add` is a no-op when the target is there; it makes a cross build work.
    if (Get-Command rustup -ErrorAction SilentlyContinue) {
        Invoke-Native rustup @("target", "add", $target)
    }
    Invoke-Native cargo @("build", "--profile", $Profile, "--locked", "--target", $target)
}

# `dist` and `release` are both directory names under target\<triple>\.
$buildDir = Join-Path $root "target\$target\$Profile"
$exe = Join-Path $buildDir "kuana.exe"
if (-not (Test-Path $exe)) { throw "$exe not found; run without -SkipBuild." }

# 2. Portable zip -----------------------------------------------------------------------------
$dist = Join-Path $root "dist"
New-Item -ItemType Directory -Force -Path $dist | Out-Null

$staging = Join-Path ([System.IO.Path]::GetTempPath()) "kuana-pkg-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Force -Path $staging | Out-Null
try {
    Copy-Item $exe $staging
    Copy-Item "LICENSE-MIT", "LICENSE-APACHE" $staging
    Copy-Item "assets\fonts\OFL.txt" (Join-Path $staging "Vidaloka-OFL.txt")
    Copy-Item "assets\fonts\JetBrainsMono-OFL.txt" $staging

    $zip = Join-Path $dist "kuana-$Version-windows-$Arch.zip"
    if (Test-Path $zip) { Remove-Item $zip }
    Compress-Archive -Path (Join-Path $staging "*") -DestinationPath $zip
    Write-Host "Zip:       $zip" -ForegroundColor Green
}
finally {
    Remove-Item -Recurse -Force $staging -ErrorAction SilentlyContinue
}

# 3. Installer --------------------------------------------------------------------------------
if (-not $SkipInstaller) {
    $iscc = @(
        $IsccPath,
        $env:ISCC_PATH,
        (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source,
        "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
        "$env:ProgramFiles\Inno Setup 6\ISCC.exe",
        "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
    ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

    if (-not $iscc) {
        Write-Warning "Inno Setup 6 not found, so no installer was made. Install it with:"
        Write-Warning "  winget install JRSoftware.InnoSetup"
        Write-Warning "or pass -SkipInstaller to silence this."
        exit 0
    }

    # kuana.iss resolves /DSource relative to the script's own folder (scripts\).
    $source = "..\target\$target\$Profile"
    Invoke-Native $iscc @(
        "/DVersion=$Version", "/DArch=$Arch", "/DArchitectures=$installerArch",
        "/DSource=$source", (Join-Path $root "scripts\kuana.iss")
    )
    Write-Host "Installer: $(Join-Path $dist "Kuana-$Version-windows-$Arch-setup.exe")" -ForegroundColor Green
}
