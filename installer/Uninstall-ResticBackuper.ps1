[CmdletBinding()]
param(
    [switch]$Unattended,
    [string]$ExpectedUserSid,
    # Given by the script to the elevated copy it starts: wait for Enter before that copy's window closes.
    [switch]$PauseBeforeClosing,
    # Machine-readable setup backend; see docs/setup-contract.md.
    [string]$ProgressPath
)

# First, before any command: modules load only from Windows' own folder, never from the person's Documents folder.
$trustedModuleRoot = [IO.Path]::Combine([Environment]::SystemDirectory, 'WindowsPowerShell', 'v1.0', 'Modules')
$env:PSModulePath = $trustedModuleRoot
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$invocationParameters = @{} + $PSBoundParameters

if (-not [Environment]::Is64BitOperatingSystem -or -not [Environment]::Is64BitProcess) {
    throw 'ResticBackuper requires 64-bit Windows and a 64-bit Windows PowerShell process.'
}
if ($ProgressPath -and -not $Unattended) {
    throw '-ProgressPath requires -Unattended.'
}

$productName = 'ResticBackuper'
$productDisplayName = 'Rewindle'
$backupTaskName = 'ResticBackuper'
$dashboardTaskName = 'ResticBackuperDashboard'
$cloudVerificationTaskName = 'ResticBackuperGoogleDriveSync'
$primaryTaskEvidenceName = 'scheduled-task.xml'
$cloudTaskEvidenceName = 'google-drive-verification-task.xml'
$programFilesRoot = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
$programDataRoot = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
$systemDirectory = [Environment]::SystemDirectory
$windowsPowerShell = Join-Path $systemDirectory 'WindowsPowerShell\v1.0\powershell.exe'
$installRoot = Join-Path $programFilesRoot $productName
$stateRoot = Join-Path $programDataRoot $productName
$cloudVerificationRoot = Join-Path (
    $programDataRoot
) 'ResticBackuperCloudVerification'
$installRegistry = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ResticBackuper'
$startMenuShortcut = Join-Path $programDataRoot 'Microsoft\Windows\Start Menu\Programs\ResticBackuper.lnk'
$uninstallWarnings = [Collections.Generic.List[object]]::new()
$removedTasks = [Collections.Generic.List[string]]::new()

# A finding is a stable code with one plain sentence; the console text stays the message this uninstaller has always printed.
function Stop-UninstallValidation {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Message,
        [Parameter(Mandatory)][string]$Console
    )
    $finding = [pscustomobject][ordered]@{ code = $Code; message = $Message }
    $finding.PSObject.TypeNames.Insert(0, 'Rewindle.UninstallFinding')
    throw [Management.Automation.ErrorRecord]::new(
        [InvalidOperationException]::new($Console),
        "Rewindle.$Code",
        [Management.Automation.ErrorCategory]::InvalidData,
        $finding
    )
}

