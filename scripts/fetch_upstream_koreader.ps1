<#
.SYNOPSIS
    Takes the assets and native libraries out of an official KOReader Android
    ARM64 APK and puts them into android-launcher.

.DESCRIPTION
    Uses the newest release on GitHub. An APK of that version that is already in
    the project folder is not downloaded again. Without a connection, the newest
    APK in the project folder is used.

.PARAMETER ApkPath
    Use this APK file instead.

.PARAMETER Offline
    Do not ask GitHub; use the newest APK in the project folder.

.EXAMPLE
    .\scripts\fetch_upstream_koreader.ps1
    .\scripts\fetch_upstream_koreader.ps1 -Offline
    .\scripts\fetch_upstream_koreader.ps1 -ApkPath "C:\Downloads\koreader-android-arm64-v2026.08.apk"
#>

param(
    [string]$ApkPath = "",
    [switch]$Offline
)

$ErrorActionPreference = "Stop"
# The progress bar makes downloads in Windows PowerShell 5.1 many times slower
$ProgressPreference = "SilentlyContinue"

$Root = Split-Path -Parent $PSScriptRoot
$LauncherDir = Join-Path $Root "android-launcher"
$AssetsDir = Join-Path $LauncherDir "assets"
$LibsDir = Join-Path $LauncherDir "libs\arm64-v8a"
$TempDir = Join-Path $Root "temp_apk_extract"
$NamePattern = '^koreader-android-arm64-v(\d+(\.\d+)+)\.apk$'

function Get-NewestLocalApk {
    Get-ChildItem -LiteralPath $Root -File |
        Where-Object { $_.Name -match $NamePattern } |
        Sort-Object { [version]([regex]::Match($_.Name, $NamePattern).Groups[1].Value) } -Descending |
        Select-Object -First 1
}

