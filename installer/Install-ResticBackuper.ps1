[CmdletBinding()]
param(
    [string]$Repository,
    [ValidateSet('local_ntfs', 'google_drivefs_stream')]
    [string]$RepositoryStorageMode = 'local_ntfs',
    # How Restic opens the backups: password (the recommended choice) or no_password. Left out, a location that already holds
    # backups keeps the way they were made, and a new one gets a password. ValidateSet ignores case in Windows PowerShell, so
    # Assert-RepositoryAccessValue checks the exact spelling.
    [ValidateSet('password', 'no_password')]
    [string]$RepositoryAccess,
    # The recovery key of backups already in the chosen folder (the file Setup saves, or one with its Repository: and Password:
    # lines), so that a new PC carries on with them. Only its path is ever on a command line, and only the installed program reads it.
    [string]$RecoveryKeyFile,
    [string]$DriveFsMyDriveRoot,
    [string]$DriveFsCacheDirectory,
    [string]$SourceList,
    # The pattern is checked in the script body (Assert-ScheduleValue) so that -PlanOnly can report a bad time in its plan
    # instead of failing parameter binding before any plan exists. A real install checks it before anything else.
    [string]$Schedule = '02:00',
    [ValidateRange(1, 1048576)]
    [int]$MinimumFreeGiB = 10,
    [switch]$DisableVss,
    [switch]$SkipDashboard,
    [switch]$StartBackup,
    [switch]$Unattended,
    [string]$ExpectedUserSid,
    # Given by the script to the elevated copy it starts: wait for Enter before that copy's window closes.
    [switch]$PauseBeforeClosing,
    # Machine-readable setup backend; see docs/setup-contract.md.
    [switch]$PlanOnly,
    [string]$PlanOutput,
    [string]$ProgressPath
)

# First, before any command: modules load only from Windows' own folder, never from the person's Documents folder.
$trustedModuleRoot = [IO.Path]::Combine([Environment]::SystemDirectory, 'WindowsPowerShell', 'v1.0', 'Modules')
$env:PSModulePath = $trustedModuleRoot
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$invocationParameters = @{} + $PSBoundParameters

if (-not $PlanOnly -and (-not [Environment]::Is64BitOperatingSystem -or -not [Environment]::Is64BitProcess)) {
    throw 'ResticBackuper requires 64-bit Windows and a 64-bit Windows PowerShell process.'
}
if ($PlanOnly -and $ProgressPath) {
    throw '-PlanOnly cannot be combined with -ProgressPath.'
}
if (-not $PlanOnly -and $PlanOutput) {
    throw '-PlanOutput requires -PlanOnly.'
}
if ($ProgressPath -and -not $Unattended) {
    throw '-ProgressPath requires -Unattended.'
}

function Get-InstallerRoots {
    $roots = [ordered]@{
        program_files = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
        program_data = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
        user_profile = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
        local_app_data = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
        drivefs_my_drive_root = 'G:\My Drive'
        known_folders = $null
        onedrive_roots = @(
            foreach ($name in @('OneDrive', 'OneDriveConsumer', 'OneDriveCommercial')) {
                $value = [Environment]::GetEnvironmentVariable($name)
                if (-not [string]::IsNullOrWhiteSpace($value) -and [IO.Path]::IsPathRooted($value)) { $value }
            }
        )
        default_repository = $null
        default_repository_set = $false
    }
    # Test hook: the hermetic plan tests point every machine-wide root at a disposable fixture so that no real Program Files,
    # ProgramData or profile folder is read. Only -PlanOnly (which changes nothing) honors it; a real install refuses it.
    $override = [Environment]::GetEnvironmentVariable('REWINDLE_SETUP_TEST_ROOTS')
    if (-not [string]::IsNullOrWhiteSpace($override)) {
        if (-not $PlanOnly) {
            throw 'REWINDLE_SETUP_TEST_ROOTS is a test hook that only -PlanOnly honors. Remove it from the environment before installing.'
        }
        $document = $override | ConvertFrom-Json
        foreach ($key in @('program_files', 'program_data', 'user_profile', 'local_app_data', 'drivefs_my_drive_root')) {
            if ($document.PSObject.Properties.Name -contains $key) {
                $value = [string]$document.$key
                if (-not [IO.Path]::IsPathRooted($value)) {
                    throw "REWINDLE_SETUP_TEST_ROOTS.$key must be an absolute path."
                }
                $roots[$key] = [IO.Path]::GetFullPath($value)
            }
        }
        if ($document.PSObject.Properties.Name -contains 'onedrive_roots') {
            $roots['onedrive_roots'] = @($document.onedrive_roots | ForEach-Object { [IO.Path]::GetFullPath([string]$_) })
        }
        if ($document.PSObject.Properties.Name -contains 'default_repository') {
            # An empty value means "no default drive", so a test can exercise that case on any machine.
            $roots['default_repository_set'] = $true
            $roots['default_repository'] = if ([string]::IsNullOrWhiteSpace([string]$document.default_repository)) { $null } else { [string]$document.default_repository }
        }
        if ($document.PSObject.Properties.Name -contains 'known_folders') {
            $folders = [ordered]@{}
            foreach ($property in $document.known_folders.PSObject.Properties) {
                $folders[$property.Name] = [string]$property.Value
            }
            $roots['known_folders'] = $folders
        }
    }
    return $roots
}

$productName = 'ResticBackuper'
$backupTaskName = 'ResticBackuper'
$dashboardTaskName = 'ResticBackuperDashboard'
# Registered separately (install_google_drive_sync_task.ps1) for Google Drive mode; the uninstaller protects it, so setup must
# not install next to a stale one.
$cloudVerificationTaskName = 'ResticBackuperGoogleDriveSync'
$primaryTaskEvidenceName = 'scheduled-task.xml'
$cloudTaskEvidenceName = 'google-drive-verification-task.xml'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$payloadRoot = Join-Path $scriptRoot 'payload'
$payloadManifestPath = Join-Path $scriptRoot 'payload-manifest.json'
$installerRoots = Get-InstallerRoots
$programFilesRoot = $installerRoots.program_files
$programDataRoot = $installerRoots.program_data
$userProfileRoot = $installerRoots.user_profile
$systemDirectory = [Environment]::SystemDirectory
$installRoot = Join-Path $programFilesRoot $productName
$stateRoot = Join-Path $programDataRoot $productName
$installRegistry = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ResticBackuper'
$startMenuShortcut = Join-Path $programDataRoot 'Microsoft\Windows\Start Menu\Programs\ResticBackuper.lnk'
$icacls = Join-Path $systemDirectory 'icacls.exe'
$windowsPowerShell = Join-Path $systemDirectory 'WindowsPowerShell\v1.0\powershell.exe'
$expectedDriveFsRoot = $installerRoots.drivefs_my_drive_root
$expectedDriveFsCache = Join-Path $installerRoots.local_app_data 'Google\DriveFS'
$defaultRepositorySuffix = 'ResticBackups\Personal'
$runtimeCreated = $false
$backupTaskCreated = $false
$cloudTaskCreated = $false
$dashboardTaskCreated = $false
$shortcutCreated = $false
$registryCreated = $false
$firstBackupStarted = $false
$dashboardAssetsManifest = $null
$webView2RuntimeVersion = $null
$webView2RuntimeGuid = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
$webView2BootstrapperUri = 'https://go.microsoft.com/fwlink/p/?LinkId=2124703'

# Results of the validation stages. Both -PlanOnly and a real install fill them through the same functions.
$identity = $null
$currentSid = $null
$payloadManifest = $null
$version = $null
$repositoryPath = $null
$repositoryParent = $null
$recoveryTools = $null
$repositoryPreviouslyInitialized = $false
# Whether this is a plan whose account may not look into the backup folder (Resolve-RepositorySelection).
$repositoryClosed = $false
# Why the last run of the installed Python failed, in its own words (Invoke-ProtectedPython).
$script:protectedPythonReason = $null
$preservedPlan = $null
$keptExclusions = $null
# What the backup task is registered with beyond its time (Get-InstallScheduleChoices).
$scheduleChoices = $null
$sources = @()
$useVss = -not $DisableVss
$canarySource = Join-Path $stateRoot 'Canary'
$canaryFile = Join-Path $canarySource 'backup-canary.txt'
$canaryAlreadyCovered = $false
$configuredSources = @()
$sourceIdentities = $null
$recoveryKey = Join-Path $userProfileRoot 'ResticBackuper-RecoveryKey.txt'
$secretFile = Join-Path $stateRoot 'repository-password.dpapi.json'
$volume = $null
$volumeCache = @{}
$planDefaultRepository = $null
$planErrors = $null
$planWarnings = $null
$installWarnings = [Collections.Generic.List[object]]::new()
$recoveryKeyReadable = $null
# How Restic opens the backups of this install: 'password' or 'no_password', or $null while that is not known (a location whose
# backups no record describes: the install asks the installed program once its files are copied). The second is how the backups
# already in the chosen folder are recorded ('password', 'no_password', 'unknown', or $null when there are none), the third
# where the answer came from: parameter, prompt, recorded, detected or default (Resolve-RepositoryAccess). The first is not
# called $script:repositoryAccess: variable names ignore case, so that would be the -RepositoryAccess parameter itself, whose
# value set refuses $null and which says what was asked for, not what was decided.
$script:repositoryAccessMode = $null
$script:existingRepositoryAccess = $null
$script:repositoryAccessSource = $null

# Findings are the stable, machine-readable form of every validation message. Each carries a code, the field of the wizard it
# belongs to, one plain sentence for the user, and the console text this installer has always printed.
function New-InstallFinding {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Field,
        [Parameter(Mandatory)][string]$Message,
        [string]$Console,
        [string]$Path
    )
    $finding = [pscustomobject][ordered]@{
        code = $Code
        field = $Field
        message = $Message
        path = if ([string]::IsNullOrEmpty($Path)) { $null } else { $Path }
        detail = $null
        console = if ([string]::IsNullOrEmpty($Console)) { $Message } else { $Console }
    }
    $finding.PSObject.TypeNames.Insert(0, 'Rewindle.InstallFinding')
    return $finding
}

function Stop-InstallFinding {
    param([Parameter(Mandatory)][object]$Finding)
    $record = [Management.Automation.ErrorRecord]::new(
        [InvalidOperationException]::new([string]$Finding.console),
        ('Rewindle.' + [string]$Finding.code),
        [Management.Automation.ErrorCategory]::InvalidData,
        $Finding
    )
    throw $record
}

function Stop-InstallValidation {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Field,
        [Parameter(Mandatory)][string]$Message,
        [string]$Console,
        [string]$Path
    )
    Stop-InstallFinding -Finding (New-InstallFinding -Code $Code -Field $Field -Message $Message -Console $Console -Path $Path)
}

function Get-InstallFinding {
    param([Management.Automation.ErrorRecord]$ErrorRecord)
    if ($null -ne $ErrorRecord -and
        $null -ne $ErrorRecord.TargetObject -and
        $ErrorRecord.TargetObject.PSObject.TypeNames -contains 'Rewindle.InstallFinding') {
        return $ErrorRecord.TargetObject
    }
    return $null
}

# region progress-feed
# This region is byte-identical in Install-ResticBackuper.ps1 and Uninstall-ResticBackuper.ps1; tests/test_setup_contract.py keeps
# the two copies equal. It writes the optional -ProgressPath feed (docs/setup-contract.md, section 3) and validates output paths.
$script:FeedStream = $null
$script:FeedPath = $null
$script:FeedSequence = 0
$script:FeedResultWritten = $false
$script:FeedCurrentPhase = $null
$script:FeedNative = $null

