# Builds plugins\boox_pen.koplugin\backends\x1pen.dex. Runs the logic tests first.
#   .\build.ps1
$ErrorActionPreference = "Stop"

$Root = $PSScriptRoot
$Out = Join-Path $Root "build"
$Dex = Join-Path $Root "..\plugins\boox_pen.koplugin\backends\x1pen.dex"
$Sdk = Join-Path $env:LOCALAPPDATA "Android\Sdk"
$Tools = Join-Path $Sdk "build-tools\36.0.0"
$AndroidJar = Join-Path $Sdk "platforms\android-30\android.jar"

function Run([string]$what, [scriptblock]$cmd) {
    & $cmd
    if ($LASTEXITCODE -ne 0) { throw "$what failed ($LASTEXITCODE)" }
}

if (Test-Path $Out) { Remove-Item -Recurse -Force $Out }
$null = New-Item -ItemType Directory -Force "$Out\classes", "$Out\stubs", "$Out\dex", "$Out\test"

$Src = @(Get-ChildItem "$Root\src" -Recurse -Filter *.java | ForEach-Object FullName)
$Logic = @("PenSample", "PenFilter", "Path") | ForEach-Object { "$Root\src\org\koreader\pen\x1\$_.java" }
Run "test compile" { javac -Xlint:-options -encoding UTF-8 -d "$Out\test" @Logic "$Root\test\Tests.java" }
# The recording is somebody's handwriting, so it is not in this repository.
$Real = @("$Root\..\..\X1 Software\x1-notes\test\real-pen.log.gz" | Where-Object { Test-Path $_ })
Run "tests" { java -cp "$Out\test" org.koreader.pen.x1.Tests @Real }

# The vendor classes exist on the X1; the stubs are for javac only.
$Boot = "$AndroidJar;$Tools\core-lambda-stubs.jar"
Run "stubs" { javac -source 8 -target 8 -Xlint:-options -bootclasspath $Boot -d "$Out\stubs" @(Get-ChildItem "$Root\stubs" -Recurse -Filter *.java | ForEach-Object FullName) }
Run "javac" { javac -source 8 -target 8 -Xlint:-options -encoding UTF-8 -bootclasspath $Boot -cp "$Out\stubs" -d "$Out\classes" @Src }
$Classes = @(Get-ChildItem "$Out\classes" -Recurse -Filter *.class | ForEach-Object FullName)
Run "d8" { java -cp "$Tools\lib\d8.jar" com.android.tools.r8.D8 --release --min-api 29 --lib $AndroidJar --classpath "$Out\stubs" --output "$Out\dex" @Classes }
Copy-Item "$Out\dex\classes.dex" $Dex
Write-Host "Built $((Get-Item $Dex).FullName), $((Get-Item $Dex).Length) bytes"