function Get-UninstallFinding {
    param([Management.Automation.ErrorRecord]$ErrorRecord)
    if ($null -ne $ErrorRecord -and
        $null -ne $ErrorRecord.TargetObject -and
        $ErrorRecord.TargetObject.PSObject.TypeNames -contains 'Rewindle.UninstallFinding') {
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

function Quote-ProcessArgument {
    param([string]$Value)
    if ($Value.IndexOf([char]0) -ge 0 -or $Value.Contains('"')) {
        throw 'Uninstaller arguments cannot contain a quote or NUL character.'
    }
    $trailingBackslashes = [regex]::Match($Value, '\\+$').Value
    return '"' + $Value + $trailingBackslashes + '"'
}

function Invoke-SelfElevation {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $arguments = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', (Quote-ProcessArgument $PSCommandPath),
        '-ExpectedUserSid', (Quote-ProcessArgument $sid)
    )
    if ($invocationParameters.ContainsKey('ProgressPath')) {
        $arguments += @('-ProgressPath', (Quote-ProcessArgument $ProgressPath))
    }
    if ($Unattended) {
        $arguments += '-Unattended'
    }
    else {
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
# takes with it what was removed and kept, or why nothing was. It waits for Enter first. An unattended run never waits, and
# neither does one in a console the person opened (nothing passes it -PauseBeforeClosing).
function Wait-BeforeClosing {
    if (-not $PauseBeforeClosing -or $Unattended) { return }
    Write-Host ''
    try { [void](Read-Host 'Press Enter to close this window') } catch { }
}

function Get-NormalizedPath {
    param([string]$Path)
    return [IO.Path]::GetFullPath($Path).TrimEnd('\')
}

function Read-Utf8Json {
    param([string]$Path)

    $text = [IO.File]::ReadAllText(
        [IO.Path]::GetFullPath($Path),
        [Text.UTF8Encoding]::new($false, $true)
    )
    return $text | ConvertFrom-Json
}

function Assert-NormalDirectory {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a normal, non-reparse directory: $Path"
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
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Required Windows executable is missing: $Path"
    }
    $facts = Get-AuthenticodeSignerFacts -Path $Path
    $problem = Get-MicrosoftSignerProblem -Status $facts.status -Subject $facts.subject -ChainThumbprints $facts.chain `
        -ChainValid $facts.chain_valid -IsOSBinary $facts.os_binary
    if ($null -ne $problem) {
        throw "Required Windows executable did not pass Microsoft signature validation ($problem): $Path"
    }
}

function Import-TrustedScheduledTasksModule {
    $manifest = Join-Path $systemDirectory 'WindowsPowerShell\v1.0\Modules\ScheduledTasks\ScheduledTasks.psd1'
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
        throw "The protected Windows ScheduledTasks module is missing: $manifest"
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

# Returns the runtime manifest when the program folder is there and provably Rewindle's. With -AllowMissing, a missing folder
# returns $false instead of stopping, so the leftovers of a removed program folder can still be cleaned up
# (see Test-UninstallLeftovers).
function Test-EmptyFolder {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    return @(Get-ChildItem -LiteralPath $Path -Force | Select-Object -First 1).Count -eq 0
}

# Removes everything in a folder of the program folder that can be removed, except the files -Keep, and returns what is left: the
# files and folders that could not be removed, and every reparse point, which is never followed or removed. The installer's
# rollback removes a failed install the same way.
function Remove-RuntimeContent {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string[]]$Keep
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
        elseif ($entry.FullName -notin $Keep) {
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

# Removes the program folder, this uninstaller and runtime-manifest.json last: while anything else is left, both stay, so that
# Installed apps, whose entry runs the script, can run it again. A folder that only some program still has as its working folder
# is left empty, which counts as removed. Returns how many files or folders could not be removed.
function Remove-ProgramFolder {
    param([Parameter(Mandatory)][string]$Path)
    # In this order: the script is refused in a folder that no longer has the list of its files.
    $last = @((Join-Path $Path 'Uninstall-ResticBackuper.ps1'), (Join-Path $Path 'runtime-manifest.json'))
    Set-Location -LiteralPath $systemDirectory
    [Environment]::CurrentDirectory = $systemDirectory
    $left = 0
    # Each attempt after the first waits half a second: a program that was just stopped, or one it started (a web view
    # helper), can keep a file or its working folder open a moment longer.
    for ($attempt = 1; $attempt -le 10; $attempt++) {
        if (-not [IO.Directory]::Exists($Path)) { return 0 }
        if ($attempt -gt 1) { Start-Sleep -Milliseconds 500 }
        $remaining = Remove-RuntimeContent -Directory $Path -Keep $last
        $left = $remaining.Count
        if ($left -eq 0) {
            try {
                foreach ($file in $last) {
                    if ([IO.File]::Exists($file)) {
                        [IO.File]::SetAttributes($file, [IO.FileAttributes]::Normal)
                        [IO.File]::Delete($file)
                    }
                }
            }
            catch {
                $left = 1
                continue
            }
            try { [IO.Directory]::Delete($Path); return 0 } catch { }
        }
    }
    return $left
}

# A change Rewindle started and hasn't finished, or $null. The engine starts no backup while its record is there, and only the
# installation that started it can finish it.
function Get-UnfinishedChange {
    foreach ($change in @(
        @('source-update.journal.json', 'changing your backup folders', 'Open Rewindle and choose Repair interrupted folder change (in an earlier version, add or remove a folder instead)'),
        @('repository-relocation.journal.json', 'moving your backups', 'Open Rewindle and choose Repair interrupted move'),
        @('credential-rotation.journal.json', 'changing your backup keys', 'Open Rewindle, run the Recovery readiness check and choose Resume key rotation'),
        @('plan-migration.journal.json', 'changing your backup settings', 'Open Rewindle and let it finish')
    )) {
        if (Test-Path -LiteralPath (Join-Path $stateRoot $change[0]) -PathType Leaf) {
            return [pscustomobject]@{
                message = "Rewindle hasn't finished $($change[1]), and removing it now would cut that off. $($change[2]), then uninstall."
            }
        }
    }
    return $null
}

# Every restore, move, clean-up and key change holds run.lock while it works, so removing the program then would cut it off.
# Returns the lock, which is held until the uninstaller ends so that none can start meanwhile, or $null when there is none to
# take. A backup that was just stopped lets go within moments.
function Enter-UninstallRunLock {
    $file = Join-Path $stateRoot 'run.lock'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while ($true) {
        $stream = $null
        try {
            $stream = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
            $stream.Lock(0, 1)
            return $stream
        }
        catch {
            if ($null -ne $stream) { $stream.Dispose() }
            if ([DateTime]::UtcNow -ge $deadline) {
                Stop-UninstallValidation -Code 'operation_running' `
                    -Message 'Rewindle is restoring, moving or cleaning up your backups, so nothing was removed. Try again when it finishes.' `
                    -Console "Another Rewindle operation holds $file; nothing was removed."
            }
            Start-Sleep -Milliseconds 500
        }
    }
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

# The folders, the schedule and the open-file setting of this installation, for the next Setup to start from. The state folder is
# kept, and only one that Administrators or SYSTEM own is written to: any account can create that folder, and put a link in it.
function Save-PreviousSetup {
    param(
        [object]$Configuration,
        [object]$BackupTask
    )
    try {
        if ($null -eq $Configuration -or -not (Test-Path -LiteralPath $stateRoot -PathType Container)) { return }
        if ((Get-Item -LiteralPath $stateRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
        if ((Get-FeedOwnerSid -Path $stateRoot) -cnotin @('S-1-5-32-544', 'S-1-5-18')) { return }
        $own = $stateRoot.TrimEnd('\') + '\'
        $sources = @(
            foreach ($source in @($Configuration.sources)) {
                # The restore canary is Rewindle's own folder, not one the person chose.
                if ($source -is [string] -and -not ($source.TrimEnd('\') + '\').StartsWith($own, [StringComparison]::OrdinalIgnoreCase)) {
                    $source
                }
            }
        )
        if ($sources.Count -eq 0) { return }
        $schedule = $null
        $choices = $null
        if ($null -ne $BackupTask) {
            $trigger = @($BackupTask.Triggers)[0]
            if ($null -ne $trigger) {
                $schedule = ConvertTo-LocalTimeOfDay -StartBoundary ([string]$trigger.StartBoundary)
            }
            $choices = Get-TaskScheduleChoices -Task $BackupTask
        }
        $record = [ordered]@{
            schema_version = 1
            removed_utc = [DateTime]::UtcNow.ToString('o')
            sources = $sources
            schedule = $schedule
            schedule_choices = $choices
            use_vss = [bool]$Configuration.use_vss
        }
        $path = Join-Path $stateRoot 'previous-setup.json'
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($record | ConvertTo-Json -Depth 4))
        $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $stream.Write($bytes, 0, $bytes.Length) }
        finally { $stream.Dispose() }
    }
    catch {
        Write-Warning "Could not note this installation's folders and schedule for the next setup: $($_.Exception.Message)"
    }
}

function Assert-OwnedRuntime {
    param([switch]$AllowMissing)
    $expected = Get-NormalizedPath (Join-Path $programFilesRoot $productName)
    $actual = Get-NormalizedPath $installRoot
    if ($actual -ne $expected) {
        throw "Refusing unexpected install path: $actual"
    }
    if (-not (Test-Path -LiteralPath $actual)) {
        if ($AllowMissing) {
            return $false
        }
        Stop-UninstallValidation -Code 'not_installed' `
            -Message "Rewindle's program files were not found on this PC, so there is nothing to remove." `
            -Console "Rewindle is not installed: $actual does not exist."
    }
    Assert-NormalDirectory -Path $actual
    # An empty folder holds nothing of anyone's: a removal leaves one when a program still had it as its working folder.
    if ($AllowMissing -and (Test-EmptyFolder -Path $actual)) {
        return $false
    }

    $notOwned = 'Rewindle could not confirm that the program folder is its own, so nothing was removed.'
    $manifestPath = Join-Path $actual 'runtime-manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        Stop-UninstallValidation -Code 'install_not_owned' -Message $notOwned `
            -Console 'The runtime manifest is missing; refusing recursive removal.'
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    if ($manifest.schema_version -ne 1 -or $manifest.product -ne $productName -or $manifest.file_count -ne @($manifest.files).Count) {
        Stop-UninstallValidation -Code 'install_not_owned' -Message $notOwned `
            -Console 'The runtime manifest is not a valid ResticBackuper manifest.'
    }

    $allowed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    [void]$allowed.Add('runtime-manifest.json')
    [void]$allowed.Add($primaryTaskEvidenceName)
    [void]$allowed.Add($cloudTaskEvidenceName)
    foreach ($entry in $manifest.files) {
        $relative = [string]$entry.relative_path
        if (-not $relative -or [IO.Path]::IsPathRooted($relative) -or $relative.Split('\') -contains '..' -or -not $allowed.Add($relative)) {
            Stop-UninstallValidation -Code 'install_not_owned' -Message $notOwned `
                -Console "The runtime manifest contains an unsafe or duplicate path: $relative"
        }
    }

    foreach ($item in Get-ChildItem -LiteralPath $actual -Recurse -Force) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            Stop-UninstallValidation -Code 'install_not_owned' -Message $notOwned `
                -Console "The runtime contains a reparse point; refusing recursive removal: $($item.FullName)"
        }
        if (-not $item.PSIsContainer) {
            $relative = $item.FullName.Substring($actual.Length + 1)
            if (-not $allowed.Contains($relative)) {
                Stop-UninstallValidation -Code 'install_not_owned' -Message $notOwned `
                    -Console "The runtime contains an unowned file; refusing recursive removal: $relative"
            }
        }
    }
    return $manifest
}