# GetLongPathNameW, which expands DOS 8.3 short names, has no managed equivalent. The P/Invoke stub is emitted in memory
# (Reflection.Emit, run only), never compiled: csc.exe would work through files in %TEMP%, a folder the account's own
# unelevated programs can change while this script runs elevated and loads what was compiled there.
function Get-FeedNativeMethods {
    if ($null -ne $script:FeedNative) { return $script:FeedNative }
    $assemblyName = [Reflection.AssemblyName]::new('ResticBackuperSetup.Native.' + [Guid]::NewGuid().ToString('N'))
    $assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($assemblyName, [Reflection.Emit.AssemblyBuilderAccess]::Run)
    $module = $assembly.DefineDynamicModule($assemblyName.Name)
    $type = $module.DefineType('ResticBackuperSetup.NativePath', [Reflection.TypeAttributes]'Public, Class, Sealed, Abstract')
    $method = $type.DefinePInvokeMethod('GetLongPathNameW', 'kernel32.dll',
        [Reflection.MethodAttributes]'Public, Static, PinvokeImpl',
        [Reflection.CallingConventions]::Standard, [uint32],
        [Type[]]@([string], [Text.StringBuilder], [uint32]),
        [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Unicode)
    $method.SetImplementationFlags([Reflection.MethodImplAttributes]::PreserveSig)
    $script:FeedNative = $type.CreateType()
    return $script:FeedNative
}

function Get-FeedLongPath {
    param([string]$Path)
    $native = Get-FeedNativeMethods
    $full = [IO.Path]::GetFullPath($Path)
    $buffer = [Text.StringBuilder]::new(1024)
    $length = $native::GetLongPathNameW($full, $buffer, [uint32]$buffer.Capacity)
    if ($length -gt $buffer.Capacity) {
        $buffer = [Text.StringBuilder]::new([int]$length + 1)
        $length = $native::GetLongPathNameW($full, $buffer, [uint32]$buffer.Capacity)
    }
    $long = if ($length -eq 0) { $full } else { $buffer.ToString() }
    $root = [IO.Path]::GetPathRoot($long)
    if ($long.Length -gt $root.Length) {
        $long = $long.TrimEnd('\')
    }
    return $long
}

function Test-FeedWithin {
    param(
        [string]$Candidate,
        [string]$Parent,
        [switch]$Strict
    )
    $candidatePath = (Get-FeedLongPath $Candidate).TrimEnd('\') + '\'
    $parentPath = (Get-FeedLongPath $Parent).TrimEnd('\') + '\'
    if ($Strict -and $candidatePath.Length -le $parentPath.Length) {
        return $false
    }
    return $candidatePath.StartsWith($parentPath, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-FeedNoReparse {
    param(
        [string]$Path,
        [string]$Label
    )
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "$Label must not pass through a reparse point (link or junction): $current"
            }
        }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}

function Get-FeedProfilePath {
    param([string]$Sid)
    try {
        $key = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$Sid"
        $value = [string](Get-ItemProperty -LiteralPath $key -Name ProfileImagePath -ErrorAction Stop).ProfileImagePath
        return [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($value))
    }
    catch {
        return $null
    }
}

function Get-FeedOwnerSid {
    param([string]$Path)
    $security = [IO.Directory]::GetAccessControl($Path, [Security.AccessControl.AccessControlSections]::Owner)
    $owner = $security.GetOwner([Security.Principal.SecurityIdentifier])
    if ($null -eq $owner) { return $null }
    return $owner.Value
}

# Validates a file the caller asked this script to create: absolute local path, expected extension, an existing folder inside
# one of the allowed roots, no reparse point anywhere in the path, nothing at the path yet and (optionally) every folder below
# the root owned by one SID. It returns the full path and never creates anything.
function Resolve-SafeOutputPath {
    param(
        [string]$Path,
        [string]$Label,
        [string]$Extension,
        [string[]]$AllowedRoots,
        [switch]$RequireStrictlyBelow,
        [string]$RequiredOwnerSid
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "$Label is required."
    }
    if ($Path -notmatch '^[A-Za-z]:[\\/]') {
        throw "$Label must be an absolute path on a local drive: $Path"
    }
    try {
        $full = [IO.Path]::GetFullPath($Path)
    }
    catch {
        throw "$Label is not a valid path: $Path"
    }
    $leaf = Split-Path -Leaf $full
    if (-not [string]::Equals([IO.Path]::GetExtension($leaf), $Extension, [StringComparison]::OrdinalIgnoreCase) -or
        $leaf.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
        throw "$Label must be a file name ending in $Extension : $full"
    }
    $parent = Split-Path -Parent $full
    if (-not $parent -or -not (Test-Path -LiteralPath $parent -PathType Container)) {
        throw "The folder for $Label does not exist: $parent"
    }
    # The deepest allowed root that contains the folder wins, so a per-session temporary folder (...\Temp\1, say) is the root and
    # only the folders below it have to belong to the expected user.
    $containedIn = $null
    foreach ($root in @($AllowedRoots | Where-Object { $_ })) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        if (Test-FeedWithin -Candidate $parent -Parent $root -Strict:$RequireStrictlyBelow) {
            if ($null -eq $containedIn -or (Get-FeedLongPath $root).Length -gt (Get-FeedLongPath $containedIn).Length) {
                $containedIn = $root
            }
        }
    }
    if ($null -eq $containedIn) {
        throw "$Label must be inside the temporary folder of the account that runs setup: $full"
    }
    Assert-FeedNoReparse -Path $full -Label $Label
    if ($RequiredOwnerSid) {
        $directory = [IO.DirectoryInfo]::new((Get-FeedLongPath $parent))
        $rootPath = (Get-FeedLongPath $containedIn).TrimEnd('\')
        while ($null -ne $directory -and (Test-FeedWithin -Candidate $directory.FullName -Parent $rootPath -Strict)) {
            if ((Get-FeedOwnerSid -Path $directory.FullName) -ne $RequiredOwnerSid) {
                throw "$Label must be in a folder owned by the account that started setup: $($directory.FullName)"
            }
            $directory = $directory.Parent
        }
    }
    if (Test-Path -LiteralPath $full) {
        throw "$Label already exists; setup only creates new files: $full"
    }
    return $full
}

function Open-ProgressFeed {
    param(
        [string]$Path,
        [string]$ExpectedSid
    )
    if ($null -ne $script:FeedStream) {
        throw 'The progress feed is already open.'
    }
    if ([string]::IsNullOrWhiteSpace($ExpectedSid)) {
        throw '-ProgressPath requires -ExpectedUserSid.'
    }
    try {
        $expected = [Security.Principal.SecurityIdentifier]::new($ExpectedSid)
    }
    catch {
        throw '-ExpectedUserSid is not a valid Windows security identifier.'
    }
    $roots = @()
    $profilePath = Get-FeedProfilePath -Sid $expected.Value
    if ($profilePath) {
        $roots += (Join-Path $profilePath 'AppData\Local\Temp')
    }
    if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq $expected.Value) {
        $processTemp = [IO.Path]::GetTempPath()
        if (-not $profilePath -or (Test-FeedWithin -Candidate $processTemp -Parent $profilePath)) {
            $roots += $processTemp
        }
    }
    if ($roots.Count -eq 0) {
        throw 'Could not determine the temporary folder of the expected user.'
    }
    $full = Resolve-SafeOutputPath -Path $Path -Label '-ProgressPath' -Extension '.jsonl' `
        -AllowedRoots $roots -RequireStrictlyBelow -RequiredOwnerSid $expected.Value
    # Created in the expected user's own temporary folder, which that user can always clean up. When elevated (always, for an
    # install), the file itself is then owned by Administrators and may be changed only by Administrators and SYSTEM; the user
    # may read it. Setup trusts the feed only when it is owned that way, so another program running as the user can't write
    # or swap in a result.
    $rights = [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::ReadAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::Synchronize
    $stream = [IO.FileStream]::new($full, [IO.FileMode]::CreateNew, $rights, [IO.FileShare]::Read, 4096, [IO.FileOptions]::WriteThrough)
    try {
        Assert-FeedNoReparse -Path $full -Label '-ProgressPath'
        if (([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
            $security = [Security.AccessControl.FileSecurity]::new()
            $security.SetOwner($administrators)
            $security.SetAccessRuleProtection($true, $false)
            $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($administrators, 'FullControl', 'Allow'))
            $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-18'), 'FullControl', 'Allow'))
            $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($expected, 'Read', 'Allow'))
            [IO.File]::SetAccessControl($full, $security)
        }
    }
    catch {
        $stream.Dispose()
        throw
    }
    $script:FeedStream = $stream
    $script:FeedPath = $full
    $script:FeedSequence = 0
    $script:FeedResultWritten = $false
    $script:FeedCurrentPhase = $null
}

function Write-FeedLine {
    param([Parameter(Mandatory)][Collections.IDictionary]$Body)
    if ($null -eq $script:FeedStream) { return }
    try {
        $script:FeedSequence++
        $line = [ordered]@{
            schema = 'Rewindle.InstallProgress.v1'
            seq = $script:FeedSequence
            time = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
        }
        foreach ($key in $Body.Keys) {
            $line[$key] = $Body[$key]
        }
        $text = (ConvertTo-Json -InputObject $line -Compress -Depth 6) + "`n"
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($text)
        $script:FeedStream.Write($bytes, 0, $bytes.Length)
        $script:FeedStream.Flush($true)
    }
    catch {
        # A progress file that stops accepting lines must never stop an installation that is otherwise healthy.
        try { $script:FeedStream.Dispose() } catch { }
        $script:FeedStream = $null
    }
}

function Write-FeedPhase {
    param(
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][ValidateSet('started', 'completed', 'skipped', 'failed')][string]$State,
        [Parameter(Mandatory)][string]$Title,
        [string]$Detail
    )
    if ($State -eq 'started') {
        $script:FeedCurrentPhase = $Phase
    }
    elseif ($script:FeedCurrentPhase -eq $Phase) {
        $script:FeedCurrentPhase = $null
    }
    Write-FeedLine ([ordered]@{
        type = 'phase'
        phase = $Phase
        state = $State
        title = $Title
        detail = if ([string]::IsNullOrEmpty($Detail)) { $null } else { $Detail }
    })
}

function Write-FeedResult {
    param(
        [Parameter(Mandatory)][bool]$Ok,
        $ErrorInfo,
        [Collections.IDictionary]$Fields
    )
    if ($script:FeedResultWritten) { return }
    $script:FeedResultWritten = $true
    $line = [ordered]@{
        type = 'result'
        ok = $Ok
        error = $ErrorInfo
    }
    if ($null -ne $Fields) {
        foreach ($key in $Fields.Keys) {
            $line[$key] = $Fields[$key]
        }
    }
    Write-FeedLine $line
}

function Close-ProgressFeed {
    if ($null -ne $script:FeedStream) {
        try { $script:FeedStream.Dispose() } catch { }
        $script:FeedStream = $null
    }
}
# endregion progress-feed

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-DotNetFrameworkRelease {
    $frameworkKey = 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full'
    try {
        return [long](Get-ItemProperty -LiteralPath $frameworkKey -Name Release -ErrorAction Stop).Release
    }
    catch {
        return $null
    }
}

function Assert-DotNetFramework48 {
    $friendly = 'Rewindle needs Microsoft .NET Framework 4.8. Install it from Windows Update or from Microsoft, then run setup again.'
    $release = Get-DotNetFrameworkRelease
    if ($null -eq $release) {
        Stop-InstallValidation -Code 'dotnet_framework_missing' -Field 'environment' -Message $friendly `
            -Console 'ResticBackuper requires the Microsoft .NET Framework 4.8 desktop runtime.'
    }
    if ($release -lt 528040) {
        Stop-InstallValidation -Code 'dotnet_framework_missing' -Field 'environment' -Message $friendly `
            -Console "ResticBackuper requires the Microsoft .NET Framework 4.8 desktop runtime (release 528040 or newer); found release $release."
    }
}

function Quote-ProcessArgument {
    param([string]$Value)
    if ($Value.IndexOf([char]0) -ge 0 -or $Value.Contains('"')) {
        throw 'Installer arguments cannot contain a quote or NUL character.'
    }
    $trailingBackslashes = [regex]::Match($Value, '\\+$').Value
    return '"' + $Value + $trailingBackslashes + '"'
}

function New-PythonChildEnvironment {
    # The complete environment of the repository set-up's Python. Setup runs elevated, but Windows builds its environment
    # from the user's profile (HKCU\Environment included), which any program the user runs can change without approval,
    # and Python and the Restic it starts read settings from it. So nothing is inherited: the Windows values come from the
    # Windows API, and LOCALAPPDATA is the user's local application-data folder as Windows reports it (the Google Drive
    # cache check needs it). TEMP and TMP are the folder given: once elevated, the one only administrators can change that
    # this install made for its temporary files; for a plan's look at the backups, the account's own.
    param([string]$TemporaryDirectory)
    $system = [Environment]::SystemDirectory
    $windows = [IO.Directory]::GetParent($system).FullName
    $environment = [ordered]@{
        SystemRoot = $windows
        windir = $windows
        SystemDrive = [IO.Path]::GetPathRoot($windows).TrimEnd('\')
        ComSpec = (Join-Path $system 'cmd.exe')
        PATH = (@($system, $windows, (Join-Path $system 'Wbem'), (Join-Path $system 'WindowsPowerShell\v1.0')) -join ';')
        PATHEXT = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC'
        OS = 'Windows_NT'
        NUMBER_OF_PROCESSORS = [string][Environment]::ProcessorCount
    }
    $architecture = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Process')
    if ($architecture -cin @('AMD64', 'x86', 'ARM64')) {
        $environment['PROCESSOR_ARCHITECTURE'] = $architecture
    }
    $localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if (-not [string]::IsNullOrEmpty($localAppData)) {
        $environment['LOCALAPPDATA'] = $localAppData
    }
    if (-not [string]::IsNullOrEmpty($TemporaryDirectory)) {
        $environment['TEMP'] = $TemporaryDirectory
        $environment['TMP'] = $TemporaryDirectory
    }
    return $environment
}

function Invoke-ProtectedPython {
    # Runs the installed Python with an allow-listed environment (see New-PythonChildEnvironment), in this console, and
    # returns its exit code. What it writes on standard error is passed on here when it ends. When it fails, its reason is
    # also kept in $script:protectedPythonReason: an unattended run's window is seen by nobody.
    param(
        [Parameter(Mandatory = $true)] [string]$Python,
        [Parameter(Mandatory = $true)] [string[]]$Arguments,
        [Parameter(Mandatory = $true)] [string]$WorkingDirectory,
        # The protected temporary folder for TEMP and TMP; this process's own TEMP is never passed on.
        [string]$TemporaryDirectory
    )
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Python
    $start.Arguments = (@($Arguments | ForEach-Object { Quote-ProcessArgument ([string]$_) }) -join ' ')
    $start.WorkingDirectory = $WorkingDirectory
    $start.UseShellExecute = $false
    $start.RedirectStandardError = $true
    $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $start.EnvironmentVariables.Clear()
    $environment = New-PythonChildEnvironment -TemporaryDirectory $TemporaryDirectory
    foreach ($name in @($environment.Keys)) {
        $start.EnvironmentVariables[[string]$name] = [string]$environment[$name]
    }
    $script:protectedPythonReason = $null
    $process = [Diagnostics.Process]::Start($start)
    try {
        # Read while it runs, so that a long report can't fill the pipe and stall it.
        $errorText = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $text = [string]$errorText.Result
        if ($text) { [Console]::Error.Write($text) }
        if ($process.ExitCode -ne 0) {
            $lines = @($text -split '[\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            # The initializer's own report starts at INITIALIZATION FAILED and can run over several lines (Restic's words);
            # otherwise the last line is the reason.
            $from = $lines.Count - 1
            for ($index = 0; $index -lt $lines.Count; $index++) {
                if ($lines[$index].StartsWith('INITIALIZATION FAILED:', [StringComparison]::Ordinal)) { $from = $index }
            }
            if ($from -ge 0) {
                $reason = $lines[$from..($lines.Count - 1)] -join ' '
                $script:protectedPythonReason = $reason.Substring(0, [Math]::Min($reason.Length, 1000))
            }
        }
        return $process.ExitCode
    }
    finally {
        $process.Dispose()
    }
}

function Invoke-SelfElevation {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $arguments = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', (Quote-ProcessArgument $PSCommandPath),
        '-MinimumFreeGiB', [string]$MinimumFreeGiB,
        '-RepositoryStorageMode', (Quote-ProcessArgument $RepositoryStorageMode),
        '-ExpectedUserSid', (Quote-ProcessArgument $sid)
    )
    if ($invocationParameters.ContainsKey('Schedule')) {
        $arguments += @('-Schedule', (Quote-ProcessArgument $Schedule))
    }
    if ($invocationParameters.ContainsKey('RepositoryAccess')) {
        $arguments += @('-RepositoryAccess', (Quote-ProcessArgument $RepositoryAccess))
    }
    if ($invocationParameters.ContainsKey('RecoveryKeyFile')) {
        $arguments += @('-RecoveryKeyFile', (Quote-ProcessArgument $RecoveryKeyFile))
    }
    if ($invocationParameters.ContainsKey('Repository')) {
        $arguments += @('-Repository', (Quote-ProcessArgument $Repository))
    }
    if ($invocationParameters.ContainsKey('SourceList')) {
        $arguments += @('-SourceList', (Quote-ProcessArgument $SourceList))
    }
    if ($invocationParameters.ContainsKey('DriveFsMyDriveRoot')) {
        $arguments += @('-DriveFsMyDriveRoot', (Quote-ProcessArgument $DriveFsMyDriveRoot))
    }
    if ($invocationParameters.ContainsKey('DriveFsCacheDirectory')) {
        $arguments += @('-DriveFsCacheDirectory', (Quote-ProcessArgument $DriveFsCacheDirectory))
    }
    if ($invocationParameters.ContainsKey('ProgressPath')) {
        $arguments += @('-ProgressPath', (Quote-ProcessArgument $ProgressPath))
    }
    foreach ($switchName in @('DisableVss', 'SkipDashboard', 'StartBackup', 'Unattended')) {
        if ($invocationParameters.ContainsKey($switchName) -and [bool]$invocationParameters[$switchName]) {
            $arguments += '-' + $switchName
        }
    }
    if (-not $Unattended) {
        # The elevated copy gets a window of its own, so it waits for Enter before that window closes.
        $arguments += '-PauseBeforeClosing'
    }
    $process = Start-Process `
        -FilePath $windowsPowerShell `
        -ArgumentList $arguments `
        -Verb RunAs `
        -WindowStyle Normal `
        -Wait `
        -PassThru
    exit $process.ExitCode
}

# The elevated copy that Invoke-SelfElevation starts has a window of its own, which closes the moment the script ends and
# takes with it why setup failed, or where the recovery key is. It waits for Enter first. An unattended run never waits, and
# neither does one in a console the person opened (nothing passes it -PauseBeforeClosing).
function Wait-BeforeClosing {
    if (-not $PauseBeforeClosing -or $Unattended) { return }
    Write-Host ''
    try { [void](Read-Host 'Press Enter to close this window') } catch { }
}

# Whether the account running this is a member of Administrators at all. A standard account is not, while an administrator's
# everyday (filtered) token still carries the group, as one that only denies. Setup runs for the account that approves it, so
# a standard account can't be served: another account's approval installs nothing for it (expected_user_mismatch).
function Test-AccountIsAdministrator {
    $claims = @([Security.Principal.WindowsIdentity]::GetCurrent().Claims)
    return [bool](@($claims | Where-Object { $_.Value -eq 'S-1-5-32-544' }).Count)
}

function Assert-AccountCanInstall {
    if (-not (Test-AccountIsAdministrator)) {
        Stop-InstallValidation -Code 'account_not_administrator' -Field 'environment' `
            -Message "This Windows account isn't an administrator, so Rewindle can't be set up for it, and another account's password won't do: Rewindle backs up the account that sets it up. Ask whoever looks after this PC to make this account an administrator, then sign out of Windows, sign in again and run Setup." `
            -Console 'This account is not a member of Administrators. Setup backs up the account that runs it, so another account cannot approve it.'
    }
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Text
    )
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Get-NormalizedPath {
    param([string]$Path)
    if (-not [IO.Path]::IsPathRooted($Path)) {
        throw "Path must be absolute: $Path"
    }
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($full)
    if ($full -eq $root) {
        return $root
    }
    return $full.TrimEnd('\')
}

# Get-NormalizedPath for a path the user typed: the same normalization, with a finding instead of a bare exception.
function Resolve-InputPath {
    param(
        [string]$Path,
        [string]$Field,
        [string]$NotAbsoluteCode,
        [string]$NotAbsoluteMessage,
        [string]$InvalidCode,
        [string]$InvalidMessage
    )
    $rooted = $false
    try { $rooted = [IO.Path]::IsPathRooted($Path) } catch { $rooted = $false }
    if (-not $rooted) {
        Stop-InstallValidation -Code $NotAbsoluteCode -Field $Field -Message $NotAbsoluteMessage `
            -Console "Path must be absolute: $Path" -Path $Path
    }
    try {
        return Get-NormalizedPath -Path $Path
    }
    catch {
        Stop-InstallValidation -Code $InvalidCode -Field $Field -Message $InvalidMessage `
            -Console $_.Exception.Message -Path $Path
    }
}

function Test-IsWithin {
    param(
        [string]$Candidate,
        [string]$Parent
    )
    $candidatePath = (Get-NormalizedPath $Candidate).TrimEnd('\') + '\'
    $parentPath = (Get-NormalizedPath $Parent).TrimEnd('\') + '\'
    return $candidatePath.StartsWith($parentPath, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NormalDirectory {
    param(
        [string]$Path,
        [string]$Code,
        [string]$Field,
        [string]$Message
    )
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $console = "Expected a normal, non-reparse directory: $Path"
        if ($Code) {
            Stop-InstallValidation -Code $Code -Field $Field -Message $Message -Console $console -Path $Path
        }
        throw $console
    }
}

function Assert-NoReparsePath {
    param(
        [string]$Path,
        [switch]$Recurse,
        [string]$Code,
        [string]$Field,
        [string]$Message,
        # The path a finding names, when that is not the link itself: the folder a wizard row is for.
        [string]$FindingPath
    )
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                $console = "Reparse points are not accepted in protected paths: $current"
                if ($Code) {
                    $named = if ($FindingPath) { $FindingPath } else { $current }
                    Stop-InstallValidation -Code $Code -Field $Field -Message $Message -Console $console -Path $named
                }
                throw $console
            }
        }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
    if ($Recurse -and (Test-Path -LiteralPath $Path -PathType Container)) {
        $reparse = Get-ChildItem -LiteralPath $Path -Recurse -Force | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } | Select-Object -First 1
        if ($reparse) {
            $console = "Reparse point found in a protected tree: $($reparse.FullName)"
            if ($Code) {
                Stop-InstallValidation -Code $Code -Field $Field -Message $Message -Console $console -Path $reparse.FullName
            }
            throw $console
        }
    }
}

# Whether a file's signer is Microsoft itself, from facts Get-AuthenticodeSignerFacts reads. Returns $null when it is, or a
# short reason. A name that merely contains "Microsoft" is not enough: the signature must be valid, the signer's subject must
# hold exactly one organization (O), "Microsoft Corporation" exactly, and its certificate chain must end at one of Microsoft's
# own root certificates. Windows' own files, which Windows signs through its catalogs and reports as such (IsOSBinary), pass
# without the chain, so an offline PC that can't fetch a missing intermediate certificate still passes them.
# Microsoft Identity Verification Root Certificate Authority 2020 (F40042E2E5F7E8EF8189FED15519AECE42C3BFA2) is left out on
# purpose: it anchors certificates that Microsoft issues to other publishers.
function Get-MicrosoftSignerProblem {
    param(
        [string]$Status,
        [string]$Subject,
        [string[]]$ChainThumbprints = @(),
        [bool]$ChainValid,
        [bool]$IsOSBinary
    )
    $microsoftRoots = @(
        '3B1EFD3A66EA28B16697394703A72CA340A05BD5', # Microsoft Root Certificate Authority 2010
        '8F43288AD272F3103B6FB1428485EA3014C0BCFE'  # Microsoft Root Certificate Authority 2011
    )
    if ($Status -cne 'Valid') {
        return "the signature is not valid ($Status)"
    }
    # The subject as X500DistinguishedName.Decode('UseNewLines') writes it: one attribute per line, and ' + ' between the
    # attributes of a multi-valued part. A value holding a line break or ' + ' is quoted and would be split, so every piece must
    # be a whole TYPE=value with balanced quotes.
    $organizations = @()
    foreach ($line in @([string]$Subject -split "`r?`n")) {
        if ($line.Length -eq 0) { continue }
        foreach ($attribute in @($line -split ' \+ ')) {
            $quotes = $attribute.Length - $attribute.Replace('"', '').Length
            if ($attribute -cnotmatch '^(?:[A-Za-z][A-Za-z0-9.-]*|[0-9]+(?:\.[0-9]+)+)=' -or ($quotes % 2) -ne 0) {
                return "the signer's name could not be read"
            }
            if ($attribute -match '^O=') { $organizations += $attribute }
        }
    }
    if ($organizations.Count -ne 1 -or $organizations[0] -cne 'O=Microsoft Corporation') {
        return 'the signer is not Microsoft Corporation'
    }
    if ($IsOSBinary) {
        return $null
    }
    $chain = @($ChainThumbprints | ForEach-Object { ([string]$_ -replace '\s', '').ToUpperInvariant() })
    if (-not $ChainValid -or $chain.Count -lt 2) {
        return 'its certificate chain could not be verified'
    }
    if ($microsoftRoots -cnotcontains $chain[-1]) {
        return "its certificate chain ends at a root that is not Microsoft's ($($chain[-1]))"
    }
    return $null
}

# What Get-MicrosoftSignerProblem decides on, read from the file: the signature's status, the signer's subject, whether Windows
# reports the file as its own, and the signer's certificate chain, leaf first. The chain is built with the certificates the
# file carries (Windows keeps those of its catalogs), without revocation checks (the signature check made them) and ignoring
# expired certificates, since a time stamp keeps a signature valid after its certificate expires.
function Get-AuthenticodeSignerFacts {
    param([string]$Path)
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    $facts = [pscustomobject][ordered]@{
        status = [string]$signature.Status
        subject = $null
        chain = @()
        chain_valid = $false
        os_binary = [bool]$signature.IsOSBinary
    }
    $signer = $signature.SignerCertificate
    if ($null -eq $signer) {
        return $facts
    }
    $facts.subject = $signer.SubjectName.Decode([Security.Cryptography.X509Certificates.X500DistinguishedNameFlags]::UseNewLines)
    $chain = [Security.Cryptography.X509Certificates.X509Chain]::new()
    try {
        $chain.ChainPolicy.RevocationMode = [Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
        $chain.ChainPolicy.VerificationFlags = [Security.Cryptography.X509Certificates.X509VerificationFlags]::IgnoreNotTimeValid
        $chain.ChainPolicy.UrlRetrievalTimeout = [TimeSpan]::FromSeconds(15)
        if ([string]$signature.SignatureType -eq 'Authenticode') {
            try {
                $carried = [Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
                $carried.Import($Path)
                $chain.ChainPolicy.ExtraStore.AddRange($carried)
            }
            catch {
                # The chain is then built from Windows' own certificate stores alone.
            }
        }
        try {
            $facts.chain_valid = [bool]$chain.Build($signer)
        }
        catch {
            $facts.chain_valid = $false
        }
        $facts.chain = @($chain.ChainElements | ForEach-Object { [string]$_.Certificate.Thumbprint })
    }
    finally {
        $chain.Reset()
    }
    return $facts
}

function Assert-MicrosoftSignedExecutable {
    param(
        [string]$Path,
        [string]$Code = 'system_tool_untrusted'
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Stop-InstallValidation -Code 'system_tool_missing' -Field 'environment' `
            -Message 'A Windows component that setup needs is missing, so this copy of Windows cannot be used for setup.' `
            -Console "Required Windows executable is missing: $Path" -Path $Path
    }
    $facts = Get-AuthenticodeSignerFacts -Path $Path
    $problem = Get-MicrosoftSignerProblem -Status $facts.status -Subject $facts.subject -ChainThumbprints $facts.chain `
        -ChainValid $facts.chain_valid -IsOSBinary $facts.os_binary
    if ($null -ne $problem) {
        $message = if ($Code -eq 'webview2_installer_untrusted') {
            "The Microsoft Edge WebView2 installer that was downloaded did not pass Microsoft's signature check, so setup stopped."
        } else {
            "A Windows component that setup needs did not pass Microsoft's signature check, so setup stopped."
        }
        Stop-InstallValidation -Code $Code -Field 'environment' -Message $message `
            -Console "Required Windows executable did not pass Microsoft signature validation ($problem): $Path" -Path $Path
    }
}

function Stop-PayloadFinding {
    param(
        [Parameter(Mandatory)][string]$Console,
        [string]$Code = 'payload_corrupt'
    )
    $message = switch ($Code) {
        'payload_missing' { 'The Rewindle setup files are missing. Download Rewindle again and run setup from the new copy.' }
        'payload_incomplete' { 'The Rewindle setup files are incomplete. Download Rewindle again and run setup from the new copy.' }
        'payload_copy_failed' { "Setup could not copy Rewindle's program files correctly." }
        default { 'The Rewindle setup files are damaged. Download Rewindle again and run setup from the new copy.' }
    }
    Stop-InstallValidation -Code $Code -Field 'environment' -Message $message -Console $Console
}

function Assert-TreeMatchesManifest {
    param(
        [string]$Root,
        [object]$Manifest,
        [string]$Label,
        [string]$Code = 'payload_corrupt',
        # A file the tree may hold on top of the manifest, as a path relative to the root.
        [string]$Also
    )
    Assert-NormalDirectory -Path $Root
    Assert-NoReparsePath -Path $Root -Recurse
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    foreach ($entry in $Manifest.files) {
        $relative = [string]$entry.relative_path
        if (-not $relative -or [IO.Path]::IsPathRooted($relative) -or $relative.Split('\') -contains '..' -or -not $seen.Add($relative)) {
            Stop-PayloadFinding -Code $Code -Console "Unsafe or duplicate $Label path: $relative"
        }
        $path = [IO.Path]::GetFullPath((Join-Path $Root $relative))
        if (-not $path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-PayloadFinding -Code $Code -Console "$Label path escapes its root: $relative"
        }
        if (-not (Test-Path -LiteralPath $path)) {
            Stop-PayloadFinding -Code $Code -Console "$Label is missing a file: $relative"
        }
        $item = Get-Item -LiteralPath $path -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Stop-PayloadFinding -Code $Code -Console "$Label entry is not a regular file: $relative"
        }
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($item.Length -ne [long]$entry.bytes -or $hash -ne [string]$entry.sha256) {
            Stop-PayloadFinding -Code $Code -Console "$Label integrity check failed: $relative"
        }
    }
    $actual = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Where-Object { $_.FullName.Substring($Root.Length + 1) -ne $Also })
    if ($actual.Count -ne $Manifest.file_count) {
        Stop-PayloadFinding -Code $Code -Console "$Label has unmanifested or missing files."
    }
    foreach ($file in $actual) {
        $relative = $file.FullName.Substring($Root.Length + 1)
        if (-not $seen.Contains($relative)) {
            Stop-PayloadFinding -Code $Code -Console "$Label contains an unmanifested file: $relative"
        }
    }
}

# The list of files the program folder is about to get. It is written before anything is copied, so that an install cut off
# half way (a restart, a killed process) leaves a folder the uninstaller still knows is Rewindle's and can remove.
# New-RuntimeManifest replaces it once everything is there.
function Write-ProvisionalRuntimeManifest {
    param(
        [string]$Root,
        [object]$Payload,
        [string]$Version
    )
    $files = @(
        foreach ($entry in $Payload.files) {
            [ordered]@{ relative_path = [string]$entry.relative_path; bytes = [long]$entry.bytes; sha256 = [string]$entry.sha256 }
        }
        # Written after the copy, before the full list is.
        [ordered]@{ relative_path = 'backup-config.json'; bytes = 0; sha256 = '' }
    )
    $manifest = [ordered]@{
        schema_version = 1
        product = $productName
        version = $Version
        created_utc = [DateTime]::UtcNow.ToString('o')
        file_count = $files.Count
        files = $files
    }
    Write-Utf8NoBom -Path (Join-Path $Root 'runtime-manifest.json') -Text ($manifest | ConvertTo-Json -Depth 7)
}

function Assert-DashboardAssetsManifest {
    param(
        [string]$Root,
        [string]$ManifestPath
    )

    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        Stop-PayloadFinding -Code 'payload_incomplete' -Console "Dashboard assets manifest is missing: $ManifestPath"
    }
    $manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    if ($manifest.schema_version -ne 1 -or -not ($manifest.PSObject.Properties.Name -contains 'files')) {
        Stop-PayloadFinding -Console 'Dashboard assets manifest schema is invalid.'
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($manifest.files)) {
        $relative = ([string]$entry.relative_path).Replace('/', '\')
        if (
            [string]::IsNullOrWhiteSpace($relative) -or
            [IO.Path]::IsPathRooted($relative) -or
            $relative.Split('\') -contains '..' -or
            $relative -match '[<>:"|?*]' -or
            -not $seen.Add($relative)
        ) {
            Stop-PayloadFinding -Console "Dashboard assets manifest contains an unsafe or duplicate path: $relative"
        }
        if (
            -not $relative.StartsWith('web\', [StringComparison]::OrdinalIgnoreCase) -and
            -not $relative.StartsWith('licenses\', [StringComparison]::OrdinalIgnoreCase) -and
            $relative -notin @(
                'Microsoft.Web.WebView2.Core.dll',
                'Microsoft.Web.WebView2.Wpf.dll',
                'WebView2Loader.dll'
            )
        ) {
            Stop-PayloadFinding -Console "Dashboard assets manifest contains an unexpected path: $relative"
        }
        $path = [IO.Path]::GetFullPath((Join-Path $Root $relative))
        $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
        if (-not $path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-PayloadFinding -Console "Dashboard assets manifest path escapes its root: $relative"
        }
        if (-not (Test-Path -LiteralPath $path)) {
            Stop-PayloadFinding -Code 'payload_incomplete' -Console "Dashboard assets manifest member is missing: $relative"
        }
        $item = Get-Item -LiteralPath $path -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Stop-PayloadFinding -Console "Dashboard assets manifest member is not a regular file: $relative"
        }
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        [long]$bytes = 0
        if (
            -not [long]::TryParse([string]$entry.bytes, [ref]$bytes) -or
            $bytes -lt 0 -or
            $item.Length -ne $bytes -or
            $hash -ne [string]$entry.sha256
        ) {
            Stop-PayloadFinding -Console "Dashboard assets manifest integrity check failed: $relative"
        }
    }
    foreach ($required in @(
        'web\index.html',
        'Microsoft.Web.WebView2.Core.dll',
        'Microsoft.Web.WebView2.Wpf.dll',
        'WebView2Loader.dll'
    )) {
        if (-not $seen.Contains($required)) {
            Stop-PayloadFinding -Code 'payload_incomplete' -Console "Dashboard assets manifest is missing required member: $required"
        }
    }
    return $manifest
}

function Get-WebView2RuntimeVersion {
    $keyPaths = @(
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\$webView2RuntimeGuid",
        "HKLM:\SOFTWARE\Microsoft\EdgeUpdate\Clients\$webView2RuntimeGuid",
        "HKCU:\SOFTWARE\Microsoft\EdgeUpdate\Clients\$webView2RuntimeGuid"
    )
    foreach ($keyPath in $keyPaths) {
        if (-not (Test-Path -LiteralPath $keyPath)) {
            continue
        }
        try {
            $properties = Get-ItemProperty -LiteralPath $keyPath -ErrorAction Stop
            $version = [string]$properties.pv
            if ($version -match '^\d+(?:\.\d+){1,3}$') {
                return $version
            }
        }
        catch {
        }
    }
    return $null
}

# The access list of a folder that only Administrators and SYSTEM can change: owned by Administrators, inheriting nothing, and
# passing full control for those two on to everything inside it (the access list the Setup bootstrap gives its own folder).
function New-AdministratorsOnlyFolderSecurity {
    $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetOwner($administrators)
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($administrators, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    }
    return $security
}

# A new, empty folder (under ProgramData unless a parent is given) that only Administrators and SYSTEM can change. It gets that
# access list as it is created, so there is no moment when the account's unelevated programs can write to it. Needs an
# administrator token. The name follows the Setup bootstrap's own (RewindleSetup-<32 hex>), so a folder an interrupted run
# leaves behind is removed by a later Setup run.
function New-AdministratorsOnlyFolder {
    param([string]$Parent = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData))
    $path = Join-Path $Parent ('RewindleSetup-' + [Guid]::NewGuid().ToString('N'))
    if (Test-Path -LiteralPath $path) {
        throw "The name for a protected setup folder is already in use: $path"
    }
    $null = [IO.Directory]::CreateDirectory($path, (New-AdministratorsOnlyFolderSecurity))
    # A folder someone else made at that name in the meantime would have kept its own owner and access list.
    $item = Get-Item -LiteralPath $path -Force
    $security = [IO.Directory]::GetAccessControl($path)
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $security.AreAccessRulesProtected -or
        $security.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544') {
        throw "Setup could not create a folder that only administrators can change: $path"
    }
    return $path
}

$script:protectedTemporaryFolder = $null

# Once elevated, the install and every program it starts (Python, Microsoft's WebView2 installer) keep their temporary files in
# a folder only administrators can change, not in the account's own %TEMP%, which its unelevated programs can change. Python
# starts with a cleared environment, so it is given this folder by name (Invoke-ProtectedPython -TemporaryDirectory), and the
# Restic it starts uses the protected state folder's own temp folder. The progress feed is opened before this, so it is still
# checked against the account's own temporary folder.
function Use-ProtectedTemporaryFolder {
    $folder = New-AdministratorsOnlyFolder
    $script:protectedTemporaryFolder = $folder
    $env:TEMP = $folder
    $env:TMP = $folder
}

function Remove-ProtectedTemporaryFolder {
    $folder = $script:protectedTemporaryFolder
    if ($null -eq $folder) { return }
    $script:protectedTemporaryFolder = $null
    Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
}

# Runs a program this script downloaded and returns its exit code. The file is held open, with only reading shared, from before
# its signature check until the program has exited: while it is held nothing can change, delete or rename it, or rename a
# folder above it, so what runs is exactly what was checked.
function Invoke-HeldExecutable {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$ArgumentList = @(),
        # The finding code when the signature check fails.
        [Parameter(Mandatory)][string]$Code
    )
    $held = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        Assert-MicrosoftSignedExecutable -Path $Path -Code $Code
        $process = Start-Process -FilePath $Path -ArgumentList $ArgumentList -WindowStyle Hidden -Wait -PassThru
        return $process.ExitCode
    }
    finally {
        $held.Dispose()
    }
}

function Ensure-WebView2Runtime {
    $existing = Get-WebView2RuntimeVersion
    if ($existing) {
        return $existing
    }

    # Downloaded into a new folder only administrators can change, never the account's own %TEMP%, where its unelevated
    # programs could swap the file between the signature check and the start.
    $folder = New-AdministratorsOnlyFolder
    $bootstrapper = Join-Path $folder 'MicrosoftEdgeWebview2Setup.exe'
    try {
        Write-Host 'Microsoft Edge WebView2 Runtime is missing; downloading the Microsoft bootstrapper.' -ForegroundColor Yellow
        Invoke-WebRequest -UseBasicParsing -Uri $webView2BootstrapperUri -OutFile $bootstrapper
        $exitCode = Invoke-HeldExecutable -Path $bootstrapper -ArgumentList @('/silent', '/install') -Code 'webview2_installer_untrusted'
        if ($exitCode -ne 0) {
            throw "WebView2 Runtime bootstrapper failed with exit code $exitCode."
        }
        $installed = Get-WebView2RuntimeVersion
        if (-not $installed) {
            throw 'WebView2 Runtime bootstrapper completed without registering a runtime.'
        }
        return $installed
    }
    finally {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Assert-Payload {
    if (-not (Test-Path -LiteralPath $payloadRoot -PathType Container)) {
        Stop-PayloadFinding -Code 'payload_missing' -Console "Installer payload is missing: $payloadRoot"
    }
    if (-not (Test-Path -LiteralPath $payloadManifestPath -PathType Leaf)) {
        Stop-PayloadFinding -Code 'payload_missing' -Console "Installer payload manifest is missing: $payloadManifestPath"
    }
    $manifest = Get-Content -LiteralPath $payloadManifestPath -Raw | ConvertFrom-Json
    if ($manifest.schema_version -ne 1 -or $manifest.file_count -ne @($manifest.files).Count) {
        Stop-PayloadFinding -Console 'Installer payload manifest header/count is invalid.'
    }
    Assert-TreeMatchesManifest -Root $payloadRoot -Manifest $manifest -Label 'Installer payload'
    $required = @(
        'VERSION',
        'Python\python.exe',
        'restic.exe',
        'initialize_repository.py',
        'refresh_recovery_tools.py',
        'recovery_health.py',
        'credential_repair.py',
        'stale_lock_repair.py',
        'key_rotation.py',
        'anomaly_review.py',
        'backup.py',
        'dry_run.py',
        'restore.py',
        'restic_common.py',
        'secret_store.py',
        'verify_my_drive_cloud_repository.ps1',
        'verify_cloud_repository_inventory.py',
        'reveal-rclone-config-password.ps1',
        'install_google_drive_sync_task.ps1',
        'excludes.txt',
        'backup-canary.txt',
        'RECOVERY.md',
        'restic-release.json',
        'Manage-Sources.ps1',
        'Manage-Schedule.ps1',
        'Manage-Backup.ps1',
        'Manage-Repository.ps1',
        'Manage-Restore.ps1',
        'Manage-Retention.ps1',
        'retention.py',
        # The dashboard's only evidence that this engine serves restore approval sessions. It is copied with the rest of the
        # payload, protected by the install-root ACL, listed in runtime-manifest.json and removed by the uninstaller.
        'engine-capabilities.json',
        'ResticBackuperTaskLauncher.exe',
        'Uninstall-ResticBackuper.ps1',
        'LICENSE',
        'THIRD_PARTY_NOTICES.md',
        'dependencies.json',
        'licenses\RESTIC.txt',
        'licenses\PYTHON.txt'
    )
    if (-not $SkipDashboard) {
        $required += 'ResticBackuperDashboard.exe'
        $required += 'dashboard-assets.json'
        $required += 'web\index.html'
        $required += 'Microsoft.Web.WebView2.Core.dll'
        $required += 'Microsoft.Web.WebView2.Wpf.dll'
        $required += 'WebView2Loader.dll'
    }
    foreach ($relative in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $payloadRoot $relative) -PathType Leaf)) {
            Stop-PayloadFinding -Code 'payload_incomplete' -Console "Installer payload lacks a required component: $relative"
        }
    }
    if (-not $SkipDashboard) {
        $script:dashboardAssetsManifest = Assert-DashboardAssetsManifest `
            -Root $payloadRoot `
            -ManifestPath (Join-Path $payloadRoot 'dashboard-assets.json')
    }
    return $manifest
}

# A part-written copy of one of the two recovery-tools files Rewindle rewrites, left when the write was cut off: by a
# folder change (Manage-Sources.ps1), a change of drive letter (Manage-Repository.ps1) or the initializer (16 hex digits,
# from its atomic write). The compatibility check passes over them, so that a plan accepts the folder, and the install
# removes them before the initializer, which refuses any entry it doesn't know.
function Test-RecoveryToolsLeftover {
    param([IO.FileSystemInfo]$Entry)
    return $Entry -is [IO.FileInfo] -and -not ($Entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        $Entry.Name -match '^\.(backup-config|recovery-manifest)\.json\.(source-update\..+|[0-9a-f]{16}|[0-9a-f]{32})\.tmp$'
}

function Assert-RecoveryToolsCompatible {
    param(
        [string]$Path,
        [string]$RepositoryPath,
        # A plan may not look into the backup folder (another account's): it is taken to hold backups.
        [switch]$RepositoryClosed
    )
    # Any folder beside the old backup folder shares their tools, and in Google Drive mode every folder does.
    $advice = if ($RepositoryStorageMode -eq 'google_drivefs_stream') {
        'To start new backups, choose a drive in this PC instead, or rename that folder and try again.'
    } else {
        'Choose a backup folder on another drive or inside a different folder, or rename that folder and try again.'
    }
    $friendly = "The folder Rewindle keeps its recovery tools in ($Path) already holds the tools of other backups, or other files. $advice"
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        return
    }
    $entries = @(Get-ChildItem -LiteralPath $Path -Force | Where-Object { -not (Test-RecoveryToolsLeftover -Entry $_) })
    if ($entries.Count -eq 0) {
        return
    }
    $expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @('restic.exe', 'restore.py', 'secret_store.py', 'backup-config.json', 'RECOVERY.md', 'restic-release.json', 'recovery-manifest.json')) {
        [void]$expected.Add($name)
    }
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $expected.Remove($entry.Name)) {
            Stop-InstallValidation -Code 'recovery_tools_conflict' -Field 'repository' -Message $friendly `
                -Console "RecoveryTools contains an unexpected entry: $($entry.FullName)" -Path $Path
        }
    }
    if ($expected.Count -ne 0) {
        $missing = @($expected | Sort-Object) -join ', '
        Stop-InstallValidation -Code 'recovery_tools_conflict' -Field 'repository' -Message $friendly `
            -Console "RecoveryTools is incomplete; missing: $missing" -Path $Path
    }
    # Both are UTF-8 without a byte-order mark, which Windows PowerShell's Get-Content would read in the system code page,
    # so a backup folder with a letter outside English in its path would no longer match itself.
    $utf8 = [Text.UTF8Encoding]::new($false)
    $manifest = [IO.File]::ReadAllText((Join-Path $Path 'recovery-manifest.json'), $utf8) | ConvertFrom-Json
    $recoveryConfig = [IO.File]::ReadAllText((Join-Path $Path 'backup-config.json'), $utf8) | ConvertFrom-Json
    # The same backup folder under another drive letter is its own too (Windows gave the drive a new one, or it came to a new
    # PC): the same path after the letter, in a folder that holds backups or on the drive with the serial number these tools
    # were made for.
    $recorded = @([string]$manifest.repository, [string]$recoveryConfig.repository)
    $valid = $manifest.schema_version -eq 1 -and
        @($recorded | Where-Object { -not (Test-SameFolderPath -First $_ -Second $RepositoryPath -AnyDriveLetter) }).Count -eq 0
    if ($valid -and @($recorded | Where-Object { -not (Test-SameFolderPath -First $_ -Second $RepositoryPath) }).Count -gt 0) {
        $valid = $RepositoryClosed -or (Test-Path -LiteralPath (Join-Path $RepositoryPath 'config') -PathType Leaf)
        if (-not $valid) {
            $serial = $recoveryConfig.PSObject.Properties['repository_volume_serial']
            $valid = $null -ne $serial -and [string]$serial.Value -eq (Get-RepositoryVolume -Path $RepositoryPath).serial
        }
    }
    if (-not $valid) {
        Stop-InstallValidation -Code 'recovery_tools_conflict' -Field 'repository' -Message $friendly `
            -Console 'RecoveryTools belongs to another repository or has invalid metadata.' -Path $Path
    }
}

# Owned by Administrators; only Administrators and SYSTEM may change it; the user (and the owner as such) may read it.
function New-ProtectedDirectorySecurity {
    param([string]$UserSid)
    $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $ownerRights = [Security.Principal.SecurityIdentifier]::new('S-1-3-4')
    $user = [Security.Principal.SecurityIdentifier]::new($UserSid)
    $inheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    $propagation = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($administrators)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($system, [Security.AccessControl.FileSystemRights]::FullControl, $inheritance, $propagation, $allow))
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($administrators, [Security.AccessControl.FileSystemRights]::FullControl, $inheritance, $propagation, $allow))
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user, [Security.AccessControl.FileSystemRights]::ReadAndExecute, $inheritance, $propagation, $allow))
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($ownerRights, [Security.AccessControl.FileSystemRights]::ReadAndExecute, $inheritance, $propagation, $allow))
    return $acl
}

function Get-FolderHandleVolume {
    param([IntPtr]$Handle, [string]$Path)
    $native = Get-InstallerNativeMethods
    # BY_HANDLE_FILE_INFORMATION: the volume serial is at offset 28.
    $information = [byte[]]::new(52)
    if (-not $native::GetFileInformationByHandle($Handle, $information)) {
        throw "Could not read which volume holds the folder (Windows error $([Runtime.InteropServices.Marshal]::GetLastWin32Error())): $Path"
    }
    return [BitConverter]::ToUInt32($information, 28)
}

# Holds a folder where it is: until the returned handle is closed, neither the folder nor one above it can be renamed, deleted
# or swapped for a link. A data drive usually lets every account rename the folders above the backup folder, and icacls goes
# by path for as long as it runs. The folder opened must really be at -Path, not somewhere a link above it leads.
function Open-FolderPin {
    param([string]$Path)
    $native = Get-InstallerNativeMethods
    $full = Get-FeedLongPath $Path
    # List access (data access, without which the hold would not count), read and write shared but never delete, OPEN_EXISTING,
    # and FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT: a link in the folder's place is opened, not followed.
    $handle = $native::CreateFileW($full, [uint32]0x00100081, [uint32]3, [IntPtr]::Zero, [uint32]3, [uint32]0x02200000, [IntPtr]::Zero)
    if ($handle.ToInt64() -eq -1) {
        throw "Could not hold the folder in place to protect it (Windows error $([Runtime.InteropServices.Marshal]::GetLastWin32Error())): $Path"
    }
    try {
        # Where it is with every link resolved: the path within its volume (VOLUME_NAME_NONE, which also works where Windows
        # gives a volume no drive-letter path), and which volume that is.
        $buffer = [byte[]]::new(65536)
        $length = $native::GetFinalPathNameByHandleW($handle, $buffer, [uint32]32767, [uint32]4)
        if ($length -eq 0) { $length = $native::GetFinalPathNameByHandleW($handle, $buffer, [uint32]32767, [uint32]12) }
        $within = if ($length -gt 0 -and $length -lt 32767) { [Text.Encoding]::Unicode.GetString($buffer, 0, [int]$length * 2) } else { '' }
        # FILE_READ_ATTRIBUTES and everything shared: only to ask which volume the drive letter stands for.
        $root = $native::CreateFileW([IO.Path]::GetPathRoot($full), [uint32]0x00100080, [uint32]7, [IntPtr]::Zero, [uint32]3, [uint32]0x02200000, [IntPtr]::Zero)
        if ($root.ToInt64() -eq -1) {
            throw "Could not open the drive of the folder (Windows error $([Runtime.InteropServices.Marshal]::GetLastWin32Error())): $Path"
        }
        try { $rootVolume = Get-FolderHandleVolume -Handle $root -Path $Path }
        finally { $null = $native::CloseHandle($root) }
        if (-not [string]::Equals($within, $full.Substring(2), [StringComparison]::OrdinalIgnoreCase) -or
            (Get-FolderHandleVolume -Handle $handle -Path $Path) -ne $rootVolume) {
            Stop-InstallValidation -Code 'protected_path_reparse_point' -Field 'environment' `
                -Message 'A link or junction appeared above one of Rewindle''s folders, so setup stopped. Remove the link, then start Setup again.' `
                -Console "The folder is not at its own path, so a link above it leads elsewhere: $Path" -Path $Path
        }
    }
    catch {
        $null = $native::CloseHandle($handle)
        throw
    }
    return $handle
}

function Set-ProtectedDirectory {
    param(
        [string]$Path,
        [string]$UserSid
    )
    # Held from before the first check until the last permission change, so nothing can be swapped for a link in between.
    $pin = Open-FolderPin -Path $Path
    try {
        Assert-NormalDirectory -Path $Path
        $acl = New-ProtectedDirectorySecurity -UserSid $UserSid
        Set-Acl -LiteralPath $Path -AclObject $acl
        # icacls /T follows junctions, /L or not, so a link below this folder would send the permission changes that follow into
        # whatever it points to. This looks again now that the folder's own permissions keep the user from adding one.
        Assert-NoReparsePath -Path $Path -Recurse -Code 'protected_path_reparse_point' -Field 'environment' `
            -Message ('A link or junction appeared inside one of Rewindle''s folders, so setup stopped. Remove the link, then ' +
                'start Setup again.')
        if (@(Get-ChildItem -LiteralPath $Path -Force).Count -gt 0) {
            & $icacls (Join-Path $Path '*') /reset /T /C /L | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "Resetting child ACLs failed for $Path"
            }
        }
        & $icacls $Path /setowner '*S-1-5-32-544' /T /C /L | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Assigning protected ownership failed for $Path"
        }
    }
    finally {
        $null = (Get-InstallerNativeMethods)::CloseHandle($pin)
    }
}

function New-RunLockSecurity {
    # run.lock is the lock every backup and protected change takes, and any handle that can read a file can lock its
    # bytes. Only Administrators and SYSTEM may open it, so a program running with standard rights cannot hold it.
    $security = [Security.AccessControl.FileSecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText),
            [Security.AccessControl.FileSystemRights]::FullControl,
            [Security.AccessControl.AccessControlType]::Allow))
    }
    return $security
}

function Test-RunLockSecurity {
    param([Security.AccessControl.FileSystemSecurity]$Acl)
    $owner = $Acl.GetOwner([Security.Principal.SecurityIdentifier])
    if (-not $Acl.AreAccessRulesProtected -or $null -eq $owner -or $owner.Value -ne 'S-1-5-32-544') { return $false }
    $seen = [Collections.Generic.HashSet[string]]::new()
    foreach ($rule in $Acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.IsInherited -or
            $rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
            $rule.FileSystemRights -ne [Security.AccessControl.FileSystemRights]::FullControl -or
            -not $seen.Add($rule.IdentityReference.Value)) {
            return $false
        }
    }
    return $seen.SetEquals([string[]]@('S-1-5-18', 'S-1-5-32-544'))
}