# Returns the path of the newest release, downloaded if necessary
function Get-LatestRelease {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $Headers = @{ "User-Agent" = "PowerShell" }

    Write-Host "[*] Asking GitHub for the newest KOReader release..." -ForegroundColor Yellow
    $Release = Invoke-RestMethod -UseBasicParsing -Headers $Headers -TimeoutSec 30 `
        -Uri "https://api.github.com/repos/koreader/koreader/releases/latest"
    $Asset = $Release.assets | Where-Object { $_.name -match $NamePattern } | Select-Object -First 1
    if (-not $Asset) { throw "release $($Release.tag_name) has no koreader-android-arm64 APK" }

    $Target = Join-Path $Root $Asset.name
    if ((Test-Path -LiteralPath $Target) -and (Get-Item -LiteralPath $Target).Length -eq $Asset.size) {
        Write-Host "[*] $($Asset.name) is the newest release and already here" -ForegroundColor Green
        return $Target
    }

    Write-Host "[*] Downloading $($Asset.name) ($([math]::Round($Asset.size / 1MB, 1)) MB)..." -ForegroundColor Yellow
    # Under another name until complete, so that a broken download is never used
    $Part = "$Target.part"
    try {
        Invoke-WebRequest -UseBasicParsing -Headers $Headers -Uri $Asset.browser_download_url -OutFile $Part
        if ((Get-Item -LiteralPath $Part).Length -ne $Asset.size) { throw "the download is incomplete" }
        if ("$($Asset.digest)" -match '^sha256:([0-9a-f]{64})$') {
            $Expected = $Matches[1]
            if ((Get-FileHash -LiteralPath $Part -Algorithm SHA256).Hash -ne $Expected) {
                throw "the checksum of the download is wrong"
            }
        }
        Move-Item -LiteralPath $Part -Destination $Target -Force
    } finally {
        if (Test-Path -LiteralPath $Part) { Remove-Item -LiteralPath $Part -Force }
    }
    return $Target
}

# Unpacks the needed folders only: names under res/ can differ in upper and
# lower case alone, which Windows cannot store side by side.
function Expand-ApkFolders([string]$Apk, [string]$Destination, [string[]]$Prefixes) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Base = [System.IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'
    $Zip = [System.IO.Compression.ZipFile]::OpenRead($Apk)
    try {
        foreach ($Entry in $Zip.Entries) {
            $Name = $Entry.FullName
            if ($Name.EndsWith("/")) { continue }
            if (-not ($Prefixes | Where-Object { $Name.StartsWith($_) })) { continue }
            $File = [System.IO.Path]::GetFullPath((Join-Path $Base $Name))
            if (-not $File.StartsWith($Base)) { throw "unexpected path in the APK: $Name" }
            [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $File))
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($Entry, $File, $true)
        }
    } finally {
        $Zip.Dispose()
    }
}

Write-Host "=== KOReader assets and libraries ===" -ForegroundColor Cyan

if ($ApkPath) {
    if (-not (Test-Path -LiteralPath $ApkPath -PathType Leaf)) { throw "There is no APK at $ApkPath" }
    $ApkPath = (Resolve-Path -LiteralPath $ApkPath).ProviderPath
} else {
    if (-not $Offline) {
        try {
            $ApkPath = Get-LatestRelease
        } catch {
            Write-Warning "Could not get the newest release: $($_.Exception.Message)"
        }
    }
    if (-not $ApkPath) {
        $Local = Get-NewestLocalApk
        if (-not $Local) {
            throw "No KOReader APK. Connect to the internet, or put koreader-android-arm64-v*.apk into $Root, or use -ApkPath."
        }
        $ApkPath = $Local.FullName
        Write-Warning "Using the local $($Local.Name). It may not be the newest release."
    }
}
Write-Host "[*] Using $ApkPath" -ForegroundColor Green

try {
    if (Test-Path -LiteralPath $TempDir) { Remove-Item -LiteralPath $TempDir -Recurse -Force }
    Write-Host "[*] Extracting..." -ForegroundColor Yellow
    Expand-ApkFolders $ApkPath $TempDir @("assets/", "lib/arm64-v8a/")

    $NewAssets = Join-Path $TempDir "assets"
    $NewLibs = Join-Path $TempDir "lib\arm64-v8a"
    foreach ($Needed in "android.lua", "module\koreader.7z", "module\version.txt") {
        if (-not (Test-Path -LiteralPath (Join-Path $NewAssets $Needed))) {
            throw "$ApkPath has no assets\$Needed. Is it a KOReader ARM64 APK?"
        }
    }
    if (-not (Test-Path -LiteralPath $NewLibs)) { throw "$ApkPath has no lib\arm64-v8a. Is it the ARM64 APK?" }

    # Bindings first: if KOReader's file no longer fits, nothing has changed yet
    & (Join-Path $PSScriptRoot "inject_bindings.ps1") -AndroidLua (Join-Path $NewAssets "android.lua")

    # These two folders come from the APK only; nothing old may stay in them
    $Module = Join-Path $AssetsDir "module"
    foreach ($Old in $Module, $LibsDir) {
        if (Test-Path -LiteralPath $Old) { Remove-Item -LiteralPath $Old -Recurse -Force }
    }
    [void](New-Item -ItemType Directory -Force -Path $AssetsDir, $LibsDir)
    Get-ChildItem -LiteralPath $NewAssets -Force | Copy-Item -Destination $AssetsDir -Recurse -Force
    Get-ChildItem -LiteralPath $NewLibs -Force | Copy-Item -Destination $LibsDir -Recurse -Force
} finally {
    if (Test-Path -LiteralPath $TempDir) { Remove-Item -LiteralPath $TempDir -Recurse -Force }
}

$Version = Get-Content -LiteralPath (Join-Path $AssetsDir "module\version.txt") -TotalCount 1
Write-Host "[*] KOReader $Version is ready. Next: scripts\build_apk.ps1" -ForegroundColor Green
