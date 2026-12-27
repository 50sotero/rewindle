[CmdletBinding(DefaultParameterSetName = 'Relocate')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Relocate')]
    [switch]$Relocate,
    [Parameter(Mandatory = $true, ParameterSetName = 'Relocate')]
    [string]$NewRepository,
    [Parameter(Mandatory = $true, ParameterSetName = 'Recover')]
    [switch]$Recover,
    [Parameter(Mandatory = $true)]
    [string]$ExpectedUserSid,
    [Parameter(Mandatory = $true, ParameterSetName = 'Relocate')]
    [string]$ExpectedCurrentRepository,
    [Parameter(Mandatory = $true, ParameterSetName = 'Relocate')]
    [string]$ExpectedConfigSha256,
    [Parameter(Mandatory = $true, ParameterSetName = 'Recover')]
    [string]$ExpectedJournalSha256,
    [Parameter(Mandatory = $true)]
    [string]$ResultPath,
    [Parameter(Mandatory = $true)]
    [string]$RequestNonce,
    [Parameter(Mandatory = $true)]
    [string]$RequestDigest,
    [string]$TestRoot,
    [ValidateRange(0, 5)]
    [int]$TestFailAfterPublish = 0,
    [ValidateRange(0, 5)]
    [int]$TestCrashAfterPublish = 0,
    [ValidateRange(0, 1000000)]
    [int]$TestCrashDuringCopyAfterFiles = 0,
    [ValidateRange(0, 2)]
    [int]$TestCrashAfterStageCreation = 0,
    [ValidateRange(0, 2)]
    [int]$TestCrashAfterEmptyDestinationRemoval = 0,
    [ValidateRange(0, 1000000)]
    [int]$TestPauseDuringCopyAfterFiles = 0,
    [switch]$TestFailFolderHoldProbe,
    [long]$TestAvailableBytes = -1
)

# First, before any command: modules load only from Windows' own folder, never from the person's Documents folder.
$trustedModuleRoot = [IO.Path]::Combine([Environment]::SystemDirectory, 'WindowsPowerShell', 'v1.0', 'Modules')
$env:PSModulePath = $trustedModuleRoot
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$productName = 'ResticBackuper'
$requestDomain = 'ResticBackuper.RepositoryRequest.v1'
$recoveryRequestDomain = 'ResticBackuper.RepositoryRecoveryRequest.v1'
$programFilesRoot = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
$programDataRoot = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
$localAppDataRoot = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
$isTestMode = -not [string]::IsNullOrWhiteSpace($TestRoot)
if ($isTestMode) {
    $testContainer = [IO.Path]::GetFullPath($TestRoot).TrimEnd('\')
    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ($testContainer -eq $temporaryRoot -or
        -not $testContainer.StartsWith($temporaryRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The disposable test root must be a child of the current user temporary directory.'
    }
    $installRoot = [IO.Path]::GetFullPath((Join-Path $testContainer "ProgramFiles\$productName")).TrimEnd('\')
    $stateRoot = [IO.Path]::GetFullPath((Join-Path $testContainer "ProgramData\$productName")).TrimEnd('\')
}
else {
    $installRoot = [IO.Path]::GetFullPath((Join-Path $programFilesRoot $productName)).TrimEnd('\')
    $stateRoot = [IO.Path]::GetFullPath((Join-Path $programDataRoot $productName)).TrimEnd('\')
}

$localNtfsMode = 'local_ntfs'
$driveFsMode = 'google_drivefs_stream'
$expectedDriveFsRoot = if ($isTestMode) {
    [IO.Path]::GetFullPath((Join-Path $testContainer 'DriveFs\My Drive')).TrimEnd('\')
} else { 'G:\My Drive' }
$expectedDriveFsCache = if ($isTestMode) {
    [IO.Path]::GetFullPath((Join-Path $testContainer 'LocalAppData\Google\DriveFS')).TrimEnd('\')
} else {
    [IO.Path]::GetFullPath((Join-Path $localAppDataRoot 'Google\DriveFS')).TrimEnd('\')
}
$driveFsRecoveryRoot = if ($isTestMode) {
    [IO.Path]::GetFullPath((Join-Path $testContainer 'ProgramData\ResticBackuperRecoveryTools')).TrimEnd('\')
} else {
    [IO.Path]::GetFullPath((Join-Path $programDataRoot 'ResticBackuperRecoveryTools')).TrimEnd('\')
}
$driveFsObjectLimitBytes = [long]4GB
$minimumDriveFsCacheBytes = [long]10GB

$configPath = Join-Path $installRoot 'backup-config.json'
$runtimeManifestPath = Join-Path $installRoot 'runtime-manifest.json'
$lockPath = Join-Path $stateRoot 'run.lock'
$journalPath = Join-Path $stateRoot 'repository-relocation.journal.json'
$repositoryRecordPath = Join-Path $stateRoot 'repository.json'
$resultRoot = Join-Path $stateRoot 'RepositoryManagerResults'
$Action = $PSCmdlet.ParameterSetName
$currentSid = $null
$canonicalCurrent = $null
$canonicalNew = $null
$canonicalConfigHash = $null
$canonicalNonce = $null
$canonicalDigest = $null
$canonicalJournalHash = $null
$resultChannelReady = $false
$progressPath = $null
$lockStream = $null
$repositoryStage = $null
$recoveryStage = $null
$repositoryStagePin = $null
$recoveryStagePin = $null
$repositoryPin = $null
$recoveryPin = $null
$repairPins = [Collections.Generic.List[object]]::new()
$repositoryPromotedIdentity = $null
$recoveryPromotedIdentity = $null
$newRecovery = $null
$journalReady = $false
$repositoryPromoted = $false
$recoveryPromoted = $false
$destinationInitiallyExisted = $false
$recoveryInitiallyExisted = $false
$destinationOriginalSddl = $null
$recoveryOriginalSddl = $null
$destinationOriginalAttributes = 0
$recoveryOriginalAttributes = 0
$originalConfigBytes = $null
$originalManifestBytes = $null
$originalRepositoryRecordBytes = $null
$newRepositoryRecordBytes = $null
$recoveryKeys = @()
$filesTotal = 0L
$bytesTotal = 0L
$filesCopied = 0L
$bytesCopied = 0L
$copyStartedUtc = $null
$lastProgressUtc = [DateTime]::MinValue
$recoveredOldRepository = $null
$recoveredOldRecovery = $null
$recoveredNewRepository = $null
$recoveredNewRecovery = $null
$planId = $null
$previousConfigGeneration = $null
$newConfigGeneration = $null
$sourceStorageMode = $null
$destinationStorageMode = $null
$destinationDriveFsRoot = $null
$destinationDriveFsCache = $null
$repositoryManifestSha256 = $null
$destinationSerial = $null
$retiredRecovery = $null
$retiredRecoveryRecord = $null
$recoveryRetired = $false
$originalBundleConfigBytes = $null
$originalBundleManifestBytes = $null
$reconnected = $false
$leftoverFolder = $null

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-PathEqual {
    param([string]$Left, [string]$Right)
    return [string]::Equals($Left, $Right, [StringComparison]::OrdinalIgnoreCase)
}

function Test-IsWithin {
    param([string]$Candidate, [string]$Parent)
    if (Test-PathEqual -Left $Candidate -Right $Parent) { return $true }
    return $Candidate.StartsWith($Parent.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoOverlap {
    param([string]$Candidate, [string]$Other, [string]$Message)
    if ((Test-IsWithin -Candidate $Candidate -Parent $Other) -or
        (Test-IsWithin -Candidate $Other -Parent $Candidate)) {
        throw "$Message`: $Candidate and $Other"
    }
}

function Get-CanonicalLocalPath {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value) -or -not [IO.Path]::IsPathRooted($Value) -or
        $Value.StartsWith('\\')) {
        throw "Only an absolute local drive-letter path is supported: $Value"
    }
    $full = [IO.Path]::GetFullPath($Value)
    $root = [IO.Path]::GetPathRoot($full)
    if ($root -notmatch '^[A-Za-z]:\\$' -or $full.Substring(2).Contains(':')) {
        throw "Only a normal local drive-letter path is supported: $Value"
    }
    if (-not (Test-PathEqual -Left $full -Right $root)) { $full = $full.TrimEnd('\') }
    return $full
}

function Assert-NormalDirectoryChain {
    param([string]$Directory)
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        throw "Directory does not exist or is offline: $Directory"
    }
    $current = Get-Item -LiteralPath $Directory -Force
    while ($null -ne $current) {
        if (-not $current.PSIsContainer -or ($current.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Directory path contains a reparse point or non-directory component: $($current.FullName)"
        }
        $parent = $current.Parent
        if ($null -eq $parent) { break }
        $current = Get-Item -LiteralPath $parent.FullName -Force
    }
}

function Assert-NormalFile {
    param([string]$File)
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "Required regular file is missing: $File" }
    $item = Get-Item -LiteralPath $File -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Path is not a normal file: $File"
    }
    return $item
}

function Get-Sha256Hex {
    param([byte[]]$Bytes)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($algorithm.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
}

function Get-FileSha256Hex {
    param([string]$File)
    $stream = [IO.File]::Open($File, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose(); $stream.Dispose() }
}

function ConvertTo-Utf8JsonBytes {
    param([object]$Value)
    return [Text.UTF8Encoding]::new($false).GetBytes(($Value | ConvertTo-Json -Depth 30) + "`n")
}

function Read-JsonObject {
    param([string]$File)
    [void](Assert-NormalFile -File $File)
    $bytes = [IO.File]::ReadAllBytes($File)
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    $json = $text | ConvertFrom-Json
    if ($null -eq $json -or $json -isnot [Management.Automation.PSCustomObject]) {
        throw "Expected one JSON object: $File"
    }
    return [pscustomobject]@{ Json = $json; RawBytes = $bytes }
}

function Set-JsonProperty {
    param([object]$Object, [string]$Name, [object]$Value)
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
    else { $property.Value = $Value }
}

function New-ResultDirectorySecurity {
    param([string]$UserSid)
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $security.SetOwner($administrators)
    $inheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    $allow = [Security.AccessControl.AccessControlType]::Allow
    foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText),
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance, [Security.AccessControl.PropagationFlags]::None, $allow))
    }
    $readRights = [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [Security.AccessControl.FileSystemRights]::Synchronize
    foreach ($sidText in @($UserSid, 'S-1-3-4')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText), $readRights,
            $inheritance, [Security.AccessControl.PropagationFlags]::None, $allow))
    }
    return $security
}

function New-ResultFileSecurity {
    param([string]$UserSid)
    $security = [Security.AccessControl.FileSecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $security.SetOwner($administrators)
    $allow = [Security.AccessControl.AccessControlType]::Allow
    foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText),
            [Security.AccessControl.FileSystemRights]::FullControl, $allow))
    }
    $readRights = [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [Security.AccessControl.FileSystemRights]::Synchronize
    foreach ($sidText in @($UserSid, 'S-1-3-4')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText), $readRights, $allow))
    }
    return $security
}

function Assert-ResultAcl {
    param([string]$Path, [string]$UserSid)
    if ($isTestMode) { return }
    $acl = Get-Acl -LiteralPath $Path
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -ne 'S-1-5-32-544' -or -not $acl.AreAccessRulesProtected) {
        throw "Protected result path has an unsafe owner or inherited ACL: $Path"
    }
    $allowed = @('S-1-5-18', 'S-1-5-32-544', 'S-1-3-4', $UserSid)
    $dangerous = [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        $sid = $rule.IdentityReference.Value
        if ($rule.IsInherited -or $rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
            $sid -notin $allowed) { throw "Protected result path has an unexpected ACL identity: $sid" }
        if ($sid -in @('S-1-5-18', 'S-1-5-32-544')) {
            if (($rule.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -ne
                [Security.AccessControl.FileSystemRights]::FullControl) {
                throw "Protected result path lacks full control for $sid"
            }
        }
        elseif (($rule.FileSystemRights -band $dangerous) -ne 0 -or
            ($rule.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadAndExecute) -ne
                [Security.AccessControl.FileSystemRights]::ReadAndExecute) {
            throw "Protected result path grants unsafe or insufficient rights to $sid"
        }
        [void]$seen.Add($sid)
    }
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544', $UserSid)) {
        if (-not $seen.Contains($sid)) { throw "Protected result ACL is missing $sid" }
    }
}

function New-ProtectedFileSecurity {
    $security = [Security.AccessControl.FileSecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $security.SetOwner($administrators)
    $allow = [Security.AccessControl.AccessControlType]::Allow
    foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText),
            [Security.AccessControl.FileSystemRights]::FullControl, $allow))
    }
    $readRights = [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [Security.AccessControl.FileSystemRights]::Synchronize
    foreach ($sidText in @($currentSid, 'S-1-3-4')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText), $readRights, $allow))
    }
    return $security
}