function Protect-RunLock {
    param([string]$File, [Security.AccessControl.FileSecurity]$Policy)
    # An older run.lock, or one an ACL reset touched, may still be readable by the user. Repair it before taking the
    # lock, so a handle that blocks the lock now cannot be opened again later.
    $sections = [Security.AccessControl.AccessControlSections]::Owner -bor [Security.AccessControl.AccessControlSections]::Access
    if (Test-RunLockSecurity -Acl ([IO.File]::GetAccessControl($File, $sections))) { return }
    [IO.File]::SetAccessControl($File, $Policy)
    if (-not (Test-RunLockSecurity -Acl ([IO.File]::GetAccessControl($File, $sections)))) {
        throw "The run lock $File could not be limited to Administrators and SYSTEM. An administrator can delete it so " +
            'the next backup creates it again.'
    }
}

function Protect-RunLockFile {
    param([string]$StateRoot)
    # Set-ProtectedDirectory gives every file in the state folder the folder's inherited permissions, which let the user
    # read run.lock. Give run.lock back its own: Administrators and SYSTEM only, as the backup and the managers expect.
    $file = Join-Path $StateRoot 'run.lock'
    if (Test-Path -LiteralPath $file) {
        $item = Get-Item -LiteralPath $file -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Expected a normal, non-reparse file: $file"
        }
        # Changing permissions needs no access to the contents, so a program that holds the file open, even without
        # sharing, can stop neither this repair nor the upgrade, and cannot open the file again once it lets go.
        Protect-RunLock -File $file -Policy (New-RunLockSecurity)
        return
    }
    $security = New-RunLockSecurity
    $stream = [IO.FileStream]::new($file, [IO.FileMode]::OpenOrCreate,
        ([Security.AccessControl.FileSystemRights]::Read -bor [Security.AccessControl.FileSystemRights]::Write),
        [IO.FileShare]::ReadWrite, 4096, [IO.FileOptions]::None, $security)
    try {
        Protect-RunLock -File $file -Policy $security
        if ($stream.Length -eq 0) { $stream.WriteByte(0); $stream.Flush($true) }
    }
    finally { $stream.Dispose() }
}

function Repair-KeptStateProtection {
    param([string]$StateRoot, [string]$UserSid)
    # Set-ProtectedDirectory gives everything in the state folder that folder's inherited permissions. The managers and the
    # restore drill want permissions of their own on these, and refuse a results folder or a drill record without them, so
    # without this an install over kept state leaves Restore, Edit schedule, folder changes, Change location and clean-up
    # failing. The results folders hold only short-lived receipts, which the managers make again.
    foreach ($name in @('BackupManagerResults', 'RepositoryManagerResults', 'RestoreManagerResults',
            'RetentionManagerResults', 'ScheduleManagerResults', 'SourceManagerResults')) {
        $folder = Join-Path $StateRoot $name
        if (-not (Test-Path -LiteralPath $folder)) { continue }
        Assert-NormalDirectory -Path $folder
        [IO.Directory]::Delete($folder, $true)
    }
    $history = Join-Path $StateRoot 'restore-history.json'
    if (-not (Test-Path -LiteralPath $history)) { return }
    $item = Get-Item -LiteralPath $history -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a normal, non-reparse file: $history"
    }
    # The permissions Manage-Restore.ps1 gives the drill record: Administrators and SYSTEM change it, the user reads it.
    $security = [Security.AccessControl.FileSecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $read = [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [Security.AccessControl.FileSystemRights]::Synchronize
    foreach ($rule in @(
            @('S-1-5-18', [Security.AccessControl.FileSystemRights]::FullControl),
            @('S-1-5-32-544', [Security.AccessControl.FileSystemRights]::FullControl),
            @($UserSid, $read),
            @('S-1-3-4', $read))) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new([string]$rule[0]), $rule[1],
            [Security.AccessControl.AccessControlType]::Allow))
    }
    [IO.File]::SetAccessControl($history, $security)
}

# Renames the records of changes an earlier installation never finished, which would otherwise stop every backup. Nothing they
# name is touched. This runs after the initializer, which has checked that the saved password and recovery key agree.
function Move-UnfinishedChangeRecords {
    foreach ($change in @(Get-UnfinishedChanges)) {
        # The new name must not end in .journal.json: clean-up treats every such file as a change still under way.
        $aside = '{0}.set-aside-{1}' -f $change.file, [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
        [IO.File]::Move((Join-Path $stateRoot $change.file), (Join-Path $stateRoot $aside))
        Add-InstallWarning -Code 'unfinished_change_set_aside' -Message $change.notice
    }
}

function Get-DefaultRepository {
    $systemRoot = [IO.Path]::GetPathRoot($systemDirectory)
    $candidates = @(
        [IO.DriveInfo]::GetDrives() |
            Where-Object {
                $_.IsReady -and
                $_.RootDirectory.FullName -ne $systemRoot -and
                $_.DriveFormat -eq 'NTFS' -and
                $_.DriveType -in @([IO.DriveType]::Removable, [IO.DriveType]::Fixed)
            } |
            Sort-Object AvailableFreeSpace -Descending
    )
    if ($candidates.Count -gt 0) {
        return (Join-Path $candidates[0].RootDirectory.FullName $defaultRepositorySuffix)
    }
    return $null
}

function Get-DownloadsFolderPath {
    try {
        $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders'
        $value = [string](Get-ItemProperty -LiteralPath $key -Name '{374DE290-123F-4565-9164-39C4925E467B}' -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            return $value
        }
    }
    catch {
    }
    return (Join-Path $userProfileRoot 'Downloads')
}

function Get-KnownFolderPaths {
    $folders = [ordered]@{}
    if ($null -ne $installerRoots.known_folders) {
        foreach ($name in $installerRoots.known_folders.Keys) {
            $folders[$name] = $installerRoots.known_folders[$name]
        }
        return $folders
    }
    $folders['Desktop'] = [Environment]::GetFolderPath([Environment+SpecialFolder]::DesktopDirectory)
    $folders['Documents'] = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyDocuments)
    $folders['Pictures'] = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyPictures)
    $folders['Music'] = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyMusic)
    $folders['Videos'] = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyVideos)
    $folders['Downloads'] = Get-DownloadsFolderPath
    $folders['Favorites'] = [Environment]::GetFolderPath([Environment+SpecialFolder]::Favorites)
    $folders['SavedGames'] = Join-Path $userProfileRoot 'Saved Games'
    return $folders
}

function Get-DefaultSources {
    $folders = Get-KnownFolderPaths
    $candidates = @(
        $folders['Desktop'],
        $folders['Documents'],
        $folders['Pictures'],
        $folders['Videos'],
        $folders['Music'],
        $folders['Favorites'],
        $folders['Downloads'],
        $folders['SavedGames']
    )
    return @(
        $candidates |
            Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } |
            ForEach-Object { [IO.Path]::GetFullPath($_) } |
            Where-Object { -not (Test-RefusedOneDriveFolder -Path $_) } |
            Select-Object -Unique
    )
}

# Whether a folder is inside one of the folders OneDrive syncs for this account, as OneDrive names them in the environment.
function Test-InOneDrive {
    param([string]$Path)
    foreach ($root in @($installerRoots.onedrive_roots)) {
        if ($root -and (Test-IsWithin -Candidate $Path -Parent $root)) { return $true }
    }
    return $false
}

# A folder setup refuses because OneDrive keeps it: inside OneDrive, and a link, as OneDrive's folders are while Files
# On-Demand is on. Setup neither picks such a folder nor accepts it; other folders in OneDrive are treated as any folder is.
function Test-RefusedOneDriveFolder {
    param([string]$Path)
    if (-not (Test-InOneDrive -Path $Path)) { return $false }
    try { Assert-NoReparsePath -Path $Path } catch { return $true }
    return $false
}

# The names of the Windows folders Get-DefaultSources leaves out because OneDrive keeps them.
function Get-OneDriveFoldersLeftOut {
    $folders = Get-KnownFolderPaths
    $chosen = @(([string]$SourceList).Split(';') | ForEach-Object { $_.Trim().TrimEnd('\') } | Where-Object { $_ })
    foreach ($key in @('Desktop', 'Documents', 'Pictures', 'Videos', 'Music', 'Favorites', 'Downloads', 'SavedGames')) {
        $path = [string]$folders[$key]
        if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Container)) { continue }
        $full = [IO.Path]::GetFullPath($path)
        # A folder the person chose anyway has its own error.
        if ($chosen -contains $full.TrimEnd('\')) { continue }
        if (Test-RefusedOneDriveFolder -Path $full) {
            if ($key -ceq 'SavedGames') { 'Saved Games' } else { $key }
        }
    }
}

# The part of Assert-SourceDrive that depends only on what Windows reports about the drive, so tests can feed it synthetic values.
function Assert-SourceDriveProperties {
    param(
        [string]$Directory,
        [bool]$Ready,
        [string]$DriveType,
        [string]$DriveFormat,
        [bool]$UseVss,
        [string]$Field = 'sources'
    )
    if (-not $Ready -or $DriveType -notin @('Fixed', 'Removable')) {
        Stop-InstallValidation -Code 'source_drive_unavailable' -Field $Field `
            -Message "The folder $Directory is on a drive that isn't ready or isn't a hard drive or USB drive on this PC, so it can't be backed up." `
            -Console "A backup source must be on a ready local fixed or removable drive: $Directory" -Path $Directory
    }
    if ($UseVss -and
        ($DriveType -ne 'Fixed' -or
         -not [string]::Equals($DriveFormat, 'NTFS', [StringComparison]::OrdinalIgnoreCase))) {
        Stop-InstallValidation -Code 'source_vss_unsupported' -Field $Field `
            -Message "The folder $Directory is on a drive that can't be backed up while files are open (it must be a fixed NTFS drive). Choose a folder on your main drives, or turn off open-file backup." `
            -Console "VSS is enabled, so every source must be on a ready local fixed NTFS volume; use -DisableVss only for supported local removable or non-NTFS sources: $Directory" -Path $Directory
    }
}

function Assert-SourceDrive {
    param(
        [string]$Directory,
        [bool]$UseVss,
        [string]$Field = 'sources'
    )
    $root = [IO.Path]::GetPathRoot($Directory)
    if ([string]::IsNullOrWhiteSpace($root) -or $root -notmatch '^[A-Za-z]:\\$') {
        Stop-InstallValidation -Code 'source_not_local' -Field $Field `
            -Message "The folder $Directory isn't on a local drive. Network folders aren't supported." `
            -Console "Backup sources must use a local drive-letter path; UNC and network sources are not supported: $Directory" -Path $Directory
    }
    $drive = [IO.DriveInfo]::new($root)
    $ready = [bool]$drive.IsReady
    Assert-SourceDriveProperties -Directory $Directory -Ready $ready -DriveType ([string]$drive.DriveType) `
        -DriveFormat $(if ($ready) { [string]$drive.DriveFormat } else { '' }) -UseVss $UseVss -Field $Field
}

$script:installerNative = $null

# GetVolumeInformationW (the file-system flags and the longest name a volume allows, which tell a Google Drive mount apart),
# the three calls that ask Windows which physical disks hold a volume, and the two that say which folder a handle holds and
# where it really is (see Open-FolderPin). The P/Invoke stubs are emitted in memory (Reflection.Emit, run only), never
# compiled: csc.exe would work through files in %TEMP%, a folder the account's own unelevated programs can change while the
# installer runs elevated and loads what was compiled there. SetLastError is set, as DllImport would set it, so
# Marshal.GetLastWin32Error reports each call's own error.
function Get-InstallerNativeMethods {
    if ($null -ne $script:installerNative) { return $script:installerNative }
    $assemblyName = [Reflection.AssemblyName]::new('ResticBackuperInstaller.Native.' + [Guid]::NewGuid().ToString('N'))
    $assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($assemblyName, [Reflection.Emit.AssemblyBuilderAccess]::Run)
    $module = $assembly.DefineDynamicModule($assemblyName.Name)
    $type = $module.DefineType('ResticBackuperInstaller.NativeMethods', [Reflection.TypeAttributes]'Public, Class, Sealed, Abstract')
    $dllImport = [Runtime.InteropServices.DllImportAttribute]
    $constructor = $dllImport.GetConstructor([Type[]]@([string]))
    $fields = [Reflection.FieldInfo[]]@(
        $dllImport.GetField('SetLastError'), $dllImport.GetField('CallingConvention'), $dllImport.GetField('CharSet'),
        $dllImport.GetField('EntryPoint'), $dllImport.GetField('ExactSpelling'))
    $outUInt32 = [uint32].MakeByRefType()
    foreach ($definition in @(
        @{ Name = 'GetVolumeInformationW'; Return = [bool]; Parameters = @([string], [Text.StringBuilder], [int], $outUInt32, $outUInt32, $outUInt32, [Text.StringBuilder], [int]) },
        @{ Name = 'CreateFileW'; Return = [IntPtr]; Parameters = @([string], [uint32], [uint32], [IntPtr], [uint32], [uint32], [IntPtr]) },
        @{ Name = 'DeviceIoControl'; Return = [bool]; Parameters = @([IntPtr], [uint32], [IntPtr], [uint32], [byte[]], [uint32], $outUInt32, [IntPtr]) },
        @{ Name = 'CloseHandle'; Return = [bool]; Parameters = @([IntPtr]) },
        @{ Name = 'GetFileInformationByHandle'; Return = [bool]; Parameters = @([IntPtr], [byte[]]) },
        @{ Name = 'GetFinalPathNameByHandleW'; Return = [uint32]; Parameters = @([IntPtr], [byte[]], [uint32], [uint32]) }
    )) {
        $method = $type.DefineMethod($definition.Name, [Reflection.MethodAttributes]'Public, Static, PinvokeImpl, HideBySig',
            $definition.Return, [Type[]]$definition.Parameters)
        $method.SetCustomAttribute([Reflection.Emit.CustomAttributeBuilder]::new($constructor, [object[]]@('kernel32.dll'), $fields,
            [object[]]@($true, [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Unicode, $definition.Name, $true)))
    }
    $script:installerNative = $type.CreateType()
    return $script:installerNative
}

function Get-RepositoryVolume {
    param(
        [string]$Path,
        [ValidateSet('repository', 'source', 'system')][string]$Scope = 'repository'
    )
    $notLocalCode = switch ($Scope) { 'source' { 'source_not_local' } 'system' { 'system_volume_unavailable' } default { 'repository_not_local' } }
    $unavailableCode = switch ($Scope) { 'source' { 'source_drive_unavailable' } 'system' { 'system_volume_unavailable' } default { 'repository_drive_unavailable' } }
    $field = switch ($Scope) { 'source' { 'sources' } 'system' { 'environment' } default { 'repository' } }
    $root = [IO.Path]::GetPathRoot($Path)
    if (-not $root -or $root.StartsWith('\\')) {
        Stop-InstallValidation -Code $notLocalCode -Field $field `
            -Message "Rewindle can only use drives on this PC that have a drive letter, such as D:. Network locations aren't supported." `
            -Console 'The alpha installer supports only local drive-letter repositories.' -Path $Path
    }
    $cacheKey = $root.ToUpperInvariant()
    if ($script:volumeCache.ContainsKey($cacheKey)) {
        return $script:volumeCache[$cacheKey]
    }
    $drive = [IO.DriveInfo]::new($root)
    if (-not $drive.IsReady -or $drive.DriveType -notin @([IO.DriveType]::Removable, [IO.DriveType]::Fixed)) {
        Stop-InstallValidation -Code $unavailableCode -Field $field `
            -Message "The drive $root isn't ready, or isn't a hard drive or USB drive on this PC." `
            -Console 'The alpha installer accepts only ready local fixed or removable drive-letter repositories.' -Path $Path
    }
    Add-Type -AssemblyName System.Management
    $device = $root.TrimEnd('\').Replace("'", "''")
    $searcher = [System.Management.ManagementObjectSearcher]::new(
        "SELECT VolumeSerialNumber FROM Win32_LogicalDisk WHERE DeviceID='$device'"
    )
    try {
        $records = @($searcher.Get())
    }
    finally {
        $searcher.Dispose()
    }
    if ($records.Count -ne 1 -or -not $records[0].VolumeSerialNumber) {
        Stop-InstallValidation -Code 'volume_serial_unreadable' -Field 'environment' `
            -Message "Windows would not tell setup the identity of the drive $root, so setup can't use it." `
            -Console "Could not read the repository volume serial: $root" -Path $Path
    }
    $native = Get-InstallerNativeMethods
    [uint32]$volumeSerial = 0
    [uint32]$maximumComponentLength = 0
    [uint32]$filesystemFlags = 0
    if (-not $native::GetVolumeInformationW($root, $null, 0, [ref]$volumeSerial, [ref]$maximumComponentLength, [ref]$filesystemFlags, $null, 0)) {
        throw [ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error())
    }
    $result = [ordered]@{
        root = $root
        serial = ([string]$records[0].VolumeSerialNumber).ToUpperInvariant()
        filesystem = [string]$drive.DriveFormat
        drive_type = [int]$drive.DriveType
        free_bytes = [long]$drive.AvailableFreeSpace
        maximum_component_length = [long]$maximumComponentLength
        filesystem_flags = [long]$filesystemFlags
    }
    $script:volumeCache[$cacheKey] = $result
    return $result
}

function Assert-NtfsProtectedPath {
    param(
        [string]$Path,
        [string]$Label
    )
    $scope = if ($Label -eq 'Recovery tools') { 'repository' } else { 'system' }
    $volume = Get-RepositoryVolume -Path $Path -Scope $scope
    if (-not [string]::Equals([string]$volume.filesystem, 'NTFS', [StringComparison]::OrdinalIgnoreCase)) {
        $console = "$Label must remain on NTFS; observed $($volume.filesystem) at $($volume.root)"
        switch ($Label) {
            'Recovery tools' {
                Stop-InstallValidation -Code 'repository_not_ntfs' -Field 'repository' -Console $console -Path $Path `
                    -Message "The drive for the backup folder is formatted as $($volume.filesystem). Rewindle needs a drive formatted as NTFS."
            }
            'Google DriveFS cache' {
                Stop-InstallValidation -Code 'drivefs_cache_not_ntfs' -Field 'storage_mode' -Console $console -Path $Path `
                    -Message "The drive that holds Google Drive's cache is formatted as $($volume.filesystem). Rewindle needs it to be NTFS."
            }
            default {
                Stop-InstallValidation -Code 'system_volume_not_ntfs' -Field 'environment' -Console $console -Path $Path `
                    -Message "Windows' own drive for Rewindle's files is formatted as $($volume.filesystem). Rewindle needs NTFS there."
            }
        }
    }
}

function Test-DriveFsMount {
    param([Parameter(Mandatory)]$Volume)
    return (
        [int]$Volume.drive_type -eq [int][IO.DriveType]::Fixed -and
        [string]::Equals([string]$Volume.filesystem, 'FAT32', [StringComparison]::OrdinalIgnoreCase) -and
        ([long]$Volume.filesystem_flags -band 0x100) -ne 0 -and
        [long]$Volume.maximum_component_length -ge 64
    )
}

function Assert-LocalNtfsVolume {
    param([Parameter(Mandatory)]$Volume)
    if (-not [string]::Equals([string]$Volume.filesystem, 'NTFS', [StringComparison]::OrdinalIgnoreCase)) {
        Stop-InstallValidation -Code 'repository_not_ntfs' -Field 'repository' `
            -Message "The drive for the backup folder is formatted as $($Volume.filesystem). Rewindle needs a drive formatted as NTFS." `
            -Console "local_ntfs requires an NTFS repository volume; observed $($Volume.filesystem)." -Path ([string]$Volume.root)
    }
}

function Assert-VolumeFreeSpace {
    param(
        [Parameter(Mandatory)]$Volume,
        [Parameter(Mandatory)][int]$MinimumFreeGiB
    )
    if ([long]$Volume.free_bytes -lt ([long]$MinimumFreeGiB * 1GB)) {
        Stop-InstallValidation -Code 'repository_low_space' -Field 'repository' `
            -Message "The drive for the backup folder has less than $MinimumFreeGiB GB free. Choose a drive with more free space." `
            -Console "Repository volume has less than $MinimumFreeGiB GiB free." -Path ([string]$Volume.root)
    }
}

function Assert-DriveFsProviderTransaction {
    param([string]$Directory)
    Assert-NormalDirectory -Path $Directory
    $token = [Guid]::NewGuid().ToString('N')
    $temporary = Join-Path $Directory ".resticbackuper-provider-$token.tmp"
    $committed = Join-Path $Directory ".resticbackuper-provider-$token.commit"
    $payload = [Text.Encoding]::ASCII.GetBytes("ResticBackuper DriveFS provider $token`n")
    $stream = $null
    try {
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $stream.Write($payload, 0, $payload.Length)
        $stream.Flush($true)
        $stream.Dispose()
        $stream = $null
        [IO.File]::Move($temporary, $committed)
        if (-not [IO.File]::Exists($committed) -or [IO.File]::Exists($temporary)) {
            throw 'Google DriveFS did not expose the provider probe rename.'
        }
        $observed = [IO.File]::ReadAllBytes($committed)
        if ([Convert]::ToBase64String($observed) -cne [Convert]::ToBase64String($payload)) {
            throw 'Google DriveFS provider probe readback differed from the committed payload.'
        }
    }
    catch {
        Stop-InstallValidation -Code 'drivefs_provider_failed' -Field 'storage_mode' `
            -Message "Google Drive didn't accept a test file written to the backup folder. Make sure Google Drive for desktop is signed in and running, then try again." `
            -Console $_.Exception.Message -Path $Directory
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
        foreach ($path in @($temporary, $committed)) {
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
    }
}

function Import-TrustedScheduledTasksModule {
    $manifest = Join-Path $systemDirectory 'WindowsPowerShell\v1.0\Modules\ScheduledTasks\ScheduledTasks.psd1'
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
        Stop-InstallValidation -Code 'scheduled_tasks_module_missing' -Field 'environment' `
            -Message 'This copy of Windows is missing the part that schedules backups, so setup cannot continue.' `
            -Console "The protected Windows ScheduledTasks module is missing: $manifest" -Path $manifest
    }
    $previousVariable = Get-Variable -Name PSModuleAutoLoadingPreference -ErrorAction SilentlyContinue
    $previousAutoLoading = if ($null -eq $previousVariable) { 'All' } else { [string]$previousVariable.Value }
    try {
        $script:PSModuleAutoLoadingPreference = 'None'
        Import-Module -Name $manifest -Force -ErrorAction Stop
    }
    finally {
        $script:PSModuleAutoLoadingPreference = $previousAutoLoading
    }
}

function New-RuntimeManifest {
    param(
        [string]$Root,
        [string]$Version
    )
    $files = @(
        Get-ChildItem -LiteralPath $Root -Recurse -File -Force |
            Where-Object Name -notin @(
                'runtime-manifest.json',
                $primaryTaskEvidenceName,
                $cloudTaskEvidenceName
            ) |
            Sort-Object FullName
    )
    # A new random value on every install, a reinstall of the same release included. Clean-up of old backups is bound to
    # it, so every install starts with clean-up off; the managers that rewrite this file for a folder change or a move of
    # the backup location keep it.
    $installationBytes = [byte[]]::new(32)
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($installationBytes) } finally { $random.Dispose() }
    $manifest = [ordered]@{
        schema_version = 1
        product = $productName
        version = $Version
        installation_id = ([BitConverter]::ToString($installationBytes)).Replace('-', '').ToLowerInvariant()
        created_utc = [DateTime]::UtcNow.ToString('o')
        file_count = $files.Count
        files = @(
            foreach ($file in $files) {
                [ordered]@{
                    relative_path = $file.FullName.Substring($Root.Length + 1)
                    bytes = $file.Length
                    sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
                }
            }
        )
    }
    Write-Utf8NoBom -Path (Join-Path $Root 'runtime-manifest.json') -Text ($manifest | ConvertTo-Json -Depth 7)
    return $manifest
}

# ---------------------------------------------------------------------------------------------------------------------------
# Volumes, recommendation and the other facts the plan reports. The two functions that decide eligibility and the recommendation
# take plain objects so tests can feed synthetic volumes.
# ---------------------------------------------------------------------------------------------------------------------------

# The physical disks that hold a volume (IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS), or null when Windows will not say. Opening the
# volume with no access rights is enough, so this works for a standard user.
function Get-VolumeDiskNumbers {
    param([Parameter(Mandatory)][string]$Drive)
    try {
        $native = Get-InstallerNativeMethods
        $handle = $native::CreateFileW('\\.\' + $Drive.TrimEnd('\'), [uint32]0, [uint32]3, [IntPtr]::Zero, [uint32]3, [uint32]0, [IntPtr]::Zero)
        if ($handle.ToInt64() -eq -1) { return $null }
        try {
            $size = 1024
            for ($attempt = 0; $attempt -lt 4; $attempt++) {
                $buffer = [byte[]]::new($size)
                [uint32]$returned = 0
                if ($native::DeviceIoControl($handle, [uint32]0x00560000, [IntPtr]::Zero, [uint32]0, $buffer, [uint32]$size, [ref]$returned, [IntPtr]::Zero)) {
                    $count = [BitConverter]::ToInt32($buffer, 0)
                    $numbers = [Collections.Generic.List[int]]::new()
                    for ($index = 0; $index -lt $count; $index++) { $numbers.Add([BitConverter]::ToInt32($buffer, 8 + 24 * $index)) }
                    if ($numbers.Count -eq 0) { return $null }
                    return $numbers.ToArray()
                }
                # ERROR_MORE_DATA: the volume spans more disks than the buffer holds.
                if ([Runtime.InteropServices.Marshal]::GetLastWin32Error() -ne 234) { return $null }
                $size *= 4
            }
            return $null
        }
        finally {
            [void]$native::CloseHandle($handle)
        }
    }
    catch {
        return $null
    }
}

# $Volume needs drive_type (fixed|removable|network|cdrom|ram|unknown), ready, filesystem and free_bytes.
function Get-VolumeEligibility {
    param(
        [Parameter(Mandatory)]$Volume,
        [Parameter(Mandatory)][long]$MinimumFreeBytes
    )
    $reason = $null
    $message = $null
    $type = [string]$Volume.drive_type
    if ($type -eq 'network') {
        $reason = 'network_drive'
        $message = "Network drives can't hold a Rewindle backup."
    }
    elseif ($type -eq 'cdrom') {
        $reason = 'optical_drive'
        $message = "CD and DVD drives can't hold a Rewindle backup."
    }
    elseif ($type -eq 'ram') {
        $reason = 'ram_disk'
        $message = "A RAM disk is erased when the PC restarts, so it can't hold a backup."
    }
    elseif ($type -notin @('fixed', 'removable')) {
        $reason = 'unknown_drive_type'
        $message = "Windows doesn't say what kind of drive this is, so Rewindle can't use it."
    }
    elseif (-not [bool]$Volume.ready) {
        $reason = 'not_ready'
        $message = "This drive isn't ready. It may be empty, locked or disconnected."
    }
    elseif (-not [string]::Equals([string]$Volume.filesystem, 'NTFS', [StringComparison]::OrdinalIgnoreCase)) {
        $reason = 'not_ntfs'
        $message = "This drive is formatted as $($Volume.filesystem). Rewindle needs a drive formatted as NTFS."
    }
    elseif ([long]$Volume.free_bytes -lt $MinimumFreeBytes) {
        $reason = 'low_free_space'
        $message = "This drive has less than $([Math]::Round($MinimumFreeBytes / 1GB, 1)) GB free."
    }
    return [pscustomobject]@{
        eligible = ($null -eq $reason)
        reason = $reason
        message = $message
    }
}

# Each volume needs root, eligible, filesystem, same_physical_disk_as_system (true, false or null) and free_bytes. The
# recommendation is the eligible NTFS volume that is known to be on a different physical disk from Windows and has the most
# free space (ties go to the lower drive letter). With no such volume nothing is recommended.
function Select-RecommendedVolume {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Volumes)
    $candidates = @(
        $Volumes | Where-Object {
            [bool]$_.eligible -and
            [string]::Equals([string]$_.filesystem, 'NTFS', [StringComparison]::OrdinalIgnoreCase) -and
            $null -ne $_.same_physical_disk_as_system -and
            -not [bool]$_.same_physical_disk_as_system
        }
    )
    if ($candidates.Count -eq 0) {
        return $null
    }
    $best = $candidates |
        Sort-Object @{ Expression = { [long]$_.free_bytes }; Descending = $true }, @{ Expression = { [string]$_.root }; Descending = $false } |
        Select-Object -First 1
    return [string]$best.root
}