# True when the program folder is gone but something that names Rewindle remains: the Installed apps entry, the Start menu
# shortcut, or a scheduled task under its names. Setup would refuse to install over them, and Windows' own uninstall entry
# points at the missing uninstaller, so this script removes them. Each one is still checked for ownership before removal,
# exactly as in a full uninstall; a leftover that is not provably Rewindle's is kept and reported.
function Test-UninstallLeftovers {
    if (Test-Path -LiteralPath $installRegistry) { return $true }
    if (Test-Path -LiteralPath $startMenuShortcut -PathType Leaf) { return $true }
    foreach ($taskName in @($backupTaskName, $dashboardTaskName, $cloudVerificationTaskName)) {
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) { return $true }
    }
    return $false
}

function Assert-OwnedTask {
    param(
        [string]$TaskName,
        [string]$ExpectedExecutable,
        [string]$ExpectedArguments = '',
        # Instead of exact arguments: a case-sensitive pattern the whole argument string must match.
        [string]$ExpectedArgumentsPattern = ''
    )
    $notOwned = "A scheduled task named $TaskName was not created by Rewindle, so it was left alone. If you don't need it, delete it in Task Scheduler (search for it in the Start menu)."
    $tasks = @(Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)
    if ($tasks.Count -eq 0) {
        return $null
    }
    if ($tasks.Count -ne 1) {
        Stop-UninstallValidation -Code 'task_not_owned' -Message $notOwned `
            -Console "More than one scheduled task uses the protected name: $TaskName"
    }
    $task = $tasks[0]
    $expected = Get-NormalizedPath $ExpectedExecutable
    $actions = @($task.Actions)
    if ($actions.Count -ne 1) {
        Stop-UninstallValidation -Code 'task_not_owned' -Message $notOwned `
            -Console "Scheduled task '$TaskName' is not owned by this installation."
    }
    $workingDirectory = Get-NormalizedPath ([Environment]::ExpandEnvironmentVariables([string]$actions[0].WorkingDirectory))
    if (
        $task.TaskPath -ne '\' -or
        (Get-NormalizedPath ([Environment]::ExpandEnvironmentVariables([string]$actions[0].Execute))) -ne $expected -or
        $workingDirectory -ne (Get-NormalizedPath $installRoot) -or
        -not $(if ($ExpectedArgumentsPattern) { ([string]$actions[0].Arguments) -cmatch $ExpectedArgumentsPattern } else { ([string]$actions[0].Arguments) -eq $ExpectedArguments })
    ) {
        Stop-UninstallValidation -Code 'task_not_owned' -Message $notOwned `
            -Console "Scheduled task '$TaskName' is not owned by this installation."
    }
    return $task
}

function Get-CloudTaskExpectation {
    # The action this installation's Google Drive verification task must have. The task starts the check through the task
    # launcher; a task registered by an earlier version starts Windows PowerShell with the verifier itself. Either is this
    # installation's. With the repository ID the arguments must be exactly the ones registered; without it (the
    # configuration that names the repository went with the program folder) a pattern accepts any well-formed ID.
    param(
        [Parameter(Mandatory)] [object]$Task,
        [string]$RepositoryId = ''
    )

    $launcher = Join-Path $installRoot 'ResticBackuperTaskLauncher.exe'
    $actions = @($Task.Actions)
    if ($actions.Count -eq 1 -and
        -not [string]::IsNullOrWhiteSpace([string]$actions[0].Execute) -and
        (Get-NormalizedPath ([Environment]::ExpandEnvironmentVariables([string]$actions[0].Execute))) -eq
            (Get-NormalizedPath $launcher)) {
        $executable = $launcher
        $beforeId = '--google-drive-check --expected-repository-id '
        $afterId = ''
    }
    else {
        $executable = $windowsPowerShell
        $beforeId = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass ' +
            '-WindowStyle Hidden -File "' +
            (Join-Path $installRoot 'verify_my_drive_cloud_repository.ps1') +
            '" -ConfigPath "' + $configurationPath +
            '" -CloudVerificationRoot "' + $cloudVerificationRoot +
            '" -ExpectedRepositoryId "'
        $afterId = '"'
    }
    if ($RepositoryId) {
        return @{
            Executable = $executable
            Arguments = $beforeId + $RepositoryId + $afterId
            ArgumentsPattern = ''
        }
    }
    # \z, not $: in .NET, $ also matches before a line break at the end.
    return @{
        Executable = $executable
        Arguments = ''
        ArgumentsPattern = '^' + [regex]::Escape($beforeId) + '[0-9a-f]{64}' + [regex]::Escape($afterId) + '\z'
    }
}

function Convert-TaskPrincipalToSid {
    param([string]$UserId)

    try {
        return ([Security.Principal.SecurityIdentifier]$UserId).Value
    }
    catch {
        return ([Security.Principal.NTAccount]$UserId).Translate(
            [Security.Principal.SecurityIdentifier]
        ).Value
    }
}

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

$uninstallPhaseTitles = @{
    preflight = 'Checking what is installed'
    stop = 'Stopping Rewindle'
    tasks = 'Removing the scheduled tasks'
    program_files = 'Removing the Rewindle program files'
    shortcut = 'Removing the Start menu shortcut'
    registration = 'Removing Rewindle from Installed apps'
    verification = 'Checking that Rewindle was removed'
}
# What a failure in each phase is called when no more specific code applies, and what is said about it.
$uninstallPhaseFailures = @{
    preflight = @('preflight_failed', 'Setup could not finish checking what is installed. Nothing was removed.')
    stop = @('stop_failed', 'Setup could not stop Rewindle, so the program files were kept.')
    tasks = @('task_removal_failed', 'Setup could not remove the scheduled tasks.')
    program_files = @('program_files_removal_failed', 'Setup could not remove the Rewindle program files.')
    shortcut = @('shortcut_removal_failed', 'Setup could not remove the Start menu shortcut.')
    registration = @('registration_removal_failed', 'Setup could not remove Rewindle from Installed apps.')
    verification = @('verification_failed', 'Setup could not confirm that Rewindle was removed.')
}

function Start-UninstallPhase {
    param([Parameter(Mandatory)][string]$Phase)
    Write-FeedPhase -Phase $Phase -State 'started' -Title $uninstallPhaseTitles[$Phase]
}

function Complete-UninstallPhase {
    param(
        [Parameter(Mandatory)][string]$Phase,
        [string]$Detail
    )
    Write-FeedPhase -Phase $Phase -State 'completed' -Title $uninstallPhaseTitles[$Phase] -Detail $Detail
}

function Skip-UninstallPhase {
    param(
        [Parameter(Mandatory)][string]$Phase,
        [string]$Detail
    )
    Write-FeedPhase -Phase $Phase -State 'skipped' -Title $uninstallPhaseTitles[$Phase] -Detail $Detail
}

function Add-UninstallWarning {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Message
    )
    $script:uninstallWarnings.Add([ordered]@{ code = $Code; message = $Message })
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

# Stops the given tasks that are running and waits for them to end, for up to 20 seconds.
function Stop-UninstallTasks {
    param(
        [object[]]$Task,
        [string[]]$Name
    )
    foreach ($item in $Task) {
        if ($item -and $item.State -eq 'Running') {
            Stop-ScheduledTask -InputObject $item -ErrorAction Stop
        }
    }
    $stopDeadline = [DateTime]::UtcNow.AddSeconds(20)
    foreach ($taskName in $Name) {
        while ([DateTime]::UtcNow -lt $stopDeadline) {
            $currentTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            if (-not $currentTask -or $currentTask.State -ne 'Running') {
                break
            }
            Start-Sleep -Milliseconds 250
        }
        $currentTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($currentTask -and $currentTask.State -eq 'Running') {
            Stop-UninstallValidation -Code 'process_not_stopped' `
                -Message 'Rewindle is still running a task and would not stop, so its program files were kept. Try again in a few minutes.' `
                -Console "Scheduled task did not stop; runtime is preserved: $taskName"
        }
    }
}

# What an uninstall keeps, so a setup program can tell the user. A path is null when it is not known. Backups without a password
# have no recovery key, so that path is reported only for backups with one (repository_access says which kind these are; it is
# null when the configuration names a kind this program doesn't know).
function Get-KeptData {
    $kept = [ordered]@{
        state_root = $stateRoot
        repository = $null
        repository_access = $null
        recovery_key = $null
        recovery_tools = $null
        cloud_verification_root = $null
    }
    if ($null -ne $script:configuration) {
        $kept['repository'] = [string]$script:configuration.repository
        $kept['repository_access'] = Get-RecordedRepositoryAccess -Record $script:configuration
        if ($kept['repository_access'] -ceq 'password') {
            $kept['recovery_key'] = [string]$script:configuration.recovery_key_file
        }
        $kept['recovery_tools'] = [string]$script:configuration.recovery_tools_directory
    }
    if (Test-Path -LiteralPath $cloudVerificationRoot -PathType Container) {
        $kept['cloud_verification_root'] = $cloudVerificationRoot
    }
    return $kept
}

# The folders and files the person left out of their backups go with the program folder, so they are saved in the state
# folder, which an uninstall keeps, for a reinstall that continues this plan (Get-KeptExclusions in
# Install-ResticBackuper.ps1, which checks each one again). With nothing left out no such file is kept. It never stops an
# uninstall.
function Save-KeptExclusions {
    if ($null -eq $script:configuration) { return }
    $property = $script:configuration.PSObject.Properties['excluded_paths']
    $leftOut = @(if ($null -ne $property -and $null -ne $property.Value) { $property.Value })
    try {
        if (-not (Test-Path -LiteralPath $stateRoot -PathType Container) -or
            ((Get-Item -LiteralPath $stateRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            if ($leftOut.Count -eq 0) { return }
            throw "The state folder is not a normal folder: $stateRoot"
        }
        $path = Join-Path $stateRoot 'left-out.json'
        [IO.File]::Delete($path)
        if ($leftOut.Count -eq 0) { return }
        $saved = [ordered]@{
            schema_version = 1
            plan_id = [string]$script:configuration.plan_id
            excluded_paths = $leftOut
        }
        [IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $saved -Depth 3), [Text.UTF8Encoding]::new($false))
    }
    catch {
        Write-Warning "Could not save the list of folders and files left out of the backups: $($_.Exception.Message)"
        Add-UninstallWarning -Code 'left_out_not_saved' `
            -Message "The list of folders and files you left out of your backups couldn't be saved. If you install Rewindle again, leave them out again on the Protection page."
    }
}

