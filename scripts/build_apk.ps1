<#
.SYNOPSIS
    Builds the KOReader APK with the Onyx Boox pen bridge and the pen plugin.

.DESCRIPTION
    Copies plugins\ into the APK assets (without tests\), updates the pen
    bindings in android.lua and runs Gradle. The APK goes to output\; the one
    from the build before is kept as *.prev.apk.

.PARAMETER BuildType
    "Debug" (default) or "Release". A Release APK is not signed.

.PARAMETER JavaHome
    JDK folder to use. Without it the script looks for an installed JDK 17 to 21.

.PARAMETER MaxWorkers
    Number of parallel Gradle workers. 0 (default) lets Gradle decide.

.PARAMETER LowPriority
    Run the build at below-normal priority.
#>

param(
    [ValidateSet("Debug", "Release")]
    [string]$BuildType = "Debug",
    [string]$JavaHome = "",
    [int]$MaxWorkers = 0,
    [switch]$LowPriority
)

$ErrorActionPreference = "Stop"

$Root = Split-Path -Parent $PSScriptRoot
$LauncherDir = Join-Path $Root "android-launcher"
$AssetsDir = Join-Path $LauncherDir "assets"
$OutputDir = Join-Path $Root "output"

# The Android Gradle plugin 8.4 needs at least JDK 17; Gradle 8.6 runs on 21 at most
$MinJava = 17
$MaxJava = 21

# Major version of the JDK in a folder; 0 when it is not a complete JDK
function Get-JdkMajor([string]$Folder) {
    if (-not $Folder) { return 0 }
    foreach ($Needed in "release", "bin\java.exe", "bin\javac.exe", "bin\jlink.exe") {
        if (-not (Test-Path -LiteralPath (Join-Path $Folder $Needed))) { return 0 }
    }
    $Line = Get-Content -LiteralPath (Join-Path $Folder "release") |
        Where-Object { $_ -match '^JAVA_VERSION=' } | Select-Object -First 1
    if ("$Line" -match '"(1\.)?(\d+)') { return [int]$Matches[2] }
    return 0
}

function Find-Jdk {
    if ($JavaHome) {
        $Major = Get-JdkMajor $JavaHome
        if ($Major -lt $MinJava -or $Major -gt $MaxJava) {
            throw "-JavaHome '$JavaHome' is not a JDK $MinJava to $MaxJava."
        }
        return $JavaHome
    }

    $Candidates = @($env:JAVA_HOME)
    $Candidates += Get-Command java.exe -All -CommandType Application -ErrorAction SilentlyContinue |
        ForEach-Object { Split-Path -Parent (Split-Path -Parent $_.Path) }
    $Patterns = @()
    foreach ($Base in $env:ProgramFiles, "$env:LOCALAPPDATA\Programs") {
        if (-not $Base) { continue }
        $Patterns += "$Base\Android\Android Studio*\jbr", "$Base\Android\openjdk\*"
        foreach ($Vendor in "Eclipse Adoptium", "Java", "Microsoft", "Zulu", "Amazon Corretto", "BellSoft", "OpenJDK") {
            $Patterns += "$Base\$Vendor\*"
        }
    }
    $Patterns += "$env:USERPROFILE\scoop\apps\*jdk*\current", "$env:USERPROFILE\.jdks\*", "$env:USERPROFILE\.gradle\jdks\*"
    $Candidates += Get-Item -Path $Patterns -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }

    $Rejected = @()
    foreach ($Candidate in ($Candidates | Where-Object { $_ } | Select-Object -Unique)) {
        $Major = Get-JdkMajor $Candidate
        if ($Major -ge $MinJava -and $Major -le $MaxJava) { return $Candidate }
        if ($Major) { $Rejected += "  JDK $Major in $Candidate" }
    }
    $Message = "No JDK $MinJava to $MaxJava found. Install one (for example Temurin 21) or use -JavaHome."
    if ($Rejected) { $Message += "`nFound, but not usable:`n" + ($Rejected -join "`n") }
    throw $Message
}

function Find-AndroidSdk {
    $Candidates = $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, "$env:LOCALAPPDATA\Android\Sdk",
        "${env:ProgramFiles(x86)}\Android\android-sdk", "$env:ProgramFiles\Android\android-sdk"
    foreach ($Candidate in $Candidates) {
        if ($Candidate -and (Test-Path -LiteralPath (Join-Path $Candidate "platforms"))) { return $Candidate }
    }
    throw "No Android SDK found. Install it with Android Studio or set ANDROID_HOME."
}