function Get-PlanVolumes {
    param([Parameter(Mandatory)][long]$MinimumFreeBytes)
    $systemRoot = [IO.Path]::GetPathRoot($systemDirectory)
    $systemDisks = Get-VolumeDiskNumbers -Drive $systemRoot
    $volumes = @()
    foreach ($disk in @(Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction Stop | Sort-Object DeviceID)) {
        $root = ([string]$disk.DeviceID) + '\'
        $driveType = switch ([int]$disk.DriveType) {
            2 { 'removable' }
            3 { 'fixed' }
            4 { 'network' }
            5 { 'cdrom' }
            6 { 'ram' }
            default { 'unknown' }
        }
        $filesystem = [string]$disk.FileSystem
        $ready = (-not [string]::IsNullOrEmpty($filesystem)) -and $null -ne $disk.Size
        $isSystem = [string]::Equals($root, $systemRoot, [StringComparison]::OrdinalIgnoreCase)
        $samePhysical = $null
        if ($isSystem) {
            $samePhysical = $true
        }
        elseif ($ready -and $driveType -in @('fixed', 'removable') -and $null -ne $systemDisks) {
            $disks = Get-VolumeDiskNumbers -Drive $root
            if ($null -ne $disks) {
                $samePhysical = @($disks | Where-Object { $systemDisks -contains $_ }).Count -gt 0
            }
        }
        $volume = [pscustomobject][ordered]@{
            root = $root
            label = [string]$disk.VolumeName
            filesystem = $filesystem
            drive_type = $driveType
            size_bytes = if ($null -ne $disk.Size) { [long]$disk.Size } else { [long]0 }
            free_bytes = if ($null -ne $disk.FreeSpace) { [long]$disk.FreeSpace } else { [long]0 }
            is_system = $isSystem
            same_physical_disk_as_system = $samePhysical
            ready = $ready
        }
        $eligibility = Get-VolumeEligibility -Volume $volume -MinimumFreeBytes $MinimumFreeBytes
        $volume | Add-Member -NotePropertyName eligible -NotePropertyValue $eligibility.eligible
        $volume | Add-Member -NotePropertyName ineligible_reason -NotePropertyValue $eligibility.reason
        $volume | Add-Member -NotePropertyName ineligible_message -NotePropertyValue $eligibility.message
        $volumes += $volume
    }
    $recommendedRoot = Select-RecommendedVolume -Volumes $volumes
    foreach ($volume in $volumes) {
        $volume | Add-Member -NotePropertyName recommended `
            -NotePropertyValue ($null -ne $recommendedRoot -and [string]::Equals($volume.root, $recommendedRoot, [StringComparison]::OrdinalIgnoreCase))
    }
    return $volumes
}

function Get-OsSummary {
    $caption = $null
    $build = $null
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $caption = [string]$os.Caption
        $build = [string]$os.BuildNumber
    }
    catch {
        $build = [string][Environment]::OSVersion.Version.Build
    }
    $buildNumber = 0
    [void][int]::TryParse($build, [ref]$buildNumber)
    $x64 = [bool][Environment]::Is64BitOperatingSystem
    return [ordered]@{
        caption = $caption
        build = $build
        x64 = $x64
        supported = ($x64 -and $buildNumber -ge 10240)
    }
}

function Test-LegacyEngineInstalled {
    $config = Join-Path $programFilesRoot 'ResticPersonalBackup\backup-config.json'
    try {
        $attributes = [IO.File]::GetAttributes($config)
        return (-not ($attributes -band [IO.FileAttributes]::Directory))
    }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
        return $false
    }
    catch {
        # Same rule as the dashboard: an unreadable root counts as installed, so it is never passed over.
        return $true
    }
}

# Whether Rewindle's program folder is there. An empty one is no installation: a removal leaves one behind when a program still
# had it as its working folder. One that can't be read counts as there.
function Test-ProgramFilesPresent {
    if (-not (Test-Path -LiteralPath $installRoot)) { return $false }
    try {
        $item = Get-Item -LiteralPath $installRoot -Force
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $true }
        return @(Get-ChildItem -LiteralPath $installRoot -Force | Select-Object -First 1).Count -gt 0
    }
    catch {
        return $true
    }
}

function Get-RewindleInstallInfo {
    $rootExists = Test-ProgramFilesPresent
    $registered = Test-Path -LiteralPath $installRegistry
    # A Start menu shortcut or a backup, dashboard or Google Drive verification task left behind by a removed program folder
    # counts too: setup refuses to install over them, and the uninstaller (run from setup's maintenance page) removes them after
    # its ownership checks.
    $leftovers = (Test-Path -LiteralPath $startMenuShortcut -PathType Leaf)
    foreach ($taskName in @($backupTaskName, $dashboardTaskName, $cloudVerificationTaskName)) {
        if (-not $leftovers) {
            try { $leftovers = $null -ne (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) } catch { }
        }
    }
    if (-not $rootExists -and -not $registered -and -not $leftovers) {
        return $null
    }
    $installedVersion = $null
    $versionPath = Join-Path $installRoot 'VERSION'
    try {
        if (Test-Path -LiteralPath $versionPath -PathType Leaf) {
            $text = ([IO.File]::ReadAllText($versionPath)).Trim()
            if ($text -match '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') { $installedVersion = $text }
        }
        if (-not $installedVersion -and $registered) {
            $text = [string](Get-ItemProperty -LiteralPath $installRegistry -ErrorAction Stop).DisplayVersion
            if ($text -match '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') { $installedVersion = $text }
        }
    }
    catch {
    }
    return [ordered]@{
        version = $installedVersion
        install_root = $installRoot
    }
}

# A backup folder as an earlier installation recorded it: a full, normalized path below the root of a lettered drive. Anything
# else in a record is not trusted as a place to suggest.
function Test-KeptRepositoryPath {
    param([object]$Value)
    if ($Value -isnot [string] -or $Value.Length -lt 4 -or $Value.Length -gt 1024) { return $false }
    if ($Value -cnotmatch '^[A-Za-z]:\\[^\\]' -or $Value -match '["*?<>|\x00-\x1f]' -or $Value.IndexOf(':', 2) -ge 0) { return $false }
    try { $full = [IO.Path]::GetFullPath($Value) } catch { return $false }
    # GetFullPath folds "." and ".." segments, doubled separators and trailing dots, so only a path that was already in that form
    # comes back unchanged.
    return ([string]::Equals($full, $Value, [StringComparison]::Ordinal) -and -not $full.EndsWith('\'))
}

# The local time of day (HH:mm) a task trigger's start means, or $null when it can't be read. 0.2.0-alpha.1 and alpha.2 kept
# New-ScheduledTaskTrigger's own start, which is in UTC ("...T05:00:00Z" for 02:00 at UTC-3); one without an offset is already
# a local clock time.
function ConvertTo-LocalTimeOfDay {
    param([string]$StartBoundary)
    if ($StartBoundary -match '(Z|[+-]\d{2}:\d{2})$') {
        $invariant = [Globalization.CultureInfo]::InvariantCulture
        $moment = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse($StartBoundary, $invariant, [Globalization.DateTimeStyles]::None, [ref]$moment)) { return $null }
        return $moment.ToLocalTime().ToString('HH:mm', $invariant)
    }
    if ($StartBoundary -match 'T([01]\d|2[0-3]):([0-5]\d)') { return $Matches[1] + ':' + $Matches[2] }
    return $null
}

# The local time of day the backup task runs, or $null when it can't be read.
function Get-BackupTaskTime {
    try {
        $task = Get-ScheduledTask -TaskName $backupTaskName -ErrorAction Stop
        return ConvertTo-LocalTimeOfDay -StartBoundary ([string]@($task.Triggers)[0].StartBoundary)
    }
    catch {
    }
    return $null
}

# The choices of a backup task beyond its time, which Edit schedule sets: its days (null for every day), whether automatic
# backups are on, catch-up, wake and the two battery choices. $null when the task doesn't say them.
function Get-TaskScheduleChoices {
    param([object]$Task)
    try {
        $settings = $Task.Settings
        $trigger = @($Task.Triggers)[0]
        $days = $null
        if ($null -ne $trigger.PSObject.Properties['DaysOfWeek']) {
            $names = @('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat')
            $mask = [int]$trigger.DaysOfWeek
            $days = @(0..6 | Where-Object { $mask -band (1 -shl $_) } | ForEach-Object { $names[$_] })
            if ($days.Count -eq 0) { return $null }
        }
        return [ordered]@{
            days = $days
            enabled = [bool]$settings.Enabled
            start_when_available = [bool]$settings.StartWhenAvailable
            wake_to_run = [bool]$settings.WakeToRun
            allow_start_on_batteries = -not [bool]$settings.DisallowStartIfOnBatteries
            stop_if_going_on_batteries = [bool]$settings.StopIfGoingOnBatteries
        }
    }
    catch {
        return $null
    }
}

# The same choices as a removal noted them; $null for an older note, which has none, or one that can't be used.
function ConvertTo-ScheduleChoices {
    param([object]$Value)
    try {
        foreach ($name in @('enabled', 'start_when_available', 'wake_to_run', 'allow_start_on_batteries', 'stop_if_going_on_batteries')) {
            if ($Value.$name -isnot [bool]) { return $null }
        }
        $days = $null
        if ($null -ne $Value.days) {
            $days = @(@('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat') | Where-Object { @($Value.days) -ccontains $_ })
            if ($days.Count -eq 0 -or $days.Count -ne @($Value.days).Count) { return $null }
        }
        return [ordered]@{
            days = $days
            enabled = $Value.enabled
            start_when_available = $Value.start_when_available
            wake_to_run = $Value.wake_to_run
            allow_start_on_batteries = $Value.allow_start_on_batteries
            stop_if_going_on_batteries = $Value.stop_if_going_on_batteries
        }
    }
    catch {
        return $null
    }
}

# Whether the state folder may be read: it is a normal folder that Administrators or SYSTEM own (see Assert-StateFolderOwner).
function Test-StateFolderTrusted {
    try {
        return ((Test-Path -LiteralPath $stateRoot -PathType Container) -and
            -not ((Get-Item -LiteralPath $stateRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -and
            (Test-TrustedStateOwner -OwnerSid (Get-FeedOwnerSid -Path $stateRoot)))
    }
    catch {
        return $false
    }
}

# What the earlier installation backed up, and when, so that setting Rewindle up again starts from it: its settings and backup
# task while it is still installed; after a removal the note the uninstaller left (previous-setup.json), or else the folders of
# the latest verified backup. Returns { folders (path, exists), schedule, vss, schedule_choices }, or $null when nothing says;
# schedule, vss and schedule_choices are $null when not known. Like Get-KeptRepository it only reads, never throws, and reads
# nothing from a state folder that Administrators or SYSTEM don't own.
function Get-PreviousChoices {
    try {
        $records = @(Join-Path $installRoot 'backup-config.json')
        if (Test-StateFolderTrusted) {
            $records += @((Join-Path $stateRoot 'previous-setup.json'), (Join-Path $stateRoot 'last-success.json'))
        }
        foreach ($path in $records) {
            try {
                if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
                if ((Get-Item -LiteralPath $path -Force).Length -gt 16MB) { continue }
                $document = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
                $properties = $document.PSObject.Properties
                if ($null -eq $properties['schema_version'] -or $document.schema_version -ne 1 -or $null -eq $properties['sources']) { continue }
                $folders = @()
                $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                foreach ($source in @($document.sources)) {
                    if ($source -isnot [string] -or $source.Length -gt 1024 -or $source -notmatch '^[A-Za-z]:\\' -or
                        $source -match '["*?<>|\x00-\x1f]') { continue }
                    $full = [IO.Path]::GetFullPath($source)
                    # The restore canary is Rewindle's own folder, not one the person chose.
                    if ((Test-IsWithin -Candidate $full -Parent $stateRoot) -or (Test-IsWithin -Candidate $full -Parent $installRoot)) { continue }
                    if (-not $seen.Add($full)) { continue }
                    $folders += [ordered]@{ path = $full; exists = [bool](Test-Path -LiteralPath $full -PathType Container) }
                    if ($folders.Count -ge 64) { break }
                }
                if ($folders.Count -eq 0) { continue }
                $vss = $null
                if ($null -ne $properties['use_vss'] -and $document.use_vss -is [bool]) { $vss = $document.use_vss }
                $schedule = $null
                $choices = $null
                if ($path -eq $records[0]) {
                    $schedule = Get-BackupTaskTime
                    try { $choices = Get-TaskScheduleChoices -Task (Get-ScheduledTask -TaskName $backupTaskName -ErrorAction Stop) }
                    catch { }
                }
                else {
                    if ($null -ne $properties['schedule'] -and [string]$document.schedule -match '^([01]\d|2[0-3]):[0-5]\d$') {
                        $schedule = [string]$document.schedule
                    }
                    if ($null -ne $properties['schedule_choices']) {
                        $choices = ConvertTo-ScheduleChoices -Value $document.schedule_choices
                    }
                }
                return [ordered]@{ folders = @($folders); schedule = $schedule; vss = $vss; schedule_choices = $choices }
            }
            catch {
                continue
            }
        }
    }
    catch {
    }
    return $null
}

# Changes an earlier installation started and never finished. The engine starts no backup while one's record is in the state
# folder, and of them only a key change is something this install can still finish (the initializer tries it).
function Get-UnfinishedChanges {
    if (-not (Test-StateFolderTrusted)) { return }
    foreach ($change in @(
        @('source-update.journal.json', 'folders',
            'Rewindle was removed before it finished changing your backup folders. Setup sets that unfinished change aside so backups can run. Check that the folders you back up are the ones you want.'),
        @('repository-relocation.journal.json', 'move',
            'Rewindle was removed before it finished moving your backups. Setup sets that unfinished move aside so backups can run. Check that the backup location is the one you want; the move may have left a partial copy at the new place.'),
        @('credential-rotation.journal.json', 'keys',
            'Rewindle was removed before it finished changing your backup keys. Setup sets that unfinished change aside so backups can run. Run the Recovery readiness check in Rewindle and keep a new copy of your recovery key.',
            'Rewindle was removed before it finished changing your backup keys. Setup finishes that change, undoes it or sets it aside, so backups can run. Run the Recovery readiness check in Rewindle and keep a new copy of your recovery key.'),
        @('plan-migration.journal.json', 'settings',
            'Rewindle was removed before it finished changing your backup settings. Setup sets that unfinished change aside so backups can run. Check your settings in Rewindle.')
    )) {
        if (Test-Path -LiteralPath (Join-Path $stateRoot $change[0]) -PathType Leaf) {
            # notice says what setup did; planned, what a plan can promise before the initializer has tried the change.
            [pscustomobject]@{ file = $change[0]; kind = $change[1]; notice = $change[2]; planned = $change[$change.Count - 1] }
        }
    }
}

# The time a record was written, from one of its ISO-8601 UTC fields. Windows PowerShell leaves those as text; a newer
# PowerShell may already have turned them into a [datetime].
function ConvertTo-KeptRecordTime {
    param([object]$Value)
    if ($Value -is [datetime]) {
        $moment = if ($Value.Kind -eq [DateTimeKind]::Unspecified) { [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc) } else { $Value }
        return [DateTimeOffset]::new($moment.ToUniversalTime())
    }
    if ($Value -isnot [string] -or $Value -cnotmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|[+-]\d\d:\d\d)$') { return $null }
    $parsed = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
        return $null
    }
    return $parsed
}

# The access a configuration or state record names. This function is byte-identical in Install-ResticBackuper.ps1 and
# Uninstall-ResticBackuper.ps1 (tests/test_setup_contract.py keeps the two equal); it never stops an install's plan or an uninstall.
function Get-RecordedRepositoryAccess {
    # The access a configuration or state record names: 'password' (also when the key is absent), 'no_password', or
    # $null when it names anything else. Callers treat $null as "can't tell".
    param([object]$Record)
    if ($null -eq $Record) { return $null }
    $property = $Record.PSObject.Properties['repository_access']
    if ($null -eq $property) { return 'password' }
    $value = $property.Value
    if ($value -is [string] -and $value -cin @('password', 'no_password')) { return [string]$value }
    return $null
}

# Where the backups of an earlier installation are, from the records it left in the state folder that an uninstall keeps:
# repository.json (written when its backup location was set up, and rewritten with relocated_utc when Manage-Repository.ps1
# completes a move of it) and last-success.json and status.json (written by every backup, so they name the place each backup
# used). The newest record wins. Returns { repository, storage_mode, repository_access, repository_volume_serial } (the last
# says which drive they were on, and is $null when the record doesn't), or $null when there is no such record, when this
# account can't read the records (only the account that installed is given access), when they are malformed or name a way of
# opening the backups setup doesn't know, or when those backups have a password and the stored password they need is gone, so
# setup could not carry on with them (backups without a password need nothing stored). It reads those small files only, never
# the backup folder (which may be on Google Drive), and never throws. As everywhere else (Assert-StateFolderOwner), nothing
# is read from a state folder that is a link or that Administrators or SYSTEM don't own, since any account can create that
# folder; here an owner that can't be read counts as one they don't own.
function Get-KeptRepository {
    try {
        if (-not (Test-Path -LiteralPath $stateRoot -PathType Container)) { return $null }
        if ((Get-Item -LiteralPath $stateRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $null }
        if (-not (Test-TrustedStateOwner -OwnerSid (Get-FeedOwnerSid -Path $stateRoot))) { return $null }
        $kept = $null
        $keptTime = $null
        foreach ($record in @(
            @('repository.json', @('initialized_utc', 'updated_utc', 'relocated_utc')),
            @('last-success.json', @('started_utc', 'finished_utc')),
            @('status.json', @('started_utc', 'finished_utc'))
        )) {
            try {
                $path = Join-Path $stateRoot $record[0]
                if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
                if ((Get-Item -LiteralPath $path -Force).Length -gt 16MB) { continue }
                $document = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
                if ($null -eq $document -or $document -isnot [Management.Automation.PSCustomObject]) { continue }
                $properties = $document.PSObject.Properties
                if ($null -eq $properties['schema_version'] -or $document.schema_version -ne 1) { continue }
                if ($null -eq $properties['repository'] -or -not (Test-KeptRepositoryPath -Value $document.repository)) { continue }
                $mode = 'local_ntfs'
                if ($null -ne $properties['repository_storage_mode']) {
                    $mode = $document.repository_storage_mode
                    if ($mode -isnot [string] -or $mode -cnotin @('local_ntfs', 'google_drivefs_stream')) { continue }
                }
                $access = Get-RecordedRepositoryAccess -Record $document
                if ($null -eq $access) { continue }
                $written = $null
                foreach ($name in $record[1]) {
                    if ($null -eq $properties[$name]) { continue }
                    $time = ConvertTo-KeptRecordTime -Value $document.$name
                    if ($null -ne $time -and ($null -eq $written -or $time -gt $written)) { $written = $time }
                }
                if ($null -eq $written) { continue }
                if ($null -eq $keptTime -or $written -gt $keptTime) {
                    $serial = if ($null -ne $properties['repository_volume_serial']) { [string]$document.repository_volume_serial } else { $null }
                    $kept = [pscustomobject]@{ repository = [string]$document.repository; storage_mode = $mode; repository_access = $access; repository_volume_serial = $serial }
                    $keptTime = $written
                }
            }
            catch {
                # Unreadable for this account, being replaced, or not JSON: this record says nothing.
                continue
            }
        }
        # Backups with a password can be carried on only with the password stored for them; backups without one need none.
        if ($null -ne $kept -and $kept.repository_access -ceq 'password' -and -not (Test-Path -LiteralPath $secretFile -PathType Leaf)) {
            return $null
        }
        return $kept
    }
    catch {
        return $null
    }
}

# Whether two folder paths name the same folder (Windows compares names without regard to case); a path that isn't one is
# never the same. With -AnyDriveLetter the letter is not compared: a drive can have another one on another PC.
function Test-SameFolderPath {
    param([string]$First, [string]$Second, [switch]$AnyDriveLetter)
    try {
        $one = Get-NormalizedPath -Path $First
        $other = Get-NormalizedPath -Path $Second
        if ($AnyDriveLetter -and $one -match '^[A-Za-z]:' -and $other -match '^[A-Za-z]:') {
            $one = $one.Substring(2)
            $other = $other.Substring(2)
        }
        return [string]::Equals($one, $other, [StringComparison]::OrdinalIgnoreCase)
    }
    catch {
        return $false
    }
}

# What the recovery tools next to the backups say about how they are opened. Setup wrote backup-config.json and
# recovery-manifest.json there when the backups were set up; both must name this backup folder and say the same. Returns
# 'password' or 'no_password' when they do, $null when the folder holds neither file, and 'unknown' when it holds only one, when
# one can't be read or names another folder or an access setup doesn't know, or when the two disagree. It never throws.
function Get-RecoveryToolsRepositoryAccess {
    $paths = @((Join-Path $recoveryTools 'backup-config.json'), (Join-Path $recoveryTools 'recovery-manifest.json'))
    try {
        $present = @($paths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
        if ($present.Count -eq 0) { return $null }
        if ($present.Count -ne $paths.Count) { return 'unknown' }
        $answers = @()
        foreach ($path in $paths) {
            if ((Get-Item -LiteralPath $path -Force).Length -gt 16MB) { return 'unknown' }
            $document = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
            if ($null -eq $document -or $document -isnot [Management.Automation.PSCustomObject]) { return 'unknown' }
            $folder = $document.PSObject.Properties['repository']
            if ($null -eq $folder -or $folder.Value -isnot [string] -or -not (Test-SameFolderPath -First $folder.Value -Second $repositoryPath -AnyDriveLetter)) { return 'unknown' }
            $access = Get-RecordedRepositoryAccess -Record $document
            if ($null -eq $access) { return 'unknown' }
            $answers += $access
        }
        if ($answers[0] -ceq $answers[1]) { return $answers[0] }
        return 'unknown'
    }
    catch {
        return 'unknown'
    }
}

# How the backups already in the chosen backup folder are opened, as earlier installations recorded it: 'password' or
# 'no_password' when a record says so (the kept record that names this folder, else the recovery tools beside it), 'unknown'
# when the folder holds backups (a Restic config file) that no record describes, and $null when it holds none. Only records are
# read, never the backups: the install itself asks Restic, and nothing here is a verdict. It runs after Resolve-RepositorySelection.
function Get-ExistingRepositoryAccess {
    if (-not $repositoryPreviouslyInitialized) { return $null }
    $kept = Get-KeptRepository
    if ($null -ne $kept -and (Test-SameFolderPath -First ([string]$kept.repository) -Second $repositoryPath)) {
        return [string]$kept.repository_access
    }
    $tools = Get-RecoveryToolsRepositoryAccess
    if ($null -ne $tools) { return $tools }
    return 'unknown'
}

# The choice for this install, from -RepositoryAccess and from how the backups already in the folder are recorded. Nothing
# ever changes the way existing backups open: a parameter that says otherwise is not followed here, it is checked against the
# backups themselves by the install (and refused there).
function Get-RepositoryAccessDecision {
    param([string]$Given, [string]$Existing)
    if (-not [string]::IsNullOrEmpty($Given)) {
        return [pscustomobject]@{ access = $Given; source = 'parameter' }
    }
    if ($Existing -ceq 'password' -or $Existing -ceq 'no_password') {
        return [pscustomobject]@{ access = $Existing; source = 'recorded' }
    }
    if ($Existing -ceq 'unknown') {
        return [pscustomobject]@{ access = $null; source = $null }
    }
    return [pscustomobject]@{ access = 'password'; source = 'default' }
}

# The warning for a choice that contradicts what is recorded for the backups already in the folder, or $null when there is none.
function Get-RepositoryAccessDifferenceMessage {
    param([string]$Existing, [string]$Chosen)
    if ($Existing -ceq 'no_password' -and $Chosen -ceq 'password') {
        return 'The backups in this location were made without a password. If they still open without one, Setup stops before changing anything. Choose no password to continue them, or choose another location.'
    }
    if ($Existing -ceq 'password' -and $Chosen -ceq 'no_password') {
        return 'The backups in this location were made with a password. If they still need one, Setup stops before changing anything. Choose a password to continue them, or choose another location.'
    }
    return $null
}

# ValidateSet ignores case in Windows PowerShell, and every reader of backup-config.json refuses anything but the two exact
# spellings, so a value written in capitals is refused here, before it can reach the configuration (a plan reports it too).
function Assert-RepositoryAccessValue {
    if (-not $invocationParameters.ContainsKey('RepositoryAccess')) { return }
    if ($RepositoryAccess -cnotin @('password', 'no_password')) {
        Stop-InstallValidation -Code 'repository_access_invalid' -Field 'repository' `
            -Message "Setup doesn't know the password choice '$RepositoryAccess'. Use password or no_password, written in lower case." `
            -Console "RepositoryAccess must be password or no_password, written in lower case (received '$RepositoryAccess')."
    }
}

# Backups without a password can't be started while an unfinished change to the keys of earlier backups is waiting in the kept
# state: the engine refuses everything until that change is finished, and finishing it needs a password.
function Assert-NoPendingKeyChange {
    if ($script:repositoryAccessMode -cne 'no_password') { return }
    $journal = Join-Path $stateRoot 'credential-rotation.journal.json'
    if (Test-Path -LiteralPath $journal -PathType Leaf) {
        Stop-InstallValidation -Code 'repository_access_rotation_pending' -Field 'repository' -Path $stateRoot `
            -Message "An unfinished change to the keys of earlier backups is waiting. To finish it, run Setup with a password for those backups. To start new backups without a password, move the folder $stateRoot aside first." `
            -Console "credential-rotation.journal.json in $stateRoot belongs to earlier backups with a password; finish it, or move the folder aside to start new backups without a password."
    }
}

# What Setup says about backups with a password whose password this PC doesn't have. The plan and the preflight say it as it is
# (nothing has been started yet); the install's refusal (initializer exit 7) adds the ending of the others. It is defined here,
# before the plan-only exit, because a plan says it too.
function Get-PasswordUnavailableMessage {
    return "The backups in this location have a password that Rewindle doesn't have on this PC. To carry on with them, give Setup their recovery key. Without it, choose another location for new backups."
}

# Backups with a password can be carried on only with the password this PC stored for them, or with their recovery key
# (-RecoveryKeyFile, which the install checks against them). When the folder holds backups that are recorded as having one and
# neither is here (they were made on another PC, or the state folder was moved aside), nothing in Setup could open them and a
# new password would not either, so the plan and the install's preflight say so now, before anything is changed. Only backups
# recorded as having a password count: backups no record describes are asked about
# later (the initializer refuses them with exit 7), and a choice of no password is checked against the backups themselves.
function Assert-PasswordAvailable {
    if ($script:repositoryAccessMode -cne 'password' -or $script:existingRepositoryAccess -cne 'password') { return }
    if (-not $repositoryPreviouslyInitialized) { return }
    if (Test-Path -LiteralPath $secretFile -PathType Leaf) { return }
    if ($invocationParameters.ContainsKey('RecoveryKeyFile')) { return }
    Stop-InstallValidation -Code 'repository_password_unavailable' -Field 'repository' -Path $repositoryPath `
        -Message (Get-PasswordUnavailableMessage) `
        -Console "The password of the backups in $repositoryPath is not stored on this PC. To carry on with them, run this installer again with -RecoveryKeyFile and the full path of their recovery key file."
}

# Decides how Restic opens this install's backups (see Get-RepositoryAccessDecision) and records what it found. A plan runs it as
# a stage once the backup folder is understood; an install runs it in its preflight. The console question for a new backup
# comes later, once the folders are chosen and before the checks that depend on the answer (see Invoke-InstallPreflight).
function Resolve-RepositoryAccess {
    Assert-RepositoryAccessValue
    $script:repositoryAccessMode = $null
    $script:repositoryAccessSource = $null
    $script:existingRepositoryAccess = Get-ExistingRepositoryAccess
    $given = if ($invocationParameters.ContainsKey('RepositoryAccess')) { [string]$RepositoryAccess } else { $null }
    $decision = Get-RepositoryAccessDecision -Given $given -Existing $script:existingRepositoryAccess
    $script:repositoryAccessMode = $decision.access
    $script:repositoryAccessSource = $decision.source
    Assert-NoPendingKeyChange
    Assert-PasswordAvailable
}

function Get-DriveFsInfo {
    $result = [ordered]@{ detected = $false; my_drive_root = $null }
    if (-not (Test-Path -LiteralPath $expectedDriveFsRoot -PathType Container)) {
        return $result
    }
    if (-not (Get-Process -Name GoogleDriveFS -ErrorAction SilentlyContinue | Select-Object -First 1)) {
        return $result
    }
    try {
        $mount = Get-RepositoryVolume -Path $expectedDriveFsRoot
    }
    catch {
        return $result
    }
    if (Test-DriveFsMount -Volume $mount) {
        $result.detected = $true
        $result.my_drive_root = $expectedDriveFsRoot
    }
    return $result
}

function Get-PlanKnownFolders {
    $defaults = @(Get-DefaultSources)
    $folders = Get-KnownFolderPaths
    $list = @()
    foreach ($key in @('Desktop', 'Documents', 'Pictures', 'Music', 'Videos', 'Downloads', 'Favorites')) {
        $path = if ($folders.Contains($key)) { [string]$folders[$key] } else { '' }
        $exists = (-not [string]::IsNullOrWhiteSpace($path)) -and (Test-Path -LiteralPath $path -PathType Container)
        $selected = $false
        if ($exists) {
            $full = [IO.Path]::GetFullPath($path)
            $selected = @($defaults | Where-Object { [string]::Equals($_, $full, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
        }
        $list += [ordered]@{
            key = $key
            path = if ([string]::IsNullOrWhiteSpace($path)) { $null } else { $path }
            exists = [bool]$exists
            default_selected = [bool]$selected
        }
    }
    return $list
}

# Can the unelevated account read the recovery key? These functions answer from the key file's DACL and the account's
# unelevated group list; docs/setup-contract.md, section 5 explains why that is enough and what it assumes.
function Convert-FileAccessMask {
    param([long]$Mask)
    # The generic rights are decimal because PowerShell reads 0x80000000 as a negative 32-bit number.
    $genericAll = [long]268435456
    $genericRead = [long]2147483648
    $genericWrite = [long]1073741824
    $genericExecute = [long]536870912
    $mapped = $Mask -band [long]33554431
    if (($Mask -band $genericAll) -ne 0) { $mapped = $mapped -bor [long]2032127 }      # FILE_ALL_ACCESS
    if (($Mask -band $genericRead) -ne 0) { $mapped = $mapped -bor [long]1179785 }     # FILE_GENERIC_READ
    if (($Mask -band $genericWrite) -ne 0) { $mapped = $mapped -bor [long]1179926 }    # FILE_GENERIC_WRITE
    if (($Mask -band $genericExecute) -ne 0) { $mapped = $mapped -bor [long]1179808 }  # FILE_GENERIC_EXECUTE
    return $mapped
}

function Test-DescriptorGrantsAccess {
    param(
        [Parameter(Mandatory)][Security.AccessControl.RawSecurityDescriptor]$Descriptor,
        [Parameter(Mandatory)][string[]]$Sids,
        [long]$Mask = 0x120089
    )
    $acl = $Descriptor.DiscretionaryAcl
    if ($null -eq $acl) {
        return $true
    }
    $remaining = $Mask
    foreach ($ace in $acl) {
        if ($ace -isnot [Security.AccessControl.CommonAce]) { continue }
        if (([int]$ace.AceFlags -band [int][Security.AccessControl.AceFlags]::InheritOnly) -ne 0) { continue }
        if ($Sids -notcontains $ace.SecurityIdentifier.Value) { continue }
        $aceMask = Convert-FileAccessMask -Mask ([long][BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$ace.AccessMask), 0))
        if ($ace.AceType -eq [Security.AccessControl.AceType]::AccessDenied) {
            if (($aceMask -band $remaining) -ne 0) { return $false }
        }
        elseif ($ace.AceType -eq [Security.AccessControl.AceType]::AccessAllowed) {
            $remaining = $remaining -band (-bnot $aceMask)
            if ($remaining -eq 0) { return $true }
        }
    }
    return ($remaining -eq 0)
}

# The groups the same account has when it is not elevated. An elevated token carries Administrators as an active group; the
# filtered token the account uses the rest of the time does not, unless User Account Control is off.
function Get-UnelevatedTokenSids {
    $current = [Security.Principal.WindowsIdentity]::GetCurrent()
    $sids = [Collections.Generic.List[string]]::new()
    [void]$sids.Add($current.User.Value)
    $filtered = $true
    try {
        $policies = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction Stop
        if ($policies.PSObject.Properties.Name -contains 'EnableLUA' -and [int]$policies.EnableLUA -eq 0) {
            $filtered = $false
        }
    }
    catch {
    }
    if ($current.User.Value -match '-500$') {
        # The built-in Administrator account is not filtered unless FilterAdministratorToken is set.
        $filtered = $false
        try {
            $policies = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction Stop
            if ($policies.PSObject.Properties.Name -contains 'FilterAdministratorToken' -and [int]$policies.FilterAdministratorToken -eq 1) {
                $filtered = $true
            }
        }
        catch {
        }
    }
    foreach ($group in $current.Groups) {
        $value = $group.Value
        if ($filtered -and ($value -eq 'S-1-5-32-544' -or $value -eq 'S-1-5-114')) { continue }
        [void]$sids.Add($value)
    }
    return $sids
}

function Test-FileReadableByUser {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$Sids
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }
    try {
        if (-not $Sids) { $Sids = Get-UnelevatedTokenSids }
        $security = [IO.File]::GetAccessControl($Path, [Security.AccessControl.AccessControlSections]::Access)
        $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($security.GetSecurityDescriptorSddlForm([Security.AccessControl.AccessControlSections]::Access))
        return (Test-DescriptorGrantsAccess -Descriptor $descriptor -Sids $Sids)
    }
    catch {
        return $null
    }
}

# ---------------------------------------------------------------------------------------------------------------------------
# Validation stages. A real install runs them in this order and stops at the first problem (the finding's console text is the
# message it has always printed). -PlanOnly runs the same functions and collects what they report.
# ---------------------------------------------------------------------------------------------------------------------------

function Assert-ScheduleValue {
    if ($Schedule -notmatch '^([01]\d|2[0-3]):[0-5]\d$') {
        Stop-InstallValidation -Code 'schedule_invalid' -Field 'schedule' `
            -Message "The backup time '$Schedule' isn't a valid time. Use the 24-hour clock, for example 02:00." `
            -Console "Schedule must be a 24-hour time written HH:mm, for example 02:00 (received '$Schedule')."
    }
}

function Read-PayloadVersion {
    $versionFile = Join-Path $payloadRoot 'VERSION'
    if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) {
        Stop-PayloadFinding -Code 'payload_incomplete' -Console 'Payload VERSION file is missing.'
    }
    $text = (Get-Content -LiteralPath $versionFile -Raw).Trim()
    if ($text -notmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') {
        Stop-InstallValidation -Code 'payload_version_invalid' -Field 'environment' `
            -Message 'The Rewindle setup files carry a version number setup does not understand. Download Rewindle again.' `
            -Console "Payload version is invalid: $text"
    }
    $script:version = $text
}

function Resolve-StorageSettings {
    if ($RepositoryStorageMode -eq 'google_drivefs_stream') {
        if ([string]::IsNullOrWhiteSpace($DriveFsMyDriveRoot)) {
            $script:DriveFsMyDriveRoot = $expectedDriveFsRoot
        }
        if ([string]::IsNullOrWhiteSpace($DriveFsCacheDirectory)) {
            $script:DriveFsCacheDirectory = $expectedDriveFsCache
        }
        $script:DriveFsMyDriveRoot = Resolve-InputPath -Path $DriveFsMyDriveRoot -Field 'storage_mode' `
            -NotAbsoluteCode 'drivefs_root_unsupported' `
            -NotAbsoluteMessage "Rewindle can only use Google Drive when it appears as $expectedDriveFsRoot." `
            -InvalidCode 'drivefs_root_unsupported' `
            -InvalidMessage "Rewindle can only use Google Drive when it appears as $expectedDriveFsRoot."
        $script:DriveFsCacheDirectory = Resolve-InputPath -Path $DriveFsCacheDirectory -Field 'storage_mode' `
            -NotAbsoluteCode 'drivefs_cache_unsupported' `
            -NotAbsoluteMessage "Rewindle expects Google Drive's cache in $expectedDriveFsCache." `
            -InvalidCode 'drivefs_cache_unsupported' `
            -InvalidMessage "Rewindle expects Google Drive's cache in $expectedDriveFsCache."
        if (-not [string]::Equals($DriveFsMyDriveRoot, $expectedDriveFsRoot, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-InstallValidation -Code 'drivefs_root_unsupported' -Field 'storage_mode' `
                -Message "Rewindle can only use Google Drive when it appears as $expectedDriveFsRoot." `
                -Console "google_drivefs_stream requires the exact My Drive root $expectedDriveFsRoot" -Path $DriveFsMyDriveRoot
        }
        if (-not [string]::Equals($DriveFsCacheDirectory, $expectedDriveFsCache, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-InstallValidation -Code 'drivefs_cache_unsupported' -Field 'storage_mode' `
                -Message "Rewindle expects Google Drive's cache in $expectedDriveFsCache, the standard place for this Windows account." `
                -Console "drivefs_cache_directory must be the current user's Google DriveFS cache: $expectedDriveFsCache" -Path $DriveFsCacheDirectory
        }
    }
    elseif ($invocationParameters.ContainsKey('DriveFsMyDriveRoot') -or
        $invocationParameters.ContainsKey('DriveFsCacheDirectory')) {
        Stop-InstallValidation -Code 'drivefs_options_without_mode' -Field 'storage_mode' `
            -Message 'Google Drive folders were given, but backups are not set to be kept in Google Drive.' `
            -Console 'DriveFS path parameters require -RepositoryStorageMode google_drivefs_stream.'
    }
}

# Where setup keeps backups when the user did not say: the console asks, a plan proposes its recommended drive.
function Get-RepositoryInput {
    if ($Repository) {
        return
    }
    if ($PlanOnly) {
        $script:Repository = $planDefaultRepository
        if (-not $Repository) {
            Stop-InstallValidation -Code 'repository_required' -Field 'repository' `
                -Message 'Choose where your backups should be kept. No drive other than the Windows drive was found to suggest.' `
                -Console 'A repository path is required; no safe non-system default was found.'
        }
        return
    }
    if ($Unattended) {
        Stop-InstallValidation -Code 'repository_required' -Field 'repository' `
            -Message 'Choose where your backups should be kept.' -Console '-Repository is required with -Unattended.'
    }
    # A reinstall suggests the folder that already holds this PC's backups, so it carries on with them instead of starting a
    # second, empty backup somewhere else.
    $kept = Get-KeptRepository
    $keptFits = $null -ne $kept -and $kept.storage_mode -eq $RepositoryStorageMode
    if ($keptFits) {
        Write-Host "Backups from an earlier installation are in $($kept.repository). Press Enter to keep using them."
    }
    elseif ($null -ne $kept) {
        Write-Host "Backups from an earlier installation are in $($kept.repository). To keep using them, run setup again with -RepositoryStorageMode $($kept.storage_mode)."
    }
    $defaultRepository = if ($keptFits) {
        $kept.repository
    } elseif ($RepositoryStorageMode -eq 'google_drivefs_stream') {
        Join-Path $DriveFsMyDriveRoot $defaultRepositorySuffix
    } else {
        Get-DefaultRepository
    }
    if ($defaultRepository) {
        $prompt = if ($RepositoryStorageMode -eq 'google_drivefs_stream') {
            "Repository path strictly beneath $DriveFsMyDriveRoot [$defaultRepository]"
        } else {
            "Repository path (prefer a separate physical NTFS drive) [$defaultRepository]"
        }
        $answer = Read-Host $prompt
        $script:Repository = if ([string]::IsNullOrWhiteSpace($answer)) { $defaultRepository } else { $answer.Trim() }
    }
    else {
        $answer = Read-Host 'Repository path on a local NTFS volume (prefer a separate physical drive)'
        if ([string]::IsNullOrWhiteSpace($answer)) {
            Stop-InstallValidation -Code 'repository_required' -Field 'repository' `
                -Message 'Choose where your backups should be kept.' -Console 'A repository path is required; no safe non-system default was found.'
        }
        $script:Repository = $answer.Trim()
    }
}

# Whether there is a folder here that this account may not look into.
function Test-FolderClosed {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
        $null = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop | Select-Object -First 1)
        return $false
    }
    catch [UnauthorizedAccessException] { return $true }
    catch { return $false }
}

function Assert-RecoveryKeyFileValue {
    if (-not $invocationParameters.ContainsKey('RecoveryKeyFile')) { return }
    $usable = $false
    try {
        if ($RecoveryKeyFile -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $RecoveryKeyFile -PathType Leaf)) {
            $item = Get-Item -LiteralPath $RecoveryKeyFile -Force
            $usable = -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $item.Length -le 64KB
        }
    }
    catch { $usable = $false }
    if (-not $usable) {
        Stop-InstallValidation -Code 'recovery_key_file_invalid' -Field 'repository' `
            -Message "Setup can't read that recovery key file. Choose the file again, from a drive with a letter." `
            -Console '-RecoveryKeyFile must be the full path of a recovery key file (a normal file of at most 64 KB).'
    }
}

function Resolve-RepositorySelection {
    Get-RepositoryInput
    $script:repositoryPath = Resolve-InputPath -Path $Repository -Field 'repository' `
        -NotAbsoluteCode 'repository_not_absolute' `
        -NotAbsoluteMessage "The backup folder '$Repository' isn't a complete folder path. Write it out in full, for example D:\Backups\Rewindle." `
        -InvalidCode 'repository_path_invalid' `
        -InvalidMessage "The backup folder '$Repository' isn't a valid folder path."
    # A network path must be refused before any probe could contact it.
    $pathRoot = [IO.Path]::GetPathRoot($repositoryPath)
    if ([string]::IsNullOrWhiteSpace($pathRoot) -or $pathRoot -notmatch '^[A-Za-z]:\\$') {
        Stop-InstallValidation -Code 'repository_not_local' -Field 'repository' `
            -Message "Rewindle can only keep backups on a drive that has a drive letter, such as D:. Network locations aren't supported." `
            -Console 'The alpha installer supports only local drive-letter repositories.' -Path $repositoryPath
    }
    $script:repositoryParent = Split-Path -Parent $repositoryPath
    if (-not $repositoryParent) {
        Stop-InstallValidation -Code 'repository_is_drive_root' -Field 'repository' `
            -Message 'Backups cannot be kept in the top level of a drive. Choose a folder inside it, for example D:\Rewindle.' `
            -Console 'Repository must not be a drive root.' -Path $repositoryPath
    }
    $script:recoveryTools = if ($RepositoryStorageMode -eq 'google_drivefs_stream') {
        Join-Path $programDataRoot 'ResticBackuperRecoveryTools'
    } else {
        Join-Path $repositoryParent 'RecoveryTools'
    }
    if ($RepositoryStorageMode -eq 'google_drivefs_stream' -and
        ((-not (Test-IsWithin -Candidate $repositoryPath -Parent $DriveFsMyDriveRoot)) -or
         [string]::Equals($repositoryPath, $DriveFsMyDriveRoot, [StringComparison]::OrdinalIgnoreCase))) {
        Stop-InstallValidation -Code 'repository_not_in_drivefs' -Field 'repository' `
            -Message "When backups are kept in Google Drive, the backup folder must be inside $DriveFsMyDriveRoot." `
            -Console "A google_drivefs_stream repository must be strictly beneath $DriveFsMyDriveRoot" -Path $repositoryPath
    }
    foreach ($protectedPath in @($installRoot, $stateRoot, $recoveryTools)) {
        if ((Test-IsWithin -Candidate $repositoryPath -Parent $protectedPath) -or (Test-IsWithin -Candidate $protectedPath -Parent $repositoryPath)) {
            Stop-InstallValidation -Code 'repository_overlaps_install' -Field 'repository' `
                -Message "The backup folder can't be inside, or contain, a folder Rewindle uses for itself ($protectedPath). Choose another folder." `
                -Console "Repository overlaps a protected ResticBackuper path: $protectedPath" -Path $repositoryPath
        }
    }
    # A plan runs without administrator rights, and backups that another PC or Windows account set up are closed to it: their
    # folder and the recovery tools beside it name only that account and Administrators. Either may have been opened since
    # (Explorer's "Continue"), renamed or left behind. What is in a closed one is left for the install, which runs as an
    # administrator and checks it all then; a closed backup folder is taken to hold backups.
    $script:repositoryClosed = $PlanOnly -and (Test-FolderClosed -Path $repositoryPath)
    $toolsClosed = $PlanOnly -and (Test-FolderClosed -Path $recoveryTools)
    $linkMessage = "The backup folder, or a folder above it, is a shortcut-like link that Rewindle won't follow. Choose a normal folder."
    Assert-NoReparsePath -Path $repositoryPath -Recurse:(-not $repositoryClosed) -Code 'repository_has_reparse_point' -Field 'repository' -Message $linkMessage
    Assert-NoReparsePath -Path $repositoryParent -Code 'repository_has_reparse_point' -Field 'repository' -Message $linkMessage
    $protectedLinkMessage = "A folder Rewindle needs to protect contains a link, so setup can't use it safely. Remove the link or choose a different backup folder."
    Assert-NoReparsePath -Path $recoveryTools -Recurse:(-not $toolsClosed) -Code 'protected_path_reparse_point' -Field 'environment' -Message $protectedLinkMessage
    Assert-NoReparsePath -Path $installRoot -Code 'protected_path_reparse_point' -Field 'environment' -Message $protectedLinkMessage
    Assert-NoReparsePath -Path $stateRoot -Recurse -Code 'protected_path_reparse_point' -Field 'environment' -Message $protectedLinkMessage
    if ($RepositoryStorageMode -eq 'google_drivefs_stream') {
        $driveLinkMessage = "Google Drive's folders contain a link that Rewindle won't follow."
        Assert-NoReparsePath -Path $DriveFsMyDriveRoot -Code 'drivefs_reparse_point' -Field 'storage_mode' -Message $driveLinkMessage
        Assert-NoReparsePath -Path $DriveFsCacheDirectory -Recurse -Code 'drivefs_reparse_point' -Field 'storage_mode' -Message $driveLinkMessage
    }
    foreach ($existingDirectory in @($repositoryPath, $repositoryParent)) {
        if (Test-Path -LiteralPath $existingDirectory) {
            Assert-NormalDirectory -Path $existingDirectory -Code 'repository_not_a_folder' -Field 'repository' `
                -Message "'$existingDirectory' is a file or a link, not a normal folder. Choose a different backup folder."
        }
    }
    foreach ($existingDirectory in @($recoveryTools, $stateRoot)) {
        if (Test-Path -LiteralPath $existingDirectory) {
            Assert-NormalDirectory -Path $existingDirectory -Code 'protected_path_not_directory' -Field 'environment' `
                -Message "'$existingDirectory' is a file or a link where Rewindle needs a normal folder."
        }
    }
    if (-not $toolsClosed) {
        Assert-RecoveryToolsCompatible -Path $recoveryTools -RepositoryPath $repositoryPath -RepositoryClosed:$repositoryClosed
    }
    $script:repositoryPreviouslyInitialized = $repositoryClosed -or (Test-Path -LiteralPath (Join-Path $repositoryPath 'config') -PathType Leaf)
    if ((Test-Path -LiteralPath $repositoryPath -PathType Container) -and -not $repositoryPreviouslyInitialized) {
        if (@(Get-ChildItem -LiteralPath $repositoryPath -Force | Select-Object -First 1).Count -gt 0) {
            Stop-InstallValidation -Code 'repository_not_empty' -Field 'repository' `
                -Message "The backup folder '$repositoryPath' already contains other files. Choose an empty or new folder." `
                -Console "Repository path is nonempty but is not a Restic repository: $repositoryPath" -Path $repositoryPath
        }
    }
    if ($invocationParameters.ContainsKey('RecoveryKeyFile') -and -not $repositoryPreviouslyInitialized) {
        Stop-InstallValidation -Code 'recovery_key_without_backups' -Field 'repository' -Path $repositoryPath `
            -Message "There are no backups in this folder for the recovery key to open. Choose the folder that holds your backups." `
            -Console "-RecoveryKeyFile was given, but $repositoryPath holds no backups."
    }
}

function Get-SourceCandidates {
    if (-not $SourceList) {
        $defaults = @(Get-DefaultSources)
        if ($PlanOnly) {
            $script:SourceList = $defaults -join ';'
        }
        elseif ($Unattended) {
            Stop-InstallValidation -Code 'sources_required' -Field 'sources' `
                -Message 'Choose at least one folder to back up.' -Console '-SourceList is required with -Unattended.'
        }
        else {
            $previous = Get-PreviousChoices
            if ($null -ne $previous) {
                foreach ($missing in @($previous.folders | Where-Object { -not $_.exists })) {
                    Write-Warning "Backed up before, but not found on this PC now: $($missing.path)"
                }
                # The folder list is separated by semicolons, so a folder with one in its name (the dashboard takes it) can't be given.
                foreach ($unfit in @($previous.folders | Where-Object { $_.exists -and $_.path.Contains(';') })) {
                    Write-Warning "Backed up before, but setup can't take a folder with a semicolon in its name (add it in Rewindle afterwards): $($unfit.path)"
                }
                $before = @($previous.folders | Where-Object { $_.exists -and -not $_.path.Contains(';') } | ForEach-Object { $_.path })
                if ($before.Count -gt 0) {
                    $defaults = $before
                    Write-Host 'Suggesting the folders the earlier installation backed up.'
                }
            }
            $shown = $defaults -join ';'
            $answer = Read-Host "Source folders, separated by semicolons [$shown]"
            $script:SourceList = if ([string]::IsNullOrWhiteSpace($answer)) { $shown } else { $answer.Trim() }
        }
    }
    $candidates = @($SourceList.Split(';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($candidates.Count -eq 0) {
        Stop-InstallValidation -Code 'sources_required' -Field 'sources' `
            -Message 'Choose at least one folder to back up.' -Console 'At least one source directory is required.'
    }
    return $candidates
}

# The top of a drive that keeps permissions holds System Volume Information and other folders that no backup can open, so every
# backup of it would fail (the same refusal as Assert-SourceIsNotWholeDrive in Manage-Sources.ps1).
function Assert-SourceIsNotWholeDrive {
    param([string]$Directory)
    $root = [IO.Path]::GetPathRoot($Directory)
    if (-not [string]::Equals($Directory, $root, [StringComparison]::OrdinalIgnoreCase)) { return }
    if ([IO.DriveInfo]::new($root).DriveFormat -in @('NTFS', 'ReFS')) {
        Stop-InstallValidation -Code 'source_whole_drive' -Field 'sources' `
            -Message "Rewindle can't back up the whole of drive $($root.TrimEnd('\')), because Windows keeps folders on it that no backup can open. Choose the folders on it instead." `
            -Console "A whole NTFS or ReFS drive cannot be a backup source: $Directory" -Path $Directory
    }
}

# Whether the names of a path, from the drive down, hold a run that an exclusion rule matches, as Restic matches an
# --iexclude-file line. The same as Test-SourceRuleMatch in Manage-Sources.ps1.
function Test-SourceRuleMatch {
    param([string]$Directory, [string]$Rule)
    $expression = '(?:^|(?<=/))'
    foreach ($part in $Rule.Replace('\', '/').Split([char[]]@('/'), [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($part -eq '**') {
            $expression += '(?:[^/]+/)*'
            continue
        }
        for ($index = 0; $index -lt $part.Length; $index++) {
            $character = [string]$part[$index]
            $end = if ($character -eq '[') { $part.IndexOf(']', $index + 1) } else { -1 }
            if ($character -eq '*') { $expression += '[^/]*' }
            elseif ($character -eq '?') { $expression += '[^/]' }
            elseif ($end -gt $index + 1) {
                $expression += '[' + $part.Substring($index + 1, $end - $index - 1).Replace('\', '\\').Replace('[', '\[') + ']'
                $index = $end
            }
            else { $expression += [regex]::Escape($character) }
        }
        $expression += '/'
    }
    $names = $Directory.Replace('\', '/').TrimEnd('/') + '/'
    return [regex]::IsMatch($names, $expression, [Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant')
}

# A folder that is, or is inside, something the exclusion list names would be backed up empty: Restic keeps a folder it is given,
# but leaves out each item below it that a rule matches by its full path.
function Assert-SourceIsNotExcluded {
    param([string]$Directory)
    # The list that is about to be installed. A payload without one is reported by the payload checks.
    $excludeFile = Join-Path $payloadRoot 'excludes.txt'
    if (-not (Test-Path -LiteralPath $excludeFile -PathType Leaf)) { return }
    foreach ($line in [IO.File]::ReadAllLines($excludeFile)) {
        $rule = $line.Trim()
        if ($rule.Length -eq 0 -or $rule.StartsWith('#') -or $rule.StartsWith('!')) { continue }
        if (Test-SourceRuleMatch -Directory $Directory -Rule $rule) {
            $name = if ($rule.StartsWith('**/')) { $rule.Substring(3) } else { $rule }
            Stop-InstallValidation -Code 'source_excluded' -Field 'sources' `
                -Message "Nothing in $Directory would be backed up: Rewindle always leaves out `"$name`", and this folder is one, or is inside one. Choose a folder outside it." `
                -Console "The source is left out by the exclusion rule '$rule': $Directory" -Path $Directory
        }
    }
}