function Write-UninstallFailure {
    param([Parameter(Mandatory)][Management.Automation.ErrorRecord]$ErrorRecord)
    if ($null -eq $script:FeedStream) { return }
    $phase = $script:FeedCurrentPhase
    $finding = Get-UninstallFinding -ErrorRecord $ErrorRecord
    if ($null -ne $finding) {
        $code = [string]$finding.code
        $message = [string]$finding.message
    }
    elseif ($null -ne $phase -and $uninstallPhaseFailures.ContainsKey($phase)) {
        $code = $uninstallPhaseFailures[$phase][0]
        $message = $uninstallPhaseFailures[$phase][1]
    }
    else {
        $code = 'uninstall_failed'
        $message = 'Setup could not finish removing Rewindle.'
    }
    if ($phase) {
        Write-FeedPhase -Phase $phase -State 'failed' -Title $uninstallPhaseTitles[$phase] -Detail $message
    }
    Write-FeedResult -Ok $false -ErrorInfo ([ordered]@{
        code = $code
        message = $message
        detail = $ErrorRecord.Exception.Message
    }) -Fields ([ordered]@{
        operation = 'uninstall'
        install_root = $installRoot
        removed = $null
        kept = Get-KeptData
        warnings = @($script:uninstallWarnings)
    })
}