# Makes assets\plugins an exact copy of plugins\, without the tests folders
function Copy-Plugins {
    $Source = Join-Path $Root "plugins"
    $Target = Join-Path $AssetsDir "plugins"
    if (-not (Test-Path -LiteralPath (Join-Path $Source "boox_pen.koplugin\main.lua"))) {
        throw "plugins\boox_pen.koplugin\main.lua is missing."
    }
    if (Test-Path -LiteralPath $Target) { Remove-Item -LiteralPath $Target -Recurse -Force }
    $Count = 0
    foreach ($File in Get-ChildItem -LiteralPath $Source -Recurse -File) {
        $Relative = $File.FullName.Substring($Source.Length + 1)
        if ((Split-Path -Parent $Relative) -split '\\' -contains "tests") { continue }
        $Copy = Join-Path $Target $Relative
        [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $Copy))
        Copy-Item -LiteralPath $File.FullName -Destination $Copy
        $Count++
    }
    Write-Host "[*] Copied $Count plugin files into the assets" -ForegroundColor Green
}

Write-Host "=== KOReader with Boox pen support: $BuildType, ARM64 ===" -ForegroundColor Cyan

$Jdk = Find-Jdk
Write-Host "[*] JDK $(Get-JdkMajor $Jdk): $Jdk" -ForegroundColor Green
$Sdk = Find-AndroidSdk
Write-Host "[*] Android SDK: $Sdk" -ForegroundColor Green

foreach ($Needed in "assets\android.lua", "assets\module\koreader.7z", "assets\module\version.txt", "libs\arm64-v8a") {
    if (-not (Test-Path -LiteralPath (Join-Path $LauncherDir $Needed))) {
        throw "android-launcher\$Needed is missing. Run scripts\fetch_upstream_koreader.ps1 first."
    }
}

Copy-Plugins
& (Join-Path $PSScriptRoot "inject_bindings.ps1")

# Properties files take forward slashes, and "\" is their escape character.
# ISO-8859-1 is what Java reads them as.
[System.IO.File]::WriteAllText((Join-Path $LauncherDir "local.properties"),
    "sdk.dir=$($Sdk.Replace('\', '/'))`n", [System.Text.Encoding]::GetEncoding(28591))

$Task = "assembleArm64Rocks$BuildType"
$ApkDir = Join-Path $LauncherDir "app\build\outputs\apk\arm64Rocks\$($BuildType.ToLower())"
# An APK of an earlier build must not be taken for the new one
if (Test-Path -LiteralPath $ApkDir) { Remove-Item -LiteralPath $ApkDir -Recurse -Force }

# The wrapper jar is called directly: gradlew.bat breaks when the path contains "&"
$GradleArgs = @("-cp", "gradle\wrapper\gradle-wrapper.jar", "org.gradle.wrapper.GradleWrapperMain", $Task, "--stacktrace")
if ($MaxWorkers -gt 0) { $GradleArgs += "--max-workers=$MaxWorkers" }
if ($LowPriority) { $GradleArgs += "--priority=low" }

$Self = Get-Process -Id $PID
$OldPriority = $Self.PriorityClass
$OldEnv = $env:JAVA_HOME, $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT
Push-Location -LiteralPath $LauncherDir
try {
    $env:JAVA_HOME = $Jdk
    $env:ANDROID_HOME = $Sdk
    $env:ANDROID_SDK_ROOT = $Sdk
    # Inherited by the processes started from here
    if ($LowPriority) { $Self.PriorityClass = "BelowNormal" }

    Write-Host "[*] Running Gradle task $Task..." -ForegroundColor Yellow
    # Gradle writes warnings to stderr; with "Stop", Windows PowerShell 5.1
    # takes those for errors when the output of this script is redirected
    $ErrorActionPreference = "Continue"
    & (Join-Path $Jdk "bin\java.exe") $GradleArgs
    $ExitCode = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
    if ($ExitCode -ne 0) { throw "The Gradle build failed with exit code $ExitCode" }
} finally {
    Pop-Location
    $env:JAVA_HOME, $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT = $OldEnv
    if ($LowPriority) { $Self.PriorityClass = $OldPriority }
}

$Built = Get-ChildItem -Path $ApkDir -Filter "*.apk" -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $Built) { throw "Gradle finished, but there is no APK in $ApkDir" }

[void](New-Item -ItemType Directory -Force -Path $OutputDir)
$Final = Join-Path $OutputDir "KOReader-Boox-Stylus-$BuildType.apk"
if (Test-Path -LiteralPath $Final) {
    Move-Item -LiteralPath $Final -Destination (Join-Path $OutputDir "KOReader-Boox-Stylus-$BuildType.prev.apk") -Force
}
Copy-Item -LiteralPath $Built.FullName -Destination $Final

Write-Host "[*] Built $Final" -ForegroundColor Green
if ($BuildType -eq "Release") {
    Write-Warning "This APK is not signed. Sign it with apksigner before installing it."
} else {
    Write-Host "    Install it with: adb install -r `"$Final`""
}