function Test-SourceCandidate {
    param(
        [string]$Candidate,
        [object[]]$Accepted,
        [Collections.Generic.HashSet[string]]$Seen
    )
    $source = Resolve-InputPath -Path $Candidate -Field 'sources' `
        -NotAbsoluteCode 'source_not_absolute' `
        -NotAbsoluteMessage "'$Candidate' isn't a complete folder path. Write it out in full, for example C:\Users\you\Documents." `
        -InvalidCode 'source_path_invalid' `
        -InvalidMessage "'$Candidate' isn't a valid folder path."
    # Reject UNC/network and unsupported drive classes before any filesystem
    # probe can contact a remote path or accept a source the manager cannot edit.
    Assert-SourceDrive -Directory $source -UseVss $useVss
    if (-not (Test-Path -LiteralPath $source -PathType Container)) {
        Stop-InstallValidation -Code 'source_not_found' -Field 'sources' `
            -Message "The folder $source can't be found, or Windows won't let setup open it." `
            -Console "Source directory does not exist: $source" -Path $source
    }
    Assert-SourceIsNotWholeDrive -Directory $source
    if (-not $Seen.Add($source)) {
        Stop-InstallValidation -Code 'source_duplicate' -Field 'sources' `
            -Message "The folder $source is in the list more than once." `
            -Console "Duplicate source directory: $source" -Path $source
    }
    foreach ($existingSource in $Accepted) {
        if ((Test-IsWithin -Candidate $source -Parent $existingSource) -or (Test-IsWithin -Candidate $existingSource -Parent $source)) {
            Stop-InstallValidation -Code 'sources_overlap' -Field 'sources' `
                -Message "The folders $source and $existingSource overlap, because one is inside the other. Choose only one of them." `
                -Console "Configured sources must not contain one another: $source and $existingSource" -Path $source
        }
    }
    try {
        Assert-NoReparsePath -Path $source -Code 'source_has_reparse_point' -Field 'sources' -FindingPath $source `
            -Message "The folder $source (or a folder above it) is a link that Rewindle won't follow. Choose the real folder instead."
    }
    catch {
        $finding = Get-InstallFinding -ErrorRecord $_
        if ($null -eq $finding -or $finding.code -cne 'source_has_reparse_point' -or -not (Test-InOneDrive -Path $source)) { throw }
        Stop-InstallValidation -Code 'source_in_onedrive' -Field 'sources' `
            -Message "The folder $source is in OneDrive, and Rewindle can't back up OneDrive folders yet. Leave it out, or move the files out of OneDrive first." `
            -Console "Source folders in OneDrive are not supported yet: $source" -Path $source
    }
    Assert-SourceIsNotExcluded -Directory $source
    if ($repositoryPath -and
        ((Test-IsWithin -Candidate $repositoryPath -Parent $source) -or (Test-IsWithin -Candidate $source -Parent $repositoryPath))) {
        Stop-InstallValidation -Code 'source_overlaps_repository' -Field 'sources' `
            -Message "The folder $source and the backup folder overlap, because one is inside the other. A backup can't be stored inside what it backs up." `
            -Console "Repository and source overlap: $source" -Path $source
    }
    foreach ($protectedPath in @($installRoot, $stateRoot)) {
        if ((Test-IsWithin -Candidate $source -Parent $protectedPath) -or (Test-IsWithin -Candidate $protectedPath -Parent $source)) {
            Stop-InstallValidation -Code 'source_overlaps_install' -Field 'sources' `
                -Message "The folder $source overlaps a folder Rewindle uses for itself and can't be backed up." `
                -Console "Source overlaps ResticBackuper runtime/state and is unsupported in this alpha: $source" -Path $source
        }
    }
    return $source
}

# A console install over an earlier one starts from its backup time and open-file setting, unless they were given. Its folders are
# offered at the folder question.
function Use-PreviousConsoleChoices {
    if ($Unattended) { return }
    $previous = Get-PreviousChoices
    if ($null -eq $previous) { return }
    if (-not $invocationParameters.ContainsKey('Schedule') -and $previous.schedule) { $script:Schedule = $previous.schedule }
    if (-not $invocationParameters.ContainsKey('DisableVss') -and $previous.vss -eq $false) { $script:useVss = $false }
}

# The backup task keeps what the earlier installation chose beyond the time (Edit schedule in the dashboard); where nothing
# says, it backs up every day, catches up, may wake the PC, runs on battery and is turned on.
function Get-InstallScheduleChoices {
    $previous = Get-PreviousChoices
    if ($null -ne $previous -and $null -ne $previous.schedule_choices) { return $previous.schedule_choices }
    return [ordered]@{
        days = $null
        enabled = $true
        start_when_available = $true
        wake_to_run = $true
        allow_start_on_batteries = $true
        stop_if_going_on_batteries = $false
    }
}

function Resolve-SourceSelection {
    $candidates = Get-SourceCandidates
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $accepted = @()
    foreach ($candidate in $candidates) {
        try {
            $accepted += Test-SourceCandidate -Candidate $candidate -Accepted $accepted -Seen $seen
        }
        catch {
            if (-not $PlanOnly) { throw }
            Add-PlanErrorRecord -ErrorRecord $_ -Field 'sources'
        }
    }
    $script:sources = @($accepted)
}

# Administrators and SYSTEM are the only owners a Rewindle state folder has: the permissions phase gives the folder and
# everything in it to Administrators, and the canary phase creates it that way.
function Test-TrustedStateOwner {
    param([string]$OwnerSid)
    return ($OwnerSid -ceq 'S-1-5-32-544' -or $OwnerSid -ceq 'S-1-5-18')
}

# A change that stopped part-way leaves part-written copies behind. The initializer refuses a recovery folder that holds
# anything it doesn't know, so those go before it runs. A folder change's journal is set aside later, with the other
# unfinished changes (Move-UnfinishedChangeRecords), and Setup says so.
function Remove-PartWrittenCopies {
    if (Test-Path -LiteralPath $stateRoot -PathType Container) {
        Get-ChildItem -LiteralPath $stateRoot -Filter 'source-update.journal.*.tmp' -File -Force | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force
        }
    }
    if (Test-Path -LiteralPath $recoveryTools -PathType Container) {
        Get-ChildItem -LiteralPath $recoveryTools -Force | Where-Object { Test-RecoveryToolsLeftover -Entry $_ } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
    }
}

# Any account can create a folder in ProgramData, so an existing state folder that Administrators or SYSTEM don't own may hold
# whatever another account put there: a plan identity a reinstall would adopt, or journals the elevated managers would act
# on, all of which the permissions phase would then make Administrators' own. Nothing in such a folder is read or used. A
# link is left to protected_path_reparse_point. In plan mode an account that can't read the owner leaves the check to the
# elevated install, which treats an unreadable owner as an untrusted one.
function Assert-StateFolderOwner {
    if (-not (Test-Path -LiteralPath $stateRoot -PathType Container)) {
        return
    }
    if ((Get-Item -LiteralPath $stateRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        return
    }
    $owner = $null
    try {
        $owner = Get-FeedOwnerSid -Path $stateRoot
    }
    catch [UnauthorizedAccessException] {
        if ($PlanOnly) { return }
    }
    catch [IO.IOException] {
        if ($PlanOnly) { return }
    }
    if (-not (Test-TrustedStateOwner -OwnerSid $owner)) {
        $ownerText = if ($owner) { $owner } else { 'an owner that could not be read' }
        Stop-InstallValidation -Code 'state_folder_untrusted' -Field 'environment' `
            -Message "Setup won't use the folder $stateRoot, where Rewindle keeps its records, because it doesn't belong to this PC's administrators: another program or account may have made it. Move that folder somewhere else or delete it (Windows will ask an administrator to approve), then run setup again." `
            -Console "The ProgramData state folder is owned by $ownerText, not by Administrators or SYSTEM, so nothing in it is trusted: $stateRoot" -Path $stateRoot
    }
}

# The backup plan an earlier installation recorded in the state folder that an uninstall keeps: plan-state.json, and the plan
# named by last-success.json and status.json. A reinstall continues that plan, because the engine refuses every backup whose
# configured plan_id differs from it, or whose config_generation is lower than the highest one recorded
# (validate_and_record_plan_state in restic_common.py, whose checks this mirrors). Returns $null when there is no such state,
# or in plan mode when this account can't read the state folder (the elevated install reads it and checks again). Otherwise
# also returns the latest verified backup's record (last_success, $null when there is none), which
# Get-ContinuedConfigGeneration compares with the new configuration.
function Get-PreservedPlanIdentity {
    # Nothing is read from a state folder that Administrators or SYSTEM don't own.
    Assert-StateFolderOwner
    $planIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $highest = [long]0
    $lastSuccess = $null
    $unreadable = 'Rewindle''s saved backup state from an earlier installation can''t be used, so setup can''t continue that backup plan. Move the folder ' + $stateRoot + ' somewhere else to start a new one, then run setup again.'
    foreach ($name in @('plan-state.json', 'last-success.json', 'status.json')) {
        $path = Join-Path $stateRoot $name
        $text = $null
        try {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            $text = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false))
        }
        catch [UnauthorizedAccessException] {
            if ($PlanOnly) { return $null }
            throw
        }
        $document = $null
        try { $document = $text | ConvertFrom-Json } catch { $document = $null }
        $required = $name -eq 'plan-state.json'
        if ($null -eq $document -or $document -isnot [Management.Automation.PSCustomObject]) {
            if ($required) {
                Stop-InstallValidation -Code 'preserved_state_unreadable' -Field 'environment' -Message $unreadable `
                    -Console "The kept backup plan state is unreadable or corrupt: $path" -Path $path
            }
            continue
        }
        $properties = $document.PSObject.Properties
        if ($required -and ($null -eq $properties['schema_version'] -or $document.schema_version -ne 1)) {
            Stop-InstallValidation -Code 'preserved_state_unreadable' -Field 'environment' -Message $unreadable `
                -Console "The kept backup plan state has an unsupported schema: $path" -Path $path
        }
        $planId = if ($null -ne $properties['plan_id']) { $document.plan_id } else { $null }
        $generation = if ($null -ne $properties['config_generation']) { $document.config_generation } else { $null }
        if (-not $required -and $null -eq $planId -and $null -eq $generation) { continue }
        if ($planId -isnot [string] -or $planId -cnotmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' -or
            -not ($generation -is [int] -or $generation -is [long]) -or [long]$generation -le 0) {
            Stop-InstallValidation -Code 'preserved_state_unreadable' -Field 'environment' -Message $unreadable `
                -Console "The kept state names an invalid backup-plan identity: $path" -Path $path
        }
        [void]$planIds.Add($planId)
        if ([long]$generation -gt $highest) { $highest = [long]$generation }
        if ($name -eq 'last-success.json') { $lastSuccess = $document }
    }
    if ($planIds.Count -eq 0) {
        return $null
    }
    if ($planIds.Count -gt 1) {
        Stop-InstallValidation -Code 'preserved_state_inconsistent' -Field 'environment' -Message $unreadable `
            -Console "The kept backup state names more than one backup plan: $stateRoot" -Path $stateRoot
    }
    return [pscustomobject]@{ plan_id = @($planIds)[0]; config_generation = $highest; last_success = $lastSuccess }
}

# The folders and files the person had left out of the backup plan this install continues, which Uninstall-ResticBackuper.ps1
# saved in the state folder (left-out.json). Each is checked again against the folders being installed, by the rules the
# backup engine holds it to (configured_exclusions in restic_common.py); one that no longer fits is dropped, so it is backed
# up again. It never stops an install: a list that can't be read leaves nothing out.
function Get-KeptExclusions {
    $result = [pscustomobject]@{ paths = [string[]]@(); unreadable = $false }
    if ($null -eq $preservedPlan) {
        return $result
    }
    $path = Join-Path $stateRoot 'left-out.json'
    try {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $result }
        $item = Get-Item -LiteralPath $path -Force
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -gt 1MB) {
            throw 'The saved left-out list is not a small normal file.'
        }
        $saved = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false, $true)) | ConvertFrom-Json
        if ($saved.schema_version -ne 1 -or $saved.plan_id -cne $preservedPlan.plan_id) { return $result }
        $folders = @($configuredSources | Where-Object { -not [string]::Equals($_, $canarySource, [StringComparison]::OrdinalIgnoreCase) })
        $kept = [Collections.Generic.List[string]]::new()
        $total = 0
        foreach ($value in @($saved.excluded_paths)) {
            if ($value -isnot [string] -or $value.Length -gt 4096 -or $value -cnotmatch '^[A-Za-z]:(\\[^\\/:*?"<>|]+)+$' -or
                $value -match '[\x00-\x1f]|[\x85\xa0]$' -or @($value.Split('\') | Where-Object { $_.EndsWith(' ') -or $_.EndsWith('.') }).Count -gt 0) {
                continue
            }
            # A lone surrogate can't be written into Restic's exclusion file.
            try { [void][Text.UTF8Encoding]::new($false, $true).GetByteCount($value) } catch { continue }
            # Inside exactly one of the folders being backed up (not one of them), and apart from the others left out.
            $inside = @($folders | Where-Object {
                (Test-IsWithin -Candidate $value -Parent $_) -and -not (Test-IsWithin -Candidate $_ -Parent $value)
            })
            $overlapping = @($kept | Where-Object {
                (Test-IsWithin -Candidate $value -Parent $_) -or (Test-IsWithin -Candidate $_ -Parent $value)
            })
            # Never the restore test file, a folder holding it, or anything in the folder made for it.
            if ($inside.Count -ne 1 -or $overlapping.Count -gt 0 -or (Test-IsWithin -Candidate $canaryFile -Parent $value) -or
                (Test-IsWithin -Candidate $value -Parent $canarySource)) { continue }
            if ($kept.Count -ge 200 -or ($total + $value.Length) -gt 32768) { break }
            $total += $value.Length
            $kept.Add($value)
        }
        $result.paths = $kept.ToArray()
    }
    catch [UnauthorizedAccessException] {
        # A plan made without administrator rights may not be let into the state folder; the install reads it again.
        $result.unreadable = -not $PlanOnly
    }
    catch {
        $result.unreadable = $true
    }
    return $result
}

# The configuration generation a reinstall over kept state writes. A generation names one backup scope: the folders and the
# drives they are on, the exclusion list, what is left out of the folders, this computer, and the backup location. A backup looks for the one before it only
# within its generation (backup.py: --group-by host,paths,tags, with the generation's tag), and the Google Drive check, the
# off-site copy, recovery readiness, the anomaly review and restore drills accept evidence of the current generation only. So
# when the latest verified backup is of the highest generation the kept state records, and was made with exactly the scope of
# the configuration being written, in the backup location this install reuses, the reinstall keeps that generation: the next
# backup reads only what changed, and nothing already checked has to be checked again. Anything else, or anything that can't
# be read, starts the next generation, as every reinstall did before (and backup.py's first backup of it compares its files
# with that latest verified backup when the folders, their drives, this computer and the repository are the same).
# validate_and_record_plan_state refuses a lower generation either way.
function Get-ContinuedConfigGeneration {
    param(
        [Parameter(Mandatory = $true)]$PreservedPlan,
        [Parameter(Mandatory = $true)][Collections.IDictionary]$Configuration,
        [Parameter(Mandatory = $true)][bool]$RepositoryKept
    )
    $highest = [long]$PreservedPlan.config_generation
    $next = $highest + 1
    try {
        $evidence = $PreservedPlan.last_success
        if (-not $RepositoryKept -or $evidence -isnot [Management.Automation.PSCustomObject]) { return $next }
        # The exclusion list just installed, hashed as backup.py hashes it for exclude_file_sha256.
        $excludeSha256 = (Get-FileHash -LiteralPath ([string]$Configuration['exclude_file']) -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        $properties = $evidence.PSObject.Properties
        foreach ($name in @('state', 'verification_complete', 'config_generation', 'snapshot_id', 'hostname', 'repository',
                'repository_storage_mode', 'repository_volume_serial', 'exclude_file_sha256', 'sources', 'source_identities')) {
            if ($null -eq $properties[$name]) { return $next }
        }
        $ignoreCase = [StringComparison]::OrdinalIgnoreCase
        if ($evidence.state -cnotin @('success', 'success_unchanged') -or
            $evidence.verification_complete -isnot [bool] -or -not $evidence.verification_complete -or
            -not ($evidence.config_generation -is [int] -or $evidence.config_generation -is [long]) -or
            [long]$evidence.config_generation -ne $highest -or
            $evidence.snapshot_id -isnot [string] -or $evidence.snapshot_id -cnotmatch '^[0-9a-f]{64}$' -or
            $evidence.hostname -isnot [string] -or
            -not [string]::Equals($evidence.hostname, [string]$Configuration['hostname'], $ignoreCase) -or
            $evidence.repository -isnot [string] -or
            -not [string]::Equals((Get-NormalizedPath -Path $evidence.repository),
                (Get-NormalizedPath -Path ([string]$Configuration['repository'])), $ignoreCase) -or
            $evidence.repository_storage_mode -isnot [string] -or
            $evidence.repository_storage_mode -cne [string]$Configuration['repository_storage_mode'] -or
            $evidence.repository_volume_serial -isnot [string] -or
            -not [string]::Equals($evidence.repository_volume_serial, [string]$Configuration['repository_volume_serial'], $ignoreCase) -or
            $evidence.exclude_file_sha256 -isnot [string] -or $evidence.exclude_file_sha256 -cne $excludeSha256) {
            return $next
        }
        # The same folders and files left out. A record of a backup made before anything could be left out names none.
        $leftOut = @(if ($Configuration.Contains('excluded_paths')) { $Configuration['excluded_paths'] })
        $leftOutThen = @(if ($null -ne $properties['excluded_paths']) { $evidence.excluded_paths })
        if ($leftOut.Count -ne $leftOutThen.Count) { return $next }
        $unmatched = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $leftOut) { [void]$unmatched.Add([string]$item) }
        foreach ($item in $leftOutThen) {
            if ($item -isnot [string] -or -not $unmatched.Remove($item)) { return $next }
        }
        # The same folders, each on the drive it was on (the volume serial every backup checks it against).
        $configured = @($Configuration['sources'])
        $identities = $Configuration['source_identities']
        $drives = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($source in $configured) {
            $serial = [string]$identities[$source]['expected_volume_serial']
            if ([string]::IsNullOrEmpty($serial)) { return $next }
            $drives[(Get-NormalizedPath -Path $source)] = $serial
        }
        if ($drives.Count -eq 0 -or $drives.Count -ne $configured.Count -or
            $evidence.sources -isnot [Array] -or $evidence.sources.Count -ne $drives.Count -or
            $evidence.source_identities -isnot [Array] -or $evidence.source_identities.Count -ne $drives.Count) {
            return $next
        }
        $backedUp = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($source in $evidence.sources) {
            if ($source -isnot [string]) { return $next }
            $path = Get-NormalizedPath -Path $source
            if (-not $drives.ContainsKey($path) -or -not $backedUp.Add($path)) { return $next }
        }
        $checked = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($record in $evidence.source_identities) {
            if ($record -isnot [Management.Automation.PSCustomObject]) { return $next }
            $fields = $record.PSObject.Properties
            if ($null -eq $fields['configured_path'] -or $null -eq $fields['volume_identity'] -or
                $null -eq $fields['observed_volume_serial'] -or $record.configured_path -isnot [string] -or
                $record.volume_identity -cne 'match' -or $record.observed_volume_serial -isnot [string]) {
                return $next
            }
            $path = Get-NormalizedPath -Path $record.configured_path
            if (-not $drives.ContainsKey($path) -or -not $checked.Add($path) -or
                -not [string]::Equals($drives[$path], $record.observed_volume_serial, $ignoreCase)) {
                return $next
            }
        }
        return $highest
    }
    catch {
        return $next
    }
}

function Resolve-ProtectedBindings {
    if ((Test-IsWithin -Candidate $repositoryPath -Parent $canarySource) -or (Test-IsWithin -Candidate $canarySource -Parent $repositoryPath)) {
        Stop-InstallValidation -Code 'repository_overlaps_canary' -Field 'repository' `
            -Message "The backup folder can't be inside, or contain, a folder Rewindle uses for itself ($canarySource). Choose another folder." `
            -Console 'The repository overlaps ResticBackuper protected canary state. Choose another repository path.' -Path $repositoryPath
    }
    $script:configuredSources = @($sources)
    $script:canaryAlreadyCovered = $false
    foreach ($source in $sources) {
        if (Test-IsWithin -Candidate $canaryFile -Parent $source) {
            $script:canaryAlreadyCovered = $true
            break
        }
    }
    if (-not $canaryAlreadyCovered) {
        $script:configuredSources += $canarySource
    }
    foreach ($source in $configuredSources) {
        Assert-SourceDrive -Directory $source -UseVss $useVss -Field $(if ($source -eq $canarySource) { 'environment' } else { 'sources' })
    }
    $identities = [ordered]@{}
    foreach ($source in $configuredSources) {
        $sourceVolume = Get-RepositoryVolume -Path $source -Scope $(if ($source -eq $canarySource) { 'system' } else { 'source' })
        $identities[$source] = [ordered]@{
            expected_volume_serial = ([string]$sourceVolume.serial).ToUpperInvariant()
        }
    }
    $script:sourceIdentities = $identities
    # Backups without a password have no recovery key and no stored password, so none of the checks on them apply, whatever an
    # earlier installation left in the profile folder. While the way the backups open is not known yet ($null), the key's
    # location is still checked, but a key without its stored password is not held against the install.
    if ($script:repositoryAccessMode -cne 'no_password') {
        Assert-NoReparsePath -Path $recoveryKey -Code 'recovery_key_path_unsafe' -Field 'environment' `
            -Message "The recovery key's location in your profile folder is a link, so setup can't use it safely."
        if (Test-Path -LiteralPath $recoveryKey) {
            $recoveryKeyItem = Get-Item -LiteralPath $recoveryKey -Force
            if ($recoveryKeyItem.PSIsContainer -or ($recoveryKeyItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                Stop-InstallValidation -Code 'recovery_key_path_unsafe' -Field 'environment' `
                    -Message "Something other than a file is where Rewindle keeps the recovery key in your profile folder ($recoveryKey)." `
                    -Console "Recovery key path is not a regular file: $recoveryKey" -Path $recoveryKey
            }
            # Not when the person gives the key of the backups here, nor over backups recorded with a password, which
            # repository_password_unavailable speaks for.
            if ($script:repositoryAccessMode -ceq 'password' -and -not (Test-Path -LiteralPath $secretFile -PathType Leaf) -and
                -not $invocationParameters.ContainsKey('RecoveryKeyFile') -and
                -not ($repositoryPreviouslyInitialized -and $script:existingRepositoryAccess -ceq 'password')) {
                Stop-InstallValidation -Code 'recovery_key_stale' -Field 'environment' `
                    -Message "A recovery key from an earlier setup is still in your profile folder, but the password that goes with it is gone. Move that file somewhere safe, then run setup again." `
                    -Console "A recovery key already exists but the matching DPAPI credential is absent. Move the stale key aside only after identifying it: $recoveryKey" -Path $recoveryKey
            }
        }
    }
    foreach ($protectedBinding in @(
        @($installRoot, 'Protected runtime'),
        @($stateRoot, 'ProgramData state'),
        @($secretFile, 'DPAPI credential'),
        @($recoveryKey, 'Recovery key'),
        @($recoveryTools, 'Recovery tools')
    )) {
        if ($script:repositoryAccessMode -ceq 'no_password' -and $protectedBinding[1] -cin @('DPAPI credential', 'Recovery key')) { continue }
        Assert-NtfsProtectedPath -Path $protectedBinding[0] -Label $protectedBinding[1]
    }
    $script:preservedPlan = Get-PreservedPlanIdentity
    $script:keptExclusions = Get-KeptExclusions
}

