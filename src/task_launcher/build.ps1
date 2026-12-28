param(
    [string]$Configuration = 'Release',
    # Also builds obj\test\ResticBackuperTaskLauncherTest.dll, the same source with its decisions exported, for
    # tests\Test-TaskLauncherCancellation.ps1. The release build never asks for it.
    [switch]$TestLibrary
)

$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $MyInvocation.MyCommand.Path
$projectRoot = Split-Path -Parent (Split-Path -Parent $project)
# The version resources come from the repository's VERSION file (see build\RewindleVersion.ps1).
. (Join-Path $projectRoot 'build\RewindleVersion.ps1')
$version = Get-RewindleVersion -ProjectRoot $projectRoot
$outputDirectory = Join-Path $project 'dist'
$output = Join-Path $outputDirectory 'ResticBackuperTaskLauncher.exe'

# The launcher is native (see the head of launcher.cpp), so it takes the Visual C++ compiler: Visual Studio, or its
# Build Tools, with the x64 C++ tools and a Windows SDK.
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$installation = $null
if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
    $installation = & $vswhere -latest -products '*' -requires 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' `
        -property installationPath | Select-Object -First 1
}
if (-not $installation) {
    throw 'The Visual C++ compiler is unavailable. Install Visual Studio or Visual Studio Build Tools with "Desktop development with C++".'
}
$environmentScript = Join-Path $installation 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path -LiteralPath $environmentScript -PathType Leaf)) {
    throw "The Visual C++ environment script is missing: $environmentScript"
}
foreach ($directory in @($outputDirectory, (Join-Path $project 'obj'), (Join-Path $project 'obj\test'))) {
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory | Out-Null
    }
}
$null = Write-RewindleVersionHeader -Version $version -Path (Join-Path $project 'obj\version.h')

if ($Configuration -eq 'Debug') {
    $codeOptions = '/Od /Zi /MTd /Fdobj\ /D_DEBUG'
    $linkDebug = '/DEBUG'
}
else {
    $codeOptions = '/O2 /MT /DNDEBUG'
    $linkDebug = '/DEBUG:NONE'
}
# /MT and /DEPENDENTLOADFLAG: no runtime DLL to find, and Windows' own DLLs come from System32 only.
$compile = "cl.exe /nologo /W4 /EHsc /std:c++17 /GS /sdl /guard:cf /DUNICODE /D_UNICODE $codeOptions /Fo:obj\"
$link = "/link /NOLOGO $linkDebug /DYNAMICBASE /NXCOMPAT /CETCOMPAT /guard:cf /DEPENDENTLOADFLAG:0x800 " +
    'kernel32.lib user32.lib advapi32.lib shell32.lib ole32.lib uuid.lib bcrypt.lib'
$steps = @(
    'rc.exe /nologo /I obj /fo obj\launcher.res launcher.rc',
    ($compile + ' launcher.cpp obj\launcher.res /Fe:dist\ResticBackuperTaskLauncher.exe ' + $link +
        ' /SUBSYSTEM:WINDOWS /ENTRY:wmainCRTStartup /MANIFEST:EMBED /MANIFESTUAC:"level=''asInvoker'' uiAccess=''false''"')
)
if ($TestLibrary) {
    $steps += $compile + 'test\ /LD /DREWINDLE_LAUNCHER_TEST launcher.cpp /Fe:obj\test\ResticBackuperTaskLauncherTest.dll ' + $link
}
# The compiler's environment is set up in a cmd.exe of its own, so this PowerShell session's environment stays as it was.
# Every path in the script is relative to this folder; the one that is not is passed in a variable.
$script = @(
    '@echo off',
    'set VSCMD_SKIP_SENDTELEMETRY=1',
    # vcvars looks for vswhere on PATH and says so when it is not there.
    'set "PATH=%PATH%;%ProgramFiles(x86)%\Microsoft Visual Studio\Installer"',
    'call "%REWINDLE_VCVARS%" >nul',
    'if errorlevel 1 exit /b 1',
    'cd /d "%~dp0.."'
)
foreach ($step in $steps) {
    $script += $step
    $script += 'if errorlevel 1 exit /b 1'
}
[IO.File]::WriteAllText((Join-Path $project 'obj\compile.cmd'), (($script -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)

if (Test-Path -LiteralPath $output) {
    Remove-Item -LiteralPath $output -Force
}
$previousEnvironmentScript = $env:REWINDLE_VCVARS
Push-Location -LiteralPath $project
try {
    $env:REWINDLE_VCVARS = $environmentScript
    & (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') /d /c 'obj\compile.cmd' | Out-Host
    $exitCode = $LASTEXITCODE
}
finally {
    $env:REWINDLE_VCVARS = $previousEnvironmentScript
    Pop-Location
}
if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $output -PathType Leaf)) {
    throw "Task launcher compilation failed with exit code $exitCode."
}

$item = Get-Item -LiteralPath $output
$result = [ordered]@{
    executable = $item.FullName
    bytes = $item.Length
    sha256 = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    file_version = $item.VersionInfo.FileVersion
    configuration = $Configuration
}
if ($TestLibrary) {
    $result.test_library = Join-Path $project 'obj\test\ResticBackuperTaskLauncherTest.dll'
}
[pscustomobject]$result | ConvertTo-Json -Depth 3