function Complete-UninstallFeed {
    if (-not $script:FeedResultWritten) {
        Write-FeedResult -Ok $false -ErrorInfo ([ordered]@{
            code = 'uninstall_interrupted'
            message = 'Setup was stopped before it finished removing Rewindle.'
            detail = $null
        }) -Fields ([ordered]@{
            operation = 'uninstall'
            install_root = $installRoot
            removed = $null
            kept = Get-KeptData
            warnings = @($script:uninstallWarnings)
        })
    }
    Close-ProgressFeed
}

$configuration = $null
$progressOpened = $false
$runLock = $null
try {
    if ($ProgressPath -and (Test-Administrator)) {
        Open-ProgressFeed -Path $ProgressPath -ExpectedSid $ExpectedUserSid
        $progressOpened = $true
    }
    Start-UninstallPhase 'preflight'
    Assert-MicrosoftSignedExecutable -Path $windowsPowerShell

    if (-not (Test-Administrator)) {
        Invoke-SelfElevation
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $currentSid = $identity.User.Value
    if ($ExpectedUserSid -and $ExpectedUserSid -ne $currentSid) {
        Stop-UninstallValidation -Code 'expected_user_mismatch' `
            -Message 'Setup was approved with a different Windows account than the one that started it. Run setup again and approve it with your own account.' `
            -Console 'Approve elevation with the same Windows account that started uninstall.'
    }
    Import-TrustedScheduledTasksModule

    $runtimePresent = [bool](Assert-OwnedRuntime -AllowMissing)
    $emptyFolder = -not $runtimePresent -and (Test-EmptyFolder -Path $installRoot)
    if (-not $runtimePresent -and -not $emptyFolder -and -not (Test-UninstallLeftovers)) {
        $null = Assert-OwnedRuntime
    }
    if (-not $runtimePresent) {
        Write-Warning "The program files in $installRoot are already gone; removing what they left behind."
    }
    $configurationPath = Join-Path $installRoot 'backup-config.json'
    if (Test-Path -LiteralPath $configurationPath -PathType Leaf) {
        try {
            $configuration = Read-Utf8Json -Path $configurationPath
        }
        catch {
            Write-Warning "Could not read display-only uninstall metadata; continuing with protected runtime ownership checks: $($_.Exception.Message)"
            Add-UninstallWarning -Code 'uninstall_metadata_unreadable' `
                -Message "Rewindle's settings file could not be read, so setup cannot list which backup data it keeps. Nothing in your backups is removed."
        }
    }
    $backupTask = Assert-OwnedTask `
        -TaskName $backupTaskName `
        -ExpectedExecutable (Join-Path $installRoot 'ResticBackuperTaskLauncher.exe')
    $dashboardExecutable = Join-Path $installRoot 'ResticBackuperDashboard.exe'
    $dashboardArguments = '--minimized --state-dir "{0}"' -f $stateRoot
    $dashboardTask = Assert-OwnedTask `
        -TaskName $dashboardTaskName `
        -ExpectedExecutable $dashboardExecutable `
        -ExpectedArguments $dashboardArguments

    $cloudTask = $null
    $cloudTaskCandidate = Get-ScheduledTask `
        -TaskName $cloudVerificationTaskName `
        -ErrorAction SilentlyContinue
    # Only while the backup plan is still Google Drive can the task be matched against its repository. Moving the backups to
    # another drive leaves the task registered, and a removed program folder took its configuration with it.
    $drivePlan = $runtimePresent -and $null -ne $configuration -and
        $configuration.PSObject.Properties.Name -contains 'repository_storage_mode' -and
        [string]$configuration.repository_storage_mode -ceq 'google_drivefs_stream'
    if ($null -ne $cloudTaskCandidate -and -not $drivePlan) {
        # The task is then matched on everything else it must hold: this product's launcher, or its verifier, configuration
        # and protected evidence folder, a well-formed repository ID, and this account as its principal.
        $cloudExpectation = Get-CloudTaskExpectation -Task $cloudTaskCandidate
        $cloudTask = Assert-OwnedTask `
            -TaskName $cloudVerificationTaskName `
            -ExpectedExecutable $cloudExpectation.Executable `
            -ExpectedArgumentsPattern $cloudExpectation.ArgumentsPattern
        if ($null -eq $cloudTask -or
            (Convert-TaskPrincipalToSid -UserId ([string]$cloudTask.Principal.UserId)) -cne $currentSid) {
            Stop-UninstallValidation -Code 'cloud_task_not_owned' `
                -Message 'The Google Drive verification task belongs to a different Windows account, so nothing was removed.' `
                -Console 'The Google Drive verification task belongs to another account.'
        }
    }
    elseif ($null -ne $cloudTaskCandidate) {
        $cloudNotOwned = 'The Google Drive verification task does not belong to this Rewindle installation, so nothing was removed.'
        $repositoryStatePath = Join-Path $stateRoot 'repository.json'
        if (-not (Test-Path -LiteralPath $repositoryStatePath -PathType Leaf)) {
            Stop-UninstallValidation -Code 'cloud_task_not_owned' -Message $cloudNotOwned `
                -Console 'The Google Drive verification task lacks protected repository identity.'
        }
        $repositoryState = Read-Utf8Json -Path $repositoryStatePath
        $repositoryId = [string]$repositoryState.repository_id
        if ($repositoryState.schema_version -ne 1 -or
            $repositoryId -cnotmatch '^[0-9a-f]{64}$' -or
            (Get-NormalizedPath ([string]$repositoryState.repository)) -ne
                (Get-NormalizedPath ([string]$configuration.repository))) {
            Stop-UninstallValidation -Code 'cloud_task_not_owned' -Message $cloudNotOwned `
                -Console 'The Google Drive verification task repository identity is invalid.'
        }
        $cloudExpectation = Get-CloudTaskExpectation -Task $cloudTaskCandidate -RepositoryId $repositoryId
        $cloudTask = Assert-OwnedTask `
            -TaskName $cloudVerificationTaskName `
            -ExpectedExecutable $cloudExpectation.Executable `
            -ExpectedArguments $cloudExpectation.Arguments
        if ($null -eq $cloudTask -or
            (Convert-TaskPrincipalToSid `
                -UserId ([string]$cloudTask.Principal.UserId)) -cne
            $currentSid) {
            Stop-UninstallValidation -Code 'cloud_task_not_owned' `
                -Message 'The Google Drive verification task belongs to a different Windows account, so nothing was removed.' `
                -Console 'The Google Drive verification task belongs to another account.'
        }
    }

    # With the program files gone there is nothing left to finish it with; the next install sets its record aside.
    $unfinished = if ($runtimePresent) { Get-UnfinishedChange } else { $null }
    if ($null -ne $unfinished) {
        if ($Unattended) {
            Stop-UninstallValidation -Code 'unfinished_change' `
                -Message ("$($unfinished.message) If it can't finish, remove Rewindle from Windows Settings (Apps, " +
                    'Installed apps), which asks whether to remove it anyway.') `
                -Console "$($unfinished.message) Nothing was removed."
        }
        Write-Warning $unfinished.message
        if ((Read-Host 'Remove Rewindle anyway? The next install sets the unfinished change aside. [y/N]') -notmatch '^(?i)y(?:es)?$') {
            throw 'Uninstall cancelled before any changes were made.'
        }
    }

    if (-not $Unattended) {
        Write-Host ''
        Write-Host "$productDisplayName uninstall" -ForegroundColor Cyan
        Write-Host "  App runtime : $installRoot"
        Write-Host "  Preserved   : $stateRoot"
        if ($configuration) {
            Write-Host "  Repository  : $($configuration.repository) (preserved)"
            $keptAccess = Get-RecordedRepositoryAccess -Record $configuration
            if ($keptAccess -ceq 'password') {
                Write-Host "  Recovery key: $($configuration.recovery_key_file) (preserved)"
            }
            elseif ($keptAccess -ceq 'no_password') {
                Write-Host '  Backups have no password, so there is no recovery key.'
            }
        }
        $confirmation = Read-Host 'Remove the app runtime and scheduled tasks? Backup data is kept. [y/N]'
        if ($confirmation -notmatch '^(?i)y(?:es)?$') {
            throw 'Uninstall cancelled before any changes were made.'
        }
    }
    Complete-UninstallPhase 'preflight'
    Save-KeptExclusions

    Start-UninstallPhase 'stop'
    Stop-UninstallTasks -Task @($cloudTask, $backupTask) -Name @($cloudVerificationTaskName, $backupTaskName)
    Stop-OwnedProcesses -ProcessName 'ResticBackuperTaskLauncher' -ExpectedExecutable (Join-Path $installRoot 'ResticBackuperTaskLauncher.exe')
    # The dashboard stays open when a restore or move turns out to be running.
    if ($runtimePresent) {
        $runLock = Enter-UninstallRunLock
    }
    Stop-UninstallTasks -Task @($dashboardTask) -Name @($dashboardTaskName)
    Stop-OwnedProcesses -ProcessName 'ResticBackuperDashboard' -ExpectedExecutable $dashboardExecutable
    if ($runtimePresent) {
        Save-PreviousSetup -Configuration $configuration -BackupTask $backupTask
    }
    Complete-UninstallPhase 'stop'

    Start-UninstallPhase 'tasks'
    foreach ($task in @($cloudTask, $dashboardTask, $backupTask)) {
        if ($task) {
            Unregister-ScheduledTask -InputObject $task -Confirm:$false
            $removedTasks.Add([string]$task.TaskName)
        }
    }
    Complete-UninstallPhase 'tasks'

    if ($runtimePresent -or $emptyFolder) {
        Start-UninstallPhase 'program_files'
        $resolved = Get-NormalizedPath $installRoot
        $expected = Get-NormalizedPath (Join-Path $programFilesRoot $productName)
        if ($resolved -ne $expected) {
            throw "Install path changed during uninstall: $resolved"
        }
        $left = Remove-ProgramFolder -Path $resolved
        if ($left -gt 0) {
            Stop-UninstallValidation -Code 'program_files_removal_failed' `
                -Message 'Some of Rewindle''s program files are in use, so they were kept. Restart Windows, then uninstall Rewindle again.' `
                -Console "$left files or folders in $resolved could not be removed."
        }
        Complete-UninstallPhase 'program_files'
    }
    else {
        Skip-UninstallPhase 'program_files' 'The program files were already gone.'
    }

    $shortcutRemoved = $false
    $shortcutKept = $false
    if (Test-Path -LiteralPath $startMenuShortcut -PathType Leaf) {
        Start-UninstallPhase 'shortcut'
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($startMenuShortcut)
        if ((Get-NormalizedPath $shortcut.TargetPath) -eq (Get-NormalizedPath $dashboardExecutable)) {
            Remove-Item -LiteralPath $startMenuShortcut -Force
            $shortcutRemoved = $true
            Complete-UninstallPhase 'shortcut'
        }
        else {
            Write-Warning "Preserved a Start Menu shortcut with an unexpected target: $startMenuShortcut"
            $shortcutKept = $true
            $shortcutDetail = "A Start menu shortcut with Rewindle's name opens another program, so it was left alone. Delete $startMenuShortcut yourself if you don't need it."
            Add-UninstallWarning -Code 'shortcut_kept_unexpected_target' -Message $shortcutDetail
            Complete-UninstallPhase 'shortcut' $shortcutDetail
        }
    }
    else {
        Skip-UninstallPhase 'shortcut' 'There was no Start menu shortcut.'
    }

    $registrationRemoved = $false
    $registrationKept = $false
    if (Test-Path -LiteralPath $installRegistry) {
        Start-UninstallPhase 'registration'
        $registration = Get-ItemProperty -LiteralPath $installRegistry
        if (($registration.DisplayName -eq $productName -or $registration.DisplayName -eq $productDisplayName) -and
            (Get-NormalizedPath ([string]$registration.InstallLocation)) -eq (Get-NormalizedPath $installRoot)) {
            Remove-Item -LiteralPath $installRegistry -Recurse -Force
            $registrationRemoved = $true
            Complete-UninstallPhase 'registration'
        }
        else {
            Write-Warning 'Preserved an uninstall registry entry with unexpected ownership metadata.'
            $registrationKept = $true
            $registrationDetail = 'An entry in Installed apps does not belong to this Rewindle installation, so it was left alone.'
            Add-UninstallWarning -Code 'registration_kept_unexpected_owner' -Message $registrationDetail
            Complete-UninstallPhase 'registration' $registrationDetail
        }
    }
    else {
        Skip-UninstallPhase 'registration' 'Rewindle was not listed in Installed apps.'
    }

    Start-UninstallPhase 'verification'
    if ((Test-Path -LiteralPath $installRoot) -and -not (Test-EmptyFolder -Path $installRoot)) {
        Stop-UninstallValidation -Code 'verification_failed' `
            -Message 'Setup finished, but could not confirm that the Rewindle program files are gone.' `
            -Console "Uninstall verification failed: $installRoot still exists."
    }
    foreach ($taskName in @($backupTaskName, $dashboardTaskName, $cloudVerificationTaskName)) {
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
            Stop-UninstallValidation -Code 'verification_failed' `
                -Message "Setup finished, but could not confirm that the scheduled task $taskName is gone." `
                -Console "Uninstall verification failed: scheduled task $taskName still exists."
        }
    }
    if (-not $registrationKept -and (Test-Path -LiteralPath $installRegistry)) {
        Stop-UninstallValidation -Code 'verification_failed' `
            -Message 'Setup finished, but could not confirm that Rewindle is gone from Installed apps.' `
            -Console 'Uninstall verification failed: the uninstall registry entry still exists.'
    }
    Complete-UninstallPhase 'verification'

    Write-Host ''
    Write-Host "$productDisplayName app components were removed." -ForegroundColor Green
    Write-Host "Preserved backup state: $stateRoot"
    if (Test-Path -LiteralPath $cloudVerificationRoot -PathType Container) {
        Write-Host "Preserved cloud verification assets/evidence: $cloudVerificationRoot"
    }
    if ($configuration) {
        Write-Host "Preserved repository: $($configuration.repository)"
        $keptAccess = Get-RecordedRepositoryAccess -Record $configuration
        if ($keptAccess -ceq 'password') {
            Write-Host "Preserved recovery key: $($configuration.recovery_key_file)"
        }
        elseif ($keptAccess -ceq 'no_password') {
            Write-Host 'Backups have no password, so there is no recovery key.'
        }
        Write-Host "Preserved recovery tools: $($configuration.recovery_tools_directory)"
    }
    Write-FeedResult -Ok $true -ErrorInfo $null -Fields ([ordered]@{
        operation = 'uninstall'
        install_root = $installRoot
        removed = [ordered]@{
            install_root = $runtimePresent -or $emptyFolder
            scheduled_tasks = @($removedTasks)
            start_menu_shortcut = $shortcutRemoved
            installed_apps_entry = $registrationRemoved
        }
        kept = Get-KeptData
        warnings = @($uninstallWarnings)
    })
    exit 0
}
catch {
    Write-UninstallFailure -ErrorRecord $_
    if ($PauseBeforeClosing) {
        # Written here rather than thrown: the finally block, which waits, runs before a thrown error is shown.
        Write-Host $_.Exception.Message -ForegroundColor Red
        # The window opened from Installed apps has no progress feed, so what to do next, and whether backups still run, are
        # said here.
        $finding = Get-UninstallFinding -ErrorRecord $_
        if ($null -ne $finding) { Write-Host $finding.message -ForegroundColor Yellow }
        if ($removedTasks -contains $backupTaskName) {
            Write-Host 'Scheduled backups are off until Rewindle is installed again.' -ForegroundColor Yellow
        }
        exit 1
    }
    throw
}
finally {
    if ($null -ne $runLock) { $runLock.Dispose() }
    Complete-UninstallFeed
    Wait-BeforeClosing
}