function Assert-RepositoryTarget {
    $script:volume = Get-RepositoryVolume -Path $repositoryPath
    if ($RepositoryStorageMode -eq 'local_ntfs') {
        Assert-LocalNtfsVolume -Volume $volume
    }
    else {
        if (-not (Test-Path -LiteralPath $DriveFsMyDriveRoot -PathType Container)) {
            Stop-InstallValidation -Code 'drivefs_unavailable' -Field 'storage_mode' `
                -Message "Google Drive for desktop doesn't show $DriveFsMyDriveRoot. Make sure it is installed, signed in and running." `
                -Console "Google DriveFS My Drive is unavailable: $DriveFsMyDriveRoot" -Path $DriveFsMyDriveRoot
        }
        Assert-NormalDirectory -Path $DriveFsMyDriveRoot -Code 'drivefs_reparse_point' -Field 'storage_mode' `
            -Message "Google Drive's My Drive folder is a link that Rewindle won't follow."
        if (-not (Get-Process -Name GoogleDriveFS -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            Stop-InstallValidation -Code 'drivefs_not_running' -Field 'storage_mode' `
                -Message 'Google Drive for desktop is not running. Start it and wait until it finishes starting, then try again.' `
                -Console 'Google DriveFS provider process is not running.'
        }
        if (-not (Test-DriveFsMount -Volume $volume)) {
            Stop-InstallValidation -Code 'drivefs_mount_unsupported' -Field 'storage_mode' `
                -Message "The folder isn't the Google Drive streaming drive that Rewindle supports. Check that Google Drive for desktop is set to stream files." `
                -Console 'The selected path is not the supported Google DriveFS streaming FAT32 mount.' -Path $repositoryPath
        }
        if (-not (Test-Path -LiteralPath $DriveFsCacheDirectory -PathType Container)) {
            Stop-InstallValidation -Code 'drivefs_cache_unavailable' -Field 'storage_mode' `
                -Message "Google Drive's cache folder can't be found ($DriveFsCacheDirectory). Make sure Google Drive for desktop has been running." `
                -Console "Google DriveFS cache directory is unavailable: $DriveFsCacheDirectory" -Path $DriveFsCacheDirectory
        }
        Assert-NormalDirectory -Path $DriveFsCacheDirectory -Code 'drivefs_reparse_point' -Field 'storage_mode' `
            -Message "Google Drive's cache folder is a link that Rewindle won't follow."
        Assert-NtfsProtectedPath -Path $DriveFsCacheDirectory -Label 'Google DriveFS cache'
        $cacheFreeBytes = [long]([IO.DriveInfo]::new(
            [IO.Path]::GetPathRoot($DriveFsCacheDirectory))).AvailableFreeSpace
        $minimumCacheBytes = [Math]::Max([long]$MinimumFreeGiB * 1GB, [long]10GB)
        if ($cacheFreeBytes -lt $minimumCacheBytes) {
            $cacheGiB = [Math]::Round($minimumCacheBytes / 1GB, 1)
            Stop-InstallValidation -Code 'drivefs_cache_low_space' -Field 'storage_mode' `
                -Message "The drive that holds Google Drive's cache has less than $cacheGiB GB free." `
                -Console "Google DriveFS cache has less than $cacheGiB GiB free." -Path $DriveFsCacheDirectory
        }
        if (Test-Path -LiteralPath $repositoryPath -PathType Container) {
            $oversized = Get-ChildItem -LiteralPath $repositoryPath -Recurse -File -Force |
                Where-Object { $_.Length -ge [long]4GB } |
                Select-Object -First 1
            if ($oversized) {
                Stop-InstallValidation -Code 'drivefs_object_too_large' -Field 'storage_mode' `
                    -Message "A file in the backup folder is 4 GB or larger, which Google Drive can't hold for Rewindle ($($oversized.FullName))." `
                    -Console "DriveFS cannot host a repository object of 4 GiB or larger: $($oversized.FullName)" -Path $oversized.FullName
            }
        }
    }
    # Backups already in the folder can be connected again on a nearly full drive: they can't be restored through Rewindle
    # otherwise, and backups still refuse to run until there is room (Get-InstallWarnings says so). New ones need the room.
    if (-not $repositoryPreviouslyInitialized) {
        Assert-VolumeFreeSpace -Volume $volume -MinimumFreeGiB $MinimumFreeGiB
    }
}

# Everything that would make a real install refuse because Rewindle, or something using its names, is already on this PC.
# Returns findings; it never throws.
function Get-InstallationConflicts {
    $conflicts = @()
    if (Test-ProgramFilesPresent) {
        $conflicts += New-InstallFinding -Code 'already_installed' -Field 'environment' `
            -Message 'Rewindle is already installed on this PC. Remove it first (your backups are kept), then run setup again.' `
            -Console "ResticBackuper is already installed at $installRoot. This alpha refuses in-place upgrades; uninstall the app binaries first (data is preserved)." `
            -Path $installRoot
    }
    if (Test-Path -LiteralPath $installRegistry) {
        $conflicts += New-InstallFinding -Code 'stale_registration' -Field 'environment' `
            -Message 'Windows still lists a Rewindle installation, so setup will not start. Remove Rewindle from Installed apps first.' `
            -Console 'A ResticBackuper uninstall registration already exists. Remove the prior app installation first.'
    }
    if (-not $SkipDashboard -and (Test-Path -LiteralPath $startMenuShortcut)) {
        $conflicts += New-InstallFinding -Code 'start_menu_shortcut_exists' -Field 'environment' `
            -Message "A Start menu shortcut left over from an earlier installation is in the way, so setup won't overwrite it. Delete $startMenuShortcut, then try again." `
            -Console "A Start Menu item already occupies the ResticBackuper shortcut path: $startMenuShortcut" -Path $startMenuShortcut
    }
    foreach ($taskName in @($backupTaskName, $dashboardTaskName, $cloudVerificationTaskName)) {
        $existingTask = $null
        try { $existingTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
        if ($existingTask) {
            $conflicts += New-InstallFinding -Code 'task_name_in_use' -Field 'environment' `
                -Message "A scheduled task named $taskName is left over from an earlier installation, so setup can't continue. Open Task Scheduler (search for it in the Start menu), delete that task, then try again." `
                -Console "A scheduled task already uses the product name: $taskName" -Path $taskName
        }
    }
    return $conflicts
}

# The arguments for the initializer of the program folder $ProgramRoot (the installed one, or the bundle's for a plan) to
# list the plans of the backups already in the folder, or $null when nothing here can open them. They are opened with the
# recovery key given for them, else with the password saved on this PC, else without one (backups that have none). A plan
# may not know yet which way they open.
function Get-BackupInspectionArguments {
    param([Parameter(Mandatory)][string]$ProgramRoot)
    $arguments = @('-I', '-S', '-B', (Join-Path $ProgramRoot 'initialize_repository.py'), '--inspect-backups',
        '--repository', $repositoryPath, '--restic', (Join-Path $ProgramRoot 'restic.exe'))
    if ($script:repositoryAccessMode -ceq 'no_password') { return $arguments }
    if ($invocationParameters.ContainsKey('RecoveryKeyFile')) {
        return $arguments + @('--recovery-key-file', $RecoveryKeyFile, '--secret-file', $secretFile, '--profile-key', $recoveryKey)
    }
    if (Test-Path -LiteralPath $secretFile -PathType Leaf) {
        return $arguments + @('--secret-file', $secretFile, '--profile-key', $recoveryKey)
    }
    if ($script:repositoryAccessMode -ceq 'password') { return $null }
    return $arguments
}

# What to say when the plan this PC is about to take over was last backed up to by a PC with another name: two PCs on one
# plan would mix their backups in lists, clean-up and warnings. Never more than a warning, since a replaced PC is the usual
# case. Returns $null when the name is this PC's, or when there is none.
function Get-OtherPcMessage {
    param([Parameter(Mandatory)][object]$Plan)
    $property = $Plan.PSObject.Properties['latest_host']
    $name = if ($null -ne $property) { ([string]$property.Value).Trim() } else { '' }
    if (-not $name -or [string]::Equals($name, [Environment]::MachineName, [StringComparison]::OrdinalIgnoreCase)) {
        return $null
    }
    $when = ''
    try {
        $made = [DateTimeOffset]::Parse([string]$Plan.latest_time, [Globalization.CultureInfo]::InvariantCulture).ToLocalTime()
        $when = ', on ' + $made.ToString("d MMMM yyyy 'at' HH:mm", [Globalization.CultureInfo]::InvariantCulture)
    }
    catch { }
    return "The newest backup here was made by another PC, $name$when. This PC takes its place, so Rewindle on $name must no longer back up to this folder."
}

# For a plan: what to say about backups this PC would take over, so that Review can warn before anything changes. A folder
# closed to this account was set up by another PC or Windows account, and nothing in it can be read to name that one (the
# install can, and names a PC in its result). Otherwise the plan takes the look the install takes, with the bundle's own
# program. It only reads (the initializer writes nothing without a report file). The program is never run by an elevated
# process, which must not run one from the bundle's folder, and nothing here is a reason to fail a plan.
function Get-PlanOtherPcMessage {
    if (-not $repositoryPreviouslyInitialized -or $null -ne $preservedPlan) { return $null }
    if ($repositoryClosed) {
        return 'Another PC or Windows account set up these backups. This PC takes its place, so Rewindle there must no longer back up to this folder.'
    }
    if ($null -eq $payloadManifest -or (Test-Administrator)) { return $null }
    try {
        $arguments = Get-BackupInspectionArguments -ProgramRoot $payloadRoot
        if ($null -eq $arguments) { return $null }
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.FileName = Join-Path $payloadRoot 'Python\python.exe'
        $start.Arguments = (@($arguments | ForEach-Object { Quote-ProcessArgument ([string]$_) }) -join ' ')
        $start.WorkingDirectory = $systemDirectory
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.EnvironmentVariables.Clear()
        $environment = New-PythonChildEnvironment -TemporaryDirectory ([IO.Path]::GetTempPath())
        foreach ($name in @($environment.Keys)) {
            $start.EnvironmentVariables[[string]$name] = [string]$environment[$name]
        }
        $process = [Diagnostics.Process]::Start($start)
        try {
            $output = $process.StandardOutput.ReadToEndAsync()
            $null = $process.StandardError.ReadToEndAsync()
            # The initializer gives up on Restic sooner than this.
            if (-not $process.WaitForExit(60000)) {
                $process.Kill()
                return $null
            }
            if ($process.ExitCode -ne 0) { return $null }
            $plans = @(([string]$output.Result | ConvertFrom-Json).plans)
        }
        finally {
            $process.Dispose()
        }
        if ($plans.Count -eq 0) { return $null }
        return Get-OtherPcMessage -Plan $plans[0]
    }
    catch {
        return $null
    }
}

# Warnings the installer can raise; a finding with no console text is reported only to a plan.
function Get-InstallWarnings {
    $warnings = @()
    # The dashboard refuses an administrator token, and some accounts have no other kind (see Get-UnelevatedTokenSids).
    if (-not $SkipDashboard -and @(Get-UnelevatedTokenSids) -contains 'S-1-5-32-544') {
        $message = "This Windows account always has administrator rights (User Account Control is off, or it is the built-in Administrator), and the Rewindle window doesn't open for such an account. Backups would run on schedule, but you couldn't see them or restore from the app. Turn User Account Control on, or set up Rewindle from another administrator account."
        $warnings += New-InstallFinding -Code 'account_always_administrator' -Field 'environment' -Message $message -Console $message
    }
    if ($null -ne $volume) {
        $systemVolume = [IO.Path]::GetPathRoot($systemDirectory)
        $repositoryOnSystemVolume = $volume.root -eq $systemVolume
        if ($RepositoryStorageMode -eq 'local_ntfs' -and $repositoryOnSystemVolume) {
            $warnings += New-InstallFinding -Code 'repository_on_system_disk' -Field 'repository' `
                -Message 'Your backups would be on the same drive as Windows. If that drive fails you could lose both, so a different physical drive is strongly recommended.' `
                -Console 'The repository is on the Windows system volume. This does not protect against failure or loss of that volume; a separate physical drive is strongly recommended.' `
                -Path $repositoryPath
        }
        elseif ($RepositoryStorageMode -eq 'local_ntfs') {
            $repositoryDisks = Get-VolumeDiskNumbers -Drive $volume.root
            $systemDisks = Get-VolumeDiskNumbers -Drive $systemVolume
            if ($null -ne $repositoryDisks -and $null -ne $systemDisks -and
                @($repositoryDisks | Where-Object { $systemDisks -contains $_ }).Count -gt 0) {
                $finding = New-InstallFinding -Code 'repository_on_system_disk' -Field 'repository' `
                    -Message 'Your backups would be on the same physical disk as Windows, just in another partition. If that disk fails you could lose both.' `
                    -Path $repositoryPath
                $finding.console = $null
                $warnings += $finding
            }
        }
    }
    $leftOut = @(Get-OneDriveFoldersLeftOut)
    if ($leftOut.Count -gt 0) {
        $named = if ($leftOut.Count -eq 1) { "$($leftOut[0]) folder" } else {
            (($leftOut[0..($leftOut.Count - 2)] -join ', ') + " and $($leftOut[-1]) folders")
        }
        $those = if ($leftOut.Count -eq 1) { "it's" } else { "they're" }
        $warnings += New-InstallFinding -Code 'onedrive_folders_left_out' -Field 'sources' `
            -Message "OneDrive keeps your $named, and Rewindle can't back up OneDrive folders yet, so $those left out of your backups."
    }
    if ($repositoryPreviouslyInitialized -and $null -ne $volume -and [long]$volume.free_bytes -lt ([long]$MinimumFreeGiB * 1GB)) {
        $warnings += New-InstallFinding -Code 'repository_low_free_space' -Field 'repository' `
            -Message "The drive with your backups has less than $MinimumFreeGiB GB free. Setup can still connect to them, but Rewindle won't back up again until there is more free space." `
            -Console "The backup drive has less than $MinimumFreeGiB GiB free. Backups will not run until there is more free space." `
            -Path $repositoryPath
    }
    if ($repositoryPreviouslyInitialized) {
        $finding = New-InstallFinding -Code 'repository_exists' -Field 'repository' `
            -Message 'The backup folder already holds a Rewindle backup. Setup will keep and reuse it, and earlier backups stay available.' `
            -Path $repositoryPath
        $finding.console = $null
        $warnings += $finding
    }
    $otherPc = Get-PlanOtherPcMessage
    if ($otherPc) {
        $warnings += New-InstallFinding -Code 'backups_from_another_pc' -Field 'repository' -Message $otherPc -Path $repositoryPath
    }
    # With the program files still there, the installed Rewindle can finish it; nothing is set aside until they are gone.
    if (-not (Test-ProgramFilesPresent)) {
        foreach ($change in @(Get-UnfinishedChanges)) {
            $warnings += New-InstallFinding -Code 'unfinished_change_set_aside' -Field 'environment' -Message $change.planned `
                -Console $change.planned -Path $stateRoot
        }
    }
    # A choice that contradicts the recorded way those backups open. The install checks the backups themselves before it
    # changes anything and refuses a choice that doesn't match; this only says so beforehand.
    if ($script:repositoryAccessSource -ceq 'parameter') {
        $differs = Get-RepositoryAccessDifferenceMessage -Existing $script:existingRepositoryAccess -Chosen $script:repositoryAccessMode
        if ($null -ne $differs) {
            $warnings += New-InstallFinding -Code 'repository_access_differs' -Field 'repository' -Message $differs -Path $repositoryPath
        }
    }
    if ($null -ne $keptExclusions -and $keptExclusions.paths.Count -gt 0) {
        $what = if ($keptExclusions.paths.Count -eq 1) { '1 folder or file you left out before. You can include it' }
            else { "$($keptExclusions.paths.Count) folders and files you left out before. You can include them" }
        $warnings += New-InstallFinding -Code 'left_out_kept' -Field 'sources' `
            -Message "Rewindle will keep leaving out $what again on the Protection page." `
            -Console "Left out of the backups, as before: $($keptExclusions.paths -join '; ')"
    }
    elseif ($null -ne $keptExclusions -and $keptExclusions.unreadable) {
        $warnings += New-InstallFinding -Code 'left_out_unreadable' -Field 'sources' `
            -Message "The list of folders and files you had left out can't be read, so everything in your folders will be backed up. You can leave them out again on the Protection page after setup."
    }
    return $warnings
}

# ---------------------------------------------------------------------------------------------------------------------------
# -PlanOnly
# ---------------------------------------------------------------------------------------------------------------------------

function ConvertTo-PlanFinding {
    param([object]$Finding)
    return [ordered]@{
        code = [string]$Finding.code
        field = [string]$Finding.field
        message = [string]$Finding.message
        path = $Finding.path
        detail = $Finding.detail
    }
}

function Add-PlanFinding {
    param(
        [Parameter(Mandatory)][object]$Finding,
        [Parameter(Mandatory)][ValidateSet('error', 'warning')][string]$Severity
    )
    # Not "$list = if (...) { ... }": an empty list would be unrolled into nothing.
    if ($Severity -eq 'error') { $list = $script:planErrors } else { $list = $script:planWarnings }
    foreach ($existing in $list) {
        if ($existing.code -eq $Finding.code -and [string]$existing.path -eq [string]$Finding.path) {
            return
        }
    }
    $list.Add((ConvertTo-PlanFinding -Finding $Finding))
}

function Add-PlanErrorRecord {
    param(
        [Parameter(Mandatory)][Management.Automation.ErrorRecord]$ErrorRecord,
        [string]$Field = 'environment'
    )
    $finding = Get-InstallFinding -ErrorRecord $ErrorRecord
    if ($null -eq $finding) {
        $finding = New-InstallFinding -Code 'plan_internal_error' -Field $Field `
            -Message 'Setup hit an unexpected problem while checking this PC.' `
            -Console $ErrorRecord.Exception.Message
        $finding.detail = $ErrorRecord.Exception.Message
    }
    Add-PlanFinding -Finding $finding -Severity 'error'
}

function Invoke-PlanStage {
    param(
        [Parameter(Mandatory)][scriptblock]$Stage,
        [string]$Field = 'environment'
    )
    try {
        & $Stage
        return $true
    }
    catch {
        Add-PlanErrorRecord -ErrorRecord $_ -Field $Field
        return $false
    }
}

function Get-PlanEnvironmentPart {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Probe,
        $Default
    )
    try {
        return (& $Probe)
    }
    catch {
        $finding = New-InstallFinding -Code 'environment_probe_failed' -Field 'environment' `
            -Message "Setup could not read part of the information about this PC ($Name). The plan may be incomplete." `
            -Path $null
        $finding.detail = $_.Exception.Message
        Add-PlanFinding -Finding $finding -Severity 'warning'
        return $Default
    }
}

function Write-PlanDocument {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Json
    )
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Json + "`n")
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    }
    finally {
        $stream.Dispose()
    }
    Assert-FeedNoReparse -Path $Path -Label '-PlanOutput'
}

