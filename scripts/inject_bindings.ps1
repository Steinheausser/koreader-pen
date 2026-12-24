<#
.SYNOPSIS
    Puts the Boox pen bindings (boox_android_bindings.lua) into android.lua.

.DESCRIPTION
    Replaces the block of an earlier run, also one from before the BEGIN/END
    markers existed. Writes the file only when something changed.
    Called by fetch_upstream_koreader.ps1 and build_apk.ps1.

.PARAMETER AndroidLua
    The file to change. Default: android-launcher\assets\android.lua
#>

param(
    [string]$AndroidLua = ""
)

$ErrorActionPreference = "Stop"

if (-not $AndroidLua) {
    $AndroidLua = Join-Path (Split-Path -Parent $PSScriptRoot) "android-launcher\assets\android.lua"
}
if (-not (Test-Path -LiteralPath $AndroidLua)) {
    throw "$AndroidLua is missing. Run scripts\fetch_upstream_koreader.ps1 first."
}
# .NET resolves relative paths against the process folder, not the PowerShell one
$AndroidLua = (Resolve-Path -LiteralPath $AndroidLua).ProviderPath

$Original = [System.IO.File]::ReadAllText($AndroidLua)
$Block = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "boox_android_bindings.lua"))
$Eol = if ($Original.Contains("`r`n")) { "`r`n" } else { "`n" }
$Content = $Original.Replace("`r`n", "`n")
$Block = $Block.Replace("`r`n", "`n").TrimEnd() + "`n`n"

# Remove what an earlier run left
$Marked = '(?ms)^[ \t]*-- BEGIN BOOX PEN BINDINGS.*?-- END BOOX PEN BINDINGS[ \t]*\n\n?'
$Legacy = '(?ms)^[ \t]*-- Onyx Boox low-latency stylus bridge\n.*?^    android\.booxClearStrokes = function\(\)\n.*?^    end\n\n?'
$Content = [regex]::Replace($Content, $Marked, '')
$Content = [regex]::Replace($Content, $Legacy, '')
if ($Content.Contains("android.boox")) {
    throw "$AndroidLua still has boox functions outside the known blocks. Restore the original file and try again."
}

# The plugin needs the module as a global too
$Register = "    package.loaded.android = android`n"
if ([regex]::Matches($Content, [regex]::Escape($Register)).Count -ne 1) {
    throw "Cannot find 'package.loaded.android = android' in $AndroidLua. KOReader changed the file: adapt scripts\inject_bindings.ps1."
}
if (-not $Content.Contains("_G.android = android")) {
    $Content = $Content.Replace($Register, $Register + "    _G.android = android`n")
}

# The block goes before the line that registers the module, or its comment
$At = $Content.IndexOf($Register)
$Comment = "    -- register the `"android`" module (ourself)`n"
if ($At -ge $Comment.Length -and $Content.Substring($At - $Comment.Length, $Comment.Length) -eq $Comment) {
    $At -= $Comment.Length
}
$Content = $Content.Insert($At, $Block).Replace("`n", $Eol)

if ($Content -ceq $Original) {
    Write-Host "[*] Boox pen bindings in android.lua are up to date" -ForegroundColor Green
} else {
    [System.IO.File]::WriteAllText($AndroidLua, $Content, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[*] Boox pen bindings written to android.lua" -ForegroundColor Green
}