function Write-AtomicJson {
    param([string]$Path, [object]$Value, [ValidateSet('Result','Protected','Ordinary')][string]$Kind)
    $bytes = ConvertTo-Utf8JsonBytes -Value $Value
    $parent = Split-Path -Parent $Path
    # Keep this short for Windows PowerShell 5.1 callers that do not have long-path support.
    $temporary = Join-Path $parent ('.rr-{0}.tmp' -f [Guid]::NewGuid().ToString('N').Substring(0, 12))
    $stream = $null
    try {
        if (-not $isTestMode -and $Kind -in @('Result', 'Protected')) {
            $security = if ($Kind -eq 'Result') { New-ResultFileSecurity -UserSid $currentSid } else { New-ProtectedFileSecurity }
            $stream = [IO.FileStream]::new($temporary, [IO.FileMode]::CreateNew,
                [Security.AccessControl.FileSystemRights]::Write, [IO.FileShare]::None,
                4096, [IO.FileOptions]::WriteThrough, $security)
        }
        else {
            $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        }
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
        $stream.Dispose(); $stream = $null
        if ([IO.File]::Exists($Path)) {
            $replace = [IO.File].GetMethod('Replace', [type[]]@([string], [string], [string]))
            if ($null -eq $replace) { throw 'The required atomic file replacement API is unavailable.' }
            [void]$replace.Invoke($null, [object[]]@([string]$temporary, [string]$Path, $null))
        }
        else { [IO.File]::Move($temporary, $Path) }
        $temporary = $null
        if ($Kind -eq 'Result') { Assert-ResultAcl -Path $Path -UserSid $currentSid }
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $temporary -and [IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-RequestDigest {
    param([string]$Sid, [string]$CurrentRepository, [string]$Destination, [string]$ConfigSha256, [string]$Nonce)
    # Protocol v1 is UTF-8 without BOM, LF-separated, and has no trailing LF.
    $payload = "$requestDomain`n$Sid`nrelocate`n$CurrentRepository`n$Destination`n$($ConfigSha256.ToLowerInvariant())`n$($Nonce.ToLowerInvariant())"
    return Get-Sha256Hex -Bytes ([Text.UTF8Encoding]::new($false).GetBytes($payload))
}

function Get-RecoveryRequestDigest {
    param([string]$Sid, [string]$JournalSha256, [string]$Nonce)
    $payload = "$recoveryRequestDomain`n$Sid`nrecover`n$($JournalSha256.ToLowerInvariant())`n$($Nonce.ToLowerInvariant())"
    return Get-Sha256Hex -Bytes ([Text.UTF8Encoding]::new($false).GetBytes($payload))
}

function Initialize-ResultChannel {
    if ($canonicalNonce -notmatch '^[0-9a-f]{64}$') { throw 'The repository-manager request nonce is invalid.' }
    if ($canonicalDigest -notmatch '^[0-9a-f]{64}$') { throw 'The repository-manager request digest is invalid.' }
    $expectedDigest = if ($Action -eq 'Recover') {
        Get-RecoveryRequestDigest -Sid $currentSid -JournalSha256 $canonicalJournalHash -Nonce $canonicalNonce
    }
    else {
        Get-RequestDigest -Sid $currentSid -CurrentRepository $canonicalCurrent `
            -Destination $canonicalNew -ConfigSha256 $canonicalConfigHash -Nonce $canonicalNonce
    }
    if (-not [string]::Equals($canonicalDigest, $expectedDigest, [StringComparison]::Ordinal)) {
        throw 'The repository-manager request digest does not match the request.'
    }
    Assert-NormalDirectoryChain -Directory $stateRoot
    if (-not (Test-Path -LiteralPath $resultRoot)) {
        if ($isTestMode) { [void][IO.Directory]::CreateDirectory($resultRoot) }
        else { [void][IO.Directory]::CreateDirectory($resultRoot, (New-ResultDirectorySecurity -UserSid $currentSid)) }
    }
    Assert-NormalDirectoryChain -Directory $resultRoot
    Assert-ResultAcl -Path $resultRoot -UserSid $currentSid
    foreach ($entry in Get-ChildItem -LiteralPath $resultRoot -Force) {
        # A half-written file of a run that was stopped (power lost, or a sign-out during a move): Write-AtomicJson's temporary
        # name or the one Windows' own file replacement uses. Nothing reads it, so it never stops a later move or Repair.
        $leftover = $entry.Name -match '^(\.rr-[0-9a-f]{12}\.tmp|[0-9a-f]{64}\.json(\.progress\.json)?~RF[0-9a-f]+\.tmp)$'
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (-not $leftover -and $entry.Name -notmatch '^[0-9a-f]{64}\.json(\.progress\.json)?$')) {
            throw "The protected repository-result directory contains an unexpected entry: $($entry.Name)"
        }
        if ($leftover) {
            # Nothing ever reads it. A young one may belong to a manager that is still writing it.
            if ($entry.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddHours(-1)) { try { [IO.File]::Delete($entry.FullName) } catch { } }
            continue
        }
        Assert-ResultAcl -Path $entry.FullName -UserSid $currentSid
        if ($entry.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-7)) { [IO.File]::Delete($entry.FullName) }
    }
    $expectedResult = Join-Path $resultRoot "$canonicalNonce.json"
    $actualResult = [IO.Path]::GetFullPath($ResultPath)
    if (-not (Test-PathEqual -Left $actualResult -Right $expectedResult)) {
        throw 'The repository-manager result path does not match its request nonce.'
    }
    $script:progressPath = $actualResult + '.progress.json'
    foreach ($target in @($actualResult, $progressPath)) {
        if ([IO.File]::Exists($target) -or [IO.Directory]::Exists($target)) {
            throw "The repository-manager result target already exists: $target"
        }
    }
    $script:resultChannelReady = $true
}

function Write-Progress {
    param(
        [ValidateSet('preflight','copying','verifying','activating','complete','failed')][string]$Stage,
        [string]$Message,
        [double]$Percent,
        [bool]$Cancellable
    )
    if (-not $resultChannelReady) { return }
    $copying = $Stage -eq 'copying'
    $elapsed = if (-not $copying -or $null -eq $copyStartedUtc) { 0.0 } else { ([DateTime]::UtcNow - $copyStartedUtc).TotalSeconds }
    $throughput = if ($elapsed -gt 0.0) { [double]$bytesCopied / $elapsed } else { 0.0 }
    $remaining = if ($throughput -gt 0.0 -and $bytesTotal -gt $bytesCopied) { [double]($bytesTotal - $bytesCopied) / $throughput } else { $null }
    $document = [ordered]@{
        schema_version = 1
        request_nonce = $canonicalNonce
        request_digest = $canonicalDigest
        request_user_sid = $currentSid
        action = $Action.ToLowerInvariant()
        current_repository = $canonicalCurrent
        new_repository = $canonicalNew
        expected_config_sha256 = $canonicalConfigHash
        expected_journal_sha256 = $canonicalJournalHash
        plan_id = $planId
        previous_config_generation = $previousConfigGeneration
        config_generation = $newConfigGeneration
        stage = $Stage
        message = $Message
        percent = [Math]::Round([Math]::Max(0.0, [Math]::Min(100.0, $Percent)), 2)
        files_copied = $filesCopied
        files_total = $filesTotal
        bytes_copied = $bytesCopied
        bytes_total = $bytesTotal
        throughput_bytes_per_second = if ($copying) { [Math]::Round($throughput, 2) } else { $null }
        estimated_seconds_remaining = if ($null -eq $remaining) { $null } else { [Math]::Round($remaining, 1) }
        updated_utc = [DateTime]::UtcNow.ToString('o')
        cancellable = $Cancellable
    }
    # Progress is only for the window that watches. A reader or a scanner that holds the file for a moment must never stop
    # a move or a rollback, so a write that fails is dropped and the next one replaces it.
    try { Write-AtomicJson -Path $progressPath -Value $document -Kind Result }
    catch { }
    $script:lastProgressUtc = [DateTime]::UtcNow
}

function Write-VerificationProgress {
    # Called as each file of a full read is hashed: at most every 0.75 s, the bar moves from -From to -To.
    param([string]$Stage, [string]$Message, [double]$From, [double]$To, [long]$Done, [long]$Total)
    if (([DateTime]::UtcNow - $lastProgressUtc).TotalSeconds -lt 0.75) { return }
    $fraction = if ($Total -gt 0) { [Math]::Min(1.0, [double]$Done / $Total) } else { 1.0 }
    Write-Progress -Stage $Stage -Message ('{0} ({1}%).' -f $Message, [int][Math]::Floor(100.0 * $fraction)) `
        -Percent ($From + ($To - $From) * $fraction) -Cancellable $false
}

function Write-FinalResult {
    param([bool]$Ok, [bool]$Changed, [string]$ErrorMessage)
    if (-not $resultChannelReady) { return }
    $document = [ordered]@{
        schema_version = 1
        request_nonce = $canonicalNonce
        request_digest = $canonicalDigest
        request_user_sid = $currentSid
        action = 'relocate'
        current_repository = $canonicalCurrent
        new_repository = $canonicalNew
        expected_config_sha256 = $canonicalConfigHash
        plan_id = $planId
        previous_config_generation = $previousConfigGeneration
        config_generation = $newConfigGeneration
        ok = $Ok
        changed = $Changed
        repository = if ($Ok) { $canonicalNew } else { $canonicalCurrent }
        old_repository = $canonicalCurrent
        old_repository_retained = $true
        recovery_tools_directory = if ($Ok) { $newRecovery } else { $null }
        repository_storage_mode = if ($Ok) { $destinationStorageMode } else { $sourceStorageMode }
        repository_manifest_sha256 = $repositoryManifestSha256
        files_copied = $filesCopied
        bytes_copied = $bytesCopied
        reconnected = $reconnected
        error = if ([string]::IsNullOrWhiteSpace($ErrorMessage)) { $null } else { $ErrorMessage.Substring(0, [Math]::Min(2000, $ErrorMessage.Length)) }
        finished_utc = [DateTime]::UtcNow.ToString('o')
    }
    Write-AtomicJson -Path ([IO.Path]::GetFullPath($ResultPath)) -Value $document -Kind Result
    if ($isTestMode) { $document | ConvertTo-Json -Compress -Depth 8 }
}

function Write-RecoveryResult {
    param([bool]$Ok, [string]$ErrorMessage)
    if (-not $resultChannelReady) { return }
    $document = [ordered]@{
        schema_version = 1
        request_nonce = $canonicalNonce
        request_digest = $canonicalDigest
        request_user_sid = $currentSid
        action = 'recover'
        expected_journal_sha256 = $canonicalJournalHash
        plan_id = $planId
        previous_config_generation = $previousConfigGeneration
        config_generation = $previousConfigGeneration
        abandoned_config_generation = $newConfigGeneration
        ok = $Ok
        changed = $Ok
        current_repository = $recoveredOldRepository
        old_repository = $recoveredOldRepository
        new_repository = $recoveredNewRepository
        repository = $recoveredOldRepository
        old_repository_retained = if ($Ok) { $true } else { $null }
        recovery_tools_directory = if ($Ok) { $recoveredOldRecovery } else { $null }
        abandoned_recovery_tools_directory = $recoveredNewRecovery
        leftover_path = $leftoverFolder
        error = if ([string]::IsNullOrWhiteSpace($ErrorMessage)) { $null } else { $ErrorMessage.Substring(0, [Math]::Min(2000, $ErrorMessage.Length)) }
        finished_utc = [DateTime]::UtcNow.ToString('o')
    }
    Write-AtomicJson -Path ([IO.Path]::GetFullPath($ResultPath)) -Value $document -Kind Result
    if ($isTestMode) { $document | ConvertTo-Json -Compress -Depth 8 }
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

function Open-RunLockFile {
    param([string]$File)
    $security = New-RunLockSecurity
    if (-not (Test-RunLockSecurity -Acl $security)) { throw 'The run lock permission policy is invalid.' }
    if ($isTestMode) {
        return [IO.File]::Open($File, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
    }
    # A new run.lock is created with its final permissions, so the user can never open it, not even for a moment.
    try {
        $stream = [IO.FileStream]::new($File, [IO.FileMode]::OpenOrCreate,
            ([Security.AccessControl.FileSystemRights]::Read -bor [Security.AccessControl.FileSystemRights]::Write),
            [IO.FileShare]::ReadWrite, 4096, [IO.FileOptions]::None, $security)
    }
    catch {
        # A program that holds an older, user-readable run.lock open without sharing blocks this open, but not a
        # repair: changing permissions needs no access to the contents. Repair it anyway, so that program cannot open
        # the file again once it lets go, then report the failed open.
        $openFailure = $_
        if (Test-Path -LiteralPath $File -PathType Leaf) { Protect-RunLock -File $File -Policy (New-RunLockSecurity) }
        throw $openFailure
    }
    try { Protect-RunLock -File $File -Policy $security }
    catch { $stream.Dispose(); throw }
    return $stream
}

function Enter-RunLock {
    param([string]$File)
    Assert-NormalDirectoryChain -Directory (Split-Path -Parent $File)
    if (Test-Path -LiteralPath $File) { [void](Assert-NormalFile -File $File) }
    $stream = Open-RunLockFile -File $File
    try {
        if ($stream.Length -eq 0) { $stream.WriteByte(0); $stream.Flush($true) }
        $stream.Lock(0, 1)
        return $stream
    }
    catch { $stream.Dispose(); throw 'A backup or another protected change already holds the run lock.' }
}

function Exit-RunLock {
    param([IO.FileStream]$Stream)
    if ($null -eq $Stream) { return }
    try { $Stream.Unlock(0, 1) } finally { $Stream.Dispose() }
}

$script:repositoryNative = $null

# The manager's Windows calls. GetVolumeInformationW gives the volume serial and the raw file-system flags (a Google Drive
# mount reports remote storage), which WMI does not; the handle calls hold, identify, locate and rename the folders a move
# copies into (see Open-PinnedDirectory). The P/Invoke stubs are emitted in memory (Reflection.Emit, run only), never
# compiled: csc.exe would work through files in %TEMP%, a folder the requesting account's unelevated programs can change
# while this manager runs elevated and loads what was compiled there. SetLastError is set on each, as DllImport would set it.
function Get-RepositoryNativeMethods {
    if ($null -ne $script:repositoryNative) { return $script:repositoryNative }
    $assemblyName = [Reflection.AssemblyName]::new('ResticBackuper.RepositoryManager.Native.' + [Guid]::NewGuid().ToString('N'))
    $assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($assemblyName, [Reflection.Emit.AssemblyBuilderAccess]::Run)
    $module = $assembly.DefineDynamicModule($assemblyName.Name)
    $type = $module.DefineType('ResticBackuper.RepositoryManager.NativeMethods', [Reflection.TypeAttributes]'Public, Class, Sealed, Abstract')
    $dllImport = [Runtime.InteropServices.DllImportAttribute]
    $fields = [Reflection.FieldInfo[]]@(
        $dllImport.GetField('SetLastError'), $dllImport.GetField('CallingConvention'), $dllImport.GetField('CharSet'),
        $dllImport.GetField('EntryPoint'), $dllImport.GetField('ExactSpelling'))
    $outUInt32 = [uint32].MakeByRefType()
    $handleType = [Microsoft.Win32.SafeHandles.SafeFileHandle]
    foreach ($signature in @(
        @('GetVolumeInformationW', [bool],
            [Type[]]@([string], [Text.StringBuilder], [int], $outUInt32, $outUInt32, $outUInt32, [Text.StringBuilder], [int])),
        @('CreateFileW', $handleType, [Type[]]@([string], [uint32], [uint32], [IntPtr], [uint32], [uint32], [IntPtr])),
        @('GetFileInformationByHandle', [bool], [Type[]]@($handleType, [byte[]])),
        @('GetFinalPathNameByHandleW', [uint32], [Type[]]@($handleType, [byte[]], [uint32], [uint32])),
        @('SetFileInformationByHandle', [bool], [Type[]]@($handleType, [int], [byte[]], [uint32])),
        @('SetThreadExecutionState', [uint32], [Type[]]@([uint32]))
    )) {
        $method = $type.DefineMethod($signature[0], [Reflection.MethodAttributes]'Public, Static, PinvokeImpl, HideBySig',
            $signature[1], $signature[2])
        $method.SetCustomAttribute([Reflection.Emit.CustomAttributeBuilder]::new(
            $dllImport.GetConstructor([Type[]]@([string])), [object[]]@('kernel32.dll'), $fields,
            [object[]]@($true, [Runtime.InteropServices.CallingConvention]::Winapi,
                [Runtime.InteropServices.CharSet]::Unicode, $signature[0], $true)))
    }
    $script:repositoryNative = $type.CreateType()
    return $script:repositoryNative
}

function Get-VolumeDetails {
    param([string]$Root)
    $native = Get-RepositoryNativeMethods
    [uint32]$serial = 0
    [uint32]$maximum = 0
    [uint32]$flags = 0
    if (-not $native::GetVolumeInformationW($Root, $null, 0, [ref]$serial, [ref]$maximum, [ref]$flags, $null, 0)) {
        throw [ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error())
    }
    return [pscustomobject]@{ Serial = $serial; MaximumComponentLength = $maximum; Flags = $flags }
}

function Get-VolumeSerial {
    param([string]$Path)
    $details = Get-VolumeDetails -Root ([IO.Path]::GetPathRoot($Path))
    return ([uint32]$details.Serial).ToString('X8')
}

function Get-VolumeMetadata {
    param([string]$Path)
    $root = [IO.Path]::GetPathRoot($Path)
    $drive = [IO.DriveInfo]::new($root)
    if (-not $drive.IsReady) { throw "Volume is not ready: $root" }
    $details = Get-VolumeDetails -Root $root
    return [pscustomobject]@{
        Root = $root
        Serial = ([uint32]$details.Serial).ToString('X8')
        MaximumComponentLength = [long]$details.MaximumComponentLength
        Flags = [long]$details.Flags
        FileSystem = [string]$drive.DriveFormat
        DriveType = [int]$drive.DriveType
        FreeBytes = [long]$drive.AvailableFreeSpace
    }
}

function Assert-NtfsProtectedPath {
    param([string]$Path, [string]$Label)
    $metadata = Get-VolumeMetadata -Path $Path
    if (-not [string]::Equals($metadata.FileSystem, 'NTFS', [StringComparison]::OrdinalIgnoreCase)) {
        throw "$Label must remain on NTFS: $Path"
    }
}

function Assert-ReadyNtfsDestination {
    param([string]$Destination)
    $root = [IO.Path]::GetPathRoot($Destination)
    if (Test-PathEqual -Left $Destination -Right $root) { throw 'The repository destination must not be a drive root.' }
    $drive = [IO.DriveInfo]::new($root)
    if (-not $drive.IsReady -or $drive.DriveType -notin @([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -or
        -not [string]::Equals($drive.DriveFormat, 'NTFS', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The repository destination must be on a ready local NTFS drive.'
    }
    $parent = Split-Path -Parent $Destination
    Assert-NormalDirectoryChain -Directory $parent
    if (Test-Path -LiteralPath $Destination) {
        Assert-NormalDirectoryChain -Directory $Destination
        if (@(Get-ChildItem -LiteralPath $Destination -Force).Count -ne 0) {
            throw 'The repository destination must be missing or completely empty; existing repositories are never adopted.'
        }
    }
}

function Assert-ReadyRecoveryDestination {
    # Rewindle's recovery tools go beside the new backup folder. That folder is refused by its own name, so the person is
    # not told to empty the folder they chose.
    param([string]$Destination)
    if ((Test-Path -LiteralPath $Destination -PathType Container) -and
        @(Get-ChildItem -LiteralPath $Destination -Force).Count -ne 0) {
        throw "Nothing was moved: the folder $Destination already holds files. Rewindle keeps its recovery tools there, beside the new backup folder, so choose a new location inside a different folder."
    }
    Assert-ReadyNtfsDestination -Destination $Destination
}

function Assert-RetainedRecoveryTools {
    # The recovery tools an earlier Google Drive location left in ProgramData. They are set aside only when they are
    # Rewindle's own: protected, complete, unchanged and naming a Google Drive location.
    param([string]$Directory)
    try {
        Assert-ProtectedTreeAcl -Path $Directory
        $named = (Read-JsonObject -File (Join-Path $Directory 'backup-config.json')).Json.repository
        $namedRepository = Get-CanonicalLocalPath -Value ([string]$named)
        if ((Get-StorageModeForPath -Repository $namedRepository) -ne $driveFsMode) {
            throw 'They do not name a Google Drive location.'
        }
        [void](Get-ValidatedRecoveryBundle -Directory $Directory -ExpectedRepository $namedRepository)
    }
    catch {
        throw "Nothing was moved: the folder $Directory, where Rewindle keeps its recovery tools for Google Drive, holds something it did not write. Details: $($_.Exception.Message)"
    }
}

function Get-StorageModeForPath {
    param([string]$Repository)
    if ((Test-IsWithin -Candidate $Repository -Parent $expectedDriveFsRoot) -and
        -not (Test-PathEqual -Left $Repository -Right $expectedDriveFsRoot)) {
        return $driveFsMode
    }
    return $localNtfsMode
}

function Assert-DriveFsProviderTransaction {
    param([string]$Directory)
    Assert-NormalDirectoryChain -Directory $Directory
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
        if ([IO.File]::Exists($temporary) -or -not [IO.File]::Exists($committed)) {
            throw 'Google DriveFS did not expose the provider probe rename.'
        }
        if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($committed)) -cne
            [Convert]::ToBase64String($payload)) {
            throw 'Google DriveFS provider probe readback did not match.'
        }
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
        foreach ($path in @($temporary, $committed)) {
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
    }
}

function Assert-ReadyDriveFsDestination {
    param([string]$Destination)
    if (-not (Test-IsWithin -Candidate $Destination -Parent $expectedDriveFsRoot) -or
        (Test-PathEqual -Left $Destination -Right $expectedDriveFsRoot)) {
        throw "DriveFS repository destination must be strictly beneath $expectedDriveFsRoot"
    }
    foreach ($directory in @($expectedDriveFsRoot, $expectedDriveFsCache, (Split-Path -Parent $Destination))) {
        Assert-NormalDirectoryChain -Directory $directory
    }
    if (Test-Path -LiteralPath $Destination) {
        throw 'A DriveFS repository destination must be missing so promotion cannot depend on synthetic ACL restoration.'
    }
    if (-not $isTestMode) {
        $metadata = Get-VolumeMetadata -Path $Destination
        if ($metadata.DriveType -ne [int][IO.DriveType]::Fixed -or
            -not [string]::Equals($metadata.FileSystem, 'FAT32', [StringComparison]::OrdinalIgnoreCase) -or
            ($metadata.Flags -band 0x100) -eq 0 -or
            $metadata.MaximumComponentLength -lt 64) {
            throw 'The repository destination is not the supported Google DriveFS streaming FAT32 mount.'
        }
        if (-not (Get-Process -Name GoogleDriveFS -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            throw 'Google DriveFS provider process is not running.'
        }
        Assert-NtfsProtectedPath -Path $expectedDriveFsCache -Label 'Google DriveFS cache'
    }
    $cacheFree = [long]([IO.DriveInfo]::new([IO.Path]::GetPathRoot($expectedDriveFsCache))).AvailableFreeSpace
    if ($cacheFree -lt $minimumDriveFsCacheBytes) {
        throw 'Google DriveFS cache has less than 10 GiB free.'
    }
    Assert-DriveFsProviderTransaction -Directory (Split-Path -Parent $Destination)
    Assert-DriveFsFolderHold -Directory (Split-Path -Parent $Destination)
}

function Assert-DriveFsFolderHold {
    # The move holds its folders open, finds them again by file ID and renames them through a handle (see
    # Open-PinnedDirectory), and rollback and recovery need the same. Google Drive's own file system has not been tried for
    # that, so before the journal is written the same steps run on a throwaway folder there: hold it, check where it is,
    # rename it through the handle and hold it again by its file ID under the new name. If any step fails, the move is
    # refused before it starts instead of stopping half way with a folder it cannot remove.
    param([string]$Directory)
    $token = [Guid]::NewGuid().ToString('N')
    $probe = Join-Path $Directory ".resticbackuper-hold-$token.tmp"
    $renamed = Join-Path $Directory ".resticbackuper-hold-$token.commit"
    $pin = $null
    try {
        [void][IO.Directory]::CreateDirectory($probe)
        $pin = Open-PinnedDirectory -Path $probe
        Assert-PinnedDirectory -Pin $pin
        $identity = Move-PinnedDirectory -Pin $pin -Destination $renamed
        if ($isTestMode -and $TestFailFolderHoldProbe) {
            # As if the file ID did not survive the rename.
            $identity = [pscustomobject]@{ VolumeSerial = $identity.VolumeSerial; FileId = '0000000000000000' }
        }
        $pin = Open-PinnedDirectory -Path $renamed -ExpectedIdentity $identity
        Assert-PinnedDirectory -Pin $pin
    }
    catch {
        throw ('Google Drive could not keep a folder in place while it was renamed, so the backup location was not ' +
            'moved and nothing was changed. Choose a folder on this computer instead, or try again later. Details: ' +
            $_.Exception.Message)
    }
    finally {
        Close-PinnedDirectory -Pin $pin
        foreach ($path in @($probe, $renamed)) {
            # An empty folder, or a link in its place, is removed itself and never followed.
            try { if ([IO.Directory]::Exists($path)) { [IO.Directory]::Delete($path, $false) } } catch { }
        }
    }
}

# Held folders. The stages are created in the folder the user chose, which the user can usually rename things in, and
# the copy then writes into them by path for as long as it takes. A folder is therefore held open from the moment it is
# checked until the manager is done with it: with list access, so the hold counts for sharing, and without delete
# sharing, so neither it nor any folder above it can be renamed or swapped for a junction meanwhile. The hold never
# includes delete access itself, because Restic (a Go program) could then no longer open the folder. Renaming a held
# folder therefore closes the hold, opens it again with delete access and proves by its file ID that it is still the same
# folder. The Windows calls come from Get-RepositoryNativeMethods, emitted in memory and never compiled.
$stagePinAccess = 0x00100081    # SYNCHRONIZE | FILE_READ_ATTRIBUTES | FILE_LIST_DIRECTORY, never DELETE
$stagePinShare = 0x3            # FILE_SHARE_READ | FILE_SHARE_WRITE, never FILE_SHARE_DELETE
$stageMoveAccess = 0x00110080   # SYNCHRONIZE | DELETE | FILE_READ_ATTRIBUTES, only for the rename itself
$stageProbeAccess = 0x00100080  # SYNCHRONIZE | FILE_READ_ATTRIBUTES: no data access, so a hold does not stop it
$stageOpenFlags = 0x02200000    # FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT: a link is opened, not followed

function Open-DirectoryHandle {
    param([string]$Path, [uint32]$Access, [uint32]$Share)
    $native = Get-RepositoryNativeMethods
    $handle = $native::CreateFileW($Path, $Access, $Share, [IntPtr]::Zero, 3, $stageOpenFlags, [IntPtr]::Zero)
    $errorCode = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
    if ($handle.IsInvalid) {
        $handle.Dispose()
        throw "Could not hold the folder in place for the move (Windows error $errorCode): $Path"
    }
    return $handle
}

function Get-DirectoryHandleIdentity {
    param([Microsoft.Win32.SafeHandles.SafeFileHandle]$Handle, [string]$Path)
    $native = Get-RepositoryNativeMethods
    # BY_HANDLE_FILE_INFORMATION: attributes at 0, volume serial at 28, file index (high, low) at 44 and 48.
    $buffer = [byte[]]::new(52)
    if (-not $native::GetFileInformationByHandle($Handle, $buffer)) {
        $errorCode = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "Could not read which folder is held for the move (Windows error $errorCode): $Path"
    }
    $attributes = [BitConverter]::ToUInt32($buffer, 0)
    if (($attributes -band 0x10) -eq 0 -or ($attributes -band 0x400) -ne 0) {
        throw "A folder used for the move is a link or not a folder: $Path"
    }
    return [pscustomobject]@{
        VolumeSerial = [BitConverter]::ToUInt32($buffer, 28).ToString('X8')
        FileId = [BitConverter]::ToUInt32($buffer, 44).ToString('X8') + [BitConverter]::ToUInt32($buffer, 48).ToString('X8')
    }
}

function Get-DirectoryHandlePath {
    param([Microsoft.Win32.SafeHandles.SafeFileHandle]$Handle, [uint32]$Flags)
    $native = Get-RepositoryNativeMethods
    $buffer = [byte[]]::new(65536)
    $length = $native::GetFinalPathNameByHandleW($Handle, $buffer, 32767, $Flags)
    if ($length -eq 0 -or $length -ge 32767) { return $null }
    return [Text.Encoding]::Unicode.GetString($buffer, 0, [int]$length * 2)
}

function Assert-DirectoryHandleAt {
    # Where the open folder really is, with every link on the way resolved: its path within its volume (short names
    # expanded) and that volume's serial must name the expected path, and so must its drive-letter path when Windows can
    # give one. Get-CanonicalLocalPath (.NET Framework GetFullPath) has already expanded short names in the expected path.
    param([Microsoft.Win32.SafeHandles.SafeFileHandle]$Handle, [string]$Path, [string]$VolumeSerial)
    $root = [IO.Path]::GetPathRoot($Path)
    $rootHandle = Open-DirectoryHandle -Path $root -Access $stageProbeAccess -Share 7
    try { $rootSerial = (Get-DirectoryHandleIdentity -Handle $rootHandle -Path $root).VolumeSerial }
    finally { $rootHandle.Dispose() }
    $withinVolume = Get-DirectoryHandlePath -Handle $Handle -Flags 4         # FILE_NAME_NORMALIZED | VOLUME_NAME_NONE
    if ($null -eq $withinVolume) { $withinVolume = Get-DirectoryHandlePath -Handle $Handle -Flags 12 }  # FILE_NAME_OPENED
    $located = $null -ne $withinVolume -and $Path.Length -gt 2 -and
        [string]::Equals($withinVolume, $Path.Substring(2), [StringComparison]::OrdinalIgnoreCase) -and
        [string]::Equals($VolumeSerial, $rootSerial, [StringComparison]::Ordinal)
    $withLetter = Get-DirectoryHandlePath -Handle $Handle -Flags 0              # FILE_NAME_NORMALIZED | VOLUME_NAME_DOS
    if ($located -and $null -ne $withLetter) {
        if ($withLetter.StartsWith('\\?\') -and -not $withLetter.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {
            $withLetter = $withLetter.Substring(4)
        }
        $located = [string]::Equals($withLetter, $Path, [StringComparison]::OrdinalIgnoreCase)
    }
    if (-not $located) { throw "A folder used for the move is no longer where it was checked, so the move stopped: $Path" }
}

function Open-PinnedDirectory {
    param([string]$Path, [object]$ExpectedIdentity)
    $handle = Open-DirectoryHandle -Path $Path -Access $stagePinAccess -Share $stagePinShare
    try {
        $identity = Get-DirectoryHandleIdentity -Handle $handle -Path $Path
        if ($null -ne $ExpectedIdentity -and
            ($identity.VolumeSerial -cne [string]$ExpectedIdentity.VolumeSerial -or
             $identity.FileId -cne [string]$ExpectedIdentity.FileId)) {
            throw "A folder used for the move was replaced while it was being prepared: $Path"
        }
        Assert-DirectoryHandleAt -Handle $handle -Path $Path -VolumeSerial $identity.VolumeSerial
    }
    catch { $handle.Dispose(); throw }
    return [pscustomobject]@{ Handle = $handle; Path = $Path; VolumeSerial = $identity.VolumeSerial; FileId = $identity.FileId }
}

function Close-PinnedDirectory {
    param([object]$Pin)
    if ($null -ne $Pin -and $null -ne $Pin.Handle) { $Pin.Handle.Dispose() }
}

function Assert-PinnedDirectory {
    # The held folder is still where it was checked, and its path, opened afresh, still leads to that same folder.
    param([object]$Pin)
    if ($null -eq $Pin -or $null -eq $Pin.Handle -or $Pin.Handle.IsClosed) {
        throw 'A folder used for the move is no longer held open.'
    }
    Assert-DirectoryHandleAt -Handle $Pin.Handle -Path $Pin.Path -VolumeSerial $Pin.VolumeSerial
    $probe = Open-DirectoryHandle -Path $Pin.Path -Access $stageProbeAccess -Share 7
    try { $current = Get-DirectoryHandleIdentity -Handle $probe -Path $Pin.Path }
    finally { $probe.Dispose() }
    if ($current.VolumeSerial -cne $Pin.VolumeSerial -or $current.FileId -cne $Pin.FileId) {
        throw "A folder used for the move was replaced while it was being prepared: $($Pin.Path)"
    }
}

function Move-PinnedDirectory {
    # Renames a held folder to its final name in the same parent, through a handle on that very folder, never replacing
    # anything already there. Returns the moved folder's identity; the caller holds it again with Open-PinnedDirectory.
    param([object]$Pin, [string]$Destination)
    Assert-PinnedDirectory -Pin $Pin
    if (-not (Test-PathEqual -Left (Split-Path -Parent $Pin.Path) -Right (Split-Path -Parent $Destination))) {
        throw "A held folder can only be renamed within its own parent: $($Pin.Path)"
    }
    Close-PinnedDirectory -Pin $Pin
    $native = Get-RepositoryNativeMethods
    $mover = Open-DirectoryHandle -Path $Pin.Path -Access $stageMoveAccess -Share $stagePinShare
    try {
        $identity = Get-DirectoryHandleIdentity -Handle $mover -Path $Pin.Path
        if ($identity.VolumeSerial -cne $Pin.VolumeSerial -or $identity.FileId -cne $Pin.FileId) {
            throw "A folder used for the move was replaced just before it was renamed: $($Pin.Path)"
        }
        Assert-DirectoryHandleAt -Handle $mover -Path $Pin.Path -VolumeSerial $identity.VolumeSerial
        # FILE_RENAME_INFO on 64-bit Windows: ReplaceIfExists (FALSE) at 0, RootDirectory (none) at 8, FileNameLength at
        # 16, the full destination path at 20, followed by a terminating NUL.
        $nameBytes = [Text.Encoding]::Unicode.GetBytes($Destination)
        $buffer = [byte[]]::new(24 + $nameBytes.Length)
        [BitConverter]::GetBytes([uint32]$nameBytes.Length).CopyTo($buffer, 16)
        [Array]::Copy($nameBytes, 0, $buffer, 20, $nameBytes.Length)
        if (-not $native::SetFileInformationByHandle($mover, 3, $buffer, [uint32]$buffer.Length)) {
            $errorCode = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            throw "Could not give the copied folder its final name (Windows error $errorCode): $Destination"
        }
        # From here on the folder has its final name, so nothing that could fail runs before the caller has its identity
        # (read above; a rename keeps the file ID) and marks it promoted; its own Open-PinnedDirectory checks where it is.
    }
    finally { $mover.Dispose() }
    return $identity
}

function Get-ResticLayoutVerdict {
    # Restic's own files in a local repository: the file config; keys, index and snapshots, each holding files named by
    # 64 hex digits; data, holding folders named by two hex digits, each holding 64-hex files that start with those two.
    # locks belongs to Restic too but is never copied or compared. Returns Keep, Lock or Other.
    param([string]$Relative, [bool]$IsDirectory)
    $parts = $Relative.Split('\')
    if ($parts.Count -eq 1) {
        if (-not $IsDirectory) { if ($parts[0] -eq 'config') { return 'Keep' } else { return 'Other' } }
        if ($parts[0] -eq 'locks') { return 'Lock' }
        if ($parts[0] -in @('keys', 'index', 'snapshots', 'data')) { return 'Keep' }
        return 'Other'
    }
    if ($parts.Count -eq 2) {
        if ($parts[0] -eq 'data') {
            if ($IsDirectory -and $parts[1] -match '^[0-9a-f]{2}$') { return 'Keep' } else { return 'Other' }
        }
        if (-not $IsDirectory -and $parts[1] -match '^[0-9a-f]{64}$') { return 'Keep' }
        return 'Other'
    }
    if ($parts.Count -eq 3 -and -not $IsDirectory -and $parts[0] -eq 'data' -and $parts[2] -match '^[0-9a-f]{64}$' -and
        $parts[2].StartsWith($parts[1], [StringComparison]::OrdinalIgnoreCase)) {
        return 'Keep'
    }
    return 'Other'
}

function Get-StageLayoutPolicy {
    # A local stage or backup location is admin-only, so anything outside Restic's layout there means tampering. A Google
    # Drive folder keeps no permissions, so other files there are left alone and never copied or compared.
    param([string]$StorageMode)
    if ($StorageMode -eq $localNtfsMode) { return 'Refuse' }
    return 'Skip'
}

function Get-TreeInventory {
    # -ResticLayout Skip or Refuse limits the inventory to Restic's own files (Get-ResticLayoutVerdict): Skip leaves
    # anything else out without reading it, Refuse stops. Recovery tools use the whole tree (All). -NoHash lists names and
    # sizes without reading any file. -OnHashed runs after each file read, with the bytes read so far and in all.
    param(
        [string]$Root,
        [ValidateSet('All', 'Skip', 'Refuse')][string]$ResticLayout = 'All',
        [switch]$NoHash,
        [scriptblock]$OnHashed
    )
    Assert-NormalDirectoryChain -Directory $Root
    $directories = [Collections.Generic.List[string]]::new()
    $files = [Collections.Generic.List[string]]::new()
    $records = [Collections.Generic.List[object]]::new()
    $totalBytes = 0L
    $maximumBytes = 0L
    $stack = [Collections.Generic.Stack[string]]::new()
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $directory = $stack.Pop()
        foreach ($item in Get-ChildItem -LiteralPath $directory -Force) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "A repository or recovery path contains a reparse point: $($item.FullName)"
            }
            $relative = $item.FullName.Substring($Root.Length + 1)
            if ($ResticLayout -ne 'All') {
                $verdict = Get-ResticLayoutVerdict -Relative $relative -IsDirectory ([bool]$item.PSIsContainer)
                if ($verdict -eq 'Lock') { continue }
                if ($verdict -eq 'Other') {
                    if ($ResticLayout -eq 'Refuse') {
                        throw "The copy of the backup holds something that is not part of the backup: $relative"
                    }
                    continue
                }
            }
            if ($item.PSIsContainer) {
                $directories.Add($relative)
                $stack.Push($item.FullName)
            }
            else {
                $files.Add($item.FullName)
                $totalBytes += $item.Length
                $maximumBytes = [Math]::Max($maximumBytes, [long]$item.Length)
                $records.Add([pscustomobject]@{
                    RelativePath = $relative
                    Bytes = [long]$item.Length
                    Sha256 = $null
                })
            }
        }
    }
    if ($NoHash) {
        return [pscustomobject]@{
            Root = $Root; Directories = $directories; Files = $files; Records = $records
            Bytes = $totalBytes; MaximumBytes = $maximumBytes; ManifestSha256 = $null
        }
    }
    $bytesRead = 0L
    for ($index = 0; $index -lt $records.Count; $index++) {
        $records[$index].Sha256 = Get-FileSha256Hex -File $files[$index]
        $bytesRead += $records[$index].Bytes
        if ($null -ne $OnHashed) { & $OnHashed $bytesRead $totalBytes }
    }
    $manifestRows = @(
        $records |
            Sort-Object RelativePath |
            ForEach-Object { "$($_.RelativePath)|$($_.Bytes)|$($_.Sha256)" }
    )
    $manifestBytes = [Text.UTF8Encoding]::new($false).GetBytes($manifestRows -join "`n")
    return [pscustomobject]@{
        Root = $Root
        Directories = $directories
        Files = $files
        Records = $records
        Bytes = $totalBytes
        MaximumBytes = $maximumBytes
        ManifestSha256 = Get-Sha256Hex -Bytes $manifestBytes
    }
}

function Wait-DisposableCopyResume {
    # Test mode only: lets a test act while the copy is under way, as a program running as the user could.
    [IO.File]::WriteAllText((Join-Path $testContainer 'copy-paused.signal'), "paused`n")
    $resumeSignal = Join-Path $testContainer 'copy-resume.signal'
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not [IO.File]::Exists($resumeSignal)) {
        if ([DateTime]::UtcNow -gt $deadline) { throw 'The disposable copy pause was never resumed.' }
        Start-Sleep -Milliseconds 50
    }
}

function Copy-Inventory {
    # Writes by path, which is safe only because the destination is held (no rename of it or of any folder above it) and,
    # for local NTFS, admin-only (nothing can be planted inside it).
    param([pscustomobject]$Inventory, [string]$Destination, [object]$Pin, [bool]$ReportProgress)
    if ($null -eq $Pin -or -not (Test-PathEqual -Left $Pin.Path -Right $Destination)) {
        throw "Refusing to copy into a folder that is not held open: $Destination"
    }
    Assert-PinnedDirectory -Pin $Pin
    Assert-NormalDirectoryChain -Directory $Destination
    foreach ($relative in $Inventory.Directories) {
        [void][IO.Directory]::CreateDirectory((Join-Path $Destination $relative))
    }
    foreach ($record in $Inventory.Records) {
        $relative = [string]$record.RelativePath
        $source = Join-Path $Inventory.Root $relative
        $target = Join-Path $Destination $relative
        [IO.File]::Copy($source, $target, $false)
        [IO.File]::SetLastWriteTimeUtc($target, [IO.File]::GetLastWriteTimeUtc($source))
        $targetItem = Get-Item -LiteralPath $target -Force
        # The contents are read back once, when the whole copy is checked: the backups against this inventory, the
        # recovery tools against their manifest.
        if ([long]$record.Bytes -ne $targetItem.Length) {
            throw "Copied file verification failed: $relative"
        }
        $script:filesCopied++
        $script:bytesCopied += $targetItem.Length
        if ($TestCrashDuringCopyAfterFiles -gt 0 -and $filesCopied -eq $TestCrashDuringCopyAfterFiles) {
            Stop-Process -Id $PID -Force
            throw 'Unreachable after disposable copy crash injection.'
        }
        if ($isTestMode -and $TestPauseDuringCopyAfterFiles -gt 0 -and $filesCopied -eq $TestPauseDuringCopyAfterFiles) {
            Wait-DisposableCopyResume
        }
        if ($ReportProgress -and ([DateTime]::UtcNow - $lastProgressUtc).TotalSeconds -ge 0.75) {
            $fraction = if ($bytesTotal -gt 0) { [double]$bytesCopied / $bytesTotal } else { 1.0 }
            Write-Progress -Stage copying -Message 'Copying your backups and the recovery tools.' `
                -Percent (10.0 + 45.0 * $fraction) -Cancellable $false
        }
    }
    Assert-PinnedDirectory -Pin $Pin
}

function Assert-TreeMatchesInventory {
    param(
        [string]$Root,
        [pscustomobject]$Expected,
        [ValidateSet('All', 'Skip', 'Refuse')][string]$ResticLayout = 'All',
        [scriptblock]$OnHashed
    )
    $actual = Get-TreeInventory -Root $Root -ResticLayout $ResticLayout -OnHashed $OnHashed
    if ($actual.Records.Count -ne $Expected.Records.Count -or
        $actual.Bytes -ne $Expected.Bytes -or
        -not [string]::Equals($actual.ManifestSha256, $Expected.ManifestSha256, [StringComparison]::Ordinal)) {
        throw "Repository inventory/commit manifest mismatch: $Root"
    }
    return $actual
}

function Assert-TreeListingMatches {
    # The same files with the same sizes, without reading them again. Their contents were read and compared once, right
    # after the copy; since then the folder has been held, and a local one only administrators can write to.
    param(
        [string]$Root,
        [pscustomobject]$Expected,
        [ValidateSet('All', 'Skip', 'Refuse')][string]$ResticLayout = 'All'
    )
    $actual = Get-TreeInventory -Root $Root -ResticLayout $ResticLayout -NoHash
    $listing = {
        param($Inventory)
        return @($Inventory.Records | Sort-Object RelativePath | ForEach-Object { "$($_.RelativePath)|$($_.Bytes)" }) -join "`n"
    }
    if ($actual.Records.Count -ne $Expected.Records.Count -or
        $actual.Bytes -ne $Expected.Bytes -or
        -not [string]::Equals((& $listing $actual), (& $listing $Expected), [StringComparison]::Ordinal)) {
        throw "Repository inventory/commit manifest mismatch: $Root"
    }
}

function New-ProtectedStagingDirectory {
    # Creates the stage with the protected ACL already in place and holds it before anything else touches it. Outside
    # tests, its owner must still be Administrators once held: a folder a program running as the user swapped in before
    # the hold would be the user's own, and the ACL reset below must never run on a tree the user can still change.
    # Returns the hold.
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { throw "Protected staging path already exists: $Path" }
    if ($isTestMode) { [void][IO.Directory]::CreateDirectory($Path) }
    else { [void][IO.Directory]::CreateDirectory($Path, (New-ProtectedDirectorySecurity)) }
    $pin = Open-PinnedDirectory -Path $Path
    try {
        Assert-ProtectedTreeAcl -Path $Path
        if (@(Get-ChildItem -LiteralPath $Path -Force).Count -ne 0) { throw "A new folder for the copy is not empty: $Path" }
        Set-ProtectedTreeAcl -Path $Path -Pin $pin
        Assert-ProtectedTreeAcl -Path $Path
    }
    catch { Close-PinnedDirectory -Pin $pin; throw }
    return $pin
}

function New-RepositoryStagingDirectory {
    # Returns the hold on the new stage.
    param([string]$Path, [string]$StorageMode)
    if ($StorageMode -eq $localNtfsMode) {
        return (New-ProtectedStagingDirectory -Path $Path)
    }
    if ($StorageMode -ne $driveFsMode) {
        throw "Unsupported repository staging storage mode: $StorageMode"
    }
    if (Test-Path -LiteralPath $Path) {
        throw "DriveFS repository staging path already exists: $Path"
    }
    [void][IO.Directory]::CreateDirectory($Path)
    $pin = Open-PinnedDirectory -Path $Path
    try {
        Assert-NormalDirectoryChain -Directory $Path
        if (@(Get-ChildItem -LiteralPath $Path -Force).Count -ne 0) { throw "A new folder for the copy is not empty: $Path" }
    }
    catch { Close-PinnedDirectory -Pin $pin; throw }
    return $pin
}

function Assert-RepositoryTreeSecurity {
    param([string]$Path, [string]$StorageMode)
    if ($StorageMode -eq $localNtfsMode) {
        Assert-ProtectedTreeAcl -Path $Path
        return
    }
    Assert-NormalDirectoryChain -Directory $Path
    [void](Get-TreeInventory -Root $Path -ResticLayout (Get-StageLayoutPolicy -StorageMode $StorageMode) -NoHash)
}

function Restore-EmptyDirectorySecurity {
    param([string]$Path, [string]$Sddl, [int]$Attributes)
    if ([string]::IsNullOrWhiteSpace($Sddl)) { throw "Original empty-directory ACL is unavailable: $Path" }
    if (Test-Path -LiteralPath $Path) { throw "Cannot restore an empty directory over an existing path: $Path" }
    [void][IO.Directory]::CreateDirectory($Path)
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetSecurityDescriptorSddlForm($Sddl, [Security.AccessControl.AccessControlSections]::All)
    # Held while its ACL is put back, so the user's permissions land on this new folder and never through a junction.
    $pin = Open-PinnedDirectory -Path $Path
    try {
        if (@(Get-ChildItem -LiteralPath $Path -Force).Count -ne 0) { throw "A restored empty folder is not empty: $Path" }
        Set-Acl -LiteralPath $Path -AclObject $security
        [IO.File]::SetAttributes($Path, [IO.FileAttributes]$Attributes)
    }
    finally { Close-PinnedDirectory -Pin $pin }
}

function Write-StageOwnershipMarker {
    param([string]$Directory)
    $marker = [ordered]@{
        schema_version = 1; domain = $requestDomain; request_nonce = $canonicalNonce;
        request_digest = $canonicalDigest; request_user_sid = $currentSid
    }
    Write-AtomicJson -Path (Join-Path $Directory '.relocation-owner.json') -Value $marker -Kind Ordinary
}

function Assert-StageOwnershipMarker {
    param([string]$Directory, [object]$Journal)
    $markerPath = Join-Path $Directory '.relocation-owner.json'
    $marker = (Read-JsonObject -File $markerPath).Json
    if ($marker.schema_version -ne 1 -or [string]$marker.domain -cne $requestDomain -or
        [string]$marker.request_nonce -cne [string]$Journal.request_nonce -or
        [string]$marker.request_digest -cne [string]$Journal.request_digest -or
        -not [string]::Equals([string]$marker.request_user_sid, $currentSid, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Relocation staging ownership marker is invalid: $Directory"
    }
}

function Remove-OwnedTree {
    param([string]$Path, [string]$ExpectedParent, [object]$ExpectedIdentity)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $parent = [IO.Path]::GetFullPath($ExpectedParent).TrimEnd('\')
    if ((Test-PathEqual -Left $full -Right ([IO.Path]::GetPathRoot($full))) -or
        -not $full.StartsWith($parent + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to remove an unowned relocation path: $full"
    }
    # Held while its contents go, so neither it nor a folder above it can be swapped for a junction meanwhile, and, given
    # -ExpectedIdentity (a hold or a moved folder's identity), proven to be the folder this run made. The emptied folder
    # itself is removed last, which never follows a link.
    $holder = Open-PinnedDirectory -Path $full -ExpectedIdentity $ExpectedIdentity
    try {
        if ($null -eq $ExpectedIdentity -and (Get-StorageModeForPath -Repository $full) -eq $localNtfsMode) {
            # Not proven to be this run's folder: delete only a tree the user cannot change, so nothing inside it can be
            # swapped for a junction while it is being emptied.
            Assert-ProtectedTreeAcl -Path $full
        }
        foreach ($entry in @(Get-ChildItem -LiteralPath $full -Force)) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                if ($entry.PSIsContainer) { [IO.Directory]::Delete($entry.FullName, $false) }
                else { [IO.File]::Delete($entry.FullName) }
            }
            elseif ($entry.PSIsContainer) { [IO.Directory]::Delete($entry.FullName, $true) }
            else { [IO.File]::Delete($entry.FullName) }
        }
    }
    finally { Close-PinnedDirectory -Pin $holder }
    [IO.Directory]::Delete($full, $false)
}

function New-ProtectedDirectorySecurity {
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $inheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
        [Security.AccessControl.InheritanceFlags]::ObjectInherit
    $allow = [Security.AccessControl.AccessControlType]::Allow
    foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText),
            [Security.AccessControl.FileSystemRights]::FullControl, $inheritance,
            [Security.AccessControl.PropagationFlags]::None, $allow))
    }
    foreach ($sidText in @($currentSid, 'S-1-3-4')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText),
            [Security.AccessControl.FileSystemRights]::ReadAndExecute, $inheritance,
            [Security.AccessControl.PropagationFlags]::None, $allow))
    }
    return $security
}

function Assert-ProtectedAclDescriptor {
    param([Security.AccessControl.DirectorySecurity]$Acl)
    if (-not $Acl.AreAccessRulesProtected -or
        $Acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544') {
        throw 'Protected-tree ACL policy does not disable inheritance or bind Administrators ownership.'
    }
    $rules = @($Acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    $allowed = @('S-1-5-18', 'S-1-5-32-544', 'S-1-3-4', $currentSid)
    $dangerous = [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    foreach ($rule in $rules) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
            $rule.IdentityReference.Value -notin $allowed) {
            throw "Protected-tree ACL policy contains an unexpected identity: $($rule.IdentityReference.Value)"
        }
        if ($rule.IdentityReference.Value -in @($currentSid, 'S-1-3-4') -and
            ($rule.FileSystemRights -band $dangerous) -ne 0) {
            throw "Protected-tree ACL policy grants write-capable rights to $($rule.IdentityReference.Value)"
        }
    }
}

function Assert-ProtectedTreeAcl {
    param([string]$Path)
    if ($isTestMode) {
        Assert-ProtectedAclDescriptor -Acl (New-ProtectedDirectorySecurity)
        return
    }
    $allowed = @('S-1-5-18', 'S-1-5-32-544', 'S-1-3-4', $currentSid)
    $dangerous = [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    foreach ($item in @(Get-Item -LiteralPath $Path -Force; Get-ChildItem -LiteralPath $Path -Recurse -Force)) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Protected tree contains a reparse point: $($item.FullName)" }
        $acl = Get-Acl -LiteralPath $item.FullName
        $owner = ([Security.Principal.NTAccount]$acl.Owner).Translate([Security.Principal.SecurityIdentifier]).Value
        if ($owner -ne 'S-1-5-32-544') { throw "Protected item is not owned by Administrators: $($item.FullName)" }
        foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
                $rule.IdentityReference.Value -notin $allowed) {
                throw "Unexpected protected-tree ACL identity: $($rule.IdentityReference.Value)"
            }
            if ($rule.IdentityReference.Value -in @($currentSid, 'S-1-3-4') -and
                $rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
                ($rule.FileSystemRights -band $dangerous) -ne 0) {
                throw "Normal user or OWNER RIGHTS has write-capable rights: $($item.FullName)"
            }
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

# System32's icacls.exe, which Set-ProtectedTreeAcl and Set-RepositoryRecordBytes run as administrator, once it is a normal
# file that Microsoft itself signed. The rule is the installer's: the two functions above are exact copies of its own, and
# tests/test_setup_contract.py keeps them so.
function Get-TrustedIcacls {
    $icacls = Join-Path ([Environment]::SystemDirectory) 'icacls.exe'
    [void](Assert-NormalFile -File $icacls)
    $facts = Get-AuthenticodeSignerFacts -Path $icacls
    $problem = Get-MicrosoftSignerProblem -Status $facts.status -Subject $facts.subject -ChainThumbprints $facts.chain `
        -ChainValid $facts.chain_valid -IsOSBinary $facts.os_binary
    if ($null -ne $problem) {
        throw ("Windows' permissions tool didn't pass Microsoft's signature check ($problem), so Rewindle didn't use it. " +
            'Choose Save problem report in Settings and ask for help.')
    }
    return $icacls
}

function Set-ProtectedTreeAcl {
    # icacls /T follows a junction planted inside the tree, and Set-Acl and icacls both work by path. So this runs only on
    # a held stage (nothing can swap it or a folder above it) whose contents only Administrators and SYSTEM can change
    # (nothing can be planted inside it between the reparse-point check below and icacls).
    param([string]$Path, [object]$Pin)
    if ($null -eq $Pin -or -not (Test-PathEqual -Left $Pin.Path -Right $Path)) {
        throw "Refusing to reset permissions on a folder that is not held open: $Path"
    }
    Assert-PinnedDirectory -Pin $Pin
    Assert-NormalDirectoryChain -Directory $Path
    foreach ($item in Get-ChildItem -LiteralPath $Path -Recurse -Force) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Refusing ACL changes on a tree containing a reparse point: $($item.FullName)" }
    }
    $policy = New-ProtectedDirectorySecurity
    Assert-ProtectedAclDescriptor -Acl $policy
    if ($isTestMode) { return }
    $icacls = Get-TrustedIcacls
    Set-Acl -LiteralPath $Path -AclObject $policy
    & $icacls (Join-Path $Path '*') /reset /T /C /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Resetting protected relocation child ACLs failed: $LASTEXITCODE" }
    & $icacls $Path /setowner '*S-1-5-32-544' /T /C /L | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Assigning protected relocation ownership failed: $LASTEXITCODE" }
    Assert-ProtectedTreeAcl -Path $Path
}

function Get-RepositoryAccess {
    # How Restic opens these backups (backup-config.json "repository_access"): 'password' (also when the key is absent,
    # as in every configuration written before the choice existed) or 'no_password'. Anything else is refused.
    param([Parameter(Mandatory = $true)] [object]$Configuration)
    $property = $Configuration.PSObject.Properties['repository_access']
    if ($null -eq $property) { return 'password' }
    $value = $property.Value
    if ($value -isnot [string] -or $value -cnotin @('password', 'no_password')) {
        throw 'unsupported repository_access'
    }
    return [string]$value
}

function Get-RequiredProperty {
    param([object]$Object, [string]$Name)
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { throw "Backup configuration is missing required property: $Name" }
    return $property.Value
}

function Get-ValidatedPlanSchema {
    param([object]$Configuration)
    $required = @('plan_id', 'config_generation', 'source_identities', 'cloud_placeholder_policy')
    $present = @($required | Where-Object { $null -ne $Configuration.PSObject.Properties[$_] })
    if ($present.Count -eq 0) {
        throw 'Backup configuration migration is required before repository relocation; plan identity fields are absent.'
    }
    if ($present.Count -ne $required.Count) {
        throw 'Backup configuration migration is required before repository relocation; the plan/source identity schema is incomplete.'
    }
    $parsedPlanId = [Guid]::Empty
    if ($Configuration.plan_id -isnot [string] -or
        -not [Guid]::TryParseExact([string]$Configuration.plan_id, 'D', [ref]$parsedPlanId) -or
        -not [string]::Equals([string]$Configuration.plan_id, $parsedPlanId.ToString('D'), [StringComparison]::Ordinal)) {
        throw 'Configured plan_id must be one canonical lowercase UUID.'
    }
    $generation = $Configuration.config_generation
    if ($null -eq $generation -or
        $generation.GetType().FullName -notin @('System.Int32', 'System.Int64') -or
        [long]$generation -le 0) {
        throw 'Configured config_generation must be a positive integer.'
    }
    if ($Configuration.cloud_placeholder_policy -isnot [string] -or
        [string]$Configuration.cloud_placeholder_policy -notin @('strict', 'allow')) {
        throw 'Configured cloud_placeholder_policy must be strict or allow.'
    }
    if ($Configuration.source_identities -isnot [Management.Automation.PSCustomObject]) {
        throw 'Configured source_identities must be one JSON object keyed by canonical source path.'
    }
    return [pscustomobject]@{
        PlanId = $parsedPlanId.ToString('D')
        ConfigGeneration = [long]$generation
        CloudPlaceholderPolicy = [string]$Configuration.cloud_placeholder_policy
    }
}

function Get-ValidatedSourceIdentityMap {
    param([object]$Configuration, [string[]]$Sources)
    $properties = @($Configuration.source_identities.PSObject.Properties)
    if ($properties.Count -ne $Sources.Count) {
        throw 'Configured source_identities must contain exactly one entry for every source.'
    }
    $map = [ordered]@{}
    $expectedSerials = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($source in $Sources) {
        $matches = @($properties | Where-Object {
            [string]::Equals($_.Name, $source, [StringComparison]::OrdinalIgnoreCase)
        })
        if ($matches.Count -ne 1) { throw "Configured source identity is missing or duplicated: $source" }
        $property = $matches[0]
        if (-not [string]::Equals($property.Name, $source, [StringComparison]::Ordinal)) {
            throw "Configured source identity key is not the exact canonical source path: $($property.Name)"
        }
        $identity = $property.Value
        if ($identity -isnot [Management.Automation.PSCustomObject]) {
            throw "Configured source identity must be a JSON object: $source"
        }
        $serial = $identity.PSObject.Properties['expected_volume_serial']
        if ($null -eq $serial -or $serial.Value -isnot [string] -or
            [string]$serial.Value -notmatch '^[0-9A-Fa-f]{8}$') {
            throw "Configured source expected_volume_serial is invalid: $source"
        }
        $map[$source] = $identity
        $expectedSerials[$source] = ([string]$serial.Value).ToUpperInvariant()
    }
    return [pscustomobject]@{ Map = $map; ExpectedSerials = $expectedSerials }
}

function Assert-SourceListsEqual {
    param([string[]]$Expected, [object[]]$Actual, [string]$Message)
    if ($Expected.Count -ne $Actual.Count) { throw $Message }
    for ($index = 0; $index -lt $Expected.Count; $index++) {
        if ($Actual[$index] -isnot [string] -or
            -not [string]::Equals($Expected[$index], [string]$Actual[$index], [StringComparison]::Ordinal)) {
            throw $Message
        }
    }
}

function Assert-SourceIdentityMapsEqual {
    param([Collections.IDictionary]$Expected, [Collections.IDictionary]$Actual, [string]$Message)
    if ($Expected.Count -ne $Actual.Count) { throw $Message }
    foreach ($source in $Expected.Keys) {
        if (-not $Actual.Contains($source)) { throw "$Message Missing: $source" }
        if (($Expected[$source] | ConvertTo-Json -Depth 20 -Compress) -ne
            ($Actual[$source] | ConvertTo-Json -Depth 20 -Compress)) {
            throw "$Message Field: $source"
        }
    }
}

function Assert-JsonPropertyEqual {
    param([object]$Expected, [object]$Actual, [string]$Name, [string]$Message)
    $expectedProperty = $Expected.PSObject.Properties[$Name]
    $actualProperty = $Actual.PSObject.Properties[$Name]
    if (($null -eq $expectedProperty) -ne ($null -eq $actualProperty)) { throw $Message }
    if ($null -eq $expectedProperty) { return }
    if (($expectedProperty.Value | ConvertTo-Json -Depth 20 -Compress) -ne
        ($actualProperty.Value | ConvertTo-Json -Depth 20 -Compress)) { throw $Message }
}

function Get-ValidatedTopologyPaths {
    param([object]$Configuration, [string[]]$BaseProtectedPaths)
    $protected = [Collections.Generic.List[string]]::new()
    foreach ($path in $BaseProtectedPaths) { $protected.Add($path) }
    $property = $Configuration.PSObject.Properties['topology_paths']
    if ($null -ne $property) {
        if ($property.Value -isnot [Management.Automation.PSCustomObject]) {
            throw 'Configured topology_paths must be a JSON object.'
        }
        $reserved = @('repository', 'recovery_tools_directory', 'state_directory')
        foreach ($entry in $property.Value.PSObject.Properties) {
            if ([string]::IsNullOrWhiteSpace($entry.Name) -or $entry.Name -in $reserved -or
                $entry.Value -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$entry.Value)) {
                throw 'Configured topology_paths contains an invalid or reserved entry.'
            }
            $protected.Add((Get-CanonicalLocalPath -Value ([string]$entry.Value)))
        }
    }
    for ($leftIndex = 0; $leftIndex -lt $protected.Count; $leftIndex++) {
        for ($rightIndex = 0; $rightIndex -lt $leftIndex; $rightIndex++) {
            Assert-NoOverlap -Candidate $protected[$leftIndex] -Other $protected[$rightIndex] `
                -Message 'Protected backup topology paths overlap'
        }
    }
    return ,@($protected)
}