function Invoke-PlanMode {
    if ([string]::IsNullOrWhiteSpace($PlanOutput)) {
        throw '-PlanOnly requires -PlanOutput <absolute path of a new .json file in your temporary folder>.'
    }
    $outputPath = Resolve-SafeOutputPath -Path $PlanOutput -Label '-PlanOutput' -Extension '.json' `
        -AllowedRoots @([IO.Path]::GetTempPath())
    $script:planErrors = [Collections.Generic.List[object]]::new()
    $script:planWarnings = [Collections.Generic.List[object]]::new()
    $minimumFreeBytes = [long]$MinimumFreeGiB * 1GB

    # What this PC looks like.
    $volumes = @(Get-PlanEnvironmentPart -Name 'drives' -Default @() -Probe { Get-PlanVolumes -MinimumFreeBytes $minimumFreeBytes })
    $os = Get-PlanEnvironmentPart -Name 'Windows version' -Default $null -Probe { Get-OsSummary }
    $release = Get-PlanEnvironmentPart -Name '.NET Framework' -Default $null -Probe { Get-DotNetFrameworkRelease }
    $webView2 = Get-PlanEnvironmentPart -Name 'WebView2' -Default $null -Probe { Get-WebView2RuntimeVersion }
    $rewindleInstall = Get-PlanEnvironmentPart -Name 'existing installation' -Default $null -Probe { Get-RewindleInstallInfo }
    $legacy = Get-PlanEnvironmentPart -Name 'earlier edition' -Default $false -Probe { Test-LegacyEngineInstalled }
    # Not a probe that can fail: a record this account can't read, or a malformed one, means "not known", with no warning.
    $keptRepository = Get-KeptRepository
    $driveFs = Get-PlanEnvironmentPart -Name 'Google Drive' -Default ([ordered]@{ detected = $false; my_drive_root = $null }) -Probe { Get-DriveFsInfo }
    $knownFolders = @(Get-PlanEnvironmentPart -Name 'known folders' -Default @() -Probe { Get-PlanKnownFolders })
    $elevated = [bool](Get-PlanEnvironmentPart -Name 'elevation' -Default $false -Probe { Test-Administrator })
    $script:planDefaultRepository = $null
    $recommended = @($volumes | Where-Object { $_.recommended }) | Select-Object -First 1
    if ($recommended) {
        $script:planDefaultRepository = Join-Path $recommended.root $defaultRepositorySuffix
    }
    if ($installerRoots.default_repository_set) {
        $script:planDefaultRepository = $installerRoots.default_repository
    }
    $defaultSources = @(Get-PlanEnvironmentPart -Name 'default folders' -Default @() -Probe { Get-DefaultSources })

    # Validation, with the functions the real install uses. One problem per stage, one per source folder.
    if (-not [Environment]::Is64BitOperatingSystem -or -not [Environment]::Is64BitProcess) {
        Add-PlanFinding -Severity 'error' -Finding (New-InstallFinding -Code 'os_not_64bit' -Field 'environment' `
            -Message 'Rewindle needs 64-bit Windows and the 64-bit version of Windows PowerShell.' `
            -Console 'ResticBackuper requires 64-bit Windows and a 64-bit Windows PowerShell process.')
    }
    [void](Invoke-PlanStage { Assert-AccountCanInstall })
    [void](Invoke-PlanStage { Assert-MicrosoftSignedExecutable -Path $windowsPowerShell })
    [void](Invoke-PlanStage { Assert-MicrosoftSignedExecutable -Path $icacls })
    [void](Invoke-PlanStage { Assert-DotNetFramework48 })
    [void](Invoke-PlanStage { Import-TrustedScheduledTasksModule })
    # Reported whatever backup location is chosen (Get-PreservedPlanIdentity checks it again; the plan lists it once).
    [void](Invoke-PlanStage { Assert-StateFolderOwner })
    if (Invoke-PlanStage { $script:payloadManifest = Assert-Payload }) {
        [void](Invoke-PlanStage { Read-PayloadVersion })
    }
    $scheduleOk = Invoke-PlanStage -Field 'schedule' { Assert-ScheduleValue }
    $storageOk = Invoke-PlanStage -Field 'storage_mode' { Resolve-StorageSettings }
    # Reported whether or not the backup folder is understood (Resolve-RepositoryAccess checks it again; the plan lists it once).
    [void](Invoke-PlanStage -Field 'repository' { Assert-RepositoryAccessValue })
    [void](Invoke-PlanStage -Field 'repository' { Assert-RecoveryKeyFileValue })
    $repositoryOk = $false
    if ($storageOk -or $RepositoryStorageMode -eq 'local_ntfs') {
        $repositoryOk = Invoke-PlanStage -Field 'repository' { Resolve-RepositorySelection }
    }
    if ($repositoryOk) {
        [void](Invoke-PlanStage -Field 'repository' { Resolve-RepositoryAccess })
    }
    [void](Invoke-PlanStage -Field 'sources' { Resolve-SourceSelection })
    if ($repositoryOk) {
        [void](Invoke-PlanStage { Resolve-ProtectedBindings })
        [void](Invoke-PlanStage -Field 'repository' { Assert-RepositoryTarget })
    }
    foreach ($conflict in @(Get-InstallationConflicts)) {
        Add-PlanFinding -Finding $conflict -Severity 'error'
    }

    # Warnings.
    foreach ($warning in @(Get-InstallWarnings)) {
        Add-PlanFinding -Finding $warning -Severity 'warning'
    }
    if (-not $SkipDashboard -and -not $webView2) {
        Add-PlanFinding -Severity 'warning' -Finding (New-InstallFinding -Code 'webview2_missing' -Field 'environment' `
            -Message "The Microsoft Edge WebView2 component that the dashboard needs isn't installed. Setup will download it from Microsoft.")
    }
    if ($null -ne $os -and -not $os.supported) {
        Add-PlanFinding -Severity 'warning' -Finding (New-InstallFinding -Code 'os_unsupported' -Field 'environment' `
            -Message "This version of Windows isn't one Rewindle is tested on. It supports 64-bit Windows 10 and Windows 11.")
    }

    $version = if ($script:version) { $script:version } else {
        $fallback = Join-Path $scriptRoot 'VERSION'
        if (Test-Path -LiteralPath $fallback -PathType Leaf) {
            $text = ([IO.File]::ReadAllText($fallback)).Trim()
            if ($text -match '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') { $text } else { $null }
        } else { $null }
    }
    $drivefsRootResolved = $null
    if ($RepositoryStorageMode -eq 'google_drivefs_stream' -and $DriveFsMyDriveRoot) {
        $drivefsRootResolved = $DriveFsMyDriveRoot
    }
    $previousChoices = Get-PreviousChoices
    # Only the installed Rewindle can finish a change; without its program files the warning above says what happens instead.
    $unfinishedChange = $null
    if (Test-ProgramFilesPresent) {
        # Through a variable: an empty pipeline assigned directly is written to the JSON as {}, not null.
        $first = @(Get-UnfinishedChanges) | Select-Object -First 1
        if ($null -ne $first) { $unfinishedChange = [string]$first.kind }
    }
    $plan = [ordered]@{
        schema = 'Rewindle.InstallPlan.v1'
        ok = ($planErrors.Count -eq 0)
        errors = @($planErrors)
        warnings = @($planWarnings)
        resolved = [ordered]@{
            repository = $script:repositoryPath
            storage_mode = $RepositoryStorageMode
            repository_access = $script:repositoryAccessMode
            existing_repository_access = $script:existingRepositoryAccess
            drivefs_my_drive_root = $drivefsRootResolved
            sources = @($script:sources)
            canary_source = $canarySource
            schedule = if ($scheduleOk) { $Schedule } else { $null }
            vss = [bool]$useVss
            minimum_free_bytes = $minimumFreeBytes
            estimated_source_bytes = $null
            # What a continued backup plan goes on leaving out, so that measuring a folder skips it as the backup will.
            left_out = @(if ($null -ne $keptExclusions) { $keptExclusions.paths })
        }
        defaults = [ordered]@{
            repository = $script:planDefaultRepository
            storage_mode = 'local_ntfs'
            sources = @($defaultSources)
            schedule = '02:00'
        }
        environment = [ordered]@{
            version = $version
            os = $os
            powershell = $PSVersionTable.PSVersion.ToString()
            dotnet_framework_48 = ($null -ne $release -and $release -ge 528040)
            elevated = $elevated
            webview2 = $webView2
            existing_install = [ordered]@{
                rewindle = $rewindleInstall
                legacy_personal_edition = [bool]$legacy
                kept_repository = if ($null -ne $keptRepository) { $keptRepository.repository } else { $null }
                kept_repository_access = if ($null -ne $keptRepository) { $keptRepository.repository_access } else { $null }
                previous_choices = $previousChoices
                unfinished_change = $unfinishedChange
            }
            volumes = @(
                foreach ($entry in $volumes) {
                    [ordered]@{
                        root = $entry.root
                        label = $entry.label
                        filesystem = $entry.filesystem
                        drive_type = $entry.drive_type
                        size_bytes = $entry.size_bytes
                        free_bytes = $entry.free_bytes
                        is_system = [bool]$entry.is_system
                        same_physical_disk_as_system = $entry.same_physical_disk_as_system
                        eligible = [bool]$entry.eligible
                        ineligible_reason = $entry.ineligible_reason
                        ineligible_message = $entry.ineligible_message
                        recommended = [bool]$entry.recommended
                    }
                }
            )
            drivefs = $driveFs
            known_folders = @($knownFolders)
        }
    }
    Write-PlanDocument -Path $outputPath -Json (ConvertTo-Json -InputObject $plan -Depth 8)
}

if ($PlanOnly) {
    try {
        # Plan mode prints nothing and its exit code is decided here, not by whatever a stage might leak into the pipeline.
        [void](Invoke-PlanMode)
        exit 0
    }
    catch {
        [Console]::Error.WriteLine("No plan was written: $($_.Exception.Message)")
        [Console]::Error.WriteLine($_.ScriptStackTrace)
        exit 1
    }
}

# ---------------------------------------------------------------------------------------------------------------------------
# Real installation
# ---------------------------------------------------------------------------------------------------------------------------

$installPhaseTitles = @{
    preflight = 'Checking your PC and the choices you made'
    webview2 = 'Making sure Microsoft Edge WebView2 is available'
    payload = 'Copying Rewindle onto this PC'
    canary = 'Preparing the restore test file'
    credential = 'Creating the backup password and storing it for your account'
    repository = 'Creating the encrypted backup location'
    recovery_key = 'Writing your recovery key'
    permissions = 'Locking the Rewindle folders so only administrators can change them'
    tasks = 'Scheduling the daily backup and registering Rewindle with Windows'
    dashboard = 'Setting up the Rewindle dashboard'
    verification = 'Checking that everything was installed correctly'
    first_backup = 'Starting the first backup'
}
# The titles of the phases that read differently for backups without a password (the other phases keep theirs). Setup's window
# shows its own titles; these are what the progress feed carries.
$noPasswordPhaseTitles = @{
    credential = 'Choosing no password'
    repository = 'Creating the backup location'
    recovery_key = 'Saving the recovery tools'
}
# What a failure in each phase is called when nothing more specific (a validation code) applies, and what is said about it.
$installPhaseFailures = @{
    preflight = @('preflight_failed', 'Setup could not finish checking this PC.')
    webview2 = @('webview2_install_failed', "Setup could not download or install Microsoft Edge WebView2, which the dashboard needs. Check your internet connection and try again.")
    payload = @('payload_copy_failed', "Setup could not copy Rewindle's program files.")
    canary = @('canary_failed', 'Setup could not prepare the restore test file.')
    credential = @('credential_failed', 'Setup could not create the backup password for your account.')
    repository = @('repository_initialization_failed', 'Setup could not create the encrypted backup repository.')
    recovery_key = @('recovery_key_failed', 'Setup could not write your recovery key.')
    permissions = @('permissions_failed', "Setup could not lock down Rewindle's folders.")
    tasks = @('task_registration_failed', 'Setup could not schedule the daily backup.')
    dashboard = @('dashboard_setup_failed', 'Setup could not set up the dashboard.')
    verification = @('verification_failed', 'Setup could not confirm that everything was installed correctly.')
}

# The title a phase carries in the progress feed: the same for every phase, except that backups without a password don't create
# a password, a recovery key or an encrypted location.
function Get-InstallPhaseTitle {
    param([Parameter(Mandatory)][string]$Phase)
    if ($script:repositoryAccessMode -ceq 'no_password' -and $noPasswordPhaseTitles.ContainsKey($Phase)) {
        return [string]$noPasswordPhaseTitles[$Phase]
    }
    return [string]$installPhaseTitles[$Phase]
}

function Start-InstallPhase {
    param([Parameter(Mandatory)][string]$Phase)
    Write-FeedPhase -Phase $Phase -State 'started' -Title (Get-InstallPhaseTitle -Phase $Phase)
}

function Complete-InstallPhase {
    param(
        [Parameter(Mandatory)][string]$Phase,
        [string]$Detail
    )
    Write-FeedPhase -Phase $Phase -State 'completed' -Title (Get-InstallPhaseTitle -Phase $Phase) -Detail $Detail
}

function Skip-InstallPhase {
    param(
        [Parameter(Mandatory)][string]$Phase,
        [string]$Detail
    )
    Write-FeedPhase -Phase $Phase -State 'skipped' -Title (Get-InstallPhaseTitle -Phase $Phase) -Detail $Detail
}

function Add-InstallWarning {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Message
    )
    $script:installWarnings.Add([ordered]@{ code = $Code; message = $Message })
}

function Register-KeptGoogleDriveCheck {
    # Updating or reinstalling removes the nightly Google Drive check task and keeps its protected assets (see the
    # uninstaller), so the installed task installer registers it again with them, as running it by hand would. It runs in a
    # Windows PowerShell of its own, so that its checks and module loading apply. A failure is a warning: Rewindle is
    # installed either way. Returns whether the task exists, for the rollback.
    $assetManifest = Join-Path $programDataRoot 'ResticBackuperCloudVerification\assets-manifest.json'
    if ($RepositoryStorageMode -cne 'google_drivefs_stream' -or
        -not (Test-Path -LiteralPath $assetManifest -PathType Leaf)) {
        return $false
    }
    $failure = $null
    try {
        $start = [Diagnostics.ProcessStartInfo]::new($windowsPowerShell)
        $start.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f
            (Join-Path $installRoot 'install_google_drive_sync_task.ps1')
        $start.WorkingDirectory = $installRoot
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.EnvironmentVariables.Clear()
        $environment = New-PythonChildEnvironment -TemporaryDirectory $script:protectedTemporaryFolder
        $environment['PSModulePath'] = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\Modules'
        foreach ($name in @($environment.Keys)) {
            $start.EnvironmentVariables[[string]$name] = [string]$environment[$name]
        }
        $process = [Diagnostics.Process]::Start($start)
        try {
            $process.StandardInput.Close()
            $output = $process.StandardOutput.ReadToEndAsync()
            $errors = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit(300000)) {
                try { $process.Kill() } catch { }
                $failure = 'Registering the check did not finish within five minutes.'
            }
            elseif ($process.ExitCode -ne 0) {
                [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($output, $errors), 10000)
                $failure = "Registering the check failed with exit code $($process.ExitCode): " +
                    $(if ($errors.IsCompleted) { $errors.Result.Trim() } else { '' })
            }
        }
        finally {
            $process.Dispose()
        }
    }
    catch {
        $failure = $_.Exception.Message
    }
    $registered = $null -ne (Get-ScheduledTask -TaskName $cloudVerificationTaskName -ErrorAction SilentlyContinue)
    if ($null -ne $failure -or -not $registered) {
        Write-Warning "The Google Drive check was not scheduled again. $failure"
        Add-InstallWarning -Code 'google_drive_check_not_scheduled' -Message (
            "Setup couldn't schedule the nightly check of your Google Drive copy again, so the copy isn't being " +
            "checked. Set the check up again as Rewindle's guide to Google Drive describes.")
    }
    return $registered
}

# ---------------------------------------------------------------------------------------------------------------------------
# Choosing how the backups open: with a password (recommended) or without one
# ---------------------------------------------------------------------------------------------------------------------------
# Everything here runs only in a real installation, after the plan-only exit above: a plan never asks a question and never starts
# a program from the install folder.

# The two sentences every place that offers or confirms backups without a password has to say, in these words.
function Get-NoPasswordWarning {
    return 'Anyone who can open the backup folder can restore every backed-up file, including saved sign-ins. That includes the folder in Google Drive or on a lost USB drive.'
}

# What a typed answer to the password question means: 'no_password' for yes, 'password' for no or just Enter, $null for
# anything else.
function ConvertTo-RepositoryAccessChoice {
    param([string]$Answer)
    $typed = if ($null -eq $Answer) { '' } else { $Answer.Trim() }
    if ($typed -match '^(?:y|yes)$') { return 'no_password' }
    if ($typed -match '^(?:n|no)?$') { return 'password' }
    return $null
}

# The console question for a new backup location. It says the consequence first, in plain words, then asks; Enter keeps the
# password. It asks nothing in a plan or an unattended run.
function Read-RepositoryAccessChoice {
    if ($PlanOnly -or $Unattended) { return $null }
    Write-Host ''
    Write-Host 'Setup normally protects your backups with a password that it makes and keeps safe for you.'
    Write-Host (Get-NoPasswordWarning) -ForegroundColor Yellow
    Write-Host "You can't change this later for these backups."
    while ($true) {
        $answer = Read-Host 'Make backups without a password? Type yes for no password, or press Enter to keep the password (recommended)'
        $choice = ConvertTo-RepositoryAccessChoice -Answer $answer
        if ($null -ne $choice) { return $choice }
        Write-Host 'Please type yes or no, or press Enter.'
    }
}

# Asked once the location and the folders are chosen, before the checks that depend on the answer (Resolve-ProtectedBindings
# checks the recovery key's place in the profile folder unless the backups have no password) and before the summary. A location
# that already holds backups is never asked: they keep the way they open, and the console says so.
function Invoke-RepositoryAccessQuestion {
    if ($script:repositoryAccessSource -ceq 'default' -and -not $Unattended) {
        $choice = Read-RepositoryAccessChoice
        if ($null -ne $choice) {
            $script:repositoryAccessMode = $choice
            $script:repositoryAccessSource = 'prompt'
            Assert-NoPendingKeyChange
        }
        return
    }
    if ($script:repositoryAccessSource -ceq 'recorded') {
        if ($script:repositoryAccessMode -ceq 'no_password') {
            Write-Host 'These backups were made without a password, so Setup keeps them that way.'
        }
        else {
            Write-Host 'These backups were made with a password, so Setup keeps them that way.'
        }
    }
    elseif ($null -eq $script:repositoryAccessMode) {
        Write-Host 'Setup will check whether these backups have a password and keep them that way.'
    }
}

# Backups already in the folder carry on as the backup plan they were made as, so that Rewindle goes on listing every earlier day
# (it lists only its own plan's) instead of starting a second history beside them. A PC with no plan record of its own takes theirs:
# a new PC, and also a reinstall before the first backup or a new try after a failed install, which may have saved the password
# already (only a backup writes the record). The installed program reads the plans: with the recovery key, with the password saved
# here, or without a password when the backups have none. Returns the plan and generation to write, or $null to leave them as they
# are (no backups there, no plan among them, nothing here opens them, or this PC's own plan is already the one to go on with).
function Get-ExistingBackupPlan {
    if (-not $repositoryPreviouslyInitialized) { return $null }
    $withPassword = $script:repositoryAccessMode -ceq 'password'
    $withKey = $withPassword -and $invocationParameters.ContainsKey('RecoveryKeyFile')
    # A PC with a plan record keeps that plan. The backups in the folder it recorded, on the drive it recorded, need no look.
    # Those of any other folder may be another plan's, and so may those on another drive that took the letter (Setup suggests the
    # same folder on every PC). With a recovery key, which another PC may have used, the generation is looked up too.
    if ($null -ne $preservedPlan -and -not $withKey) {
        $kept = Get-KeptRepository
        if ($null -ne $kept -and (Test-SameFolderPath -First ([string]$kept.repository) -Second $repositoryPath) -and
            [string]::Equals([string]$kept.repository_volume_serial, [string]$volume.serial, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    }
    $arguments = Get-BackupInspectionArguments -ProgramRoot $installRoot
    if ($null -eq $arguments) { return $null }
    $report = Join-Path $script:protectedTemporaryFolder 'existing-backups.json'
    $arguments += @('--report', $report)
    $inspectExit = Invoke-ProtectedPython -Python $python -WorkingDirectory $installRoot `
        -TemporaryDirectory $script:protectedTemporaryFolder -Arguments $arguments
    if ($inspectExit -ne 0) {
        # Without a key, backups whose plans can't be read start a plan of their own; the initializer checks them next, and
        # refuses them when the password saved here is not theirs.
        if (-not $withKey) { return $null }
        Stop-ExistingBackupsRefusal -ExitCode $inspectExit
    }
    $plans = @((Get-Content -LiteralPath $report -Raw | ConvertFrom-Json).plans)
    if ($plans.Count -eq 0) { return $null }
    if ($null -eq $preservedPlan) {
        # Review said this already for a wizard; an install from the console is told here, before the configuration is written.
        $otherPc = Get-OtherPcMessage -Plan $plans[0]
        if ($otherPc) {
            Write-Warning $otherPc
            Add-InstallWarning -Code 'backups_from_another_pc' -Message $otherPc
        }
        return [pscustomobject]@{ plan_id = [string]$plans[0].plan_id; config_generation = [long]$plans[0].highest_generation + 1 }
    }
    # This PC has a plan of its own, and the engine refuses any other while its state is kept.
    $own = @($plans | Where-Object { $_.plan_id -ceq $preservedPlan.plan_id })
    if ($own.Count -eq 0) { Stop-ExistingBackupsRefusal -ExitCode 10 }
    if ([long]$own[0].highest_generation -le [long]$preservedPlan.config_generation) { return $null }
    return [pscustomobject]@{ plan_id = $preservedPlan.plan_id; config_generation = [long]$own[0].highest_generation + 1 }
}

# Ends the install for what the initializer answered about backups and their recovery key (exit 8, 9 or 10, else: not readable).
function Stop-ExistingBackupsRefusal {
    param([int]$ExitCode)
    $console = "The backups in $repositoryPath can't be carried on with (exit code $ExitCode)."
    if ($ExitCode -eq 8) {
        Stop-InstallValidation -Code 'recovery_key_rejected' -Field 'repository' -Path $repositoryPath -Console $console `
            -Message (Get-RepositoryAccessRefusalMessage -ExitCode 8 -Source $script:repositoryAccessSource)
    }
    if ($ExitCode -eq 9 -or $ExitCode -eq 10) {
        Stop-InstallValidation -Code 'recovery_key_conflict' -Field 'repository' -Path $repositoryPath -Console $console `
            -Message (Get-RepositoryAccessRefusalMessage -ExitCode $ExitCode -Source $script:repositoryAccessSource)
    }
    Stop-InstallValidation -Code 'repository_access_unreadable' -Field 'repository' -Path $repositoryPath -Console $console `
        -Message (Get-RepositoryAccessRefusalMessage -ExitCode 6 -Source $script:repositoryAccessSource)
}

# What Setup says when the backups don't open the way this install expects (initializer exit 4 or 5), can't be opened at all
# (exit 6), need a password this PC doesn't have (exit 7), or a recovery key given for them is refused (exit 8, 9 or 10).
# Every one of these ends the install with nothing changed; the sentence says so, and the failure helper leaves it as it is
# instead of adding a generic tail.
function Get-RepositoryAccessRefusalMessage {
    param([int]$ExitCode, [string]$Source)
    $ending = ' Setup undid its changes, and your backups were not touched.'
    if ($ExitCode -eq 6) {
        return "Setup couldn't open the backups in this location to continue them. Check that the backup drive or Google Drive folder is connected and available, then try again. If they still can't be opened, they may be damaged: choose another location for new backups, and keep this folder until you've checked it.$ending"
    }
    if ($ExitCode -eq 7) {
        return "$(Get-PasswordUnavailableMessage)$ending"
    }
    if ($ExitCode -eq 8) {
        return "That recovery key doesn't open the backups in this location. Check that you chose the recovery key of these backups, and the folder that holds them.$ending"
    }
    if ($ExitCode -eq 9) {
        return "Your user folder already holds the recovery key of other backups ($recoveryKey). Move that file somewhere safe, then run Setup again.$ending"
    }
    if ($ExitCode -eq 10) {
        return "This PC still keeps the settings of other backups, so Setup can't carry on with these. Move the folder $stateRoot somewhere else, then run Setup again.$ending"
    }
    if ($Source -ceq 'recorded' -or $Source -ceq 'detected') {
        return "These backups no longer match what Setup recorded for them, usually because they were changed outside Rewindle. Setup can't carry on with them here. Choose another location, or see Switching an existing backup in SECURITY.md on Rewindle's GitHub page.$ending"
    }
    if ($ExitCode -eq 4) {
        return "The backups in this location are protected by a password, but you chose no password. To continue these backups, choose a password. To start without one, choose another location.$ending"
    }
    return "The backups in this location were made without a password, but you chose a password. To continue these backups, choose no password. To start with a password, choose another location.$ending"
}

# What the initializer's --detect-access exit means: 20 backups without a password, 21 backups with one, 22 no backups there
# (so the usual default), anything else $null (it could not tell).
function Get-RepositoryAccessFromDetectionExit {
    param([int]$ExitCode)
    if ($ExitCode -eq 20) { return [pscustomobject]@{ access = 'no_password'; source = 'detected' } }
    if ($ExitCode -eq 21) { return [pscustomobject]@{ access = 'password'; source = 'detected' } }
    if ($ExitCode -eq 22) { return [pscustomobject]@{ access = 'password'; source = 'default' } }
    return $null
}

# What the repository phase says about backups kept from before.
function Get-RepositoryPhaseDetail {
    if (-not $repositoryPreviouslyInitialized) { return $null }
    $detail = 'Your existing backups in this location were kept and reused.'
    if ($script:repositoryAccessSource -ceq 'detected') {
        if ($script:repositoryAccessMode -ceq 'no_password') { return "$detail They have no password, so Setup kept that." }
        return "$detail They have a password, so Setup kept that."
    }
    if ($script:repositoryAccessMode -ceq 'no_password') { return "$detail They have no password." }
    return $detail
}

# Asks the installed program how the backups already in the folder open, when no record said (the program is the only thing
# that can look inside them). It runs after the program files are copied and before the configuration is written, and changes
# nothing. A folder that holds no backups is a new backup with a password, as ever.
function Invoke-RepositoryAccessDetection {
    $accessExit = Invoke-ProtectedPython -Python $python -WorkingDirectory $installRoot `
        -TemporaryDirectory $script:protectedTemporaryFolder `
        -Arguments @('-I', '-S', '-B', $initializer, '--detect-access', '--repository', $repositoryPath, '--restic', (Join-Path $installRoot 'restic.exe'))
    $found = Get-RepositoryAccessFromDetectionExit -ExitCode $accessExit
    if ($null -eq $found) {
        Stop-InstallValidation -Code 'repository_access_unreadable' -Field 'repository' -Path $repositoryPath `
            -Message (Get-RepositoryAccessRefusalMessage -ExitCode 6 -Source 'detected') `
            -Console "Setup could not tell how the backups in $repositoryPath are opened (exit code $accessExit)."
    }
    $script:repositoryAccessMode = $found.access
    $script:repositoryAccessSource = $found.source
    Assert-NoPendingKeyChange
}

# One initialization step creates the DPAPI credential, the repository and the recovery key. When it fails, what exists on disk
# says how far it got, so the feed blames the right phase.
function Set-InitializationFailurePhase {
    if ($script:repositoryAccessMode -ceq 'no_password') {
        # No credential is created, so the credential phase was skipped and the repository phase is the one running; only the
        # backup folder says how far it got. Nothing is read from the stored password's place. Backups that were there before
        # say nothing about this run, so then it stays the repository phase.
        if (-not $repositoryPreviouslyInitialized -and (Test-Path -LiteralPath (Join-Path $repositoryPath 'config') -PathType Leaf)) {
            Complete-InstallPhase 'repository'
            Start-InstallPhase 'recovery_key'
        }
        return
    }
    if (-not (Test-Path -LiteralPath $secretFile -PathType Leaf)) { return }
    Complete-InstallPhase 'credential'
    Start-InstallPhase 'repository'
    if (-not $repositoryPreviouslyInitialized -and (Test-Path -LiteralPath (Join-Path $repositoryPath 'config') -PathType Leaf)) {
        Complete-InstallPhase 'repository'
        Start-InstallPhase 'recovery_key'
    }
}

function Get-RecoveryKeyFacts {
    # Backups without a password have no recovery key, whatever an earlier installation left in the profile folder.
    if ($script:repositoryAccessMode -ceq 'no_password') {
        return [ordered]@{ path = $null; readable = $null }
    }
    if (Test-Path -LiteralPath $recoveryKey -PathType Leaf) {
        return [ordered]@{
            path = $recoveryKey
            readable = (Test-FileReadableByUser -Path $recoveryKey)
        }
    }
    return [ordered]@{ path = $null; readable = $null }
}

function Write-InstallFailure {
    param(
        [Parameter(Mandatory)][Management.Automation.ErrorRecord]$ErrorRecord,
        [bool]$RolledBack = $false,
        # After a rollback: the program folder when Remove-InstalledRuntime could not remove all of it, otherwise empty.
        [string]$Leftover,
        # Why the program that failed said it did, when it was one this script ran; added to the technical detail only.
        [string]$Reason
    )
    if ($null -eq $script:FeedStream) { return }
    $phase = $script:FeedCurrentPhase
    $finding = Get-InstallFinding -ErrorRecord $ErrorRecord
    if ($null -ne $finding) {
        $code = [string]$finding.code
        $message = [string]$finding.message
    }
    elseif ($null -ne $phase -and $installPhaseFailures.ContainsKey($phase)) {
        $code = $installPhaseFailures[$phase][0]
        $message = $installPhaseFailures[$phase][1]
        if ($phase -ceq 'repository' -and $repositoryPreviouslyInitialized) {
            # Nothing was being created: the backups were already there.
            $message = 'Setup could not carry on with the backups already in this location.'
        }
        elseif ($phase -ceq 'repository' -and $script:repositoryAccessMode -cne 'password') {
            # Not a password in sight: nothing about an encrypted location.
            $message = 'Setup could not create the backup location.'
        }
        elseif ($phase -ceq 'recovery_key' -and $script:repositoryAccessMode -cne 'password') {
            # Nor a recovery key: what is saved in this phase, for backups without a password (or of a kind not known), is the
            # recovery tools beside the backups.
            $message = 'Setup could not save the recovery tools.'
        }
    }
    else {
        $code = 'setup_failed'
        $message = 'Setup could not finish.'
    }
    # The refusals about how the backups open (see Get-RepositoryAccessRefusalMessage) end by saying that Setup undid its changes
    # and left the backups alone, so they take no generic tail; with program files left behind that ending is swapped for the
    # leftover sentence. Everything else keeps the wording it always had for backups with a password; for backups without one,
    # or when it is not known, there is no recovery key to mention.
    $refusal = ($code -ceq 'repository_access_mismatch' -or $code -ceq 'repository_access_unreadable' -or $code -ceq 'repository_password_unavailable' -or $code -ceq 'recovery_key_rejected' -or $code -ceq 'recovery_key_conflict')
    $refusalEnding = ' Setup undid its changes, and your backups were not touched.'
    if ($RolledBack -and $Leftover) {
        # The program folder is still there, so a new install refuses until it is removed; say how, in Setup's own words.
        $keptTail = if ($refusal) { 'Your backups were not touched.' } elseif ($script:repositoryAccessMode -ceq 'password') { 'Backups and the recovery key it had already created were kept.' } else { 'Backups it had already created were kept.' }
        if ($refusal -and $message.EndsWith($refusalEnding)) { $message = $message.Substring(0, $message.Length - $refusalEnding.Length) }
        $message += " Setup undid its other changes, but some of Rewindle's program files could not be removed yet, usually because one of them was still in use. Restart your PC, then run Setup again and choose Reinstall or repair, which removes them first. $keptTail"
    }
    elseif ($RolledBack) {
        if (-not $refusal -and $script:repositoryAccessMode -ceq 'password') {
            $message += ' Setup undid its changes. Backups and the recovery key it had already created were kept.'
        }
        elseif (-not $refusal) {
            $message += ' Setup undid its changes. Backups it had already created were kept.'
        }
    }
    if ($phase) {
        Write-FeedPhase -Phase $phase -State 'failed' -Title (Get-InstallPhaseTitle -Phase $phase) -Detail $message
    }
    $keyFacts = Get-RecoveryKeyFacts
    Write-FeedResult -Ok $false -ErrorInfo ([ordered]@{
        code = $code
        message = $message
        detail = if ($Reason) { "$($ErrorRecord.Exception.Message) $Reason" } else { $ErrorRecord.Exception.Message }
    }) -Fields ([ordered]@{
        install_root = $installRoot
        recovery_key_path = $keyFacts.path
        recovery_key_readable_by_user = $keyFacts.readable
        dashboard_executable = $null
        version = $script:version
        repository_access = $script:repositoryAccessMode
        warnings = @($script:installWarnings)
    })
}

function Complete-InstallFeed {
    if (-not $script:FeedResultWritten) {
        Write-FeedResult -Ok $false -ErrorInfo ([ordered]@{
            code = 'setup_interrupted'
            message = 'Setup was stopped before it finished.'
            detail = $null
        }) -Fields ([ordered]@{
            install_root = $installRoot
            recovery_key_path = $null
            recovery_key_readable_by_user = $null
            dashboard_executable = $null
            version = $script:version
            repository_access = $script:repositoryAccessMode
            warnings = @($script:installWarnings)
        })
    }
    Close-ProgressFeed
}

function Write-InstallSummary {
    Write-Host ''
    Write-Host "Rewindle $version installation summary" -ForegroundColor Cyan
    Write-Host "  Repository : $repositoryPath"
    Write-Host "  Storage    : $RepositoryStorageMode"
    if ($RepositoryStorageMode -eq 'google_drivefs_stream') {
        Write-Host "  DriveFS    : $DriveFsMyDriveRoot"
        Write-Host "  Cache      : $DriveFsCacheDirectory"
    }
    if ($script:repositoryAccessMode -ceq 'no_password') {
        Write-Host '  Password   : none'
        Write-Warning (Get-NoPasswordWarning)
    }
    elseif ($script:repositoryAccessMode -ceq 'password') {
        Write-Host '  Password   : yes (recommended)'
    }
    else {
        Write-Host '  Password   : the same as the backups already in this location'
    }
    Write-Host "  Sources    : $($sources.Count)"
    foreach ($source in $sources) { Write-Host "    - $source" }
    if (-not $canaryAlreadyCovered) { Write-Host "    + protected restore canary ($canarySource)" }
    $days = if ($null -eq $scheduleChoices.days) { 'daily' } else { 'on ' + (@($scheduleChoices.days) -join ', ') }
    Write-Host "  Schedule   : $Schedule $days"
    $kept = @(
        if (-not $scheduleChoices.enabled) { 'automatic backups stay paused' }
        if (-not $scheduleChoices.start_when_available) { 'a missed backup is not caught up' }
        if (-not $scheduleChoices.wake_to_run) { 'the PC is not woken' }
        if (-not $scheduleChoices.allow_start_on_batteries) { 'no start on battery' }
        if ($scheduleChoices.stop_if_going_on_batteries) { 'stops on battery' }
    )
    if ($kept.Count -gt 0) { Write-Host "  As before  : $($kept -join '; ')" }
    Write-Host "  VSS        : $useVss"
    Write-Host "  Dashboard  : $(-not $SkipDashboard)"
    Write-Host '  First run  : real backup only when explicitly requested'
}

# Said under the summary: what an earlier installation backed up and no chosen folder covers now.
function Write-UnchosenFolderWarning {
    $previous = Get-PreviousChoices
    if ($null -eq $previous) { return }
    foreach ($folder in @($previous.folders)) {
        $covered = @($sources | Where-Object { Test-IsWithin -Candidate $folder.path -Parent $_ }).Count -gt 0
        if (-not $covered) { Write-Warning "Backed up before, but not chosen now: $($folder.path)" }
    }
}

function Invoke-InstallPreflight {
    Start-InstallPhase 'preflight'
    Assert-ScheduleValue
    Assert-RepositoryAccessValue
    Assert-RecoveryKeyFileValue
    Assert-MicrosoftSignedExecutable -Path $windowsPowerShell
    Assert-MicrosoftSignedExecutable -Path $icacls
    Assert-DotNetFramework48

    if (-not (Test-Administrator)) {
        # Before Windows asks: another account's password would only be refused after it.
        Assert-AccountCanInstall
        Invoke-SelfElevation
    }
    Use-ProtectedTemporaryFolder

    $script:identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $script:currentSid = $identity.User.Value
    if ($ExpectedUserSid -and $ExpectedUserSid -ne $currentSid) {
        Stop-InstallValidation -Code 'expected_user_mismatch' -Field 'environment' `
            -Message 'Setup was approved with a different Windows account than the one that started it. Run setup again and approve it with your own account.' `
            -Console 'Approve elevation with the same Windows account. CurrentUser DPAPI cannot be installed through a different administrator account.'
    }
    Import-TrustedScheduledTasksModule
    Assert-StateFolderOwner
    $script:payloadManifest = Assert-Payload
    Read-PayloadVersion
    Resolve-StorageSettings
    Resolve-RepositorySelection
    Resolve-RepositoryAccess
    Use-PreviousConsoleChoices
    # Read now, before this install writes its own configuration into the program folder.
    $script:scheduleChoices = Get-InstallScheduleChoices
    Resolve-SourceSelection
    # Asked before the checks that depend on the answer: an old recovery key file in the profile folder isn't checked for backups
    # without a password, so it must not stop someone who would choose none.
    Invoke-RepositoryAccessQuestion
    Resolve-ProtectedBindings
    Assert-RepositoryTarget
    $conflicts = @(Get-InstallationConflicts)
    if ($conflicts.Count -gt 0) {
        Stop-InstallFinding -Finding $conflicts[0]
    }

    Write-InstallSummary
    Write-UnchosenFolderWarning
    foreach ($warning in @(Get-InstallWarnings)) {
        if ($warning.console) {
            Write-Warning $warning.console
        }
    }
    if (-not $Unattended) {
        # Which PC made these backups is known only once the program that reads them is installed, after this question.
        if ($repositoryPreviouslyInitialized -and $null -eq $preservedPlan) {
            Write-Warning 'This PC has no record of the backups in this folder and takes them over. If another PC still backs up to it, stop Rewindle on that PC.'
        }
        $confirmation = Read-Host 'Install this configuration? [y/N]'
        if ($confirmation -notmatch '^(?i)y(?:es)?$') {
            throw 'Installation cancelled before any product files were created.'
        }
    }
    Complete-InstallPhase 'preflight'
}

function Invoke-WebView2Phase {
    if ($SkipDashboard) {
        Skip-InstallPhase 'webview2' 'The dashboard was not requested.'
        return
    }
    Start-InstallPhase 'webview2'
    $alreadyPresent = [bool](Get-WebView2RuntimeVersion)
    $script:webView2RuntimeVersion = Ensure-WebView2Runtime
    Write-Host "  WebView2   : $webView2RuntimeVersion" -ForegroundColor DarkGray
    Complete-InstallPhase 'webview2' $(if ($alreadyPresent) { "Already installed (version $webView2RuntimeVersion)." } else { "Installed (version $webView2RuntimeVersion)." })
}

# Read-only checks of what the installation just created. A failure here fails the install, so each check is a definite fact.
function Assert-InstallationVerified {
    function Stop-Verification {
        param([string]$What)
        Stop-InstallValidation -Code 'verification_failed' -Field 'environment' `
            -Message "Setup finished, but could not confirm that $What." -Console "Installation verification failed: $What."
    }
    $backupTask = Get-ScheduledTask -TaskName $backupTaskName -ErrorAction SilentlyContinue
    if (-not $backupTask) { Stop-Verification 'the daily backup task exists' }
    # Turned off only when automatic backups were paused before this install.
    if ($scheduleChoices.enabled -and $backupTask.State -eq 'Disabled') { Stop-Verification 'the daily backup task is turned on' }
    $backupActions = @($backupTask.Actions)
    if ($backupActions.Count -ne 1 -or
        (Get-NormalizedPath ([string]$backupActions[0].Execute)) -ne (Get-NormalizedPath (Join-Path $installRoot 'ResticBackuperTaskLauncher.exe'))) {
        Stop-Verification 'the daily backup task runs the Rewindle backup program'
    }
    if (-not $SkipDashboard) {
        if (-not (Get-ScheduledTask -TaskName $dashboardTaskName -ErrorAction SilentlyContinue)) { Stop-Verification 'the dashboard start-up task exists' }
        if (-not (Test-Path -LiteralPath $startMenuShortcut -PathType Leaf)) { Stop-Verification 'the Start menu shortcut exists' }
    }
    if (-not (Test-Path -LiteralPath $installRegistry)) { Stop-Verification 'Rewindle is listed in Installed apps' }
    # Backups without a password need neither (and an older one that happens to be there is none of this install's business).
    if ($script:repositoryAccessMode -cne 'no_password') {
        if (-not (Test-Path -LiteralPath $secretFile -PathType Leaf)) { Stop-Verification 'the backup password is stored for your account' }
        if (-not (Test-Path -LiteralPath $recoveryKey -PathType Leaf)) { Stop-Verification 'the recovery key was written' }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $repositoryPath 'config') -PathType Leaf)) { Stop-Verification 'the backup repository was created' }
    if (-not (Test-Path -LiteralPath (Join-Path $stateRoot 'repository.json') -PathType Leaf)) { Stop-Verification 'the repository was recorded' }
    if (-not (Test-Path -LiteralPath $canaryFile -PathType Leaf)) { Stop-Verification 'the restore test file exists' }
    $manifestPath = Join-Path $installRoot 'runtime-manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { Stop-Verification 'the list of installed files exists' }
    $installed = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
    foreach ($entry in @($installed.files)) {
        $path = Join-Path $installRoot ([string]$entry.relative_path)
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path -Force).Length -ne [long]$entry.bytes) {
            Stop-Verification "the installed file $($entry.relative_path) is intact"
        }
    }
}

# ---------------------------------------------------------------------------------------------------------------------------
# Rolling back a failed install
# ---------------------------------------------------------------------------------------------------------------------------
# The dashboard starts from the program folder before the last checks, so a late failure finds it running, and its program file
# and working directory keep the folder in use. The rollback stops it and the backup program first, while their tasks are still
# registered, then removes the folder with runtime-manifest.json last. The uninstaller removes a program folder only when that
# list names every file in it, so whatever cannot be removed yet is left in a state that Setup's Uninstall (and Reinstall or
# repair) can remove later, instead of one that blocks every later install.

# region owned-processes
# This region is byte-identical in Install-ResticBackuper.ps1 and Uninstall-ResticBackuper.ps1; tests/test_setup_contract.py keeps
# the two copies equal. It stops the processes of one program file in the program folder, and only that exact file, so another
# copy of the same program elsewhere (an earlier edition, a build folder) is never touched.
function Stop-OwnedProcesses {
    param(
        [string]$ProcessName,
        [string]$ExpectedExecutable
    )
    $expected = Get-NormalizedPath $ExpectedExecutable
    $stopped = @()
    foreach ($process in Get-Process -Name $ProcessName -ErrorAction SilentlyContinue) {
        try {
            $actual = Get-NormalizedPath $process.MainModule.FileName
            if ($actual -eq $expected) {
                Stop-Process -Id $process.Id -Force -ErrorAction Stop
                $stopped += $process
            }
        }
        catch [System.ComponentModel.Win32Exception] {
            throw "Could not verify process $($process.Id); refusing runtime removal."
        }
        catch [InvalidOperationException] {
            continue
        }
    }
    foreach ($process in $stopped) {
        if (-not $process.WaitForExit(10000)) {
            throw "Owned process did not exit; runtime is preserved: $ProcessName ($($process.Id))"
        }
    }
}
# endregion owned-processes

# Stops what the install started from the program folder: the given scheduled tasks through Task Scheduler, waiting until they
# no longer run, then every process of the given programs that runs from the program folder. It never throws: what could not be
# stopped is reported as a warning, and its files are then the ones Remove-InstalledRuntime cannot remove.
function Stop-InstalledPrograms {
    param(
        [string[]]$TaskName = @(),
        [string[]]$ProgramName = @('ResticBackuperDashboard', 'ResticBackuperTaskLauncher')
    )
    $active = @('Running', 'Queued')
    foreach ($name in $TaskName) {
        try {
            $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
            if ($task -and ([string]$task.State) -in $active) {
                Stop-ScheduledTask -TaskName $name -ErrorAction Stop
            }
        }
        catch {
            Write-Warning "Could not stop the scheduled task ${name}: $($_.Exception.Message)"
        }
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    foreach ($name in $TaskName) {
        while ([DateTime]::UtcNow -lt $deadline) {
            $task = $null
            try { $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue } catch { }
            if (-not $task -or ([string]$task.State) -notin $active) { break }
            Start-Sleep -Milliseconds 250
        }
    }
    foreach ($name in $ProgramName) {
        try {
            Stop-OwnedProcesses -ProcessName $name -ExpectedExecutable (Join-Path $installRoot ($name + '.exe'))
        }
        catch {
            Write-Warning "Could not stop ${name}: $($_.Exception.Message)"
        }
    }
}

# Removes everything in a folder of the program folder that can be removed, except the file -Keep, and returns what is left: the
# files and folders that could not be removed, and every reparse point, which is never followed or removed.
function Remove-RuntimeContent {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$Keep
    )
    $left = [Collections.Generic.List[IO.FileSystemInfo]]::new()
    $folder = [IO.DirectoryInfo]::new($Directory)
    try {
        $entries = $folder.GetFileSystemInfos()
    }
    catch {
        $left.Add($folder)
        return ,$left
    }
    foreach ($entry in $entries) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $left.Add($entry)
        }
        elseif ($entry -is [IO.DirectoryInfo]) {
            $inner = Remove-RuntimeContent -Directory $entry.FullName -Keep $Keep
            if ($inner.Count -gt 0) {
                $left.AddRange($inner)
            }
            else {
                try { $entry.Delete() } catch { $left.Add($entry) }
            }
        }
        elseif (-not [string]::Equals($entry.FullName, $Keep, [StringComparison]::OrdinalIgnoreCase)) {
            try {
                $entry.Attributes = [IO.FileAttributes]::Normal
                $entry.Delete()
            }
            catch {
                $left.Add($entry)
            }
        }
    }
    return ,$left
}

# Removes the program folder of a failed install, runtime-manifest.json last, and checks that it is gone. Returns $null when it is,
# otherwise the folder's path; runtime-manifest.json then lists every file left in it (it is written for them when the install
# failed before writing it, or lacks one of them), so the uninstaller can remove the rest later. A reparse point is left alone,
# and the uninstaller refuses it. Only the program folder itself is accepted. It never throws.
function Remove-InstalledRuntime {
    param(
        [Parameter(Mandatory)][string]$Root,
        # Each attempt after the first waits half a second: a program that was just stopped, or one it started (a web view
        # helper), can keep a file or its working directory open a moment longer.
        [int]$Attempts = 10
    )
    $resolved = [IO.Path]::GetFullPath($Root)
    if ($resolved -ne [IO.Path]::GetFullPath((Join-Path $programFilesRoot $productName))) {
        return $resolved
    }
    $manifestPath = Join-Path $resolved 'runtime-manifest.json'
    try {
        Set-Location -LiteralPath $systemDirectory
        [Environment]::CurrentDirectory = $systemDirectory
        $left = [Collections.Generic.List[IO.FileSystemInfo]]::new()
        for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
            if (-not [IO.Directory]::Exists($resolved)) { return $null }
            if ($attempt -gt 1) { Start-Sleep -Milliseconds 500 }
            $left = Remove-RuntimeContent -Directory $resolved -Keep $manifestPath
            if ($left.Count -eq 0) {
                # Only the list of files is left. The folder can still be some process's working directory; then it stays
                # empty, and the list is written again below.
                if ([IO.File]::Exists($manifestPath)) { [IO.File]::Delete($manifestPath) }
                try { [IO.Directory]::Delete($resolved) } catch { }
            }
        }
        if (-not [IO.Directory]::Exists($resolved)) { return $null }
        if (@($left | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count -eq 0) {
            $listed = $null
            try {
                $existing = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
                if ($existing.schema_version -eq 1 -and $existing.product -eq $productName -and $existing.file_count -eq @($existing.files).Count) {
                    $listed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                    foreach ($entry in @($existing.files)) { [void]$listed.Add([string]$entry.relative_path) }
                }
            }
            catch {
                $listed = $null
            }
            $unlisted = @(
                $left | Where-Object { $_ -is [IO.FileInfo] } |
                    ForEach-Object { $_.FullName.Substring($resolved.Length + 1) } |
                    Where-Object { $_ -notin @($primaryTaskEvidenceName, $cloudTaskEvidenceName) -and ($null -eq $listed -or -not $listed.Contains($_)) }
            )
            if ($null -eq $listed -or $unlisted.Count -gt 0) {
                [void](New-RuntimeManifest -Root $resolved -Version ([string]$version))
            }
        }
    }
    catch {
        Write-Warning "Could not finish removing the program folder ${resolved}: $($_.Exception.Message)"
    }
    if (-not [IO.Directory]::Exists($resolved)) { return $null }
    return $resolved
}

# Real installation: validate (the preflight phase), make sure WebView2 is present, then change the machine.
$preflightSucceeded = $false
$progressOpened = $false
try {
    if ($ProgressPath -and (Test-Administrator)) {
        Open-ProgressFeed -Path $ProgressPath -ExpectedSid $ExpectedUserSid
        $progressOpened = $true
    }
    Invoke-InstallPreflight
    Invoke-WebView2Phase
    $preflightSucceeded = $true
}
catch {
    Write-InstallFailure -ErrorRecord $_
    if ($PauseBeforeClosing) {
        # Written here rather than thrown: the finally block, which waits, runs before a thrown error is shown.
        Write-Host "INSTALLATION FAILED: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    throw
}
finally {
    if (-not $preflightSucceeded -and $progressOpened) {
        Complete-InstallFeed
    }
    if (-not $preflightSucceeded) {
        Remove-ProtectedTemporaryFolder
        Wait-BeforeClosing
    }
}

try {
    Start-InstallPhase 'payload'
    if (-not (Test-Path -LiteralPath $repositoryParent -PathType Container)) {
        New-Item -ItemType Directory -Path $repositoryParent -Force | Out-Null
    }
    if ($RepositoryStorageMode -eq 'google_drivefs_stream') {
        Assert-DriveFsProviderTransaction -Directory $repositoryParent
    }
    # An empty folder a removal left behind is used as it is; the preflight refused anything else.
    if (-not (Test-Path -LiteralPath $installRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $installRoot | Out-Null
    }
    $runtimeCreated = $true
    Write-ProvisionalRuntimeManifest -Root $installRoot -Payload $payloadManifest -Version $version
    foreach ($item in Get-ChildItem -LiteralPath $payloadRoot -Force) {
        Copy-Item -LiteralPath $item.FullName -Destination $installRoot -Recurse -Force
    }
    Assert-TreeMatchesManifest -Root $installRoot -Manifest $payloadManifest -Label 'Installed payload' -Code 'payload_copy_failed' `
        -Also 'runtime-manifest.json'
    $python = Join-Path $installRoot 'Python\python.exe'
    $initializer = Join-Path $installRoot 'initialize_repository.py'
    # Backups already in the folder that no record describes are asked about now, by the program just installed and before the
    # configuration (which the list of installed files hashes) is written.
    if ($null -eq $script:repositoryAccessMode) {
        Invoke-RepositoryAccessDetection
    }
    if ($script:repositoryAccessMode -cnotin @('password', 'no_password')) {
        throw 'Setup could not tell how the backups in this location are opened.'
    }
    $existingPlan = Get-ExistingBackupPlan

    $stateDirectory = $stateRoot
    $configPath = Join-Path $installRoot 'backup-config.json'
    $configuration = [ordered]@{
        schema_version = 1
        # A reinstall over kept state continues its plan (see Get-PreservedPlanIdentity), in the generation set below.
        plan_id = $(if ($null -ne $preservedPlan) { $preservedPlan.plan_id } else { [Guid]::NewGuid().ToString('D') })
        config_generation = 1
        repository = $repositoryPath
        repository_storage_mode = $RepositoryStorageMode
        repository_access = $script:repositoryAccessMode
        repository_volume_serial = $volume.serial
        restic_executable = Join-Path $installRoot 'restic.exe'
        recovery_tools_directory = $recoveryTools
        python_executable = Join-Path $installRoot 'Python\python.exe'
        state_directory = $stateDirectory
        secret_file = $secretFile
        recovery_key_file = $recoveryKey
        exclude_file = Join-Path $installRoot 'excludes.txt'
        canary_file = $canaryFile
        hostname = [Environment]::MachineName
        scheduled_tag = 'scheduled'
        minimum_free_gib = $MinimumFreeGiB
        read_concurrency = 4
        use_vss = $useVss
        structural_check_after_backup = $true
        read_data_subset_weekday = 'Sunday'
        read_data_subset_parts = 30
        cloud_placeholder_policy = 'strict'
        change_anomaly = [ordered]@{
            enabled = $true
            file_change_ratio = 0.35
            deletion_ratio = 0.15
            data_added_ratio = 0.50
            minimum_changed_files = 1000
        }
        sources = @($configuredSources)
        source_identities = $sourceIdentities
    }
    if ($RepositoryStorageMode -eq 'google_drivefs_stream') {
        $configuration['drivefs_my_drive_root'] = $DriveFsMyDriveRoot
        $configuration['drivefs_cache_directory'] = $DriveFsCacheDirectory
    }
    if ($null -ne $keptExclusions -and $keptExclusions.paths.Count -gt 0) {
        $configuration['excluded_paths'] = @($keptExclusions.paths)
    }
    if ($null -ne $preservedPlan) {
        # The same generation when nothing the backups cover changed, the next one otherwise. It reads the exclusion list
        # just installed, which the payload manifest has checked.
        $configuration['config_generation'] = Get-ContinuedConfigGeneration -PreservedPlan $preservedPlan `
            -Configuration $configuration -RepositoryKept $repositoryPreviouslyInitialized
    }
    if ($null -ne $existingPlan) {
        $configuration['plan_id'] = $existingPlan.plan_id
        $configuration['config_generation'] = $existingPlan.config_generation
    }
    Write-Utf8NoBom -Path $configPath -Text ($configuration | ConvertTo-Json -Depth 5)
    $runtimeManifest = New-RuntimeManifest -Root $installRoot -Version $version
    Complete-InstallPhase 'payload'

    Start-InstallPhase 'canary'
    if (-not (Test-Path -LiteralPath $stateRoot)) {
        # Created owned by Administrators with the protected access list already in place, so no other account can add
        # anything to it before the permissions phase. If another account made the folder since the preflight,
        # CreateDirectory leaves that one as it is, and the owner check below refuses it.
        [void][IO.Directory]::CreateDirectory($stateRoot, (New-ProtectedDirectorySecurity -UserSid $currentSid))
    }
    Assert-NormalDirectory -Path $stateRoot
    Assert-StateFolderOwner
    Remove-PartWrittenCopies
    if (-not (Test-Path -LiteralPath $canarySource)) {
        New-Item -ItemType Directory -Path $canarySource | Out-Null
    }
    else {
        Assert-NormalDirectory -Path $canarySource
    }
    if (-not (Test-Path -LiteralPath $canaryFile)) {
        Copy-Item -LiteralPath (Join-Path $installRoot 'backup-canary.txt') -Destination $canaryFile
    }
    else {
        $canaryItem = Get-Item -LiteralPath $canaryFile -Force
        if ($canaryItem.PSIsContainer -or ($canaryItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Restore canary is not a regular file: $canaryFile"
        }
    }
    Complete-InstallPhase 'canary'

    # One initializer creates the DPAPI credential, the repository and the recovery key, so the three phases finish together.
    # Backups without a password have no credential and no recovery key: that phase is skipped, and the initializer only
    # creates (or checks) the backup location.
    if ($script:repositoryAccessMode -ceq 'no_password') {
        Skip-InstallPhase 'credential' 'No password: this backup opens without one.'
        Start-InstallPhase 'repository'
    }
    else {
        Start-InstallPhase 'credential'
    }
    $initializerArguments = @('-I', '-S', '-B', $initializer, '--config', $configPath)
    if ($script:repositoryAccessMode -ceq 'password' -and $invocationParameters.ContainsKey('RecoveryKeyFile')) {
        # The initializer stores the key's password for this account, once it has checked that it opens the backups.
        $initializerArguments += @('--recovery-key-file', $RecoveryKeyFile)
    }
    $initializerExit = Invoke-ProtectedPython -Python $python -WorkingDirectory $installRoot `
        -TemporaryDirectory $script:protectedTemporaryFolder `
        -Arguments $initializerArguments
    if ($initializerExit -ge 8 -and $initializerExit -le 10) {
        Stop-ExistingBackupsRefusal -ExitCode $initializerExit
    }
    if ($initializerExit -eq 4 -or $initializerExit -eq 5) {
        # The backups open the other way from the one chosen (or recorded); nothing was changed, and nothing ever is.
        Stop-InstallValidation -Code 'repository_access_mismatch' -Field 'repository' -Path $repositoryPath `
            -Message (Get-RepositoryAccessRefusalMessage -ExitCode $initializerExit -Source $script:repositoryAccessSource) `
            -Console "The backups in $repositoryPath do not open the way this installation expects (exit code $initializerExit)."
    }
    if ($initializerExit -eq 6) {
        Stop-InstallValidation -Code 'repository_access_unreadable' -Field 'repository' -Path $repositoryPath `
            -Message (Get-RepositoryAccessRefusalMessage -ExitCode $initializerExit -Source $script:repositoryAccessSource) `
            -Console "The backups in $repositoryPath could not be opened (exit code $initializerExit)."
    }
    if ($initializerExit -eq 7) {
        # The backups have a password and this PC has none saved for them; nothing was changed, and no new password is made.
        Stop-InstallValidation -Code 'repository_password_unavailable' -Field 'repository' -Path $repositoryPath `
            -Message (Get-RepositoryAccessRefusalMessage -ExitCode $initializerExit -Source $script:repositoryAccessSource) `
            -Console "The backups in $repositoryPath have a password that is not stored on this PC (exit code $initializerExit)."
    }
    if ($initializerExit -eq 11) {
        # An unfinished key change in the kept state that could neither be finished nor put back.
        Stop-InstallValidation -Code 'repository_access_rotation_pending' -Field 'repository' -Path $stateRoot `
            -Message "An unfinished change to the keys of earlier backups is waiting, and Setup couldn't finish it. Connect the drive those backups are on and run Setup again, or move the folder $stateRoot aside first." `
            -Console "credential-rotation.journal.json in $stateRoot could not be finished or put back (exit code $initializerExit)."
    }
    if ($initializerExit -ne 0) {
        throw "Repository initialization failed with exit code $initializerExit."
    }
    if ($script:repositoryAccessMode -ceq 'no_password') {
        Complete-InstallPhase 'repository' (Get-RepositoryPhaseDetail)
        Start-InstallPhase 'recovery_key'
        Complete-InstallPhase 'recovery_key' 'This backup has no password, so there is no recovery key.'
    }
    else {
        Complete-InstallPhase 'credential'
        Start-InstallPhase 'repository'
        Complete-InstallPhase 'repository' (Get-RepositoryPhaseDetail)
        Start-InstallPhase 'recovery_key'
        Complete-InstallPhase 'recovery_key'
    }

    Start-InstallPhase 'permissions'
    Set-ProtectedDirectory -Path $installRoot -UserSid $currentSid
    Set-ProtectedDirectory -Path $stateRoot -UserSid $currentSid
    Protect-RunLockFile -StateRoot $stateRoot
    Repair-KeptStateProtection -StateRoot $stateRoot -UserSid $currentSid
    Move-UnfinishedChangeRecords
    if ($RepositoryStorageMode -eq 'local_ntfs') {
        Set-ProtectedDirectory -Path $repositoryPath -UserSid $currentSid
    }
    if (Test-Path -LiteralPath $recoveryTools -PathType Container) {
        Set-ProtectedDirectory -Path $recoveryTools -UserSid $currentSid
    }
    Complete-InstallPhase 'permissions'

    Start-InstallPhase 'tasks'
    $scheduleTime = [DateTime]::Today.Add([TimeSpan]::ParseExact($Schedule, 'hh\:mm', [Globalization.CultureInfo]::InvariantCulture))
    $backupAction = New-ScheduledTaskAction -Execute (Join-Path $installRoot 'ResticBackuperTaskLauncher.exe') -WorkingDirectory $installRoot
    if ($null -eq $scheduleChoices.days) {
        $backupTrigger = New-ScheduledTaskTrigger -Daily -At $scheduleTime
    }
    else {
        $dayNames = @{ Sun = 'Sunday'; Mon = 'Monday'; Tue = 'Tuesday'; Wed = 'Wednesday'; Thu = 'Thursday'; Fri = 'Friday'; Sat = 'Saturday' }
        $backupTrigger = New-ScheduledTaskTrigger -Weekly -At $scheduleTime `
            -DaysOfWeek @($scheduleChoices.days | ForEach-Object { $dayNames[$_] })
    }
    # New-ScheduledTaskTrigger writes the start in UTC, and Windows then runs the task at that same UTC moment every day,
    # an hour off the chosen time whenever the clocks change. A start with no offset is a local clock time.
    $backupTrigger.StartBoundary = $scheduleTime.ToString('yyyy-MM-dd''T''HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $backupSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 7 `
        -StartWhenAvailable:$scheduleChoices.start_when_available -WakeToRun:$scheduleChoices.wake_to_run `
        -AllowStartIfOnBatteries:$scheduleChoices.allow_start_on_batteries `
        -DontStopIfGoingOnBatteries:(-not $scheduleChoices.stop_if_going_on_batteries) -Disable:(-not $scheduleChoices.enabled)
    $backupPrincipal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $backupTaskName -Action $backupAction -Trigger $backupTrigger -Settings $backupSettings -Principal $backupPrincipal -Description 'Verified incremental Restic backup supervised by ResticBackuper.' | Out-Null
    $backupTaskCreated = $true

    New-Item -Path $installRegistry | Out-Null
    $registryCreated = $true
    New-ItemProperty -Path $installRegistry -Name DisplayName -Value 'Rewindle' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $installRegistry -Name DisplayVersion -Value $version -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $installRegistry -Name Publisher -Value 'Victor Sotero' -PropertyType String -Force | Out-Null
    # The same project address as the dashboard's About section (src\dashboard\web\src\project.ts).
    New-ItemProperty -Path $installRegistry -Name URLInfoAbout -Value 'https://github.com/50sotero/rewindle' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $installRegistry -Name InstallLocation -Value $installRoot -PropertyType String -Force | Out-Null
    $uninstallCommand = '"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}"' -f $windowsPowerShell, (Join-Path $installRoot 'Uninstall-ResticBackuper.ps1')
    New-ItemProperty -Path $installRegistry -Name UninstallString -Value $uninstallCommand -PropertyType String -Force | Out-Null
    $quietUninstallCommand = $uninstallCommand + ' -Unattended'
    New-ItemProperty -Path $installRegistry -Name QuietUninstallString -Value $quietUninstallCommand -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $installRegistry -Name NoModify -Value 1 -PropertyType DWord -Force | Out-Null
    New-ItemProperty -Path $installRegistry -Name NoRepair -Value 1 -PropertyType DWord -Force | Out-Null
    $cloudTaskCreated = Register-KeptGoogleDriveCheck
    Complete-InstallPhase 'tasks'

    if (-not $SkipDashboard) {
        Start-InstallPhase 'dashboard'
        $dashboard = Join-Path $installRoot 'ResticBackuperDashboard.exe'
        $dashboardArguments = '--minimized --state-dir "{0}"' -f $stateRoot
        $dashboardAction = New-ScheduledTaskAction -Execute $dashboard -Argument $dashboardArguments -WorkingDirectory $installRoot
        $dashboardTrigger = New-ScheduledTaskTrigger -AtLogOn -User $identity.Name
        # Priority 5 is normal priority. The default, 7, runs below it, which makes the window slow to open and respond.
        $dashboardSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 5
        $dashboardPrincipal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $dashboardTaskName -Action $dashboardAction -Trigger $dashboardTrigger -Settings $dashboardSettings -Principal $dashboardPrincipal -Description 'Least-privilege ResticBackuper dashboard with UAC-protected actions.' | Out-Null
        $dashboardTaskCreated = $true

        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($startMenuShortcut)
        $shortcut.TargetPath = $dashboard
        $shortcut.Arguments = '--state-dir "{0}"' -f $stateRoot
        $shortcut.WorkingDirectory = $installRoot
        $shortcut.IconLocation = $dashboard + ',0'
        $shortcut.Description = 'Open the Rewindle dashboard'
        $shortcut.Save()
        $shortcutCreated = $true

        $dashboardDetail = $null
        try {
            Start-ScheduledTask -TaskName $dashboardTaskName
        }
        catch {
            Write-Warning "Dashboard auto-start failed; it remains installed and will retry at next logon: $($_.Exception.Message)"
            $dashboardDetail = 'The dashboard could not be started right now. It is installed and will start the next time you sign in.'
            Add-InstallWarning -Code 'dashboard_autostart_failed' -Message $dashboardDetail
        }
        Complete-InstallPhase 'dashboard' $dashboardDetail
    }
    else {
        Skip-InstallPhase 'dashboard' 'The dashboard was not requested.'
    }

    Start-InstallPhase 'verification'
    Assert-InstallationVerified
    # A recovery key kept from an installation that used another backup location is made to name this one only now, when
    # nothing is left that rolls the installation back: a reinstall that fails leaves it naming the backups it was made for.
    $commitExit = Invoke-ProtectedPython -Python $python -WorkingDirectory $installRoot `
        -TemporaryDirectory $script:protectedTemporaryFolder `
        -Arguments @('-I', '-S', '-B', $initializer, '--config', $configPath, '--commit-recovery-key')
    if ($commitExit -ne 0) {
        throw "Updating the recovery key failed with exit code $commitExit."
    }
    $verificationDetail = $null
    # Backups without a password have no recovery key to read, whatever an earlier installation left in the profile folder.
    if ($script:repositoryAccessMode -cne 'no_password') {
        $recoveryKeyReadable = Test-FileReadableByUser -Path $recoveryKey
        if ($recoveryKeyReadable -ne $true) {
            $verificationDetail = 'Your recovery key is stored where only an administrator can open it. Setup will need to help you save a copy.'
            Add-InstallWarning -Code 'recovery_key_not_readable_by_user' -Message $verificationDetail
        }
    }
    # What was left out before is in the new configuration now. A failed install keeps the saved list for the next try.
    try { [IO.File]::Delete((Join-Path $stateRoot 'left-out.json')) } catch { }
    Complete-InstallPhase 'verification' $verificationDetail
    # The note a removal left for this setup has served: from here the installed settings say what is backed up.
    try {
        [IO.File]::Delete((Join-Path $stateRoot 'previous-setup.json'))
    }
    catch {
        Write-Warning "Could not remove the earlier installation's note: $($_.Exception.Message)"
    }

    if ($StartBackup -and -not $scheduleChoices.enabled) {
        # A paused task can't be started, by Windows or from Rewindle.
        $firstBackupDetail = 'Automatic backups are paused, as before, so no first backup was started. To back up, turn them on in Rewindle under Settings, Edit schedule.'
        Add-InstallWarning -Code 'first_backup_not_started' -Message $firstBackupDetail
        Skip-InstallPhase 'first_backup' $firstBackupDetail
    }
    elseif ($StartBackup) {
        Start-InstallPhase 'first_backup'
        try {
            Start-ScheduledTask -TaskName $backupTaskName
            $firstBackupStarted = $true
            Complete-InstallPhase 'first_backup'
        }
        catch {
            Write-Warning "The first backup did not start automatically; the scheduled installation remains intact: $($_.Exception.Message)"
            $firstBackupDetail = 'The first backup could not be started automatically. Start it from the dashboard.'
            Add-InstallWarning -Code 'first_backup_not_started' -Message $firstBackupDetail
            Skip-InstallPhase 'first_backup' $firstBackupDetail
        }
    }
    else {
        Skip-InstallPhase 'first_backup' 'A first backup was not requested.'
    }

    Write-Host ''
    if ($script:repositoryAccessMode -ceq 'no_password') {
        Write-Host 'Rewindle installed successfully. This backup has no password, so there is no recovery key to keep.' -ForegroundColor Green
    }
    else {
        Write-Host 'Rewindle installed successfully.' -ForegroundColor Green
        Write-Host "Recovery key: $recoveryKey" -ForegroundColor Yellow
        Write-Host 'Copy that key off this computer before relying on the backup.' -ForegroundColor Yellow
    }
    $resultRecoveryKey = if ($script:repositoryAccessMode -ceq 'no_password') { $null } else { $recoveryKey }
    if (-not $scheduleChoices.enabled) {
        Write-Host 'Automatic backups are paused, as before. Turn them on in Rewindle under Settings, Edit schedule.' -ForegroundColor Yellow
    }
    elseif (-not $firstBackupStarted) {
        Write-Host "Start the first real backup with: Start-ScheduledTask -TaskName '$backupTaskName'"
    }
    [pscustomobject]@{
        product = $productName
        version = $version
        repository = $repositoryPath
        repository_storage_mode = $RepositoryStorageMode
        repository_access = $script:repositoryAccessMode
        source_count = $configuredSources.Count
        user_source_count = $sources.Count
        schedule = $Schedule
        use_vss = $useVss
        webview2_runtime = $webView2RuntimeVersion
        backup_task = $backupTaskName
        dashboard_task = if ($dashboardTaskCreated) { $dashboardTaskName } else { $null }
        first_backup_started = $firstBackupStarted
        recovery_key_file = $resultRecoveryKey
        repository_preserved_on_uninstall = $true
    } | ConvertTo-Json -Depth 4
    Write-FeedResult -Ok $true -ErrorInfo $null -Fields ([ordered]@{
        install_root = $installRoot
        recovery_key_path = $resultRecoveryKey
        recovery_key_readable_by_user = $recoveryKeyReadable
        dashboard_executable = if ($SkipDashboard) { $null } else { Join-Path $installRoot 'ResticBackuperDashboard.exe' }
        version = $version
        repository_access = $script:repositoryAccessMode
        warnings = @($script:installWarnings)
    })
    exit 0
}
catch {
    $caught = $_
    $failure = $caught.Exception.Message
    # A failure of the initializer that no check named says how far it got by what exists on disk; a classified refusal already
    # says what failed, and in a backup without a password nothing is inferred from the place the stored password would be.
    if ($null -eq (Get-InstallFinding -ErrorRecord $caught) -and
        ($script:FeedCurrentPhase -ceq 'credential' -or ($script:repositoryAccessMode -ceq 'no_password' -and $script:FeedCurrentPhase -ceq 'repository'))) {
        Set-InitializationFailurePhase
    }
    # The dashboard (started before the last checks) and the backup program run from the program folder and keep it in use,
    # so they are stopped first, while their tasks are still registered.
    if ($runtimeCreated) {
        $startedTasks = @()
        if ($dashboardTaskCreated) { $startedTasks += $dashboardTaskName }
        if ($backupTaskCreated) { $startedTasks += $backupTaskName }
        if ($cloudTaskCreated) { $startedTasks += $cloudVerificationTaskName }
        Stop-InstalledPrograms -TaskName $startedTasks
    }
    if ($dashboardTaskCreated) {
        Unregister-ScheduledTask -TaskName $dashboardTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    if ($backupTaskCreated) {
        Unregister-ScheduledTask -TaskName $backupTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    if ($cloudTaskCreated) {
        Unregister-ScheduledTask -TaskName $cloudVerificationTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    if ($shortcutCreated -and (Test-Path -LiteralPath $startMenuShortcut)) {
        Remove-Item -LiteralPath $startMenuShortcut -Force -ErrorAction SilentlyContinue
    }
    if ($registryCreated -and (Test-Path -LiteralPath $installRegistry)) {
        Remove-Item -LiteralPath $installRegistry -Recurse -Force -ErrorAction SilentlyContinue
    }
    $leftover = $null
    if ($runtimeCreated) {
        $leftover = Remove-InstalledRuntime -Root $installRoot
    }
    Write-InstallFailure -ErrorRecord $caught -RolledBack $true -Leftover $leftover -Reason $script:protectedPythonReason
    if ($leftover) {
        Write-Warning "Some program files could not be removed and are still in $leftover. Restart Windows, then remove them with Rewindle Setup (Reinstall or repair, or Uninstall) or with $(Join-Path $payloadRoot 'Uninstall-ResticBackuper.ps1')."
    }
    $preservedWhat = if ($script:repositoryAccessMode -ceq 'password') { 'Repository, recovery key, recovery tools, and ProgramData state' } else { 'Repository, recovery tools, and ProgramData state' }
    $failed = "INSTALLATION FAILED: $failure`n$preservedWhat are intentionally preserved if they were created."
    if ($PauseBeforeClosing) {
        # As above: written, not thrown, so that it is on screen while the window waits.
        Write-Host $failed -ForegroundColor Red
        exit 1
    }
    Write-Error $failed
    exit 1
}
finally {
    Complete-InstallFeed
    Remove-ProtectedTemporaryFolder
    Wait-BeforeClosing
}