function Get-ConfiguredStorageBinding {
    param(
        [object]$Configuration,
        [string]$Repository,
        [string]$RecoveryTools
    )
    $modeProperty = $Configuration.PSObject.Properties['repository_storage_mode']
    $mode = if ($null -eq $modeProperty) { $localNtfsMode } else { [string]$modeProperty.Value }
    if ($mode -notin @($localNtfsMode, $driveFsMode)) {
        throw 'Configured repository_storage_mode is unsupported.'
    }
    $rootProperty = $Configuration.PSObject.Properties['drivefs_my_drive_root']
    $legacyRootProperty = $Configuration.PSObject.Properties['repository_drivefs_root']
    $cacheProperty = $Configuration.PSObject.Properties['drivefs_cache_directory']
    if ($mode -eq $localNtfsMode) {
        if ($null -ne $rootProperty -or $null -ne $legacyRootProperty -or $null -ne $cacheProperty) {
            throw 'DriveFS path bindings are invalid with local_ntfs.'
        }
        $expectedRecovery = Get-CanonicalLocalPath -Value (
            [IO.Path]::Combine((Split-Path -Parent $Repository), 'RecoveryTools'))
        if (-not (Test-PathEqual -Left $RecoveryTools -Right $expectedRecovery)) {
            throw 'The local_ntfs recovery-tools directory is not the repository sibling required by v1.'
        }
        return [pscustomobject]@{
            Mode = $mode
            DriveFsRoot = $null
            DriveFsCache = $null
        }
    }

    $rawRoot = if ($null -ne $rootProperty) { [string]$rootProperty.Value } elseif ($null -ne $legacyRootProperty) {
        [string]$legacyRootProperty.Value
    } else { '' }
    if ($null -ne $rootProperty -and $null -ne $legacyRootProperty) {
        $canonicalRoot = Get-CanonicalLocalPath -Value ([string]$rootProperty.Value)
        $canonicalLegacyRoot = Get-CanonicalLocalPath -Value ([string]$legacyRootProperty.Value)
        if (-not (Test-PathEqual -Left $canonicalRoot -Right $canonicalLegacyRoot)) {
            throw 'drivefs_my_drive_root conflicts with legacy repository_drivefs_root.'
        }
    }
    $root = Get-CanonicalLocalPath -Value $rawRoot
    $cache = if ($null -ne $cacheProperty) {
        Get-CanonicalLocalPath -Value ([string]$cacheProperty.Value)
    } elseif ($null -ne $legacyRootProperty) {
        $expectedDriveFsCache
    } else {
        throw 'google_drivefs_stream requires drivefs_cache_directory.'
    }
    if (-not (Test-PathEqual -Left $root -Right $expectedDriveFsRoot) -or
        -not (Test-PathEqual -Left $cache -Right $expectedDriveFsCache)) {
        throw 'Google DriveFS root/cache bindings do not match the supported current-user provider.'
    }
    if (-not (Test-IsWithin -Candidate $Repository -Parent $root) -or
        (Test-PathEqual -Left $Repository -Right $root)) {
        throw 'DriveFS repository is not strictly beneath drivefs_my_drive_root.'
    }
    if (-not (Test-PathEqual -Left $RecoveryTools -Right $driveFsRecoveryRoot)) {
        throw 'DriveFS recovery tools must remain in the protected NTFS recovery root.'
    }
    return [pscustomobject]@{
        Mode = $mode
        DriveFsRoot = $root
        DriveFsCache = $cache
    }
}

function Assert-CurrentDriveFsRepository {
    param([string]$Repository)
    foreach ($directory in @($expectedDriveFsRoot, $expectedDriveFsCache, $Repository)) {
        Assert-NormalDirectoryChain -Directory $directory
    }
    if (-not $isTestMode) {
        $metadata = Get-VolumeMetadata -Path $Repository
        if ($metadata.DriveType -ne [int][IO.DriveType]::Fixed -or
            -not [string]::Equals($metadata.FileSystem, 'FAT32', [StringComparison]::OrdinalIgnoreCase) -or
            ($metadata.Flags -band 0x100) -eq 0 -or
            $metadata.MaximumComponentLength -lt 64) {
            throw 'The current DriveFS repository is not on the supported streaming FAT32 mount.'
        }
        if (-not (Get-Process -Name GoogleDriveFS -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            throw 'Google DriveFS provider process is not running.'
        }
        Assert-NtfsProtectedPath -Path $expectedDriveFsCache -Label 'Google DriveFS cache'
    }
    $cacheFree = [long]([IO.DriveInfo]::new([IO.Path]::GetPathRoot($expectedDriveFsCache))).AvailableFreeSpace
    if ($cacheFree -lt $minimumDriveFsCacheBytes) {
        throw 'Google DriveFS cache has less than 10 GiB free.'
    }
    Assert-DriveFsProviderTransaction -Directory (Split-Path -Parent $Repository)
}

function Get-ValidatedConfiguration {
    # -FoundRepository: the backup folder's drive now has another letter (see Test-BackupDriveRelettered). The settings
    # still name the old letter; everything on the drive is checked where it is now.
    param([string]$FoundRepository)
    $loaded = Read-JsonObject -File $configPath
    if ((Get-Sha256Hex -Bytes $loaded.RawBytes) -ne $canonicalConfigHash) {
        throw 'The protected configuration changed after the relocation request was prepared.'
    }
    $configuration = $loaded.Json
    if ((Get-RequiredProperty -Object $configuration -Name 'schema_version') -ne 1) {
        throw 'Unsupported backup configuration schema.'
    }
    $plan = Get-ValidatedPlanSchema -Configuration $configuration
    foreach ($name in @(
        'repository', 'repository_volume_serial', 'restic_executable', 'recovery_tools_directory',
        'python_executable', 'state_directory', 'secret_file', 'recovery_key_file', 'exclude_file',
        'canary_file', 'hostname', 'scheduled_tag', 'sources', 'use_vss'
    )) { [void](Get-RequiredProperty -Object $configuration -Name $name) }
    # 'password' (also for a configuration without the key) or 'no_password'; anything else is refused here.
    $access = Get-RepositoryAccess -Configuration $configuration

    $repository = Get-CanonicalLocalPath -Value ([string]$configuration.repository)
    if (-not (Test-PathEqual -Left $repository -Right $canonicalCurrent)) {
        throw 'The configured repository no longer matches the expected current repository.'
    }
    $resticExecutable = Get-CanonicalLocalPath -Value ([string]$configuration.restic_executable)
    $pythonExecutable = Get-CanonicalLocalPath -Value ([string]$configuration.python_executable)
    $secretFile = Get-CanonicalLocalPath -Value ([string]$configuration.secret_file)
    $excludeFile = Get-CanonicalLocalPath -Value ([string]$configuration.exclude_file)
    $canaryFile = Get-CanonicalLocalPath -Value ([string]$configuration.canary_file)
    [void](Get-CanonicalLocalPath -Value ([string]$configuration.recovery_key_file))
    $configuredState = Get-CanonicalLocalPath -Value ([string]$configuration.state_directory)
    $recoveryTools = Get-CanonicalLocalPath -Value ([string]$configuration.recovery_tools_directory)
    foreach ($pair in @(
        @($configuredState, $stateRoot, 'state directory'),
        @($resticExecutable, (Join-Path $installRoot 'restic.exe'), 'Restic executable'),
        @($pythonExecutable, (Join-Path $installRoot 'Python\python.exe'), 'Python executable'),
        @($secretFile, (Join-Path $stateRoot 'repository-password.dpapi.json'), 'DPAPI secret file'),
        @($excludeFile, (Join-Path $installRoot 'excludes.txt'), 'exclude file')
    )) {
        if (-not (Test-PathEqual -Left $pair[0] -Right $pair[1])) {
            throw "Configuration names an unexpected protected $($pair[2]): $($pair[0])"
        }
    }
    $storage = Get-ConfiguredStorageBinding -Configuration $configuration `
        -Repository $repository -RecoveryTools $recoveryTools
    $presentRepository = $repository
    $presentRecoveryTools = $recoveryTools
    if ($FoundRepository) {
        if ($storage.Mode -ne $localNtfsMode) { throw 'Only a backup folder on a drive can be found under a new letter.' }
        $presentRepository = $FoundRepository
        $presentRecoveryTools = [IO.Path]::Combine((Split-Path -Parent $FoundRepository), 'RecoveryTools')
    }
    foreach ($directory in @($installRoot, $stateRoot, $presentRepository, $presentRecoveryTools)) {
        Assert-NormalDirectoryChain -Directory $directory
    }
    $requiredFiles = @((Join-Path $presentRepository 'config'), $resticExecutable, $pythonExecutable)
    if ($access -ceq 'password') {
        # Only a backup with a password has a protected secret and the helper that reveals it.
        $requiredFiles += @((Join-Path $installRoot 'secret_store.py'), $secretFile)
    }
    $requiredFiles += @($excludeFile, $canaryFile)
    foreach ($file in $requiredFiles) {
        [void](Assert-NormalFile -File $file)
    }
    $protectedBindings = @(
        @($installRoot, 'Protected runtime'),
        @($stateRoot, 'ProgramData state')
    )
    if ($access -ceq 'password') {
        $protectedBindings += ,@($secretFile, 'DPAPI secret file')
    }
    $protectedBindings += ,@($presentRecoveryTools, 'Recovery tools')
    if ($access -ceq 'password') {
        # A backup without a password has no recovery key; an older install's file is left alone and never looked at.
        $protectedBindings += ,@([string]$configuration.recovery_key_file, 'Recovery key')
    }
    foreach ($binding in $protectedBindings) {
        Assert-NtfsProtectedPath -Path $binding[0] -Label $binding[1]
    }
    if ($storage.Mode -eq $localNtfsMode) {
        Assert-NtfsProtectedPath -Path $presentRepository -Label 'local_ntfs repository'
    }
    else {
        Assert-CurrentDriveFsRepository -Repository $repository
    }
    $actualSerial = Get-VolumeSerial -Path $presentRepository
    if ($configuration.repository_volume_serial -isnot [string] -or
        [string]$configuration.repository_volume_serial -notmatch '^[0-9A-Fa-f]{8}$' -or
        -not [string]::Equals([string]$configuration.repository_volume_serial, $actualSerial, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The current repository volume does not match the protected configuration.'
    }
    if ($configuration.use_vss -isnot [bool]) { throw 'Configured use_vss value must be a JSON Boolean.' }
    $protectedPaths = Get-ValidatedTopologyPaths -Configuration $configuration `
        -BaseProtectedPaths @($presentRepository, $installRoot, $stateRoot, $presentRecoveryTools)
    $canarySource = Get-CanonicalLocalPath -Value (Split-Path -Parent $canaryFile)
    $sources = [Collections.Generic.List[string]]::new()
    $sourceSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($value in @($configuration.sources)) {
        if ($value -isnot [string]) { throw 'Every source must be a path string.' }
        $source = Get-CanonicalLocalPath -Value ([string]$value)
        if (-not [string]::Equals([string]$value, $source, [StringComparison]::Ordinal)) {
            throw "Configured source is not an exact canonical path: $value"
        }
        if (-not $sourceSet.Add($source)) { throw "Duplicate source in backup configuration: $source" }
        Assert-NormalDirectoryChain -Directory $source
        foreach ($existing in $sources) {
            Assert-NoOverlap -Candidate $source -Other $existing -Message 'Configured sources overlap'
        }
        foreach ($protected in $protectedPaths) {
            if ((Test-IsWithin -Candidate $canarySource -Parent $stateRoot) -and
                (Test-PathEqual -Left $source -Right $canarySource) -and
                (Test-PathEqual -Left $protected -Right $stateRoot)) {
                continue
            }
            Assert-NoOverlap -Candidate $source -Other $protected -Message 'Source overlaps a protected backup location'
        }
        $sources.Add($source)
    }
    if ($sources.Count -eq 0) { throw 'The protected configuration has no sources.' }
    $identities = Get-ValidatedSourceIdentityMap -Configuration $configuration -Sources @($sources)
    foreach ($source in $sources) {
        $observedSerial = Get-VolumeSerial -Path $source
        $expectedSerial = $identities.ExpectedSerials[$source]
        if (-not [string]::Equals($expectedSerial, $observedSerial, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Source volume identity mismatch: $source expected $expectedSerial, observed $observedSerial"
        }
    }
    $canarySources = @($sources | Where-Object { Test-PathEqual -Left $_ -Right $canarySource })
    if ($canarySources.Count -ne 1) {
        throw 'The exact protected canary directory must occur once in configured sources.'
    }
    return [pscustomobject]@{
        Json = $configuration; RawBytes = $loaded.RawBytes; Repository = $repository;
        RecoveryTools = $recoveryTools; ResticExecutable = $resticExecutable;
        PythonExecutable = $pythonExecutable; SecretFile = $secretFile; Sources = @($sources);
        PlanId = $plan.PlanId; ConfigGeneration = $plan.ConfigGeneration;
        CloudPlaceholderPolicy = $plan.CloudPlaceholderPolicy; IdentityMap = $identities.Map;
        ExpectedSerials = $identities.ExpectedSerials; ProtectedPaths = @($protectedPaths);
        StorageMode = $storage.Mode; DriveFsRoot = $storage.DriveFsRoot;
        DriveFsCache = $storage.DriveFsCache; RepositoryAccess = $access
    }
}

function Get-ValidatedRuntimeManifest {
    $loaded = Read-JsonObject -File $runtimeManifestPath
    $manifest = $loaded.Json
    if ($manifest.schema_version -ne 1) { throw 'Runtime manifest schema is invalid.' }
    $records = @($manifest.files)
    if ([long]$manifest.file_count -ne $records.Count) { throw 'Runtime manifest file count is invalid.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $prefix = $installRoot + '\'
    foreach ($record in $records) {
        if ($null -eq $record -or $record.relative_path -isnot [string]) { throw 'Invalid runtime manifest record.' }
        $relative = ([string]$record.relative_path).Replace('/', '\')
        if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or
            $relative.Split('\') -contains '..' -or -not $seen.Add($relative)) {
            throw "Unsafe or duplicate runtime manifest path: $relative"
        }
        $file = [IO.Path]::GetFullPath((Join-Path $installRoot $relative))
        if (-not $file.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { throw 'Runtime manifest path escapes its root.' }
        $item = Assert-NormalFile -File $file
        if ([long]$record.bytes -ne $item.Length -or
            -not [string]::Equals([string]$record.sha256, (Get-FileSha256Hex -File $file), [StringComparison]::OrdinalIgnoreCase)) {
            throw "Runtime manifest mismatch: $relative"
        }
    }
    foreach ($required in @('backup-config.json', 'Manage-Repository.ps1', 'restic.exe', 'secret_store.py')) {
        if (-not $seen.Contains($required)) { throw "Runtime manifest is missing required file: $required" }
    }
    $actual = @(Get-ChildItem -LiteralPath $installRoot -Recurse -File -Force |
        Where-Object Name -notin @(
            'runtime-manifest.json',
            'scheduled-task.xml',
            'google-drive-verification-task.xml'
        ))
    if ($actual.Count -ne $records.Count) { throw 'Runtime contains unmanifested or missing files.' }
    return [pscustomobject]@{ Json = $manifest; RawBytes = $loaded.RawBytes }
}

function Assert-RecoveryRepositoryAccess {
    # Whether these backups have a password is the same in the protected configuration (Expected), the recovery copy of it
    # and the recovery manifest (a missing key counts as 'password' in each). A difference is refused, never copied over.
    param([object]$Expected, [object]$Configuration, [object]$Manifest)
    $expectedAccess = Get-RepositoryAccess -Configuration $Expected
    if ((Get-RepositoryAccess -Configuration $Configuration) -cne $expectedAccess -or
        (Get-RepositoryAccess -Configuration $Manifest) -cne $expectedAccess) {
        throw 'Recovery repository_access is not synchronized with the protected configuration.'
    }
}

function Get-ValidatedRecoveryBundle {
    param(
        [string]$Directory,
        [string]$ExpectedRepository,
        [switch]$AllowOwnershipMarker,
        [pscustomobject]$ExpectedPlan
    )
    $payloadNames = @('restic.exe', 'restore.py', 'secret_store.py', 'backup-config.json', 'RECOVERY.md', 'restic-release.json')
    $allowed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $payloadNames) { [void]$allowed.Add($name) }
    [void]$allowed.Add('recovery-manifest.json')
    if ($AllowOwnershipMarker) { [void]$allowed.Add('.relocation-owner.json') }
    Assert-NormalDirectoryChain -Directory $Directory
    $entries = @(Get-ChildItem -LiteralPath $Directory -Force)
    if ($entries.Count -ne $allowed.Count) { throw "Recovery bundle is incomplete or has unexpected entries: $Directory" }
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            -not $allowed.Contains($entry.Name)) { throw "Unsafe recovery entry: $($entry.Name)" }
    }
    $manifestPath = Join-Path $Directory 'recovery-manifest.json'
    $manifestLoaded = Read-JsonObject -File $manifestPath
    $manifest = $manifestLoaded.Json
    if ($manifest.schema_version -ne 1 -or $manifest.repository -isnot [string] -or
        -not (Test-PathEqual -Left (Get-CanonicalLocalPath -Value ([string]$manifest.repository)) -Right $ExpectedRepository)) {
        throw 'Recovery manifest names another repository or has an invalid schema.'
    }
    $records = @($manifest.files)
    if ($records.Count -ne $payloadNames.Count) { throw 'Recovery manifest payload count is invalid.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($record in $records) {
        $name = [string]$record.name
        if (-not $allowed.Contains($name) -or $name -eq 'recovery-manifest.json' -or -not $seen.Add($name)) {
            throw 'Recovery manifest contains an invalid or duplicate payload.'
        }
        $file = Join-Path $Directory $name
        $item = Assert-NormalFile -File $file
        if ([long]$record.bytes -ne $item.Length -or
            -not [string]::Equals([string]$record.sha256, (Get-FileSha256Hex -File $file), [StringComparison]::OrdinalIgnoreCase)) {
            throw "Recovery manifest mismatch: $name"
        }
    }
    foreach ($name in $payloadNames) { if (-not $seen.Contains($name)) { throw "Recovery payload is missing: $name" } }
    $configPathInBundle = Join-Path $Directory 'backup-config.json'
    $configLoaded = Read-JsonObject -File $configPathInBundle
    $bundleConfig = $configLoaded.Json
    if ($bundleConfig.schema_version -ne 1 -or $bundleConfig.repository -isnot [string] -or
        -not (Test-PathEqual -Left (Get-CanonicalLocalPath -Value ([string]$bundleConfig.repository)) -Right $ExpectedRepository)) {
        throw 'Recovery configuration names another repository.'
    }
    $bundlePlan = Get-ValidatedPlanSchema -Configuration $bundleConfig
    $bundleSources = [Collections.Generic.List[string]]::new()
    $sourceSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($value in @($bundleConfig.sources)) {
        if ($value -isnot [string]) { throw 'Recovery configuration contains a non-string source path.' }
        $source = Get-CanonicalLocalPath -Value ([string]$value)
        if (-not [string]::Equals([string]$value, $source, [StringComparison]::Ordinal) -or
            -not $sourceSet.Add($source)) {
            throw 'Recovery configuration contains a non-canonical or duplicate source path.'
        }
        $bundleSources.Add($source)
    }
    if ($bundleSources.Count -eq 0) { throw 'Recovery configuration has no source folders.' }
    $bundleIdentities = Get-ValidatedSourceIdentityMap -Configuration $bundleConfig -Sources @($bundleSources)
    if ($null -ne $ExpectedPlan) {
        $bundleRecovery = Get-CanonicalLocalPath -Value ([string]$bundleConfig.recovery_tools_directory)
        $bundleStorage = Get-ConfiguredStorageBinding -Configuration $bundleConfig `
            -Repository $ExpectedRepository -RecoveryTools $bundleRecovery
        if (-not [string]::Equals($bundlePlan.PlanId, $ExpectedPlan.PlanId, [StringComparison]::Ordinal) -or
            $bundlePlan.ConfigGeneration -ne [long]$ExpectedPlan.ConfigGeneration -or
            -not [string]::Equals($bundleStorage.Mode, $ExpectedPlan.StorageMode, [StringComparison]::Ordinal) -or
            -not [string]::Equals(
                $bundlePlan.CloudPlaceholderPolicy,
                $ExpectedPlan.CloudPlaceholderPolicy,
                [StringComparison]::Ordinal
            )) {
            throw 'Recovery plan identity, generation, or cloud policy is not synchronized.'
        }
        if ($bundleStorage.Mode -eq $driveFsMode -and
            (-not (Test-PathEqual -Left $bundleStorage.DriveFsRoot -Right $ExpectedPlan.DriveFsRoot) -or
             -not (Test-PathEqual -Left $bundleStorage.DriveFsCache -Right $ExpectedPlan.DriveFsCache))) {
            throw 'Recovery DriveFS root/cache bindings are not synchronized.'
        }
        Assert-RecoveryRepositoryAccess -Expected $ExpectedPlan.Json -Configuration $bundleConfig -Manifest $manifest
        Assert-SourceListsEqual -Expected $ExpectedPlan.Sources -Actual @($bundleSources) `
            -Message 'Recovery source list is not synchronized with the protected configuration.'
        Assert-SourceIdentityMapsEqual -Expected $ExpectedPlan.IdentityMap -Actual $bundleIdentities.Map `
            -Message 'Recovery source identities are not synchronized with the protected configuration.'
        Assert-JsonPropertyEqual -Expected $ExpectedPlan.Json -Actual $bundleConfig -Name 'topology_paths' `
            -Message 'Recovery topology_paths is not synchronized with the protected configuration.'
        if ($bundleConfig.repository_volume_serial -isnot [string] -or
            -not [string]::Equals(
                [string]$bundleConfig.repository_volume_serial,
                [string]$ExpectedPlan.Json.repository_volume_serial,
                [StringComparison]::OrdinalIgnoreCase
            ) -or $bundleConfig.recovery_tools_directory -isnot [string] -or
            -not (Test-PathEqual `
                -Left (Get-CanonicalLocalPath -Value ([string]$bundleConfig.recovery_tools_directory)) `
                -Right (Get-CanonicalLocalPath -Value ([string]$ExpectedPlan.Json.recovery_tools_directory))) -or
            $bundleConfig.use_vss -isnot [bool] -or
            [bool]$bundleConfig.use_vss -ne [bool]$ExpectedPlan.Json.use_vss) {
            throw 'Recovery repository identity, location, or VSS policy is not synchronized.'
        }
    }
    return [pscustomobject]@{
        ConfigPath = $configPathInBundle; Config = $bundleConfig; ConfigBytes = $configLoaded.RawBytes;
        ManifestPath = $manifestPath; Manifest = $manifest; ManifestBytes = $manifestLoaded.RawBytes;
        Plan = $bundlePlan; Sources = @($bundleSources); IdentityMap = $bundleIdentities.Map
    }
}

function ConvertTo-PasswordCommand {
    param([pscustomobject]$Validated)
    # Restic runs a password command before it refuses the no-password flag next to one, so a backup without a password
    # never gets a command that reveals a saved secret, even when an older install left one behind.
    if ($Validated.RepositoryAccess -cne 'password') {
        throw 'This backup opens without a key, so there is no key command to build.'
    }
    $helper = (Join-Path $installRoot 'secret_store.py').Replace('\', '/')
    $arguments = @(
        $Validated.PythonExecutable.Replace('\', '/'), '-I', '-S', '-B', $helper,
        'reveal', '--secret-file', $Validated.SecretFile.Replace('\', '/')
    )
    return (($arguments | ForEach-Object { '"' + ([string]$_).Replace('"', '\"') + '"' }) -join ' ')
}

function ConvertTo-WindowsArgument {
    param([string]$Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $builder = [Text.StringBuilder]::new(); [void]$builder.Append('"')
    $slashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') { $slashes++; continue }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * ($slashes * 2 + 1))); [void]$builder.Append('"'); $slashes = 0; continue
        }
        if ($slashes -gt 0) { [void]$builder.Append(('\' * $slashes)); $slashes = 0 }
        [void]$builder.Append($character)
    }
    if ($slashes -gt 0) { [void]$builder.Append(('\' * ($slashes * 2))) }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Set-AllowListedChildEnvironment {
    param([Diagnostics.ProcessStartInfo]$StartInfo, [string]$TemporaryDirectory)
    # The elevated child, and the password helper Restic starts from it, get only what a Windows
    # program needs, with the Windows values taken from Windows itself. Nothing from the user's
    # own environment (HKCU\Environment) reaches them, so no RESTIC_* or RCLONE_* setting can
    # replace the password source or redirect a file.
    $system = [Environment]::SystemDirectory
    $windows = [IO.Directory]::GetParent($system).FullName
    $StartInfo.EnvironmentVariables.Clear()
    $StartInfo.EnvironmentVariables['SystemRoot'] = $windows
    $StartInfo.EnvironmentVariables['windir'] = $windows
    $StartInfo.EnvironmentVariables['SystemDrive'] = [IO.Path]::GetPathRoot($windows).TrimEnd('\')
    $StartInfo.EnvironmentVariables['ComSpec'] = Join-Path $system 'cmd.exe'
    $StartInfo.EnvironmentVariables['PATH'] = (@(
        $system, $windows, (Join-Path $system 'Wbem'), (Join-Path $system 'WindowsPowerShell\v1.0')
    ) -join ';')
    $StartInfo.EnvironmentVariables['PATHEXT'] = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC'
    $StartInfo.EnvironmentVariables['OS'] = 'Windows_NT'
    $StartInfo.EnvironmentVariables['NUMBER_OF_PROCESSORS'] = [string][Environment]::ProcessorCount
    $architecture = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Process')
    if ($architecture -cin @('AMD64', 'x86', 'ARM64')) {
        $StartInfo.EnvironmentVariables['PROCESSOR_ARCHITECTURE'] = $architecture
    }
    $StartInfo.EnvironmentVariables['TEMP'] = $TemporaryDirectory
    $StartInfo.EnvironmentVariables['TMP'] = $TemporaryDirectory
}

function Get-ResticCredentialArguments {
    # How this backup is opened: the saved-password command, or for a backup without a password the flag alone (Restic
    # refuses the flag next to any password source).
    param([pscustomobject]$Validated)
    if ($Validated.RepositoryAccess -ceq 'no_password') { return @('--insecure-no-password') }
    return @('--password-command', (ConvertTo-PasswordCommand -Validated $Validated))
}

function Invoke-ResticCapture {
    # -NoLock reads past a leftover lock: a Restic that was cut off leaves its lock behind, and Restic then refuses every
    # command that takes one.
    param([pscustomobject]$Validated, [string]$Repository, [string[]]$CommandArguments, [switch]$NoLock)
    $cache = Join-Path $stateRoot 'cache'
    # Restic's temporary files get their own protected folder next to its cache, so they never
    # mix with cached backup data.
    $temporary = Join-Path $stateRoot 'temp'
    foreach ($directory in @($cache, $temporary)) {
        if (-not (Test-Path -LiteralPath $directory)) { [void][IO.Directory]::CreateDirectory($directory) }
        Assert-NormalDirectoryChain -Directory $directory
    }
    if ($NoLock) { $CommandArguments = @('--no-lock') + $CommandArguments }
    $arguments = @('--repo', $Repository) + @(Get-ResticCredentialArguments -Validated $Validated) + @(
        '--cache-dir', $cache, '--retry-lock', '0s'
    ) + $CommandArguments
    # Windows PowerShell 5.1 does not escape the quotes inside a native argument, so the password
    # command (quoted paths under "Program Files") reached Restic split into stray words. Build
    # the command line with the Windows quoting rules instead.
    $utf8 = [Text.UTF8Encoding]::new($false)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Validated.ResticExecutable
    $start.Arguments = (($arguments | ForEach-Object { ConvertTo-WindowsArgument -Value ([string]$_) }) -join ' ')
    $start.WorkingDirectory = $installRoot
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    # Restic gets no input: with the manager's own console or pipe as its input, a backup that opens without the flag
    # would make it wait for a password for ever while this move holds the run lock.
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    Set-AllowListedChildEnvironment -StartInfo $start -TemporaryDirectory $temporary
    $process = [Diagnostics.Process]::new(); $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw 'Windows did not start the backup service to check the backup.' }
        $process.StandardInput.Close()
        # Read both pipes at once so a long check output cannot block Restic.
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        $exitCode = $process.ExitCode
    }
    finally { $process.Dispose() }
    if ($utf8.GetByteCount($stdout) -gt 32MB -or $utf8.GetByteCount($stderr) -gt 4MB) {
        throw 'The backup service returned more output than the move accepts.'
    }
    # Restic exit code 11: the backups are locked, so nothing about them was found wrong.
    if ($exitCode -eq 11) {
        throw ('Your backups are locked, so they could not be checked. Another backup task may be using them, or one that ' +
            'was cut off left its lock behind. Choose Back up now, which clears a leftover lock, or open Check recovery ' +
            'readiness and choose Repair stale locks, then try again.')
    }
    if ($exitCode -ne 0) {
        $message = (($stderr.Trim() + ' ' + $stdout.Trim()).Trim()) -replace '\s+', ' '
        if ($message.Length -gt 1000) { $message = $message.Substring(0, 1000) }
        throw "Restic verification failed with exit code $exitCode`: $message"
    }
    return $stdout
}

function Get-ResticIdentity {
    param([pscustomobject]$Validated, [string]$Repository, [switch]$NoLock)
    $configurationText = Invoke-ResticCapture -Validated $Validated -Repository $Repository -NoLock:$NoLock `
        -CommandArguments @('cat', 'config')
    $resticConfig = $configurationText | ConvertFrom-Json
    if ($null -eq $resticConfig -or $resticConfig.id -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$resticConfig.id)) {
        throw 'Restic did not return a valid repository ID.'
    }
    $idList = [Collections.Generic.List[string]]::new()
    $recordsReadable = $true
    try {
        $snapshotText = Invoke-ResticCapture -Validated $Validated -Repository $Repository -NoLock:$NoLock `
            -CommandArguments @('snapshots', '--json')
        $snapshots = $snapshotText | ConvertFrom-Json
        foreach ($snapshot in $snapshots) {
            $idProperty = $snapshot.PSObject.Properties['id']
            $id = if ($null -eq $idProperty) { '' } else { [string]$idProperty.Value }
            if ([string]::IsNullOrWhiteSpace($id)) { throw 'Restic returned an invalid snapshot ID.' }
            $idList.Add($id)
        }
    }
    catch {
        # Restic 0.20.0 fails the whole listing over one record it cannot load. The names of the records still say which
        # backups there are, so an unfinished move can still be repaired.
        if ($_.Exception.Message -notlike '*failed to load snapshot*') { throw }
        $recordsReadable = $false
        $listText = Invoke-ResticCapture -Validated $Validated -Repository $Repository -NoLock:$NoLock `
            -CommandArguments @('list', 'snapshots')
        foreach ($line in ($listText -split '\r?\n')) {
            if ($line -cmatch '^[0-9a-f]{64}$') { $idList.Add($line) }
        }
    }
    $ids = @($idList | Sort-Object -Unique)
    return [pscustomobject]@{ RepositoryId = [string]$resticConfig.id; SnapshotIds = $ids; RecordsReadable = $recordsReadable }
}

function Assert-ResticIdentityEqual {
    param([pscustomobject]$Expected, [pscustomobject]$Actual)
    if (-not [string]::Equals($Expected.RepositoryId, $Actual.RepositoryId, [StringComparison]::Ordinal) -or
        ($Expected.SnapshotIds -join "`n") -cne ($Actual.SnapshotIds -join "`n")) {
        throw 'The copied destination has a different Restic repository ID or snapshot history.'
    }
}

function Assert-EmptyDestinationUnchanged {
    param([string]$Path, [bool]$InitiallyExisted, [string]$OriginalSddl)
    if ($InitiallyExisted) {
        Assert-NormalDirectoryChain -Directory $Path
        if (@(Get-ChildItem -LiteralPath $Path -Force).Count -ne 0) {
            throw "An originally empty destination changed during relocation: $Path"
        }
        $currentSddl = (Get-Acl -LiteralPath $Path).GetSecurityDescriptorSddlForm(
            [Security.AccessControl.AccessControlSections]::All)
        if (-not [string]::Equals($currentSddl, $OriginalSddl, [StringComparison]::Ordinal)) {
            throw "An originally empty destination ACL changed during relocation: $Path"
        }
    }
    elseif (Test-Path -LiteralPath $Path) {
        throw "A previously missing destination appeared during relocation: $Path"
    }
}

function Assert-ActivationTrees {
    param(
        [pscustomobject]$Validated,
        [pscustomobject]$ExpectedIdentity,
        [pscustomobject]$ExpectedPlan,
        [string]$Repository,
        [string]$Recovery,
        [string]$StorageMode,
        [pscustomobject]$RepositoryInventory
    )
    Assert-NormalDirectoryChain -Directory $Repository
    Assert-NormalDirectoryChain -Directory $Recovery
    Assert-TreeListingMatches -Root $Repository -Expected $RepositoryInventory `
        -ResticLayout (Get-StageLayoutPolicy -StorageMode $StorageMode)
    [void](Get-TreeInventory -Root $Recovery -NoHash)
    Assert-RepositoryTreeSecurity -Path $Repository -StorageMode $StorageMode
    Assert-ProtectedTreeAcl -Path $Recovery
    Assert-ResticIdentityEqual -Expected $ExpectedIdentity -Actual (
        Get-ResticIdentity -Validated $Validated -Repository $Repository)
    [void](Get-ValidatedRecoveryBundle -Directory $Recovery -ExpectedRepository $Repository -ExpectedPlan $ExpectedPlan)
}

function New-RuntimeManifestBytes {
    param([object]$Manifest, [byte[]]$NewConfigBytes)
    $found = 0
    foreach ($record in @($Manifest.files)) {
        if ([string]::Equals([string]$record.relative_path, 'backup-config.json', [StringComparison]::OrdinalIgnoreCase)) {
            $record.bytes = $NewConfigBytes.Length
            $record.sha256 = Get-Sha256Hex -Bytes $NewConfigBytes
            $found++
        }
    }
    if ($found -ne 1) { throw 'Runtime manifest does not bind exactly one backup configuration.' }
    Set-JsonProperty -Object $Manifest -Name 'created_utc' -Value ([DateTime]::UtcNow.ToString('o'))
    Set-JsonProperty -Object $Manifest -Name 'last_update_reason' -Value 'Protected repository relocated'
    return ConvertTo-Utf8JsonBytes -Value $Manifest
}

function New-RecoveryBundleBytes {
    # The recovery tools' settings and manifest as they are to read at their new place.
    param(
        [pscustomobject]$Bundle,
        [string]$Repository,
        [string]$VolumeSerial,
        [string]$RecoveryDirectory,
        [pscustomobject]$ExpectedAfter
    )
    $bundle.Config.repository = $Repository
    $bundle.Config.repository_volume_serial = $VolumeSerial
    $bundle.Config.recovery_tools_directory = $RecoveryDirectory
    $bundle.Config.config_generation = [long]$ExpectedAfter.ConfigGeneration
    Set-JsonProperty -Object $bundle.Config -Name 'repository_storage_mode' -Value $ExpectedAfter.StorageMode
    if ($null -ne $bundle.Config.PSObject.Properties['repository_drivefs_root']) {
        $bundle.Config.PSObject.Properties.Remove('repository_drivefs_root')
    }
    if ($ExpectedAfter.StorageMode -eq $driveFsMode) {
        Set-JsonProperty -Object $bundle.Config -Name 'drivefs_my_drive_root' -Value $ExpectedAfter.DriveFsRoot
        Set-JsonProperty -Object $bundle.Config -Name 'drivefs_cache_directory' -Value $ExpectedAfter.DriveFsCache
    }
    else {
        foreach ($name in @('drivefs_my_drive_root', 'drivefs_cache_directory')) {
            if ($null -ne $bundle.Config.PSObject.Properties[$name]) {
                $bundle.Config.PSObject.Properties.Remove($name)
            }
        }
    }
    $configBytes = ConvertTo-Utf8JsonBytes -Value $bundle.Config
    $found = 0
    foreach ($record in @($bundle.Manifest.files)) {
        if ([string]::Equals([string]$record.name, 'backup-config.json', [StringComparison]::OrdinalIgnoreCase)) {
            $record.bytes = $configBytes.Length
            $record.sha256 = Get-Sha256Hex -Bytes $configBytes
            $found++
        }
    }
    if ($found -ne 1) { throw 'Recovery manifest does not bind exactly one backup configuration.' }
    $bundle.Manifest.repository = $Repository
    Set-JsonProperty -Object $bundle.Manifest -Name 'created_utc' -Value ([DateTime]::UtcNow.ToString('o'))
    Set-JsonProperty -Object $bundle.Manifest -Name 'last_update_reason' -Value 'Protected repository relocated'
    return [pscustomobject]@{
        ConfigBytes = [byte[]]$configBytes
        ManifestBytes = [byte[]](ConvertTo-Utf8JsonBytes -Value $bundle.Manifest)
        Manifest = $bundle.Manifest
    }
}

function Update-StagedRecoveryBundle {
    param(
        [string]$Directory,
        [string]$Repository,
        [string]$VolumeSerial,
        [string]$RecoveryDirectory,
        [pscustomobject]$ExpectedBefore,
        [pscustomobject]$ExpectedAfter
    )
    $bundle = Get-ValidatedRecoveryBundle -Directory $Directory -ExpectedRepository $canonicalCurrent `
        -AllowOwnershipMarker -ExpectedPlan $ExpectedBefore
    $updated = New-RecoveryBundleBytes -Bundle $bundle -Repository $Repository -VolumeSerial $VolumeSerial `
        -RecoveryDirectory $RecoveryDirectory -ExpectedAfter $ExpectedAfter
    [IO.File]::WriteAllBytes($bundle.ConfigPath, $updated.ConfigBytes)
    [IO.File]::WriteAllBytes($bundle.ManifestPath, $updated.ManifestBytes)
    [void](Get-ValidatedRecoveryBundle -Directory $Directory -ExpectedRepository $Repository `
        -AllowOwnershipMarker -ExpectedPlan $ExpectedAfter)
}

function Set-AtomicFileBytes {
    param([string]$Target, [byte[]]$Bytes)
    [void](Assert-NormalFile -File $Target)
    $parent = Split-Path -Parent $Target
    Assert-NormalDirectoryChain -Directory $parent
    $temporary = Join-Path $parent ('.{0}.{1}.tmp' -f ([IO.Path]::GetFileName($Target)), [Guid]::NewGuid().ToString('N'))
    $stream = $null
    try {
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $stream.Write($Bytes, 0, $Bytes.Length); $stream.Flush($true); $stream.Dispose(); $stream = $null
        $replace = [IO.File].GetMethod('Replace', [type[]]@([string], [string], [string]))
        if ($null -eq $replace) { throw 'The required atomic file replacement API is unavailable.' }
        [void]$replace.Invoke($null, [object[]]@([string]$temporary, [string]$Target, $null))
        $temporary = $null
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $temporary -and [IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-ValidatedRepositoryRecord {
    # <state>\repository.json is written by initialize_repository.py. The backup reads the
    # repository ID from it only while it names the configured repository, so a move must
    # rewrite it. Its absence is not an error: then there is nothing to keep in step.
    if ([IO.Directory]::Exists($repositoryRecordPath)) {
        throw 'The record of the current backup location is a folder, so nothing was moved. Run Rewindle Setup and choose reinstall or repair, then try again.'
    }
    if (-not [IO.File]::Exists($repositoryRecordPath)) { return $null }
    $damaged = 'The record of the current backup location is damaged, so nothing was moved. Run Rewindle Setup and choose reinstall or repair, then try again.'
    $item = Assert-NormalFile -File $repositoryRecordPath
    if ($item.Length -le 0 -or $item.Length -gt 1MB) { throw $damaged }
    try { $loaded = Read-JsonObject -File $repositoryRecordPath }
    catch { throw $damaged }
    $record = $loaded.Json
    $schema = $record.PSObject.Properties['schema_version']
    $repository = $record.PSObject.Properties['repository']
    $repositoryId = $record.PSObject.Properties['repository_id']
    if ($null -eq $schema -or $null -eq $schema.Value -or
        $schema.Value.GetType().FullName -notin @('System.Int32', 'System.Int64') -or [long]$schema.Value -ne 1 -or
        $null -eq $repository -or $repository.Value -isnot [string] -or
        $null -eq $repositoryId -or $repositoryId.Value -isnot [string] -or
        [string]$repositoryId.Value -notmatch '^[0-9A-Fa-f]{64}$') {
        throw $damaged
    }
    try { [void](Get-CanonicalLocalPath -Value ([string]$repository.Value)) }
    catch { throw $damaged }
    return [pscustomobject]@{ Json = $record; RawBytes = $loaded.RawBytes; RepositoryId = [string]$repositoryId.Value }
}

function New-RelocatedRepositoryRecordBytes {
    param([pscustomobject]$Record, [object]$RecoveryManifest, [string]$VolumeSerial)
    # Start from the recorded bytes so fields this manager does not know about are kept, along
    # with the repository ID, its version, initialized_utc and the credential flags.
    $updated = [Text.UTF8Encoding]::new($false, $true).GetString($Record.RawBytes) | ConvertFrom-Json
    Set-JsonProperty -Object $updated -Name 'repository' -Value $canonicalNew
    Set-JsonProperty -Object $updated -Name 'repository_volume_serial' -Value $VolumeSerial
    Set-JsonProperty -Object $updated -Name 'repository_storage_mode' -Value $destinationStorageMode
    Set-JsonProperty -Object $updated -Name 'recovery_tools_directory' -Value $newRecovery
    Set-JsonProperty -Object $updated -Name 'recovery_tools_manifest' -Value $RecoveryManifest
    if ($destinationStorageMode -eq $driveFsMode) {
        Set-JsonProperty -Object $updated -Name 'drivefs_my_drive_root' -Value $destinationDriveFsRoot
        Set-JsonProperty -Object $updated -Name 'drivefs_cache_directory' -Value $destinationDriveFsCache
    }
    else {
        foreach ($name in @('drivefs_my_drive_root', 'drivefs_cache_directory')) {
            if ($null -ne $updated.PSObject.Properties[$name]) { $updated.PSObject.Properties.Remove($name) }
        }
    }
    Set-JsonProperty -Object $updated -Name 'relocated_utc' -Value ([DateTime]::UtcNow.ToString('o'))
    return ConvertTo-Utf8JsonBytes -Value $updated
}

function Set-RepositoryRecordBytes {
    param([byte[]]$Bytes)
    Set-AtomicFileBytes -Target $repositoryRecordPath -Bytes $Bytes
    if ($isTestMode) { return }
    # The installer leaves the record owned by Administrators with only the permissions the state
    # folder passes down (Set-ProtectedDirectory: icacls /reset, then /setowner). Give the
    # rewritten record exactly that: the user can still read it and nobody else can change it.
    # The same record is written when a move commits, when it is undone and by Repair, so the
    # advice has to fit all three: trying again is safe in each.
    $tryAgain = 'Try again. If it keeps failing, choose Save problem report in Settings and ask for help.'
    $icacls = Get-TrustedIcacls
    & $icacls $repositoryRecordPath /reset /C /L | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Windows could not set the permissions of Rewindle's record of your backup location (error code $LASTEXITCODE). $tryAgain"
    }
    & $icacls $repositoryRecordPath /setowner '*S-1-5-32-544' /C /L | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Windows could not make Administrators the owner of Rewindle's record of your backup location (error code $LASTEXITCODE). $tryAgain"
    }
    $acl = Get-Acl -LiteralPath $repositoryRecordPath
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544' -or
        $acl.AreAccessRulesProtected -or
        @($acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier])).Count -ne 0) {
        throw "Rewindle's record of your backup location did not get the right owner and permissions. $tryAgain"
    }
}

function Get-CurrentProcessCreationFileTime {
    # The dashboard compares this with GetProcessTimes for owner_process_id, so a dashboard opened
    # during a move can tell a move that is still running from one that stopped. .NET reports the
    # start in local time; ToFileTimeUtc turns it back into the exact FILETIME, also in the
    # repeated hour when the clocks go back.
    $process = [Diagnostics.Process]::GetCurrentProcess()
    try { return $process.StartTime.ToFileTimeUtc().ToString([Globalization.CultureInfo]::InvariantCulture) }
    finally { $process.Dispose() }
}

function Test-DestinationPresent {
    # Whether the drive (or Google Drive folder) a move wrote to is still there. A drive that has gone, or a different one
    # that now has its letter, is never read or written.
    param([string]$Destination, [string]$StorageMode, [string]$VolumeSerial)
    if ($StorageMode -eq $driveFsMode) { return [IO.Directory]::Exists($expectedDriveFsRoot) }
    try {
        return [string]::Equals((Get-VolumeSerial -Path $Destination), $VolumeSerial, [StringComparison]::OrdinalIgnoreCase)
    }
    catch { return $false }
}

function New-FolderRecord {
    # A folder as the journal names it: its path and which folder it is (volume serial and file ID).
    param([string]$Path, [object]$Identity)
    return [ordered]@{ path = $Path; volume_serial = [string]$Identity.VolumeSerial; file_id = [string]$Identity.FileId }
}

function Test-RecordedFolder {
    param([string]$Path, [object]$Record)
    if (-not [IO.Directory]::Exists($Path)) { return $false }
    $pin = Open-PinnedDirectory -Path $Path
    try {
        return $pin.VolumeSerial -ceq [string]$Record.volume_serial -and $pin.FileId -ceq [string]$Record.file_id
    }
    finally { Close-PinnedDirectory -Pin $pin }
}

function Remove-DiscardedFolder {
    # Removes a folder the journal lists for discarding only while it is still that very folder, so a removal that stopped
    # part-way can be finished, and whatever else is at the path (the picked folder, put back empty) stays. Returns
    # whether something else that holds files is there.
    param([object]$Record)
    $path = [string]$Record.path
    if (-not [IO.Directory]::Exists($path)) { return $false }
    if (-not (Test-RecordedFolder -Path $path -Record $Record)) {
        return @(Get-ChildItem -LiteralPath $path -Force).Count -ne 0
    }
    Remove-OwnedTree -Path $path -ExpectedParent (Split-Path -Parent $path) -ExpectedIdentity ([pscustomobject]@{
        VolumeSerial = [string]$Record.volume_serial; FileId = [string]$Record.file_id
    })
    return $false
}

function Restore-RetiredRecoveryTools {
    # A move to Google Drive renames aside the recovery tools an earlier Google Drive location left in ProgramData. An
    # undone move gives them their name back.
    param([string]$Retired, [object]$Record, [string]$Recovery)
    if (Test-Path -LiteralPath $Recovery) { return }
    if (-not (Test-RecordedFolder -Path $Retired -Record $Record)) { return }
    $pin = Open-PinnedDirectory -Path $Retired
    try { [void](Move-PinnedDirectory -Pin $pin -Destination $Recovery) }
    finally { Close-PinnedDirectory -Pin $pin }
}

function Write-Journal {
    param([string]$State)
    if ($null -eq $script:journalDocument) { throw 'Relocation journal is not initialized.' }
    $script:journalDocument.state = $State
    $script:journalDocument.updated_utc = [DateTime]::UtcNow.ToString('o')
    Write-AtomicJson -Path $journalPath -Value $script:journalDocument -Kind Protected
    $script:journalReady = $true
}

function Assert-InjectionAllowed {
    param([int]$Point)
    if ($TestCrashAfterPublish -eq $Point) {
        # Disposable tests use process termination to model power loss. The OS
        # releases run.lock, while the write-through journal remains durable.
        Stop-Process -Id $PID -Force
        throw 'Unreachable after disposable crash injection.'
    }
    if ($TestFailAfterPublish -eq $Point) { throw "Injected disposable relocation failure at activation point $Point." }
}

function Get-JournalProperty {
    param([object]$Journal, [string]$Name)
    $property = $Journal.PSObject.Properties[$Name]
    if ($null -eq $property) { throw "Pending relocation journal is missing: $Name" }
    return $property.Value
}

function Test-SameLocation {
    param([string]$Left, [string]$Right)
    try { return Test-PathEqual -Left (Get-CanonicalLocalPath -Value $Left) -Right (Get-CanonicalLocalPath -Value $Right) }
    catch { return $false }
}

# The recovery key, and the keys kept from earlier key changes, name the folder the backups are in. A move rewrites that
# one line in those that named the old folder. The password in them is never put in the journal, and never changed.
function Get-RecoveryKeyLine {
    param([string]$File)
    [void](Assert-NormalFile -File $File)
    [byte[]]$bytes = [IO.File]::ReadAllBytes($File)
    if ($bytes.Length -le 0 -or $bytes.Length -gt 64KB) { return $null }
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    $found = [regex]::Matches($text, '(?m)^Repository:[ \t]*([^\r\n]+?)[ \t]*(?=\r?$)')
    if ($found.Count -ne 1) { return $null }
    return [pscustomobject]@{ Text = $text; Value = $found[0].Groups[1] }
}

function Get-RecoveryKeyPaths {
    param([string]$RecoveryKey)
    if (-not [IO.File]::Exists($RecoveryKey)) { return }
    $RecoveryKey
    $previous = [IO.Path]::GetFileNameWithoutExtension($RecoveryKey) + '.previous-'
    $extension = [IO.Path]::GetExtension($RecoveryKey)
    Get-ChildItem -LiteralPath (Split-Path -Parent $RecoveryKey) -File -Force |
        Where-Object { $_.Name.StartsWith($previous, [StringComparison]::OrdinalIgnoreCase) -and $_.Extension -eq $extension } |
        ForEach-Object { $_.FullName }
}

function Get-RecoveryKeysNaming {
    param([string]$RecoveryKey, [string]$Repository)
    try { $paths = @(Get-RecoveryKeyPaths -RecoveryKey $RecoveryKey) }
    catch { return }
    foreach ($path in $paths) {
        # A key that can't be read is left as it is; the readiness checks offer to update it.
        try {
            $line = Get-RecoveryKeyLine -File $path
            if ($null -ne $line -and (Test-SameLocation -Left $line.Value.Value -Right $Repository)) {
                [ordered]@{ path = $path; original_repository = $line.Value.Value }
            }
        }
        catch { }
    }
}

# Changes the line only while it says $From, so doing it again, or undoing what was never done, changes nothing.
function Set-RecoveryKeyLocation {
    param([string]$File, [string]$From, [string]$To)
    $line = Get-RecoveryKeyLine -File $File
    if ($null -eq $line -or -not (Test-SameLocation -Left $line.Value.Value -Right $From)) { return }
    $text = $line.Text.Substring(0, $line.Value.Index) + $To + $line.Text.Substring($line.Value.Index + $line.Value.Length)
    [byte[]]$bytes = [Text.UTF8Encoding]::new($false).GetBytes($text)
    $parent = Split-Path -Parent $File
    Assert-NormalDirectoryChain -Directory $parent
    $temporary = Join-Path $parent ('.{0}.{1}.tmp' -f ([IO.Path]::GetFileName($File)), [Guid]::NewGuid().ToString('N'))
    $stream = $null
    try {
        # The key's own access list from the start, so the password is never in a file more accounts can read.
        $stream = [IO.FileStream]::new($temporary, [IO.FileMode]::CreateNew,
            [Security.AccessControl.FileSystemRights]::Write, [IO.FileShare]::None, 4096,
            [IO.FileOptions]::WriteThrough, [IO.File]::GetAccessControl($File, [Security.AccessControl.AccessControlSections]::Access))
        $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true); $stream.Dispose(); $stream = $null
        [void][IO.File].GetMethod('Replace', [type[]]@([string], [string], [string])).Invoke(
            $null, [object[]]@([string]$temporary, [string]$File, $null))
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

# What the journal lists, limited to the configured recovery key and the keys kept beside it. Best effort: a key left
# naming the other folder still opens the backups, and the readiness checks offer to update it.
function Restore-RecoveryKeyLocations {
    param([object[]]$Keys, [string]$RecoveryKey, [string]$From)
    try { $allowed = @(Get-RecoveryKeyPaths -RecoveryKey $RecoveryKey) }
    catch { return }
    foreach ($key in $Keys) {
        try {
            if ($allowed -contains [string]$key.path) {
                Set-RecoveryKeyLocation -File ([string]$key.path) -From $From -To ([string]$key.original_repository)
            }
        }
        catch { }
    }
}

function Restore-ReboundBundle {
    # Puts the recovery tools' two rewritten files back, and removes a half-written one, which would otherwise make the
    # recovery tools look tampered with.
    param([string]$Directory, [byte[]]$ConfigBytes, [byte[]]$ManifestBytes,
        [string]$IntendedConfigSha256, [string]$IntendedManifestSha256)
    Assert-NormalDirectoryChain -Directory $Directory
    foreach ($entry in @(Get-ChildItem -LiteralPath $Directory -Force)) {
        if (-not $entry.PSIsContainer -and
            $entry.Name -match '^\.(backup-config|recovery-manifest)\.json\.[0-9a-f]{32}\.tmp$') {
            [IO.File]::Delete($entry.FullName)
        }
    }
    foreach ($file in @(
        @((Join-Path $Directory 'backup-config.json'), $ConfigBytes, $IntendedConfigSha256),
        @((Join-Path $Directory 'recovery-manifest.json'), $ManifestBytes, $IntendedManifestSha256))) {
        if (-not [IO.File]::Exists($file[0])) { continue }
        $current = Get-FileSha256Hex -File $file[0]
        if ($current -ceq $file[2]) { Set-AtomicFileBytes -Target $file[0] -Bytes ([byte[]]$file[1]) }
        elseif ($current -cne (Get-Sha256Hex -Bytes ([byte[]]$file[1]))) {
            throw "The recovery tools changed outside the unfinished change of drive letter: $($file[0])"
        }
    }
}

function Repair-PendingRebind {
    # Undoes an unfinished change of drive letter (see the reconnect branch below). Nothing was copied, so the protected
    # settings and records go back to what they were, and with them the recovery tools' copy on the backup drive.
    param([object]$Journal)
    $journal = $Journal
    foreach ($name in @(
        'schema_version','action','request_nonce','request_digest','request_user_sid','expected_config_sha256',
        'plan_id','previous_config_generation','config_generation','destination_volume_serial',
        'old_repository','new_repository','old_recovery_tools','new_recovery_tools',
        'original_config_base64','original_runtime_manifest_base64','intended_config_sha256',
        'intended_runtime_manifest_sha256','original_bundle_config_base64','original_bundle_manifest_base64',
        'intended_bundle_config_sha256','intended_bundle_manifest_sha256',
        'original_repository_record_base64','intended_repository_record_sha256'
    )) { [void](Get-JournalProperty -Journal $journal -Name $name) }
    if ($journal.schema_version -ne 1 -or [string]$journal.action -cne 'relocate' -or
        [string]$journal.request_nonce -cnotmatch '^[0-9a-f]{64}$' -or
        [string]$journal.destination_volume_serial -cnotmatch '^[0-9A-Fa-f]{8}$') {
        throw 'Pending relocation journal has an invalid protocol header.'
    }
    if (-not [string]::Equals([string]$journal.request_user_sid, $currentSid, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Pending relocation journal belongs to another Windows user.'
    }
    $oldRepository = Get-CanonicalLocalPath -Value ([string]$journal.old_repository)
    $pendingNew = Get-CanonicalLocalPath -Value ([string]$journal.new_repository)
    $oldRecovery = Get-CanonicalLocalPath -Value ([string]$journal.old_recovery_tools)
    $pendingRecovery = Get-CanonicalLocalPath -Value ([string]$journal.new_recovery_tools)
    if (-not (Test-PathEqual -Left $oldRepository.Substring(2) -Right $pendingNew.Substring(2)) -or
        -not (Test-PathEqual -Left $oldRecovery -Right ([IO.Path]::Combine((Split-Path -Parent $oldRepository), 'RecoveryTools'))) -or
        -not (Test-PathEqual -Left $pendingRecovery -Right ([IO.Path]::Combine((Split-Path -Parent $pendingNew), 'RecoveryTools')))) {
        throw 'Pending relocation journal paths are not one backup folder under two drive letters.'
    }
    $expectedPendingDigest = Get-RequestDigest -Sid $currentSid -CurrentRepository $oldRepository `
        -Destination $pendingNew -ConfigSha256 ([string]$journal.expected_config_sha256) -Nonce ([string]$journal.request_nonce)
    if (-not [string]::Equals($expectedPendingDigest, [string]$journal.request_digest, [StringComparison]::Ordinal)) {
        throw 'Pending relocation journal request binding is invalid.'
    }
    [byte[]]$savedConfig = [Convert]::FromBase64String([string]$journal.original_config_base64)
    [byte[]]$savedManifest = [Convert]::FromBase64String([string]$journal.original_runtime_manifest_base64)
    [byte[]]$savedBundleConfig = [Convert]::FromBase64String([string]$journal.original_bundle_config_base64)
    [byte[]]$savedBundleManifest = [Convert]::FromBase64String([string]$journal.original_bundle_manifest_base64)
    $savedConfigHash = Get-Sha256Hex -Bytes $savedConfig
    if ($savedConfigHash -ne [string]$journal.expected_config_sha256) {
        throw 'Pending relocation journal original configuration hash is invalid.'
    }
    if ((Get-FileSha256Hex -File $configPath) -notin @($savedConfigHash, [string]$journal.intended_config_sha256) -or
        (Get-FileSha256Hex -File $runtimeManifestPath) -notin @(
            (Get-Sha256Hex -Bytes $savedManifest), [string]$journal.intended_runtime_manifest_sha256)) {
        throw 'Protected metadata changed outside the pending relocation transaction; automatic recovery is unsafe.'
    }
    $script:recoveredOldRepository = $oldRepository
    $script:recoveredOldRecovery = $oldRecovery
    $script:recoveredNewRepository = $pendingNew
    $script:recoveredNewRecovery = $pendingRecovery
    $script:planId = [string]$journal.plan_id
    $script:previousConfigGeneration = [long]$journal.previous_config_generation
    $script:newConfigGeneration = [long]$journal.config_generation
    # The recovery tools on the backup drive have to be put back too, and only this journal holds their originals, so
    # without the drive nothing is changed and the journal stays. Windows may have given the drive yet another letter.
    $recoveryOnDrive = $null
    $roots = @([IO.Path]::GetPathRoot($pendingRecovery), [IO.Path]::GetPathRoot($oldRecovery)) + @(
        [IO.DriveInfo]::GetDrives() |
            Where-Object { $_.DriveType -in @([IO.DriveType]::Fixed, [IO.DriveType]::Removable) } |
            ForEach-Object { $_.Name })
    foreach ($root in $roots) {
        $directory = [IO.Path]::Combine($root, $oldRecovery.Substring(3))
        if ((Test-DestinationPresent -Destination $directory -StorageMode $localNtfsMode `
                -VolumeSerial ([string]$journal.destination_volume_serial)) -and [IO.Directory]::Exists($directory)) {
            $recoveryOnDrive = $directory
            break
        }
    }
    if ($null -eq $recoveryOnDrive) {
        throw "Nothing was repaired: the drive that holds your backups isn't connected. Connect it, then choose Repair again. If the drive is lost or broken, remove Rewindle from Windows Settings (Apps, Installed apps), answer y when it asks whether to remove it anyway, then run Setup again to start new backups on another drive."
    }
    if ((Get-FileSha256Hex -File $configPath) -ne $savedConfigHash) { Set-AtomicFileBytes -Target $configPath -Bytes $savedConfig }
    if ((Get-FileSha256Hex -File $runtimeManifestPath) -ne (Get-Sha256Hex -Bytes $savedManifest)) {
        Set-AtomicFileBytes -Target $runtimeManifestPath -Bytes $savedManifest
    }
    if ($null -ne $journal.original_repository_record_base64) {
        [byte[]]$savedRecord = [Convert]::FromBase64String([string]$journal.original_repository_record_base64)
        if ([IO.File]::Exists($repositoryRecordPath) -and
            (Get-FileSha256Hex -File $repositoryRecordPath) -ceq [string]$journal.intended_repository_record_sha256) {
            Set-RepositoryRecordBytes -Bytes $savedRecord
        }
    }
    $recordedKeys = $journal.PSObject.Properties['recovery_keys']
    $savedConfigJson = [Text.UTF8Encoding]::new($false, $true).GetString($savedConfig) | ConvertFrom-Json
    if ($null -ne $recordedKeys -and $null -ne $savedConfigJson.PSObject.Properties['recovery_key_file']) {
        Restore-RecoveryKeyLocations -Keys @($recordedKeys.Value) `
            -RecoveryKey ([string]$savedConfigJson.recovery_key_file) -From $pendingNew
    }
    Restore-ReboundBundle -Directory $recoveryOnDrive -ConfigBytes $savedBundleConfig -ManifestBytes $savedBundleManifest `
        -IntendedConfigSha256 ([string]$journal.intended_bundle_config_sha256) `
        -IntendedManifestSha256 ([string]$journal.intended_bundle_manifest_sha256)
}

function Repair-PendingRelocation {
    if (-not [IO.File]::Exists($journalPath)) {
        if ([IO.Directory]::Exists($journalPath)) { throw 'The pending relocation journal path is a directory.' }
        return $false
    }
    [void](Assert-NormalFile -File $journalPath)
    Assert-ResultAcl -Path $journalPath -UserSid $currentSid
    $loaded = Read-JsonObject -File $journalPath
    $journal = $loaded.Json
    if ([string](Get-JournalProperty -Journal $journal -Name 'state') -ceq 'rebinding') {
        Repair-PendingRebind -Journal $journal
        [IO.File]::Delete($journalPath)
        return $true
    }
    foreach ($name in @(
        'schema_version','action','request_nonce','request_digest','request_user_sid','expected_config_sha256',
        'plan_id','previous_config_generation','config_generation','destination_volume_serial',
        'source_storage_mode','destination_storage_mode','drivefs_my_drive_root','drivefs_cache_directory',
        'repository_manifest_sha256','repository_file_count','repository_bytes',
        'old_repository','new_repository','old_recovery_tools','new_recovery_tools','repository_stage','recovery_stage',
        'destination_initially_existed','recovery_initially_existed','original_config_base64',
        'destination_original_sddl','recovery_original_sddl',
        'destination_original_attributes','recovery_original_attributes',
        'original_runtime_manifest_base64','intended_config_sha256','intended_runtime_manifest_sha256','state'
    )) { [void](Get-JournalProperty -Journal $journal -Name $name) }
    if ($journal.schema_version -ne 1 -or [string]$journal.action -cne 'relocate' -or
        [string]$journal.request_nonce -cnotmatch '^[0-9a-f]{64}$' -or
        [string]$journal.request_digest -cnotmatch '^[0-9a-f]{64}$' -or
        [string]$journal.expected_config_sha256 -cnotmatch '^[0-9a-f]{64}$' -or
        [string]$journal.intended_config_sha256 -cnotmatch '^[0-9a-f]{64}$' -or
        [string]$journal.intended_runtime_manifest_sha256 -cnotmatch '^[0-9a-f]{64}$' -or
        [string]$journal.repository_manifest_sha256 -cnotmatch '^[0-9a-f]{64}$' -or
        [string]$journal.source_storage_mode -notin @($localNtfsMode, $driveFsMode) -or
        [string]$journal.destination_storage_mode -notin @($localNtfsMode, $driveFsMode) -or
        [long]$journal.repository_file_count -le 0 -or [long]$journal.repository_bytes -lt 0 -or
        [string]$journal.destination_volume_serial -cnotmatch '^[0-9A-Fa-f]{8}$' -or
        [string]$journal.state -notin @('copying','verifying','prepared','repository_promoted','recovery_promoted','config_published','manifest_published','committed','discarding')) {
        throw 'Pending relocation journal has an invalid protocol header.'
    }
    if (-not [string]::Equals([string]$journal.request_user_sid, $currentSid, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Pending relocation journal belongs to another Windows user.'
    }
    $oldRepository = Get-CanonicalLocalPath -Value ([string]$journal.old_repository)
    $pendingNew = Get-CanonicalLocalPath -Value ([string]$journal.new_repository)
    $oldRecovery = Get-CanonicalLocalPath -Value ([string]$journal.old_recovery_tools)
    $pendingRecovery = Get-CanonicalLocalPath -Value ([string]$journal.new_recovery_tools)
    $pendingParent = Get-CanonicalLocalPath -Value (Split-Path -Parent $pendingNew)
    $script:recoveredOldRepository = $oldRepository
    $script:recoveredOldRecovery = $oldRecovery
    $script:recoveredNewRepository = $pendingNew
    $script:recoveredNewRecovery = $pendingRecovery
    $pendingStorageMode = [string]$journal.destination_storage_mode
    $oldStorageMode = [string]$journal.source_storage_mode
    $expectedOldRecovery = if ($oldStorageMode -eq $driveFsMode) {
        $driveFsRecoveryRoot
    } else {
        Get-CanonicalLocalPath -Value ([IO.Path]::Combine((Split-Path -Parent $oldRepository), 'RecoveryTools'))
    }
    # [IO.Path]::Combine, not Join-Path: Join-Path fails when the destination's drive letter is gone.
    $expectedPendingRecovery = if ($pendingStorageMode -eq $driveFsMode) {
        $driveFsRecoveryRoot
    } else {
        Get-CanonicalLocalPath -Value ([IO.Path]::Combine($pendingParent, 'RecoveryTools'))
    }
    $expectedRepositoryStage = Get-CanonicalLocalPath -Value ([IO.Path]::Combine($pendingParent, ".restic-repository-$($journal.request_nonce).staging"))
    $expectedRecoveryParent = Get-CanonicalLocalPath -Value (Split-Path -Parent $expectedPendingRecovery)
    $expectedRecoveryStage = Get-CanonicalLocalPath -Value ([IO.Path]::Combine($expectedRecoveryParent, ".restic-recovery-$($journal.request_nonce).staging"))
    if (-not (Test-PathEqual -Left $oldRecovery -Right $expectedOldRecovery) -or
        -not (Test-PathEqual -Left $pendingRecovery -Right $expectedPendingRecovery) -or
        -not (Test-PathEqual -Left (Get-CanonicalLocalPath -Value ([string]$journal.repository_stage)) -Right $expectedRepositoryStage) -or
        -not (Test-PathEqual -Left (Get-CanonicalLocalPath -Value ([string]$journal.recovery_stage)) -Right $expectedRecoveryStage) -or
        (Test-PathEqual -Left (Split-Path -Parent $oldRepository) -Right $pendingParent) -or
        (Test-PathEqual -Left $oldRecovery -Right $pendingRecovery)) {
        throw 'Pending relocation journal paths are not the exact v1 repository/recovery/staging layout.'
    }
    if ($pendingStorageMode -eq $driveFsMode) {
        if (-not (Test-PathEqual -Left ([string]$journal.drivefs_my_drive_root) -Right $expectedDriveFsRoot) -or
            -not (Test-PathEqual -Left ([string]$journal.drivefs_cache_directory) -Right $expectedDriveFsCache) -or
            -not (Test-IsWithin -Candidate $pendingNew -Parent $expectedDriveFsRoot) -or
            [bool]$journal.destination_initially_existed) {
            throw 'Pending relocation journal has invalid DriveFS bindings.'
        }
    }
    elseif ($null -ne $journal.drivefs_my_drive_root -or $null -ne $journal.drivefs_cache_directory) {
        throw 'Pending local relocation journal unexpectedly contains DriveFS bindings.'
    }
    $expectedPendingDigest = Get-RequestDigest -Sid $currentSid -CurrentRepository $oldRepository `
        -Destination $pendingNew -ConfigSha256 ([string]$journal.expected_config_sha256) -Nonce ([string]$journal.request_nonce)
    if (-not [string]::Equals($expectedPendingDigest, [string]$journal.request_digest, [StringComparison]::Ordinal)) {
        throw 'Pending relocation journal request binding is invalid.'
    }
    try {
        [byte[]]$savedConfig = [Convert]::FromBase64String([string]$journal.original_config_base64)
        [byte[]]$savedManifest = [Convert]::FromBase64String([string]$journal.original_runtime_manifest_base64)
    }
    catch { throw 'Pending relocation journal contains invalid original metadata.' }
    $savedConfigHash = Get-Sha256Hex -Bytes $savedConfig
    $savedManifestHash = Get-Sha256Hex -Bytes $savedManifest
    if ($savedConfigHash -ne [string]$journal.expected_config_sha256) {
        throw 'Pending relocation journal original configuration hash is invalid.'
    }
    $savedConfigJson = [Text.UTF8Encoding]::new($false, $true).GetString($savedConfig) | ConvertFrom-Json
    if (-not (Test-PathEqual -Left (Get-CanonicalLocalPath -Value ([string]$savedConfigJson.repository)) -Right $oldRepository) -or
        -not (Test-PathEqual -Left (Get-CanonicalLocalPath -Value ([string]$savedConfigJson.recovery_tools_directory)) -Right $oldRecovery)) {
        throw 'Pending relocation journal original configuration does not bind the retained repository.'
    }
    $savedStorage = Get-ConfiguredStorageBinding -Configuration $savedConfigJson `
        -Repository $oldRepository -RecoveryTools $oldRecovery
    if (-not [string]::Equals($savedStorage.Mode, $oldStorageMode, [StringComparison]::Ordinal)) {
        throw 'Pending relocation journal source storage mode does not match its original configuration.'
    }
    $savedPlan = Get-ValidatedPlanSchema -Configuration $savedConfigJson
    if (-not [string]::Equals($savedPlan.PlanId, [string]$journal.plan_id, [StringComparison]::Ordinal) -or
        $savedPlan.ConfigGeneration -eq [long]::MaxValue -or
        $savedPlan.ConfigGeneration -ne [long]$journal.previous_config_generation -or
        [long]$journal.config_generation -ne ($savedPlan.ConfigGeneration + 1)) {
        throw 'Pending relocation journal plan identity or generation transition is invalid.'
    }
    $script:planId = $savedPlan.PlanId
    $script:previousConfigGeneration = $savedPlan.ConfigGeneration
    $script:newConfigGeneration = [long]$journal.config_generation
    $savedManifestJson = [Text.UTF8Encoding]::new($false, $true).GetString($savedManifest) | ConvertFrom-Json
    $configRecords = @($savedManifestJson.files | Where-Object {
        [string]::Equals([string]$_.relative_path, 'backup-config.json', [StringComparison]::OrdinalIgnoreCase)
    })
    if ($configRecords.Count -ne 1 -or [string]$configRecords[0].sha256 -ne $savedConfigHash -or
        [long]$configRecords[0].bytes -ne $savedConfig.Length) {
        throw 'Pending relocation journal original runtime manifest does not bind its configuration.'
    }
    $currentConfigHash = Get-FileSha256Hex -File $configPath
    $currentManifestHash = Get-FileSha256Hex -File $runtimeManifestPath
    if ($currentConfigHash -notin @($savedConfigHash, [string]$journal.intended_config_sha256) -or
        $currentManifestHash -notin @($savedManifestHash, [string]$journal.intended_runtime_manifest_sha256)) {
        throw 'Protected metadata changed outside the pending relocation transaction; automatic recovery is unsafe.'
    }
    # Journals from managers that did not rewrite repository.json have no record fields; then
    # the record was never touched and stays as it is.
    $savedRecord = $null
    $savedRecordHash = $null
    $currentRecordHash = $null
    $savedRecordProperty = $journal.PSObject.Properties['original_repository_record_base64']
    if ($null -ne $savedRecordProperty -and $null -ne $savedRecordProperty.Value) {
        # These checks stop Repair before it changes anything, and trying again gives the same
        # answer, so the person is told what is safe and where to get help.
        $askForHelp = "It stopped before changing anything, and your backups were not touched. Choose Save problem report in Settings and ask for help; don't delete anything in the backup location."
        $damagedNotes = "Rewindle's record of the unfinished move is damaged, so it can't repair the move by itself. $askForHelp"
        try {
            [byte[]]$savedRecord = [Convert]::FromBase64String([string]$savedRecordProperty.Value)
            $savedRecordJson = [Text.UTF8Encoding]::new($false, $true).GetString($savedRecord) | ConvertFrom-Json
        }
        catch { throw $damagedNotes }
        if ($null -eq $savedRecordJson -or $savedRecordJson -isnot [Management.Automation.PSCustomObject] -or
            $null -eq $savedRecordJson.PSObject.Properties['schema_version'] -or $savedRecordJson.schema_version -ne 1) {
            throw $damagedNotes
        }
        $savedRecordHash = Get-Sha256Hex -Bytes $savedRecord
        $intendedRecordHash = $null
        $intendedRecordProperty = $journal.PSObject.Properties['intended_repository_record_sha256']
        if ($null -ne $intendedRecordProperty -and $null -ne $intendedRecordProperty.Value) {
            $intendedRecordHash = [string]$intendedRecordProperty.Value
            if ($intendedRecordHash -cnotmatch '^[0-9a-f]{64}$') { throw $damagedNotes }
        }
        if (-not [IO.File]::Exists($repositoryRecordPath)) {
            throw "Rewindle's record of your backup location is missing, so it can't repair the move by itself. $askForHelp"
        }
        [void](Assert-NormalFile -File $repositoryRecordPath)
        $currentRecordHash = Get-FileSha256Hex -File $repositoryRecordPath
        if ($currentRecordHash -cne $savedRecordHash -and
            ($null -eq $intendedRecordHash -or $currentRecordHash -cne $intendedRecordHash)) {
            throw "Rewindle's record of your backup location changed while the move was stopped, so it can't repair the move by itself. $askForHelp"
        }
    }

    # Restore known originals first while run.lock is held. Until the journal is
    # deleted, the Python loader still refuses to start any backup.
    if ($currentConfigHash -ne $savedConfigHash) { Set-AtomicFileBytes -Target $configPath -Bytes $savedConfig }
    if ($currentManifestHash -ne $savedManifestHash) { Set-AtomicFileBytes -Target $runtimeManifestPath -Bytes $savedManifest }
    if ($null -ne $savedRecord -and $currentRecordHash -cne $savedRecordHash) {
        Set-RepositoryRecordBytes -Bytes $savedRecord
    }
    $recordedKeys = $journal.PSObject.Properties['recovery_keys']
    if ($null -ne $recordedKeys -and $null -ne $savedConfigJson.PSObject.Properties['recovery_key_file']) {
        Restore-RecoveryKeyLocations -Keys @($recordedKeys.Value) `
            -RecoveryKey ([string]$savedConfigJson.recovery_key_file) -From $pendingNew
    }

    $savedCanonicalCurrent = $canonicalCurrent
    $savedCanonicalHash = $canonicalConfigHash
    try {
        $script:canonicalCurrent = $oldRepository
        $script:canonicalConfigHash = $savedConfigHash
        $validatedOld = Get-ValidatedConfiguration
        [void](Get-ValidatedRuntimeManifest)
    }
    finally {
        $script:canonicalCurrent = $savedCanonicalCurrent
        $script:canonicalConfigHash = $savedCanonicalHash
    }
    [void](Get-ValidatedRecoveryBundle -Directory $oldRecovery -ExpectedRepository $oldRepository -ExpectedPlan $validatedOld)
    # Repair only reads with Restic, so it takes no lock: a move cut off during its check leaves the check's lock in the
    # copy, which nothing else clears, and the copy is only about to be removed.
    $oldIdentity = Get-ResticIdentity -Validated $validatedOld -Repository $oldRepository -NoLock
    $pendingJson = ($savedConfigJson | ConvertTo-Json -Depth 30 | ConvertFrom-Json)
    $pendingJson.repository = $pendingNew
    $pendingJson.repository_volume_serial = ([string]$journal.destination_volume_serial).ToUpperInvariant()
    $pendingJson.recovery_tools_directory = $pendingRecovery
    $pendingJson.config_generation = [long]$journal.config_generation
    Set-JsonProperty -Object $pendingJson -Name 'repository_storage_mode' -Value $pendingStorageMode
    if ($null -ne $pendingJson.PSObject.Properties['repository_drivefs_root']) {
        $pendingJson.PSObject.Properties.Remove('repository_drivefs_root')
    }
    if ($pendingStorageMode -eq $driveFsMode) {
        Set-JsonProperty -Object $pendingJson -Name 'drivefs_my_drive_root' -Value $expectedDriveFsRoot
        Set-JsonProperty -Object $pendingJson -Name 'drivefs_cache_directory' -Value $expectedDriveFsCache
    }
    else {
        foreach ($name in @('drivefs_my_drive_root','drivefs_cache_directory')) {
            if ($null -ne $pendingJson.PSObject.Properties[$name]) {
                $pendingJson.PSObject.Properties.Remove($name)
            }
        }
    }
    $expectedPendingPlan = [pscustomobject]@{
        Json = $pendingJson
        PlanId = $validatedOld.PlanId
        ConfigGeneration = [long]$journal.config_generation
        CloudPlaceholderPolicy = $validatedOld.CloudPlaceholderPolicy
        Sources = $validatedOld.Sources
        IdentityMap = $validatedOld.IdentityMap
        StorageMode = $pendingStorageMode
        DriveFsRoot = if ($pendingStorageMode -eq $driveFsMode) { $expectedDriveFsRoot } else { $null }
        DriveFsCache = if ($pendingStorageMode -eq $driveFsMode) { $expectedDriveFsCache } else { $null }
    }

    # Nothing on a destination that has gone is read, changed or recreated; the old location is put back all the same.
    $destinationPresent = Test-DestinationPresent -Destination $pendingNew -StorageMode $pendingStorageMode `
        -VolumeSerial ([string]$journal.destination_volume_serial)
    $destinationRoot = [IO.Path]::GetPathRoot($pendingNew)
    $reachable = {
        param([string]$Path)
        return $destinationPresent -or -not (Test-PathEqual -Left ([IO.Path]::GetPathRoot($Path)) -Right $destinationRoot)
    }
    $ownFolders = @($expectedRepositoryStage, $expectedRecoveryStage, $pendingNew, $pendingRecovery)
    $candidatePins = @{}
    if ([string]$journal.state -ceq 'discarding') {
        # An earlier Repair or rollback checked these folders and began removing them, so they are not checked again (a
        # partly removed copy would fail): each goes while it is still the folder recorded.
        $discardProperty = $journal.PSObject.Properties['discard']
        if ($null -eq $discardProperty) { throw 'Pending relocation journal is missing: discard' }
        $discard = @($discardProperty.Value)
        foreach ($record in $discard) {
            $recordedPath = Get-CanonicalLocalPath -Value ([string]$record.path)
            if (@($ownFolders | Where-Object { Test-PathEqual -Left $_ -Right $recordedPath }).Count -eq 0 -or
                [string]$record.volume_serial -cnotmatch '^[0-9A-F]{8}$' -or
                [string]$record.file_id -cnotmatch '^[0-9A-F]{16}$') {
                throw 'Pending relocation journal lists a folder to remove that is not one of its own.'
            }
        }
    }
    else {
        $repoStageExists = (& $reachable $expectedRepositoryStage) -and
            (Test-Path -LiteralPath $expectedRepositoryStage -PathType Container)
        $recoveryStageExists = (& $reachable $expectedRecoveryStage) -and
            (Test-Path -LiteralPath $expectedRecoveryStage -PathType Container)
        $newExists = (& $reachable $pendingNew) -and (Test-Path -LiteralPath $pendingNew -PathType Container)
        $newRecoveryExists = (& $reachable $pendingRecovery) -and (Test-Path -LiteralPath $pendingRecovery -PathType Container)
        # The picked folder, still or again empty, is not a copy: nothing to check, and it stays.
        if ($newExists -and [bool]$journal.destination_initially_existed -and
            @(Get-ChildItem -LiteralPath $pendingNew -Force).Count -eq 0) { $newExists = $false }
        if ($newRecoveryExists -and [bool]$journal.recovery_initially_existed -and
            @(Get-ChildItem -LiteralPath $pendingRecovery -Force).Count -eq 0) { $newRecoveryExists = $false }
        $repoPromotedByState = [string]$journal.state -in @(
            'repository_promoted','recovery_promoted','config_published','manifest_published','committed'
        )
        $recoveryPromotedByState = [string]$journal.state -in @(
            'recovery_promoted','config_published','manifest_published','committed'
        )
        $repoOwned = $repoPromotedByState -or ([string]$journal.state -eq 'prepared' -and -not $repoStageExists)
        $recoveryOwned = $recoveryPromotedByState -or
            ([string]$journal.state -eq 'repository_promoted' -and -not $recoveryStageExists)
        $candidates = [Collections.Generic.List[object]]::new()
        if ($repoStageExists) { $candidates.Add([pscustomobject]@{ Path = $expectedRepositoryStage; Kind = 'repository' }) }
        if ($repoOwned -and $newExists) { $candidates.Add([pscustomobject]@{ Path = $pendingNew; Kind = 'repository' }) }
        if ($recoveryStageExists) { $candidates.Add([pscustomobject]@{ Path = $expectedRecoveryStage; Kind = 'recovery' }) }
        if ($recoveryOwned -and $newRecoveryExists) { $candidates.Add([pscustomobject]@{ Path = $pendingRecovery; Kind = 'recovery' }) }
        foreach ($candidate in $candidates) {
            if (-not (Test-Path -LiteralPath $candidate.Path)) { continue }
            # Held from its first check until just before its removal, which then proves by file ID that it is the same
            # folder, so what is checked here is what goes.
            $candidatePin = Open-PinnedDirectory -Path $candidate.Path
            $script:repairPins.Add($candidatePin)
            $candidatePins[$candidate.Path] = $candidatePin
            $isDriveFsRepositoryCandidate = $candidate.Kind -eq 'repository' -and
                $pendingStorageMode -eq $driveFsMode
            if ($isDriveFsRepositoryCandidate) {
                Assert-NormalDirectoryChain -Directory $candidate.Path
            }
            else {
                Assert-ProtectedTreeAcl -Path $candidate.Path
            }
            $ownershipMarker = Join-Path $candidate.Path '.relocation-owner.json'
            if ([string]$journal.state -eq 'copying' -and
                ((Test-PathEqual -Left $candidate.Path -Right $expectedRepositoryStage) -or
                 (Test-PathEqual -Left $candidate.Path -Right $expectedRecoveryStage))) {
                # In copying state, an exact protected nonce stage may be empty or
                # partial if power failed between directory creation and its marker.
                # Exact journal path + protected ACL is the ownership proof for
                # NTFS. DriveFS cannot enforce that ACL and therefore requires its
                # nonce-bound marker even in the copying state.
                if ($isDriveFsRepositoryCandidate -and
                    -not (Test-Path -LiteralPath $ownershipMarker -PathType Leaf)) {
                    throw 'Unmarked DriveFS staging cannot be removed automatically.'
                }
                if (Test-Path -LiteralPath $ownershipMarker -PathType Leaf) {
                    Assert-StageOwnershipMarker -Directory $candidate.Path -Journal $journal
                }
            }
            elseif (Test-Path -LiteralPath $ownershipMarker -PathType Leaf) {
                Assert-StageOwnershipMarker -Directory $candidate.Path -Journal $journal
            }
            elseif ($candidate.Kind -eq 'repository') {
                $candidateIdentity = Get-ResticIdentity -Validated $validatedOld -Repository $candidate.Path -NoLock
                Assert-ResticIdentityEqual -Expected $oldIdentity -Actual $candidateIdentity
                $candidateInventory = Get-TreeInventory -Root $candidate.Path `
                    -ResticLayout (Get-StageLayoutPolicy -StorageMode $pendingStorageMode) -OnHashed {
                    param($Done, $Total)
                    Write-VerificationProgress -Stage activating -Message 'Checking the unfinished copy before removing it' `
                        -From 5 -To 90 -Done $Done -Total $Total
                }
                if ($candidateInventory.Records.Count -ne [long]$journal.repository_file_count -or
                    $candidateInventory.Bytes -ne [long]$journal.repository_bytes -or
                    -not [string]::Equals(
                        $candidateInventory.ManifestSha256,
                        [string]$journal.repository_manifest_sha256,
                        [StringComparison]::Ordinal
                    )) {
                    throw 'Pending relocation repository does not match its commit manifest.'
                }
            }
            else {
                [void](Get-ValidatedRecoveryBundle -Directory $candidate.Path -ExpectedRepository $pendingNew `
                    -ExpectedPlan $expectedPendingPlan)
            }
        }
        # Recorded before anything goes, so a removal that a locked file, a power cut or a restart stops part-way is
        # finished by the next Repair.
        $discard = @($candidatePins.Values | ForEach-Object { New-FolderRecord -Path $_.Path -Identity $_ })
        Set-JsonProperty -Object $journal -Name 'discard' -Value $discard
        Set-JsonProperty -Object $journal -Name 'state' -Value 'discarding'
        Set-JsonProperty -Object $journal -Name 'updated_utc' -Value ([DateTime]::UtcNow.ToString('o'))
        Write-AtomicJson -Path $journalPath -Value $journal -Kind Protected
    }
    foreach ($candidatePin in $candidatePins.Values) { Close-PinnedDirectory -Pin $candidatePin }
    $leftover = if ($destinationPresent) { $null } else { $pendingParent }
    foreach ($record in $discard) {
        if ((& $reachable ([string]$record.path)) -and (Remove-DiscardedFolder -Record $record)) {
            $leftover = [string]$record.path
        }
    }
    if ([bool]$journal.destination_initially_existed -and (& $reachable $pendingNew) -and
        -not (Test-Path -LiteralPath $pendingNew)) {
        Restore-EmptyDirectorySecurity -Path $pendingNew -Sddl ([string]$journal.destination_original_sddl) `
            -Attributes ([int]$journal.destination_original_attributes)
    }
    if ([bool]$journal.recovery_initially_existed -and (& $reachable $pendingRecovery) -and
        -not (Test-Path -LiteralPath $pendingRecovery)) {
        Restore-EmptyDirectorySecurity -Path $pendingRecovery -Sddl ([string]$journal.recovery_original_sddl) `
            -Attributes ([int]$journal.recovery_original_attributes)
    }
    $retiredProperty = $journal.PSObject.Properties['retired_recovery_tools']
    if ($null -ne $retiredProperty -and $null -ne $retiredProperty.Value) {
        $retired = Get-CanonicalLocalPath -Value ([string]$retiredProperty.Value.path)
        if (-not (Test-PathEqual -Left $pendingRecovery -Right $driveFsRecoveryRoot) -or
            -not (Test-PathEqual -Left $retired -Right "$pendingRecovery.retired-$($journal.request_nonce)")) {
            throw 'Pending relocation journal names unexpected set-aside recovery tools.'
        }
        Restore-RetiredRecoveryTools -Retired $retired -Record $retiredProperty.Value -Recovery $pendingRecovery
    }
    $script:leftoverFolder = $leftover
    [IO.File]::Delete($journalPath)
    return $true
}

function Test-BackupDriveRelettered {
    # Whether the new location is the current backup folder itself, on the same drive, which Windows now shows under
    # another letter: the same path apart from the letter, the configured volume serial at the new letter and not at the
    # old one. Nothing then needs copying; the settings only have to name the new letter.
    param([object]$Configuration)
    $serial = $Configuration.PSObject.Properties['repository_volume_serial']
    if ($null -eq $serial -or [string]$serial.Value -notmatch '^[0-9A-Fa-f]{8}$' -or
        (Get-StorageModeForPath -Repository $canonicalCurrent) -ne $localNtfsMode -or
        (Get-StorageModeForPath -Repository $canonicalNew) -ne $localNtfsMode -or
        -not (Test-PathEqual -Left $canonicalCurrent.Substring(2) -Right $canonicalNew.Substring(2))) {
        return $false
    }
    return (Test-DestinationPresent -Destination $canonicalNew -StorageMode $localNtfsMode -VolumeSerial ([string]$serial.Value)) -and
        -not (Test-DestinationPresent -Destination $canonicalCurrent -StorageMode $localNtfsMode -VolumeSerial ([string]$serial.Value))
}

function Get-ReletteredBackupDrive {
    # The letter the backup drive had ('D:') when Windows now shows that drive, known by its serial number, under another
    # one; otherwise ''. An unfinished change recorded its paths under the old letter, so only there can it be finished.
    try {
        $configuration = (Read-JsonObject -File $configPath).Json
        $repository = Get-CanonicalLocalPath -Value ([string]$configuration.repository)
        $serial = [string]$configuration.repository_volume_serial
        if ($serial -notmatch '^[0-9A-Fa-f]{8}$' -or (Get-StorageModeForPath -Repository $repository) -ne $localNtfsMode -or
            (Test-DestinationPresent -Destination $repository -StorageMode $localNtfsMode -VolumeSerial $serial)) { return '' }
        foreach ($drive in [IO.DriveInfo]::GetDrives()) {
            if ($drive.DriveType -in @([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -and
                (Test-DestinationPresent -Destination $drive.Name -StorageMode $localNtfsMode -VolumeSerial $serial)) {
                return $repository.Substring(0, 2)
            }
        }
    }
    catch { }
    return ''
}

function Assert-BackupDrivePresent {
    # A move reads the current backup folder. When its drive is gone, say what can be done instead of failing on a path.
    param([object]$Configuration)
    $serial = $Configuration.PSObject.Properties['repository_volume_serial']
    if ($null -eq $serial -or [string]$serial.Value -notmatch '^[0-9A-Fa-f]{8}$' -or
        (Get-StorageModeForPath -Repository $canonicalCurrent) -ne $localNtfsMode) { return }
    if (-not (Test-DestinationPresent -Destination $canonicalCurrent -StorageMode $localNtfsMode -VolumeSerial ([string]$serial.Value))) {
        $letter = $canonicalCurrent.Substring(0, 2)
        throw "Nothing was changed: the drive that holds your backups ($letter) isn't connected. Connect it and try again. If Windows gave it a new letter, choose Change location and pick your backup folder on it. If the drive is lost or broken, uninstall Rewindle and run Setup again to start new backups on another drive."
    }
}

function Assert-PublishedConfiguration {
    param(
        [string]$ExpectedRepository,
        [string]$ExpectedRecovery,
        [string]$ExpectedVolume,
        [pscustomobject]$ExpectedPlan
    )
    $published = (Read-JsonObject -File $configPath).Json
    if (-not (Test-PathEqual -Left (Get-CanonicalLocalPath -Value ([string]$published.repository)) -Right $ExpectedRepository) -or
        -not (Test-PathEqual -Left (Get-CanonicalLocalPath -Value ([string]$published.recovery_tools_directory)) -Right $ExpectedRecovery) -or
        -not [string]::Equals([string]$published.repository_volume_serial, $ExpectedVolume, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Published protected repository configuration differs from the staged transaction.'
    }
    $publishedStorage = Get-ConfiguredStorageBinding -Configuration $published `
        -Repository $ExpectedRepository -RecoveryTools $ExpectedRecovery
    if (-not [string]::Equals($publishedStorage.Mode, $ExpectedPlan.StorageMode, [StringComparison]::Ordinal) -or
        ($publishedStorage.Mode -eq $driveFsMode -and
         (-not (Test-PathEqual -Left $publishedStorage.DriveFsRoot -Right $ExpectedPlan.DriveFsRoot) -or
          -not (Test-PathEqual -Left $publishedStorage.DriveFsCache -Right $ExpectedPlan.DriveFsCache)))) {
        throw 'Published repository storage binding differs from the staged transaction.'
    }
    # A move never changes whether the backups have a password.
    if ((Get-RepositoryAccess -Configuration $published) -cne (Get-RepositoryAccess -Configuration $ExpectedPlan.Json)) {
        throw 'Published repository_access differs from the staged transaction.'
    }
    $publishedPlan = Get-ValidatedPlanSchema -Configuration $published
    if (-not [string]::Equals($publishedPlan.PlanId, $ExpectedPlan.PlanId, [StringComparison]::Ordinal) -or
        $publishedPlan.ConfigGeneration -ne [long]$ExpectedPlan.ConfigGeneration -or
        -not [string]::Equals(
            $publishedPlan.CloudPlaceholderPolicy,
            $ExpectedPlan.CloudPlaceholderPolicy,
            [StringComparison]::Ordinal
        )) {
        throw 'Published protected plan identity or generation differs from the staged transaction.'
    }
    Assert-SourceListsEqual -Expected $ExpectedPlan.Sources -Actual @($published.sources) `
        -Message 'Published protected sources differ from the staged transaction.'
    $publishedIdentities = Get-ValidatedSourceIdentityMap -Configuration $published -Sources $ExpectedPlan.Sources
    Assert-SourceIdentityMapsEqual -Expected $ExpectedPlan.IdentityMap -Actual $publishedIdentities.Map `
        -Message 'Published protected source identities differ from the staged transaction.'
    Assert-JsonPropertyEqual -Expected $ExpectedPlan.Json -Actual $published -Name 'topology_paths' `
        -Message 'Published protected topology paths differ from the staged transaction.'
}

try {
    if (-not [Environment]::Is64BitOperatingSystem -or -not [Environment]::Is64BitProcess) {
        throw 'Repository relocation requires 64-bit Windows PowerShell.'
    }
    if ($isTestMode) {
        if (Test-Administrator) { throw 'Disposable repository-manager tests must run without an elevated token.' }
    }
    elseif (-not (Test-Administrator)) {
        throw 'Repository relocation must be run elevated.'
    }
    if (-not $isTestMode -and ($TestFailAfterPublish -ne 0 -or $TestCrashAfterPublish -ne 0 -or
        $TestCrashDuringCopyAfterFiles -ne 0 -or $TestCrashAfterStageCreation -ne 0 -or
        $TestCrashAfterEmptyDestinationRemoval -ne 0 -or $TestPauseDuringCopyAfterFiles -ne 0 -or
        $TestFailFolderHoldProbe -or $TestAvailableBytes -ne -1)) {
        throw 'Failure and capacity injection are available only for disposable tests.'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $currentSid = $identity.User.Value
    if ([string]::IsNullOrWhiteSpace($ExpectedUserSid) -or
        -not [string]::Equals($ExpectedUserSid, $currentSid, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Approve elevation with the same Windows account that requested repository relocation.'
    }
    if ($RequestNonce -cnotmatch '^[0-9a-f]{64}$' -or $RequestDigest -cnotmatch '^[0-9a-f]{64}$') {
        throw 'Nonce and request digest must be lowercase hexadecimal.'
    }
    $canonicalNonce = $RequestNonce
    $canonicalDigest = $RequestDigest
    if ($Action -eq 'Recover') {
        if ($ExpectedJournalSha256 -cnotmatch '^[0-9a-f]{64}$') {
            throw 'Expected journal SHA-256 must be lowercase hexadecimal.'
        }
        $canonicalJournalHash = $ExpectedJournalSha256
    }
    else {
        if ($ExpectedConfigSha256 -cnotmatch '^[0-9a-f]{64}$') {
            throw 'Expected configuration SHA-256 must be lowercase hexadecimal.'
        }
        $canonicalConfigHash = $ExpectedConfigSha256
        $canonicalCurrent = Get-CanonicalLocalPath -Value $ExpectedCurrentRepository
        $canonicalNew = Get-CanonicalLocalPath -Value $NewRepository
        if (Test-PathEqual -Left $canonicalCurrent -Right $canonicalNew) {
            throw 'The new repository must differ from the current repository.'
        }
    }
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        throw 'Repository relocation must run as an installed script, not dot-sourced.'
    }
    $actualScript = [IO.Path]::GetFullPath($PSCommandPath)
    $expectedScript = Join-Path $installRoot 'Manage-Repository.ps1'
    if (-not (Test-PathEqual -Left $actualScript -Right $expectedScript)) {
        throw "Refusing to relocate a repository outside the protected installation: $actualScript"
    }
    foreach ($directory in @($installRoot, $stateRoot)) { Assert-NormalDirectoryChain -Directory $directory }
    [void](Assert-NormalFile -File $actualScript)
    Initialize-ResultChannel
    Write-Progress -Stage preflight -Message $(if ($Action -eq 'Recover') {
        'Validating the pending protected relocation journal.'
    } else { 'Validating the protected repository and destination.' }) -Percent 1 -Cancellable $false

    $lockStream = Enter-RunLock -File $lockPath
    # Copying and checking the backups can take hours, and the person may walk away: Windows is asked not to sleep on its
    # own (ES_CONTINUOUS with ES_SYSTEM_REQUIRED). The request belongs to this thread, so it ends with the manager.
    [void](Get-RepositoryNativeMethods)::SetThreadExecutionState([uint32]2147483649)
    $credentialRotationJournal = Join-Path $stateRoot 'credential-rotation.journal.json'
    if ([IO.File]::Exists($credentialRotationJournal) -or [IO.Directory]::Exists($credentialRotationJournal)) {
        $oldLetter = Get-ReletteredBackupDrive
        if ($oldLetter) {
            throw "A key change didn't finish, and the drive that holds your backups now has a new letter. In Windows Disk Management, give it the letter $oldLetter again, choose Resume key rotation, then change the location."
        }
        throw 'A pending credential rotation must be recovered before repository relocation.'
    }
    # A move rewrites the configuration a stopped folder change has to put back. Repairing a move restores it, so that
    # stays allowed.
    $sourceUpdateJournal = Join-Path $stateRoot 'source-update.journal.json'
    if ($Action -ne 'Recover' -and
        ([IO.File]::Exists($sourceUpdateJournal) -or [IO.Directory]::Exists($sourceUpdateJournal))) {
        $oldLetter = Get-ReletteredBackupDrive
        if ($oldLetter) {
            throw "A folder change didn't finish, and the drive that holds your backups now has a new letter. In Windows Disk Management, give it the letter $oldLetter again, choose Repair interrupted folder change, then change the location."
        }
        throw 'A folder change didn''t finish. Choose Repair interrupted folder change before moving your backup location.'
    }
    if ($Action -eq 'Recover') {
        if (-not (Test-Path -LiteralPath $journalPath -PathType Leaf)) {
            throw 'No pending repository relocation journal exists.'
        }
        if ((Get-FileSha256Hex -File $journalPath) -ne $canonicalJournalHash) {
            throw 'The pending relocation journal changed after recovery was requested.'
        }
        if (-not (Repair-PendingRelocation)) { throw 'No pending repository relocation was recovered.' }
        $canonicalCurrent = $recoveredOldRepository
        $canonicalNew = $recoveredNewRepository
        Write-Progress -Stage complete -Message 'Pending relocation safely rolled back to the retained old repository.' -Percent 100 -Cancellable $false
        Write-RecoveryResult -Ok $true -ErrorMessage $null
        exit 0
    }
    if ([IO.File]::Exists($journalPath) -or [IO.Directory]::Exists($journalPath)) {
        if (Repair-PendingRelocation) {
            Write-Progress -Stage preflight -Message 'Recovered a pending relocation safely; refresh and retry the request.' -Percent 0 -Cancellable $false
            throw 'A pending repository relocation was safely rolled back to the retained old repository. Refresh and retry.'
        }
    }
    $configuredNow = Read-JsonObject -File $configPath
    if ((Get-Sha256Hex -Bytes $configuredNow.RawBytes) -eq $canonicalConfigHash) {
        if (Test-BackupDriveRelettered -Configuration $configuredNow.Json) {
            # The same folder on the same drive under a new letter. Everything is checked there; then the settings, the
            # recovery tools' copy of them and the record of the location are pointed at it under the journal.
            $validated = Get-ValidatedConfiguration -FoundRepository $canonicalNew
            $planId = $validated.PlanId
            $previousConfigGeneration = [long]$validated.ConfigGeneration
            if ($previousConfigGeneration -eq [long]::MaxValue) {
                throw 'Configured config_generation cannot be incremented because it reached the supported maximum.'
            }
            $newConfigGeneration = $previousConfigGeneration + 1
            $runtime = Get-ValidatedRuntimeManifest
            $repositoryRecord = Get-ValidatedRepositoryRecord
            $sourceStorageMode = $localNtfsMode
            $destinationStorageMode = $localNtfsMode
            $newRecovery = Get-CanonicalLocalPath -Value ([IO.Path]::Combine((Split-Path -Parent $canonicalNew), 'RecoveryTools'))
            Assert-ProtectedTreeAcl -Path $newRecovery
            $recoveryPin = Open-PinnedDirectory -Path $newRecovery
            $bundle = Get-ValidatedRecoveryBundle -Directory $newRecovery -ExpectedRepository $validated.Repository `
                -ExpectedPlan $validated
            # A lock left when the drive was pulled out can only be cleared once the settings name the new letter; the
            # next backup does that.
            $foundIdentity = Get-ResticIdentity -Validated $validated -Repository $canonicalNew -NoLock
            if ($null -ne $repositoryRecord -and
                -not [string]::Equals($repositoryRecord.RepositoryId, $foundIdentity.RepositoryId, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'The folder you chose holds a different set of backups, so nothing was changed.'
            }
            $volumeSerial = [string]$validated.Json.repository_volume_serial
            $liveJson = ([Text.UTF8Encoding]::new($false, $true).GetString($validated.RawBytes) | ConvertFrom-Json)
            $liveJson.repository = $canonicalNew
            $liveJson.recovery_tools_directory = $newRecovery
            $liveJson.config_generation = $newConfigGeneration
            $stagedPlan = [pscustomobject]@{
                Json = $liveJson; PlanId = $validated.PlanId; ConfigGeneration = $newConfigGeneration
                CloudPlaceholderPolicy = $validated.CloudPlaceholderPolicy; Sources = $validated.Sources
                IdentityMap = $validated.IdentityMap; StorageMode = $localNtfsMode
                DriveFsRoot = $null; DriveFsCache = $null
            }
            [byte[]]$newConfigBytes = ConvertTo-Utf8JsonBytes -Value $liveJson
            [byte[]]$newManifestBytes = New-RuntimeManifestBytes -Manifest $runtime.Json -NewConfigBytes $newConfigBytes
            $newBundle = New-RecoveryBundleBytes -Bundle $bundle -Repository $canonicalNew -VolumeSerial $volumeSerial `
                -RecoveryDirectory $newRecovery -ExpectedAfter $stagedPlan
            if ($null -ne $repositoryRecord) {
                $originalRepositoryRecordBytes = $repositoryRecord.RawBytes
                [byte[]]$newRepositoryRecordBytes = New-RelocatedRepositoryRecordBytes -Record $repositoryRecord `
                    -RecoveryManifest $newBundle.Manifest -VolumeSerial $volumeSerial
            }
            $originalConfigBytes = $validated.RawBytes
            $originalManifestBytes = $runtime.RawBytes
            $originalBundleConfigBytes = $bundle.ConfigBytes
            $originalBundleManifestBytes = $bundle.ManifestBytes
            if ((Get-RepositoryAccess -Configuration $validated.Json) -ceq 'password') {
                $recoveryKeys = @(Get-RecoveryKeysNaming -RecoveryKey ([string]$validated.Json.recovery_key_file) `
                    -Repository $validated.Repository)
            }
            $script:journalDocument = [ordered]@{
                schema_version = 1
                action = 'relocate'
                request_nonce = $canonicalNonce
                request_digest = $canonicalDigest
                request_user_sid = $currentSid
                expected_config_sha256 = $canonicalConfigHash
                plan_id = $validated.PlanId
                previous_config_generation = $previousConfigGeneration
                config_generation = $newConfigGeneration
                destination_volume_serial = $volumeSerial
                old_repository = $validated.Repository
                new_repository = $canonicalNew
                old_recovery_tools = $validated.RecoveryTools
                new_recovery_tools = $newRecovery
                original_config_base64 = [Convert]::ToBase64String($originalConfigBytes)
                original_runtime_manifest_base64 = [Convert]::ToBase64String($originalManifestBytes)
                original_bundle_config_base64 = [Convert]::ToBase64String($originalBundleConfigBytes)
                original_bundle_manifest_base64 = [Convert]::ToBase64String($originalBundleManifestBytes)
                intended_config_sha256 = Get-Sha256Hex -Bytes $newConfigBytes
                intended_runtime_manifest_sha256 = Get-Sha256Hex -Bytes $newManifestBytes
                intended_bundle_config_sha256 = Get-Sha256Hex -Bytes $newBundle.ConfigBytes
                intended_bundle_manifest_sha256 = Get-Sha256Hex -Bytes $newBundle.ManifestBytes
                original_repository_record_base64 = if ($null -eq $originalRepositoryRecordBytes) { $null } else {
                    [Convert]::ToBase64String($originalRepositoryRecordBytes)
                }
                intended_repository_record_sha256 = if ($null -eq $newRepositoryRecordBytes) { $null } else {
                    Get-Sha256Hex -Bytes $newRepositoryRecordBytes
                }
                recovery_keys = @($recoveryKeys)
                owner_process_id = $PID
                owner_process_creation_filetime_utc = Get-CurrentProcessCreationFileTime
                state = 'rebinding'
                created_utc = [DateTime]::UtcNow.ToString('o')
                updated_utc = [DateTime]::UtcNow.ToString('o')
            }
            Write-Journal -State rebinding
            Write-Progress -Stage activating -Message 'Pointing Rewindle at your backup folder under its new drive letter.' `
                -Percent 60 -Cancellable $false
            Assert-PinnedDirectory -Pin $recoveryPin
            Set-AtomicFileBytes -Target $bundle.ConfigPath -Bytes $newBundle.ConfigBytes
            Set-AtomicFileBytes -Target $bundle.ManifestPath -Bytes $newBundle.ManifestBytes
            Assert-InjectionAllowed -Point 2
            Set-AtomicFileBytes -Target $configPath -Bytes $newConfigBytes
            Assert-InjectionAllowed -Point 3
            Set-AtomicFileBytes -Target $runtimeManifestPath -Bytes $newManifestBytes
            Assert-InjectionAllowed -Point 4
            Assert-PublishedConfiguration -ExpectedRepository $canonicalNew -ExpectedRecovery $newRecovery `
                -ExpectedVolume $volumeSerial -ExpectedPlan $stagedPlan
            [void](Get-ValidatedRuntimeManifest)
            [void](Get-ValidatedRecoveryBundle -Directory $newRecovery -ExpectedRepository $canonicalNew `
                -ExpectedPlan $stagedPlan)
            if ($null -ne $newRepositoryRecordBytes) {
                Set-RepositoryRecordBytes -Bytes $newRepositoryRecordBytes
                if ((Get-FileSha256Hex -File $repositoryRecordPath) -cne (Get-Sha256Hex -Bytes $newRepositoryRecordBytes)) {
                    throw 'The record of the new backup location could not be written, so the change was undone. Try again.'
                }
            }
            # The change stands even if a key can't be rewritten: the readiness checks then offer to update it.
            foreach ($key in $recoveryKeys) {
                try { Set-RecoveryKeyLocation -File $key.path -From $key.original_repository -To $canonicalNew }
                catch { }
            }
            Assert-InjectionAllowed -Point 5
            [IO.File]::Delete($journalPath)
            $journalReady = $false
            Close-PinnedDirectory -Pin $recoveryPin
            $reconnected = $true
            Write-Progress -Stage complete -Message 'Your backup folder was found under its new drive letter.' -Percent 100 -Cancellable $false
            Write-FinalResult -Ok $true -Changed $true -ErrorMessage $null
            exit 0
        }
        Assert-BackupDrivePresent -Configuration $configuredNow.Json
    }
    $validated = Get-ValidatedConfiguration
    $planId = $validated.PlanId
    $previousConfigGeneration = [long]$validated.ConfigGeneration
    if ($previousConfigGeneration -eq [long]::MaxValue) {
        throw 'Configured config_generation cannot be incremented because it reached the supported maximum.'
    }
    $newConfigGeneration = $previousConfigGeneration + 1
    $runtime = Get-ValidatedRuntimeManifest
    [void](Get-ValidatedRecoveryBundle -Directory $validated.RecoveryTools `
        -ExpectedRepository $validated.Repository -ExpectedPlan $validated)
    $repositoryRecord = Get-ValidatedRepositoryRecord

    $sourceStorageMode = $validated.StorageMode
    $destinationStorageMode = Get-StorageModeForPath -Repository $canonicalNew
    if ($destinationStorageMode -eq $driveFsMode) {
        Assert-ReadyDriveFsDestination -Destination $canonicalNew
        $destinationDriveFsRoot = $expectedDriveFsRoot
        $destinationDriveFsCache = $expectedDriveFsCache
    }
    else {
        Assert-ReadyNtfsDestination -Destination $canonicalNew
        $destinationDriveFsRoot = $null
        $destinationDriveFsCache = $null
    }
    $currentParent = Get-CanonicalLocalPath -Value (Split-Path -Parent $validated.Repository)
    $newParent = Get-CanonicalLocalPath -Value (Split-Path -Parent $canonicalNew)
    if (Test-PathEqual -Left $currentParent -Right $newParent) {
        throw 'Relocation requires a different parent for the destination repository.'
    }
    $newRecovery = if ($destinationStorageMode -eq $driveFsMode) {
        $driveFsRecoveryRoot
    } else {
        Get-CanonicalLocalPath -Value (Join-Path $newParent 'RecoveryTools')
    }
    if (Test-PathEqual -Left $newRecovery -Right $validated.RecoveryTools) {
        throw 'Relocation requires a distinct NTFS recovery-tools destination.'
    }
    if ($destinationStorageMode -eq $driveFsMode -and (Test-Path -LiteralPath $newRecovery -PathType Container) -and
        @(Get-ChildItem -LiteralPath $newRecovery -Force).Count -ne 0) {
        # Left by an earlier Google Drive location. They are renamed aside when the new ones go in, and kept.
        Assert-RetainedRecoveryTools -Directory $newRecovery
        $retiredRecovery = "$newRecovery.retired-$canonicalNonce"
        if (Test-Path -LiteralPath $retiredRecovery) { throw "Nonce staging path already exists: $retiredRecovery" }
    }
    else {
        Assert-ReadyRecoveryDestination -Destination $newRecovery
    }
    Assert-NoOverlap -Candidate $canonicalNew -Other $newRecovery -Message 'New repository overlaps its recovery tools'
    foreach ($protected in $validated.ProtectedPaths) {
        Assert-NoOverlap -Candidate $canonicalNew -Other $protected -Message 'New repository overlaps protected backup state'
        Assert-NoOverlap -Candidate $newRecovery -Other $protected -Message 'New recovery tools overlap protected backup state'
    }
    foreach ($source in $validated.Sources) {
        Assert-NoOverlap -Candidate $canonicalNew -Other $source -Message 'New repository overlaps a configured source'
        Assert-NoOverlap -Candidate $newRecovery -Other $source -Message 'New recovery tools overlap a configured source'
    }

    $destinationInitiallyExisted = Test-Path -LiteralPath $canonicalNew -PathType Container
    $recoveryInitiallyExisted = $null -eq $retiredRecovery -and (Test-Path -LiteralPath $newRecovery -PathType Container)
    if ($destinationInitiallyExisted) {
        $destinationOriginalSddl = (Get-Acl -LiteralPath $canonicalNew).GetSecurityDescriptorSddlForm(
            [Security.AccessControl.AccessControlSections]::All)
        $destinationOriginalAttributes = [int](Get-Item -LiteralPath $canonicalNew -Force).Attributes
    }
    if ($recoveryInitiallyExisted) {
        $recoveryOriginalSddl = (Get-Acl -LiteralPath $newRecovery).GetSecurityDescriptorSddlForm(
            [Security.AccessControl.AccessControlSections]::All)
        $recoveryOriginalAttributes = [int](Get-Item -LiteralPath $newRecovery -Force).Attributes
    }
    $repositoryStage = Join-Path $newParent ".restic-repository-$canonicalNonce.staging"
    $recoveryParent = Get-CanonicalLocalPath -Value (Split-Path -Parent $newRecovery)
    $recoveryStage = Join-Path $recoveryParent ".restic-recovery-$canonicalNonce.staging"
    foreach ($stage in @($repositoryStage, $recoveryStage)) {
        if (Test-Path -LiteralPath $stage) { throw "Nonce staging path already exists: $stage" }
        Assert-NoOverlap -Candidate $stage -Other $canonicalNew -Message 'Staging overlaps destination'
        Assert-NoOverlap -Candidate $stage -Other $newRecovery -Message 'Staging overlaps recovery destination'
    }

    # Asked before the whole backup is read, which can take hours: a lock, a record that cannot be read and a location
    # record of some other backup are all refused here.
    $sourceIdentity = Get-ResticIdentity -Validated $validated -Repository $validated.Repository
    # A copy would fail its check, after everything had been copied.
    if (-not $sourceIdentity.RecordsReadable) {
        throw 'Nothing was moved. The record of at least one backup in this folder cannot be read, so it may be damaged, and a copy could not be checked. You can still restore your other backups under Restore.'
    }
    if ($null -ne $repositoryRecord -and
        -not [string]::Equals($repositoryRecord.RepositoryId, $sourceIdentity.RepositoryId, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The record of the current backup location belongs to a different backup, so nothing was moved. Run Rewindle Setup and choose reinstall or repair, then try again.'
    }

    # Only Restic's own files are copied. A Google Drive folder keeps no permissions, so anything a program running as
    # the user drops into the current backup folder is left behind instead of being copied with administrator rights.
    $repositoryInventory = Get-TreeInventory -Root $validated.Repository -ResticLayout Skip -OnHashed {
        param($Done, $Total)
        Write-VerificationProgress -Stage preflight -Message 'Reading your backups before copying them' `
            -From 1 -To 10 -Done $Done -Total $Total
    }
    $stageLayout = Get-StageLayoutPolicy -StorageMode $destinationStorageMode
    $recoveryInventory = Get-TreeInventory -Root $validated.RecoveryTools
    $repositoryManifestSha256 = $repositoryInventory.ManifestSha256
    $filesTotal = [long]$repositoryInventory.Files.Count + [long]$recoveryInventory.Files.Count
    $bytesTotal = [long]$repositoryInventory.Bytes + [long]$recoveryInventory.Bytes
    if ($filesTotal -le 0 -or $repositoryInventory.Files.Count -le 0) {
        throw 'The current repository inventory is unexpectedly empty.'
    }
    if ($destinationStorageMode -eq $driveFsMode -and
        $repositoryInventory.MaximumBytes -ge $driveFsObjectLimitBytes) {
        throw 'DriveFS cannot host a repository containing an object of 4 GiB or larger.'
    }
    $minimumFree = 0L
    if ($validated.Json.PSObject.Properties['minimum_free_gib']) {
        $minimumFree = [long]([double]$validated.Json.minimum_free_gib * 1GB)
        if ($minimumFree -lt 0) { throw 'Configured minimum_free_gib is invalid.' }
    }
    $available = if ($TestAvailableBytes -ge 0) { $TestAvailableBytes } else {
        ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($canonicalNew))).AvailableFreeSpace
    }
    $required = $bytesTotal + $minimumFree
    if ($available -lt $required) {
        throw "The destination has insufficient space: $available bytes available, $required bytes required for the copy and configured reserve."
    }

    $destinationSerial = Get-VolumeSerial -Path $canonicalNew
    $liveJson = ([Text.UTF8Encoding]::new($false, $true).GetString($validated.RawBytes) | ConvertFrom-Json)
    $liveJson.repository = $canonicalNew
    $liveJson.repository_volume_serial = $destinationSerial
    $liveJson.recovery_tools_directory = $newRecovery
    $liveJson.config_generation = $newConfigGeneration
    Set-JsonProperty -Object $liveJson -Name 'repository_storage_mode' -Value $destinationStorageMode
    $legacyRoot = $liveJson.PSObject.Properties['repository_drivefs_root']
    if ($null -ne $legacyRoot) { $liveJson.PSObject.Properties.Remove('repository_drivefs_root') }
    if ($destinationStorageMode -eq $driveFsMode) {
        Set-JsonProperty -Object $liveJson -Name 'drivefs_my_drive_root' -Value $destinationDriveFsRoot
        Set-JsonProperty -Object $liveJson -Name 'drivefs_cache_directory' -Value $destinationDriveFsCache
    }
    else {
        foreach ($name in @('drivefs_my_drive_root', 'drivefs_cache_directory')) {
            if ($null -ne $liveJson.PSObject.Properties[$name]) { $liveJson.PSObject.Properties.Remove($name) }
        }
    }
    $stagedPlan = [pscustomobject]@{
        Json = $liveJson
        PlanId = $validated.PlanId
        ConfigGeneration = $newConfigGeneration
        CloudPlaceholderPolicy = $validated.CloudPlaceholderPolicy
        Sources = $validated.Sources
        IdentityMap = $validated.IdentityMap
        StorageMode = $destinationStorageMode
        DriveFsRoot = $destinationDriveFsRoot
        DriveFsCache = $destinationDriveFsCache
    }
    [byte[]]$newConfigBytes = ConvertTo-Utf8JsonBytes -Value $liveJson
    [byte[]]$newManifestBytes = New-RuntimeManifestBytes -Manifest $runtime.Json -NewConfigBytes $newConfigBytes
    $originalConfigBytes = $validated.RawBytes
    $originalManifestBytes = $runtime.RawBytes
    if ($null -ne $repositoryRecord) { $originalRepositoryRecordBytes = $repositoryRecord.RawBytes }
    # A backup without a password has no recovery key; an older install's file is left alone.
    if ((Get-RepositoryAccess -Configuration $validated.Json) -ceq 'password') {
        $recoveryKeys = @(Get-RecoveryKeysNaming -RecoveryKey ([string]$validated.Json.recovery_key_file) `
            -Repository $validated.Repository)
    }
    $script:journalDocument = [ordered]@{
        schema_version = 1
        action = 'relocate'
        request_nonce = $canonicalNonce
        request_digest = $canonicalDigest
        request_user_sid = $currentSid
        expected_config_sha256 = $canonicalConfigHash
        plan_id = $validated.PlanId
        previous_config_generation = $previousConfigGeneration
        config_generation = $newConfigGeneration
        destination_volume_serial = $destinationSerial
        source_storage_mode = $sourceStorageMode
        destination_storage_mode = $destinationStorageMode
        drivefs_my_drive_root = $destinationDriveFsRoot
        drivefs_cache_directory = $destinationDriveFsCache
        repository_manifest_sha256 = $repositoryInventory.ManifestSha256
        repository_file_count = [long]$repositoryInventory.Records.Count
        repository_bytes = [long]$repositoryInventory.Bytes
        old_repository = $validated.Repository
        new_repository = $canonicalNew
        old_recovery_tools = $validated.RecoveryTools
        new_recovery_tools = $newRecovery
        repository_stage = $repositoryStage
        recovery_stage = $recoveryStage
        destination_initially_existed = $destinationInitiallyExisted
        recovery_initially_existed = $recoveryInitiallyExisted
        destination_original_sddl = $destinationOriginalSddl
        recovery_original_sddl = $recoveryOriginalSddl
        destination_original_attributes = $destinationOriginalAttributes
        recovery_original_attributes = $recoveryOriginalAttributes
        original_config_base64 = [Convert]::ToBase64String($originalConfigBytes)
        original_runtime_manifest_base64 = [Convert]::ToBase64String($originalManifestBytes)
        intended_config_sha256 = Get-Sha256Hex -Bytes $newConfigBytes
        intended_runtime_manifest_sha256 = Get-Sha256Hex -Bytes $newManifestBytes
        # Optional fields (Repair accepts journals without them): the repository record to put
        # back, the hash of its rewrite once staged, and the process running this move.
        original_repository_record_base64 = if ($null -eq $originalRepositoryRecordBytes) { $null } else {
            [Convert]::ToBase64String($originalRepositoryRecordBytes)
        }
        intended_repository_record_sha256 = $null
        # Also optional: the recovery keys this move rewrites, by path and the folder each one named.
        recovery_keys = @($recoveryKeys)
        owner_process_id = $PID
        owner_process_creation_filetime_utc = Get-CurrentProcessCreationFileTime
        state = 'copying'
        created_utc = [DateTime]::UtcNow.ToString('o')
        updated_utc = [DateTime]::UtcNow.ToString('o')
    }
    Write-Journal -State copying
    $copyStartedUtc = [DateTime]::UtcNow
    Write-Progress -Stage copying -Message 'Copying your backups and the recovery tools.' -Percent 10 -Cancellable $false
    # Each stage is held from its creation until it has its final name (see Open-PinnedDirectory), so every write below
    # by path lands in it and nowhere else.
    $repositoryStagePin = New-RepositoryStagingDirectory -Path $repositoryStage -StorageMode $destinationStorageMode
    Write-StageOwnershipMarker -Directory $repositoryStage
    if ($TestCrashAfterStageCreation -eq 1) { Stop-Process -Id $PID -Force }
    $recoveryStagePin = New-ProtectedStagingDirectory -Path $recoveryStage
    Write-StageOwnershipMarker -Directory $recoveryStage
    if ($TestCrashAfterStageCreation -eq 2) { Stop-Process -Id $PID -Force }
    Copy-Inventory -Inventory $repositoryInventory -Destination $repositoryStage -Pin $repositoryStagePin -ReportProgress $true
    Copy-Inventory -Inventory $recoveryInventory -Destination $recoveryStage -Pin $recoveryStagePin -ReportProgress $true
    Update-StagedRecoveryBundle -Directory $recoveryStage -Repository $canonicalNew `
        -VolumeSerial $destinationSerial -RecoveryDirectory $newRecovery `
        -ExpectedBefore $validated -ExpectedAfter $stagedPlan
    if ($null -ne $repositoryRecord) {
        $stagedRecoveryManifest = (Read-JsonObject -File (Join-Path $recoveryStage 'recovery-manifest.json')).Json
        [byte[]]$newRepositoryRecordBytes = New-RelocatedRepositoryRecordBytes -Record $repositoryRecord `
            -RecoveryManifest $stagedRecoveryManifest -VolumeSerial $destinationSerial
        $script:journalDocument['intended_repository_record_sha256'] = Get-Sha256Hex -Bytes $newRepositoryRecordBytes
    }

    Write-Journal -State verifying
    Assert-StageOwnershipMarker -Directory $repositoryStage -Journal $script:journalDocument
    Assert-StageOwnershipMarker -Directory $recoveryStage -Journal $script:journalDocument
    [IO.File]::Delete((Join-Path $repositoryStage '.relocation-owner.json'))
    [IO.File]::Delete((Join-Path $recoveryStage '.relocation-owner.json'))
    Write-Progress -Stage verifying -Message 'Verifying repository identity, snapshot history, and Restic structure.' -Percent 56 -Cancellable $false
    $copiedIdentity = Get-ResticIdentity -Validated $validated -Repository $repositoryStage
    Assert-ResticIdentityEqual -Expected $sourceIdentity -Actual $copiedIdentity
    [void](Invoke-ResticCapture -Validated $validated -Repository $repositoryStage -CommandArguments @('check'))
    [void](Assert-TreeMatchesInventory -Root $repositoryStage -Expected $repositoryInventory -ResticLayout $stageLayout `
        -OnHashed {
            param($Done, $Total)
            Write-VerificationProgress -Stage verifying -Message 'Checking the copy against your backups' `
                -From 60 -To 78 -Done $Done -Total $Total
        })
    [void](Assert-TreeMatchesInventory -Root $validated.Repository -Expected $repositoryInventory -ResticLayout Skip `
        -OnHashed {
            param($Done, $Total)
            Write-VerificationProgress -Stage verifying -Message 'Checking that your backups did not change during the copy' `
                -From 78 -To 92 -Done $Done -Total $Total
        })
    $sourceIdentityAfterCopy = Get-ResticIdentity -Validated $validated -Repository $validated.Repository
    Assert-ResticIdentityEqual -Expected $sourceIdentity -Actual $sourceIdentityAfterCopy
    if ($destinationStorageMode -eq $localNtfsMode) {
        Set-ProtectedTreeAcl -Path $repositoryStage -Pin $repositoryStagePin
    }
    Set-ProtectedTreeAcl -Path $recoveryStage -Pin $recoveryStagePin
    Assert-RepositoryTreeSecurity -Path $repositoryStage -StorageMode $destinationStorageMode
    Assert-ProtectedTreeAcl -Path $recoveryStage

    Write-Journal -State prepared
    Write-Progress -Stage activating -Message 'Activating the verified copy with a rollback journal.' -Percent 92 -Cancellable $false

    Assert-EmptyDestinationUnchanged -Path $canonicalNew -InitiallyExisted $destinationInitiallyExisted -OriginalSddl $destinationOriginalSddl
    Assert-NormalDirectoryChain -Directory $repositoryStage
    Assert-PinnedDirectory -Pin $repositoryStagePin
    Assert-TreeListingMatches -Root $repositoryStage -Expected $repositoryInventory -ResticLayout $stageLayout
    Assert-RepositoryTreeSecurity -Path $repositoryStage -StorageMode $destinationStorageMode
    Assert-ResticIdentityEqual -Expected $sourceIdentity -Actual (Get-ResticIdentity -Validated $validated -Repository $repositoryStage)
    if ($destinationInitiallyExisted) { [IO.Directory]::Delete($canonicalNew, $false) }
    if ($TestCrashAfterEmptyDestinationRemoval -eq 1) { Stop-Process -Id $PID -Force }
    $repositoryPromotedIdentity = Move-PinnedDirectory -Pin $repositoryStagePin -Destination $canonicalNew
    $repositoryStage = $null
    $repositoryPromoted = $true
    $repositoryPin = Open-PinnedDirectory -Path $canonicalNew -ExpectedIdentity $repositoryPromotedIdentity
    Assert-RepositoryTreeSecurity -Path $canonicalNew -StorageMode $destinationStorageMode
    Write-Journal -State repository_promoted
    Assert-InjectionAllowed -Point 1

    Assert-NormalDirectoryChain -Directory $recoveryStage
    Assert-PinnedDirectory -Pin $recoveryStagePin
    Assert-ProtectedTreeAcl -Path $recoveryStage
    [void](Get-ValidatedRecoveryBundle -Directory $recoveryStage -ExpectedRepository $canonicalNew `
        -ExpectedPlan $stagedPlan)
    if ($null -ne $retiredRecovery) {
        # Its identity is written down before it is renamed, so an undone move can give it its name back.
        $retiredPin = Open-PinnedDirectory -Path $newRecovery
        try {
            $retiredRecoveryRecord = New-FolderRecord -Path $retiredRecovery -Identity $retiredPin
            $script:journalDocument['retired_recovery_tools'] = $retiredRecoveryRecord
            Write-Journal -State repository_promoted
            [void](Move-PinnedDirectory -Pin $retiredPin -Destination $retiredRecovery)
            $recoveryRetired = $true
        }
        finally { Close-PinnedDirectory -Pin $retiredPin }
    }
    Assert-EmptyDestinationUnchanged -Path $newRecovery -InitiallyExisted $recoveryInitiallyExisted -OriginalSddl $recoveryOriginalSddl
    if ($recoveryInitiallyExisted) { [IO.Directory]::Delete($newRecovery, $false) }
    if ($TestCrashAfterEmptyDestinationRemoval -eq 2) { Stop-Process -Id $PID -Force }
    $recoveryPromotedIdentity = Move-PinnedDirectory -Pin $recoveryStagePin -Destination $newRecovery
    $recoveryStage = $null
    $recoveryPromoted = $true
    $recoveryPin = Open-PinnedDirectory -Path $newRecovery -ExpectedIdentity $recoveryPromotedIdentity
    Assert-ProtectedTreeAcl -Path $newRecovery
    Write-Journal -State recovery_promoted
    Assert-InjectionAllowed -Point 2

    Assert-ActivationTrees -Validated $validated -ExpectedIdentity $sourceIdentity -ExpectedPlan $stagedPlan `
        -Repository $canonicalNew -Recovery $newRecovery -StorageMode $destinationStorageMode `
        -RepositoryInventory $repositoryInventory
    if ((Get-FileSha256Hex -File $configPath) -ne (Get-Sha256Hex -Bytes $originalConfigBytes) -or
        (Get-FileSha256Hex -File $runtimeManifestPath) -ne (Get-Sha256Hex -Bytes $originalManifestBytes)) {
        throw 'Protected metadata changed before the repository configuration switch.'
    }
    Set-AtomicFileBytes -Target $configPath -Bytes $newConfigBytes
    Write-Journal -State config_published
    Assert-InjectionAllowed -Point 3
    Assert-ActivationTrees -Validated $validated -ExpectedIdentity $sourceIdentity -ExpectedPlan $stagedPlan `
        -Repository $canonicalNew -Recovery $newRecovery -StorageMode $destinationStorageMode `
        -RepositoryInventory $repositoryInventory
    if ((Get-FileSha256Hex -File $configPath) -ne (Get-Sha256Hex -Bytes $newConfigBytes) -or
        (Get-FileSha256Hex -File $runtimeManifestPath) -ne (Get-Sha256Hex -Bytes $originalManifestBytes)) {
        throw 'Protected metadata changed before the runtime-manifest switch.'
    }
    Set-AtomicFileBytes -Target $runtimeManifestPath -Bytes $newManifestBytes
    Write-Journal -State manifest_published
    Assert-InjectionAllowed -Point 4

    Assert-PublishedConfiguration -ExpectedRepository $canonicalNew -ExpectedRecovery $newRecovery `
        -ExpectedVolume $destinationSerial -ExpectedPlan $stagedPlan
    [void](Get-ValidatedRuntimeManifest)
    [void](Get-ValidatedRecoveryBundle -Directory $newRecovery -ExpectedRepository $canonicalNew `
        -ExpectedPlan $stagedPlan)
    $finalIdentity = Get-ResticIdentity -Validated $validated -Repository $canonicalNew
    Assert-ResticIdentityEqual -Expected $sourceIdentity -Actual $finalIdentity
    Assert-TreeListingMatches -Root $canonicalNew -Expected $repositoryInventory -ResticLayout $stageLayout
    Assert-PinnedDirectory -Pin $repositoryPin
    Assert-PinnedDirectory -Pin $recoveryPin
    if ($destinationStorageMode -eq $driveFsMode) {
        Assert-DriveFsProviderTransaction -Directory (Split-Path -Parent $canonicalNew)
    }
    [void](Assert-NormalFile -File (Join-Path $validated.Repository 'config'))
    [void](Get-ValidatedRecoveryBundle -Directory $validated.RecoveryTools `
        -ExpectedRepository $validated.Repository -ExpectedPlan $validated)
    if ($null -ne $newRepositoryRecordBytes) {
        # The journal already holds the original record and the hash of this rewrite, so the
        # rollback below and Repair both put the original back if the move stops from here on.
        if ((Get-FileSha256Hex -File $repositoryRecordPath) -cne (Get-Sha256Hex -Bytes $originalRepositoryRecordBytes)) {
            throw 'The record of the backup location changed during the move, so the move was undone. Try again.'
        }
        Set-RepositoryRecordBytes -Bytes $newRepositoryRecordBytes
        if ((Get-FileSha256Hex -File $repositoryRecordPath) -cne (Get-Sha256Hex -Bytes $newRepositoryRecordBytes)) {
            throw 'The record of the new backup location could not be written, so the move was undone. Try again.'
        }
    }
    # The move stands even if a key can't be rewritten: the readiness checks then offer to update it.
    foreach ($key in $recoveryKeys) {
        try { Set-RecoveryKeyLocation -File $key.path -From $key.original_repository -To $canonicalNew }
        catch { }
    }
    Assert-InjectionAllowed -Point 5
    Write-Journal -State committed
    [IO.File]::Delete($journalPath)
    $journalReady = $false
    Close-PinnedDirectory -Pin $repositoryPin
    Close-PinnedDirectory -Pin $recoveryPin
    Write-Progress -Stage complete -Message 'Repository relocation completed; the old repository was retained.' -Percent 100 -Cancellable $false
    Write-FinalResult -Ok $true -Changed $true -ErrorMessage $null
    exit 0
}
catch {
    $failure = $_.Exception.Message
    $rollbackErrors = [Collections.Generic.List[string]]::new()
    # Removing a folder needs delete access, which a hold shuts out. Remove-OwnedTree holds each folder again and proves
    # by its file ID that it is the one this run made before anything in it goes.
    foreach ($pin in @($repositoryStagePin, $recoveryStagePin, $repositoryPin, $recoveryPin) + @($repairPins)) {
        Close-PinnedDirectory -Pin $pin
    }
    $journalWasWritten = $journalReady
    if ($journalReady) {
        try {
            if ($null -ne $originalConfigBytes -and (Test-Path -LiteralPath $configPath -PathType Leaf)) {
                Set-AtomicFileBytes -Target $configPath -Bytes $originalConfigBytes
            }
        }
        catch { $rollbackErrors.Add("protected config: $($_.Exception.Message)") }
        try {
            if ($null -ne $originalManifestBytes -and (Test-Path -LiteralPath $runtimeManifestPath -PathType Leaf)) {
                Set-AtomicFileBytes -Target $runtimeManifestPath -Bytes $originalManifestBytes
            }
        }
        catch { $rollbackErrors.Add("runtime manifest: $($_.Exception.Message)") }
        try {
            if ($null -ne $originalRepositoryRecordBytes -and
                [IO.File]::Exists($repositoryRecordPath) -and
                (Get-FileSha256Hex -File $repositoryRecordPath) -cne (Get-Sha256Hex -Bytes $originalRepositoryRecordBytes)) {
                Set-RepositoryRecordBytes -Bytes $originalRepositoryRecordBytes
            }
        }
        catch { $rollbackErrors.Add("backup location record: $($_.Exception.Message)") }
        if ($recoveryKeys.Count -gt 0) {
            Restore-RecoveryKeyLocations -Keys $recoveryKeys -From $canonicalNew `
                -RecoveryKey ([string]$validated.Json.recovery_key_file)
        }
        try {
            if ($null -ne $originalBundleConfigBytes) {
                Restore-ReboundBundle -Directory $newRecovery -ConfigBytes $originalBundleConfigBytes `
                    -ManifestBytes $originalBundleManifestBytes `
                    -IntendedConfigSha256 ([string]$script:journalDocument['intended_bundle_config_sha256']) `
                    -IntendedManifestSha256 ([string]$script:journalDocument['intended_bundle_manifest_sha256'])
            }
        }
        catch { $rollbackErrors.Add("recovery tools: $($_.Exception.Message)") }
    }
    # Removes what a move made, and only if it was still unfinished when it failed. Once the journal is gone the move has
    # committed and the settings name the new folders, so a later failure, such as writing the result, leaves them alone.
    # Nothing on a destination that has gone is read, changed or recreated.
    $destinationPresent = $true
    if ($journalWasWritten) {
        if ($null -ne $destinationSerial) {
            $destinationPresent = Test-DestinationPresent -Destination $canonicalNew `
                -StorageMode $destinationStorageMode -VolumeSerial $destinationSerial
        }
        $reachable = {
            param([string]$Path)
            return $destinationPresent -or
                -not (Test-PathEqual -Left ([IO.Path]::GetPathRoot($Path)) -Right ([IO.Path]::GetPathRoot($canonicalNew)))
        }
        $made = [Collections.Generic.List[object]]::new()
        if ($repositoryPromoted) { $made.Add(@($canonicalNew, $repositoryPromotedIdentity)) }
        if ($recoveryPromoted) { $made.Add(@($newRecovery, $recoveryPromotedIdentity)) }
        foreach ($stage in @(@($repositoryStage, $repositoryStagePin), @($recoveryStage, $recoveryStagePin))) {
            if ($null -ne $stage[0] -and $null -ne $stage[1]) { $made.Add($stage) }
        }
        $discard = @($made | Where-Object { & $reachable $_[0] } |
            ForEach-Object { New-FolderRecord -Path $_[0] -Identity $_[1] })
        $removalRecorded = $true
        if ($journalReady -and $discard.Count -gt 0) {
            # Written first, so that Repair can finish a removal that stops part-way.
            try {
                $script:journalDocument['discard'] = $discard
                Write-Journal -State discarding
            }
            catch { $removalRecorded = $false; $rollbackErrors.Add("journal: $($_.Exception.Message)") }
        }
        if ($removalRecorded) {
            foreach ($record in $discard) {
                try { [void](Remove-DiscardedFolder -Record $record) }
                catch { $rollbackErrors.Add("removing $($record.path): $($_.Exception.Message)") }
            }
        }
        # A staging folder that was made but could not be held has no identity to record.
        foreach ($stage in @(@($repositoryStage, $repositoryStagePin), @($recoveryStage, $recoveryStagePin))) {
            if ([string]::IsNullOrWhiteSpace($stage[0]) -or $null -ne $stage[1]) { continue }
            try {
                if ((& $reachable $stage[0]) -and (Test-Path -LiteralPath $stage[0])) {
                    Remove-OwnedTree -Path $stage[0] -ExpectedParent (Split-Path -Parent $stage[0]) -ExpectedIdentity $null
                }
            }
            catch { $rollbackErrors.Add("staging cleanup: $($_.Exception.Message)") }
        }
        if ($removalRecorded) {
            try {
                if ($destinationInitiallyExisted -and (& $reachable $canonicalNew) -and
                    -not (Test-Path -LiteralPath $canonicalNew)) {
                    Restore-EmptyDirectorySecurity -Path $canonicalNew -Sddl $destinationOriginalSddl `
                        -Attributes $destinationOriginalAttributes
                }
            }
            catch { $rollbackErrors.Add("new repository: $($_.Exception.Message)") }
            try {
                if ($recoveryInitiallyExisted -and (& $reachable $newRecovery) -and
                    -not (Test-Path -LiteralPath $newRecovery)) {
                    Restore-EmptyDirectorySecurity -Path $newRecovery -Sddl $recoveryOriginalSddl `
                        -Attributes $recoveryOriginalAttributes
                }
            }
            catch { $rollbackErrors.Add("new recovery tools: $($_.Exception.Message)") }
            try {
                if ($recoveryRetired) {
                    Restore-RetiredRecoveryTools -Retired $retiredRecovery -Record $retiredRecoveryRecord `
                        -Recovery $newRecovery
                }
            }
            catch { $rollbackErrors.Add("earlier recovery tools: $($_.Exception.Message)") }
        }
    }
    if ($journalReady -and $rollbackErrors.Count -eq 0) {
        try { [IO.File]::Delete($journalPath); $journalReady = $false }
        catch { $rollbackErrors.Add("journal cleanup: $($_.Exception.Message)") }
    }
    if ($journalWasWritten -and -not $destinationPresent) {
        $leftoverFolder = Split-Path -Parent $canonicalNew
        $failure = "$failure The drive you were moving to is no longer connected, so a partly copied folder may be left on it, in $leftoverFolder. Your backups in the old location are complete."
    }
    if ($rollbackErrors.Count -gt 0) {
        $consequence = if ($journalReady) {
            'Rollback needs attention and the pending journal will keep backups blocked'
        } else { 'Cleanup needs attention' }
        $failure = "$failure ${consequence}: $($rollbackErrors -join '; ')"
    }
    try { Write-Progress -Stage failed -Message $failure -Percent 0 -Cancellable $false } catch { }
    try {
        if ($Action -eq 'Recover') { Write-RecoveryResult -Ok $false -ErrorMessage $failure }
        else { Write-FinalResult -Ok $false -Changed $false -ErrorMessage $failure }
    }
    catch { }
    if ($isTestMode) {
        [Console]::Error.WriteLine($failure)
        [Console]::Error.WriteLine($_.ScriptStackTrace)
    }
    elseif (-not $resultChannelReady) {
        [Console]::Error.WriteLine($failure)
    }
    exit 1
}
finally {
    foreach ($pin in @($repositoryStagePin, $recoveryStagePin, $repositoryPin, $recoveryPin) + @($repairPins)) {
        Close-PinnedDirectory -Pin $pin
    }
    if ($null -ne $lockStream) { Exit-RunLock -Stream $lockStream }
}
