#requires -Version 5.1

# Clean-up of old backups. The dashboard starts this manager through UAC, by fixed path, for one request the person made:
#   -Action configure -Enabled 1 -KeepDaily d -KeepWeekly w -KeepMonthly m   turn clean-up on (or change the counts) and list
#                                                                             what would go; nothing is removed
#   -Action configure -Enabled 0                                              turn it off; nothing is removed
#   -Action preview                                                           list again what would go; nothing is removed
#   -Action apply -ExpectedPreviewSha256 ... -ExpectedRemoveSetSha256 ...
#                 -ExpectedRemoveCount n -ConfirmEarlierChanges 0|1           remove exactly the list the person saw
# Every request is bound to the requesting user's SID, the protected configuration, a fresh nonce and a domain-separated
# digest of all of its fields, and answers in one protected result file. The work runs under the global run lock, so no
# backup, restore step or other protected change runs meanwhile. retention.py does the Restic work; it is the only code
# that removes backups, and only here.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('configure', 'preview', 'apply')]
    [string]$Action,
    # Windows PowerShell's -File binder can drop an empty argument, so an argument that does not belong to the action is
    # left out by the dashboard and defaults to an empty string here, which the digest covers too.
    [string]$Enabled = '',
    [string]$KeepDaily = '',
    [string]$KeepWeekly = '',
    [string]$KeepMonthly = '',
    [string]$ExpectedPreviewSha256 = '',
    [string]$ExpectedRemoveSetSha256 = '',
    [string]$ExpectedRemoveCount = '',
    [string]$ConfirmEarlierChanges = '',
    [Parameter(Mandatory = $true)]
    [string]$ExpectedUserSid,
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[0-9a-f]{64}$')]
    [string]$ExpectedConfigSha256,
    [Parameter(Mandatory = $true)]
    [string]$ExpectedPlanId,
    [Parameter(Mandatory = $true)]
    [long]$ExpectedConfigGeneration,
    [Parameter(Mandatory = $true)]
    [string]$ResultPath,
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[0-9a-f]{64}$')]
    [string]$RequestNonce,
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[0-9a-f]{64}$')]
    [string]$RequestDigest,
    [string]$TestRoot
)

# First, before any command: modules load only from Windows' own folder, never from the person's Documents folder.
$trustedModuleRoot = [IO.Path]::Combine([Environment]::SystemDirectory, 'WindowsPowerShell', 'v1.0', 'Modules')
$env:PSModulePath = $trustedModuleRoot
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$productName = 'ResticBackuper'
$requestDomain = 'ResticBackuper.RetentionRequest.v1'
$programFilesRoot = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
$programDataRoot = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
$isTestMode = -not [string]::IsNullOrWhiteSpace($TestRoot)
$testContainer = $null
if ($isTestMode) {
    $testContainer = [IO.Path]::GetFullPath($TestRoot).TrimEnd('\')
    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ($testContainer -eq $temporaryRoot -or
        -not $testContainer.StartsWith($temporaryRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The disposable clean-up manager test root must be below the current-user temporary directory.'
    }
    # The disposable mode needs an explicit -TestRoot AND a copy of this script outside the protected install root, and it
    # refuses an elevated token, which is how every production launch runs.
    $protectedInstallRoot = [IO.Path]::GetFullPath((Join-Path $programFilesRoot $productName)).TrimEnd('\')
    $testScript = if ([string]::IsNullOrWhiteSpace($PSCommandPath)) { '' } else { [IO.Path]::GetFullPath($PSCommandPath) }
    if ([string]::IsNullOrWhiteSpace($testScript) -or
        [string]::Equals($testScript, $protectedInstallRoot, [StringComparison]::OrdinalIgnoreCase) -or
        $testScript.StartsWith($protectedInstallRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The disposable clean-up manager test mode cannot run from the protected install root.'
    }
    $installRoot = [IO.Path]::GetFullPath((Join-Path $testContainer "ProgramFiles\$productName")).TrimEnd('\')
    $stateRoot = [IO.Path]::GetFullPath((Join-Path $testContainer "ProgramData\$productName")).TrimEnd('\')
}
else {
    $installRoot = [IO.Path]::GetFullPath((Join-Path $programFilesRoot $productName)).TrimEnd('\')
    $stateRoot = [IO.Path]::GetFullPath((Join-Path $programDataRoot $productName)).TrimEnd('\')
}
$localNtfsMode = 'local_ntfs'
$removeSetDomain = 'ResticBackuper.RetentionRemoveSet.v1'

# How long each step of retention.py may run while this manager holds the run lock. A step still running then is
# stopped with every process it started, so a stalled Restic can never keep the run lock, and with it every scheduled
# backup, for good. Listing what would go is quick; removing, freeing space and checking get far longer, because stopping
# them half-way is worse than waiting.
$stepTimeLimits = @{
    'configure' = [TimeSpan]::FromMinutes(8); 'preview' = [TimeSpan]::FromMinutes(8); 'apply-record' = [TimeSpan]::FromMinutes(8)
    'apply-forget' = [TimeSpan]::FromHours(2); 'apply-prune' = [TimeSpan]::FromHours(24); 'apply-check' = [TimeSpan]::FromHours(24)
}
if ($isTestMode) {
    # Only the disposable test mode: lines "step=seconds" in the test root shorten a step's limit.
    $limitFile = Join-Path $testContainer 'step-time-limits.txt'
    if ([IO.File]::Exists($limitFile)) {
        foreach ($line in [IO.File]::ReadAllLines($limitFile)) {
            if ($line -cmatch '^([a-z-]+)=([1-9][0-9]{0,4})$' -and $stepTimeLimits.ContainsKey($Matches[1])) {
                $stepTimeLimits[$Matches[1]] = [TimeSpan]::FromSeconds([int]$Matches[2])
            }
        }
    }
}
$stepStarted = $false

$managerPath = Join-Path $installRoot 'Manage-Retention.ps1'
$configPath = Join-Path $installRoot 'backup-config.json'
$runtimeManifestPath = Join-Path $installRoot 'runtime-manifest.json'
$retentionPath = Join-Path $installRoot 'retention.py'
$pythonPath = Join-Path $installRoot 'Python\python.exe'
$resticPath = Join-Path $installRoot 'restic.exe'
$lockPath = Join-Path $stateRoot 'run.lock'
$resultRoot = Join-Path $stateRoot 'RetentionManagerResults'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$currentSid = $null
$resultChannelReady = $false
$progressPath = $null
$outcome = $null
$countBounds = @{ daily = @(7, 90); weekly = @(4, 104); monthly = @(6, 120) }
$refusalCodes = @('busy', 'google_drive_not_supported', 'pending_change', 'no_verified_backup', 'last_backup_not_verified',
    'folders_changed', 'change_review_open', 'clock_problem', 'future_dated_backup', 'backup_location_unavailable',
    'policy_inactive', 'preview_mismatch', 'earlier_changes_not_confirmed', 'repository_locked')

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
    if (-not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $Directory -PathType Container)) {
        throw "Required directory does not exist: $Directory"
    }
    $current = Microsoft.PowerShell.Management\Get-Item -LiteralPath $Directory -Force
    while ($null -ne $current) {
        if (-not $current.PSIsContainer -or ($current.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Directory path contains a reparse point or non-directory component: $($current.FullName)"
        }
        $parent = $current.Parent
        if ($null -eq $parent) { break }
        $current = Microsoft.PowerShell.Management\Get-Item -LiteralPath $parent.FullName -Force
    }
}

function Assert-NormalFile {
    param([string]$File)
    if (-not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $File -PathType Leaf)) {
        throw "Required regular file is missing: $File"
    }
    $item = Microsoft.PowerShell.Management\Get-Item -LiteralPath $File -Force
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

function Read-BoundedJsonObject {
    param([string]$File, [long]$MaximumBytes, [string]$Description)
    $item = Assert-NormalFile -File $File
    if ($item.Length -le 0 -or $item.Length -gt $MaximumBytes) { throw "$Description has an invalid size." }
    $bytes = [IO.File]::ReadAllBytes($File)
    try { $value = $utf8.GetString($bytes) | Microsoft.PowerShell.Utility\ConvertFrom-Json }
    catch { throw "$Description is not valid UTF-8 JSON." }
    if ($null -eq $value -or $value -isnot [Management.Automation.PSCustomObject]) {
        throw "$Description must contain exactly one JSON object."
    }
    return [pscustomobject]@{ Json = $value; Bytes = $bytes }
}

function Get-RequiredProperty {
    param([object]$Object, [string]$Name, [string]$Description)
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { throw "$Description is missing required field: $Name" }
    return $property.Value
}

function Get-OptionalProperty {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    return $(if ($null -eq $property) { $null } else { $property.Value })
}

function Assert-NtfsLocalPath {
    param([string]$Path, [string]$Label)
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path))
    if (-not $drive.IsReady -or
        $drive.DriveType -notin @([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -or
        -not [string]::Equals($drive.DriveFormat, 'NTFS', [StringComparison]::OrdinalIgnoreCase)) {
        throw "$Label must remain on a ready local NTFS volume."
    }
}

function New-ResultDirectorySecurity {
    param([string]$UserSid)
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $inheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    $allow = [Security.AccessControl.AccessControlType]::Allow
    foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText),
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance, [Security.AccessControl.PropagationFlags]::None, $allow))
    }
    $read = [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [Security.AccessControl.FileSystemRights]::Synchronize
    foreach ($sidText in @($UserSid, 'S-1-3-4')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText), $read,
            $inheritance, [Security.AccessControl.PropagationFlags]::None, $allow))
    }
    return $security
}

function New-ResultFileSecurity {
    param([string]$UserSid)
    $security = [Security.AccessControl.FileSecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $allow = [Security.AccessControl.AccessControlType]::Allow
    foreach ($sidText in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText),
            [Security.AccessControl.FileSystemRights]::FullControl, $allow))
    }
    $read = [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [Security.AccessControl.FileSystemRights]::Synchronize
    foreach ($sidText in @($UserSid, 'S-1-3-4')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sidText), $read, $allow))
    }
    return $security
}

function Assert-ResultAcl {
    param([string]$Path, [string]$UserSid)
    if ($isTestMode) { return }
    $acl = Microsoft.PowerShell.Security\Get-Acl -LiteralPath $Path
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544' -or
        -not $acl.AreAccessRulesProtected) { throw "Protected clean-up result path has an unsafe ACL: $Path" }
    $allowed = @('S-1-5-18', 'S-1-5-32-544', 'S-1-3-4', $UserSid)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $dangerous = [Security.AccessControl.FileSystemRights]::WriteData -bor `
        [Security.AccessControl.FileSystemRights]::AppendData -bor `
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor `
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor `
        [Security.AccessControl.FileSystemRights]::Delete -bor `
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor `
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor `
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        $sid = $rule.IdentityReference.Value
        if ($rule.IsInherited -or $rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
            $sid -notin $allowed) { throw "Protected clean-up result ACL contains unexpected identity: $sid" }
        if ($sid -in @('S-1-5-18', 'S-1-5-32-544')) {
            if (($rule.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -ne
                [Security.AccessControl.FileSystemRights]::FullControl) {
                throw "Protected clean-up result ACL lacks full control for $sid"
            }
        }
        elseif (($rule.FileSystemRights -band $dangerous) -ne 0 -or
            ($rule.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadAndExecute) -ne
                [Security.AccessControl.FileSystemRights]::ReadAndExecute) {
            throw "Protected clean-up result ACL grants unsafe or insufficient rights to $sid"
        }
        [void]$seen.Add($sid)
    }
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544', $UserSid)) {
        if (-not $seen.Contains($sid)) { throw "Protected clean-up result ACL is missing $sid" }
    }
}

function Write-ProtectedJson {
    param([string]$Path, [object]$Value, [switch]$Replace)
    $bytes = $utf8.GetBytes(($Value | Microsoft.PowerShell.Utility\ConvertTo-Json -Depth 10) + "`n")
    if ($bytes.Length -gt 64KB) { throw 'Protected clean-up result exceeds its size limit.' }
    $parent = Split-Path -Parent $Path
    $temporary = Join-Path $parent ('.retention-result-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $stream = $null
    try {
        if ($isTestMode) {
            $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        }
        else {
            $stream = [IO.FileStream]::new($temporary, [IO.FileMode]::CreateNew,
                [Security.AccessControl.FileSystemRights]::Write, [IO.FileShare]::None,
                4096, [IO.FileOptions]::WriteThrough, (New-ResultFileSecurity -UserSid $currentSid))
        }
        $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true); $stream.Dispose(); $stream = $null
        if ($Replace -and [IO.File]::Exists($Path)) {
            $replaceMethod = [IO.File].GetMethod('Replace', [type[]]@([string], [string], [string]))
            if ($null -eq $replaceMethod) { throw 'The required atomic result replacement API is unavailable.' }
            [void]$replaceMethod.Invoke($null, [object[]]@([string]$temporary, [string]$Path, $null))
            $temporary = $null
        }
        else {
            if ([IO.File]::Exists($Path) -or [IO.Directory]::Exists($Path)) { throw "Protected result already exists: $Path" }
            [IO.File]::Move($temporary, $Path); $temporary = $null
        }
        Assert-ResultAcl -Path $Path -UserSid $currentSid
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $temporary -and [IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Initialize-ResultChannel {
    Assert-NormalDirectoryChain -Directory $stateRoot
    if (-not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $resultRoot)) {
        if ($isTestMode) { [void][IO.Directory]::CreateDirectory($resultRoot) }
        else { [void][IO.Directory]::CreateDirectory($resultRoot, (New-ResultDirectorySecurity -UserSid $currentSid)) }
    }
    Assert-NormalDirectoryChain -Directory $resultRoot
    Assert-ResultAcl -Path $resultRoot -UserSid $currentSid
    foreach ($entry in Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath $resultRoot -Force) {
        # A half-written file of a run that was stopped (power lost, a restart): one of the temporary names Write-ProtectedJson
        # and Windows' own file replacement use.
        $leftover = $entry.Name -match '^(\.retention-result-[0-9a-f]{32}\.tmp|[0-9a-f]{64}\.json(\.progress\.json)?~RF[0-9a-f]+\.tmp)$'
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (-not $leftover -and $entry.Name -notmatch '^[0-9a-f]{64}(\.json|\.json\.progress\.json)$')) {
            throw "Protected clean-up result directory contains an unexpected entry: $($entry.Name)"
        }
        if ($leftover) {
            # Nothing ever reads it. A young one may belong to a manager that is still writing it.
            if ($entry.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddHours(-1)) { try { [IO.File]::Delete($entry.FullName) } catch { } }
            continue
        }
        Assert-ResultAcl -Path $entry.FullName -UserSid $currentSid
        if ($entry.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-7)) { [IO.File]::Delete($entry.FullName) }
    }
    $expectedResult = Join-Path $resultRoot "$RequestNonce.json"
    if (-not (Test-PathEqual -Left ([IO.Path]::GetFullPath($ResultPath)) -Right $expectedResult)) {
        throw 'The clean-up manager result path does not match its request nonce.'
    }
    $script:progressPath = $expectedResult + '.progress.json'
    foreach ($candidate in @($expectedResult, $progressPath)) {
        if ([IO.File]::Exists($candidate) -or [IO.Directory]::Exists($candidate)) {
            throw "Protected clean-up result target already exists: $candidate"
        }
    }
    $script:resultChannelReady = $true
}

function Get-SanitizedError {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return 'The protected clean-up step failed.' }
    $builder = [Text.StringBuilder]::new()
    foreach ($character in $Message.ToCharArray()) {
        if (-not [char]::IsControl($character) -or $character -eq "`t") { [void]$builder.Append($character) }
        if ($builder.Length -ge 1000) { break }
    }
    $result = $builder.ToString().Trim()
    if ($result -match '(?i)(password|RESTIC_|dpapi)') {
        return 'The protected clean-up step failed without exposing credential details.'
    }
    return $(if ($result) { $result } else { 'The protected clean-up step failed.' })
}

function Write-ProgressResult {
    # Where an apply has got to, for the dashboard: replaced in place, with the result's protected permissions.
    param([string]$Stage, [string]$Message, [object]$Percent, [object]$Count)
    if (-not $resultChannelReady) { return }
    $document = [ordered]@{
        schema_version = 1; request_nonce = $RequestNonce; request_digest = $RequestDigest
        request_user_sid = $currentSid; action = $Action; stage = $Stage; message = $Message
        percent = $Percent; count = $Count; updated_utc = [DateTime]::UtcNow.ToString('o')
    }
    Write-ProtectedJson -Path $progressPath -Value $document -Replace:([IO.File]::Exists($progressPath))
}

function Set-Outcome {
    param(
        [string]$State,
        [int]$ExitCode,
        [string]$RefusalCode = $null,
        [object]$Values = $null,
        [string]$ErrorMessage = $null,
        [int]$BackendExitCode = 0
    )
    $script:outcome = [pscustomobject]@{
        State = $State; ExitCode = $ExitCode; RefusalCode = $RefusalCode; Values = $Values
        ErrorMessage = $ErrorMessage; BackendExitCode = $BackendExitCode
    }
}

function Get-OutcomeValue {
    param([string]$Name)
    if ($null -eq $outcome -or $null -eq $outcome.Values) { return $null }
    if ($outcome.Values -is [Collections.IDictionary]) {
        return $(if ($outcome.Values.Contains($Name)) { $outcome.Values[$Name] } else { $null })
    }
    return Get-OptionalProperty -Object $outcome.Values -Name $Name
}

function New-FinalResultDocument {
    $ok = $null -ne $outcome -and $outcome.ExitCode -eq 0
    $state = if ($null -eq $outcome) { 'failed' } else { $outcome.State }
    return [ordered]@{
        schema_version = 1; request_nonce = $RequestNonce; request_digest = $RequestDigest
        request_user_sid = $currentSid; action = $Action; expected_config_sha256 = $ExpectedConfigSha256
        plan_id = $ExpectedPlanId; config_generation = $ExpectedConfigGeneration
        enabled = $Enabled; keep_daily = $KeepDaily; keep_weekly = $KeepWeekly; keep_monthly = $KeepMonthly
        expected_preview_sha256 = $ExpectedPreviewSha256; expected_remove_set_sha256 = $ExpectedRemoveSetSha256
        expected_remove_count = $ExpectedRemoveCount; confirm_earlier_changes = $ConfirmEarlierChanges
        ok = $ok; state = $state
        refusal_code = if ($null -ne $outcome -and $outcome.RefusalCode) { $outcome.RefusalCode } else { $null }
        policy_sha256 = Get-OutcomeValue -Name 'policy_sha256'
        preview_sha256 = Get-OutcomeValue -Name 'preview_sha256'
        preview_state = Get-OutcomeValue -Name 'preview_state'
        remove_count = Get-OutcomeValue -Name 'remove_count'
        removed_count = Get-OutcomeValue -Name 'removed_count'
        removed_set_sha256 = Get-OutcomeValue -Name 'removed_set_sha256'
        removal_unverified = Get-OutcomeValue -Name 'removal_unverified'
        kept_count = Get-OutcomeValue -Name 'kept_count'
        prune_completed = Get-OutcomeValue -Name 'prune_completed'
        check_completed = Get-OutcomeValue -Name 'check_completed'
        check_unfinished = Get-OutcomeValue -Name 'check_unfinished'
        prune_mode = Get-OutcomeValue -Name 'prune_mode'
        history_recorded = Get-OutcomeValue -Name 'history_recorded'
        backend_exit_code = if ($null -eq $outcome) { -1 } else { $outcome.BackendExitCode }
        error = if ($ok) { $null } elseif ($null -ne $outcome -and $outcome.ErrorMessage) {
            Get-SanitizedError -Message $outcome.ErrorMessage
        } elseif ($state -eq 'failed') { 'The protected clean-up step failed.' } else { $null }
        finished_utc = [DateTime]::UtcNow.ToString('o')
    }
}

function Write-FinalResult {
    if (-not $resultChannelReady) { return }
    $document = New-FinalResultDocument
    Write-ProtectedJson -Path ([IO.Path]::GetFullPath($ResultPath)) -Value $document
    if ($isTestMode) { $document | Microsoft.PowerShell.Utility\ConvertTo-Json -Compress -Depth 10 }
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
        $openFailure = $_
        # A program that holds an older, user-readable run.lock open without sharing blocks this open, but not a
        # repair: changing permissions needs no access to the contents. Repair it anyway, so that program cannot open
        # the file again once it lets go, then report the failed open.
        if (Microsoft.PowerShell.Management\Test-Path -LiteralPath $File -PathType Leaf) {
            Protect-RunLock -File $File -Policy (New-RunLockSecurity)
        }
        throw $openFailure
    }
    try { Protect-RunLock -File $File -Policy $security }
    catch { $stream.Dispose(); throw }
    return $stream
}

function Enter-RunLock {
    # Null when another backup or protected operation holds it: the request is then refused as busy, and nothing runs.
    $stream = Open-RunLockFile -File $lockPath
    try {
        if ($stream.Length -eq 0) { $stream.WriteByte(0); $stream.Flush($true) }
        $stream.Lock(0, 1)
        return $stream
    }
    catch { $stream.Dispose(); return $null }
}

function Exit-RunLock {
    param([IO.FileStream]$Stream)
    if ($null -eq $Stream) { return }
    try { $Stream.Unlock(0, 1) } finally { $Stream.Dispose() }
}

function Test-PendingJournal {
    # Any *.journal.json (a file, a folder or a link) is an unfinished protected change: a folder change, a move of the
    # backup location, a plan migration, a key rotation, or one a later version adds. Nothing is cleaned up meanwhile.
    foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($stateRoot)) {
        if ([IO.Path]::GetFileName($entry).EndsWith('.journal.json', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-ValidatedConfiguration {
    # The protected configuration the request was made for. -Light (turning clean-up off) checks only what binds the
    # request, so that a backup drive that is unplugged cannot keep clean-up on.
    param([switch]$Light)
    $loaded = Read-BoundedJsonObject -File $configPath -MaximumBytes 1MB -Description 'Protected backup configuration'
    if ((Get-Sha256Hex -Bytes $loaded.Bytes) -cne $ExpectedConfigSha256) {
        throw 'The protected configuration changed after the clean-up request was prepared.'
    }
    $config = $loaded.Json
    if ($config.schema_version -ne 1) { throw 'Unsupported protected configuration schema.' }
    $parsedPlan = [Guid]::Empty
    if ($config.plan_id -isnot [string] -or
        -not [Guid]::TryParseExact([string]$config.plan_id, 'D', [ref]$parsedPlan) -or
        $parsedPlan.ToString('D') -cne $ExpectedPlanId -or
        [string]$config.plan_id -cne $ExpectedPlanId) {
        throw 'The protected clean-up request names another backup plan.'
    }
    if ($config.config_generation.GetType().FullName -notin @('System.Int32', 'System.Int64') -or
        [long]$config.config_generation -ne $ExpectedConfigGeneration -or $ExpectedConfigGeneration -le 0) {
        throw 'The protected clean-up request names another configuration generation.'
    }
    foreach ($name in @('repository', 'repository_volume_serial', 'restic_executable', 'python_executable', 'state_directory')) {
        [void](Get-RequiredProperty -Object $config -Name $name -Description 'Protected backup configuration')
    }
    $configuredState = Get-CanonicalLocalPath -Value ([string]$config.state_directory)
    $configuredRestic = Get-CanonicalLocalPath -Value ([string]$config.restic_executable)
    $configuredPython = Get-CanonicalLocalPath -Value ([string]$config.python_executable)
    if (-not (Test-PathEqual -Left $configuredState -Right $stateRoot) -or
        -not (Test-PathEqual -Left $configuredRestic -Right $resticPath) -or
        -not (Test-PathEqual -Left $configuredPython -Right $pythonPath)) {
        throw 'The protected configuration names an unexpected runtime or state path.'
    }
    $modeProperty = $config.PSObject.Properties['repository_storage_mode']
    $mode = if ($null -eq $modeProperty) { $localNtfsMode } else { [string]$modeProperty.Value }
    foreach ($directory in @($installRoot, $stateRoot)) { Assert-NormalDirectoryChain -Directory $directory }
    foreach ($file in @($managerPath, $retentionPath, $pythonPath, $resticPath, $configPath)) {
        [void](Assert-NormalFile -File $file)
    }
    $repository = Get-CanonicalLocalPath -Value ([string]$config.repository)
    $locationAvailable = $true
    if (-not $Light -and $mode -eq $localNtfsMode) {
        if ((Test-IsWithin -Candidate $repository -Parent $stateRoot) -or (Test-IsWithin -Candidate $stateRoot -Parent $repository) -or
            (Test-IsWithin -Candidate $repository -Parent $installRoot) -or (Test-IsWithin -Candidate $installRoot -Parent $repository)) {
            throw 'The backup location overlaps the protected runtime or state.'
        }
        # An unplugged or missing backup drive is a reason to wait, not a failure: the request is refused before anything runs.
        # A location that is there is checked in full, and anything unusual about it still stops the request.
        $locationAvailable = (Test-BackupLocationPresent -Repository $repository)
        if ($locationAvailable) {
            Assert-NormalDirectoryChain -Directory $repository
            Assert-NtfsLocalPath -Path $repository -Label 'The backup location'
            [void](Assert-NormalFile -File (Join-Path $repository 'config'))
        }
    }
    return [pscustomobject]@{
        Json = $config; Repository = $repository; RepositoryStorageMode = $mode; LocationAvailable = $locationAvailable
    }
}

function Test-BackupLocationPresent {
    # The backup location's folder and its config file exist. Never throws: a drive that is not there answers false.
    param([string]$Repository)
    try {
        return ([IO.Directory]::Exists($Repository) -and [IO.File]::Exists((Join-Path $Repository 'config')))
    }
    catch {
        return $false
    }
}

function Assert-RuntimeManifest {
    $loaded = Read-BoundedJsonObject -File $runtimeManifestPath -MaximumBytes 8MB -Description 'Protected runtime manifest'
    $manifest = $loaded.Json
    $records = @($manifest.files)
    if ($manifest.schema_version -ne 1 -or [long]$manifest.file_count -ne $records.Count) {
        throw 'Protected runtime manifest header is invalid.'
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $checkedDirectories = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $prefix = $installRoot + '\'
    foreach ($record in $records) {
        if ($record.relative_path -isnot [string]) { throw 'Protected runtime manifest contains an invalid record.' }
        $relative = ([string]$record.relative_path).Replace('/', '\')
        if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or
            $relative.Split('\') -contains '..' -or -not $seen.Add($relative)) {
            throw "Protected runtime manifest contains an unsafe path: $relative"
        }
        $file = [IO.Path]::GetFullPath((Join-Path $installRoot $relative))
        if (-not $file.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { throw 'Runtime manifest path escapes its root.' }
        $directory = [IO.Path]::GetDirectoryName($file)
        if ($checkedDirectories.Add($directory)) { Assert-NormalDirectoryChain -Directory $directory }
        $item = Assert-NormalFile -File $file
        if ([long]$record.bytes -ne $item.Length -or
            -not [string]::Equals([string]$record.sha256, (Get-FileSha256Hex -File $file), [StringComparison]::OrdinalIgnoreCase)) {
            throw "Protected runtime manifest mismatch: $relative"
        }
    }
    foreach ($required in @('backup-config.json', 'Manage-Retention.ps1', 'retention.py', 'restic_common.py', 'secret_store.py',
        'restic.exe', 'Python\python.exe')) {
        if (-not $seen.Contains($required)) { throw "Protected runtime manifest is missing: $required" }
    }
    # The installer's two task evidence files are the only files beside the manifest that it does not list.
    $actualFiles = @(
        Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath $installRoot -Recurse -File -Force |
            Microsoft.PowerShell.Core\Where-Object Name -notin @(
                'runtime-manifest.json',
                'scheduled-task.xml',
                'google-drive-verification-task.xml'
            )
    )
    if ($actualFiles.Count -ne $records.Count) {
        throw 'Protected runtime contains unmanifested or missing files.'
    }
    foreach ($file in $actualFiles) {
        if ($checkedDirectories.Add($file.DirectoryName)) { Assert-NormalDirectoryChain -Directory $file.DirectoryName }
        $relative = $file.FullName.Substring($installRoot.Length + 1)
        if (-not $seen.Contains($relative)) {
            throw "Protected runtime contains an unmanifested file: $relative"
        }
    }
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

function New-RetentionBackendEnvironment {
    # The complete environment of retention.py. This manager runs elevated, but Windows builds its environment from the
    # user's profile (HKCU\Environment included), which the user can change without approval, and Python and the Restic
    # it starts read settings from it. So nothing is inherited: the Windows values come from the Windows API. Restic's own
    # children get a further allow-listed environment from restic_common.restic_child_environment.
    $system = [Environment]::SystemDirectory
    $windows = [IO.Directory]::GetParent($system).FullName
    $environment = [ordered]@{
        SystemRoot = $windows; windir = $windows; SystemDrive = [IO.Path]::GetPathRoot($windows).TrimEnd('\')
        ComSpec = (Join-Path $system 'cmd.exe')
        PATH = (@($system, $windows, (Join-Path $system 'Wbem'), (Join-Path $system 'WindowsPowerShell\v1.0')) -join ';')
        PATHEXT = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC'; OS = 'Windows_NT'
        NUMBER_OF_PROCESSORS = [string][Environment]::ProcessorCount
    }
    $architecture = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Process')
    if ($architecture -cin @('AMD64', 'x86', 'ARM64')) { $environment['PROCESSOR_ARCHITECTURE'] = $architecture }
    if ($isTestMode) {
        # Only the disposable test mode: retention.py checks that its test folder is below the user's temporary folder.
        $temporary = [IO.Path]::GetTempPath().TrimEnd('\')
        $environment['TEMP'] = $temporary; $environment['TMP'] = $temporary
    }
    return $environment
}

$script:powerNative = $null

function Get-PowerNativeMethods {
    # SetThreadExecutionState, emitted in memory (Reflection.Emit, run only) and never compiled: csc.exe would work through
    # files in %TEMP%, which the requesting account's unelevated programs can change while this manager runs elevated.
    if ($null -ne $script:powerNative) { return $script:powerNative }
    $assemblyName = [Reflection.AssemblyName]::new('ResticBackuper.RetentionManager.Native.' + [Guid]::NewGuid().ToString('N'))
    $assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($assemblyName, [Reflection.Emit.AssemblyBuilderAccess]::Run)
    $module = $assembly.DefineDynamicModule($assemblyName.Name)
    $type = $module.DefineType('ResticBackuper.RetentionManager.NativeMethods', [Reflection.TypeAttributes]'Public, Class, Sealed, Abstract')
    $method = $type.DefinePInvokeMethod('SetThreadExecutionState', 'kernel32.dll',
        [Reflection.MethodAttributes]'Public, Static, PinvokeImpl', [Reflection.CallingConventions]::Standard,
        [uint32], [Type[]]@([uint32]), [Runtime.InteropServices.CallingConvention]::Winapi,
        [Runtime.InteropServices.CharSet]::Unicode)
    $method.SetImplementationFlags([Reflection.MethodImplAttributes]::PreserveSig)
    $script:powerNative = $type.CreateType()
    return $script:powerNative
}

function Set-SystemKeptAwake {
    # Asks Windows not to sleep on its own while this manager works, and lets go afterwards. A sleep the person asks for
    # still happens, and the screen is left alone. The request belongs to this thread, so it ends with the manager.
    param([bool]$Awake)
    [uint32]$flags = if ($Awake) { 2147483649 } else { 2147483648 }  # ES_CONTINUOUS, with ES_SYSTEM_REQUIRED to hold
    [void](Get-PowerNativeMethods)::SetThreadExecutionState($flags)
}

function Stop-ProcessTree {
    # Ends a helper that ran past its time limit and every process it started (Restic among them): taskkill /T follows the
    # parent links. retention.py also runs Restic in a job that Windows ends with it.
    param([Diagnostics.Process]$Process)
    try {
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.FileName = Join-Path ([Environment]::SystemDirectory) 'taskkill.exe'
        $start.Arguments = '/PID ' + $Process.Id.ToString([Globalization.CultureInfo]::InvariantCulture) + ' /T /F'
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $killer = [Diagnostics.Process]::Start($start)
        try {
            $killerOutput = $killer.StandardOutput.ReadToEndAsync()
            $killerErrors = $killer.StandardError.ReadToEndAsync()
            [void]$killer.WaitForExit(30000)
            [void]$killerOutput.Wait(5000); [void]$killerErrors.Wait(5000)
        }
        finally { $killer.Dispose() }
    }
    catch { }
    try { if (-not $Process.HasExited) { $Process.Kill() } } catch { }
    [void]$Process.WaitForExit(30000)
}

function Invoke-RetentionStep {
    # One step of retention.py, which prints one JSON object. Its exit code must agree with the state it reports. A step
    # that runs past its time limit is stopped, with everything it started, and reported as a failure; $stepStarted then
    # says whether the helper had started at all.
    param([string]$Step, [string[]]$Extra = @())
    $script:stepStarted = $false
    $limit = $stepTimeLimits[$Step]
    if ($null -eq $limit) { throw "The clean-up step $Step has no time limit." }
    foreach ($value in $Extra) {
        if ([string]::IsNullOrEmpty($value)) { throw 'The clean-up step was prepared with an empty argument.' }
    }
    $arguments = @('-I', '-S', '-B', $retentionPath, '--config', $configPath, '--expected-config-sha256', $ExpectedConfigSha256,
        '--request-nonce', $RequestNonce, '--step', $Step) + $Extra
    if ($isTestMode) { $arguments += @('--test-root', $testContainer) }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $pythonPath
    $start.Arguments = (($arguments | Microsoft.PowerShell.Core\ForEach-Object { ConvertTo-WindowsArgument -Value ([string]$_) }) -join ' ')
    $start.WorkingDirectory = $installRoot
    $start.EnvironmentVariables.Clear()
    $environment = New-RetentionBackendEnvironment
    foreach ($name in @($environment.Keys)) { $start.EnvironmentVariables[[string]$name] = [string]$environment[$name] }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $process = [Diagnostics.Process]::new(); $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw 'Windows did not start the protected clean-up helper.' }
        $script:stepStarted = $true
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit([int]$limit.TotalMilliseconds)) {
            Stop-ProcessTree -Process $process
            throw "The clean-up step $Step did not finish within its time limit, so it was stopped."
        }
        $process.WaitForExit()
        if (-not $stdoutTask.Wait(30000) -or -not $stderrTask.Wait(30000)) {
            throw "The clean-up step $Step did not close its output."
        }
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        if ($isTestMode -and $stderr) { [Console]::Error.WriteLine($stderr) }
        if ($utf8.GetByteCount($stdout) -gt 1MB -or $utf8.GetByteCount($stderr) -gt 1MB) {
            throw 'The protected clean-up helper returned more output than the manager accepts.'
        }
        try { $value = $stdout | Microsoft.PowerShell.Utility\ConvertFrom-Json }
        catch { throw "The clean-up step $Step returned invalid JSON." }
        if ($null -eq $value -or $value -isnot [Management.Automation.PSCustomObject]) {
            throw "The clean-up step $Step did not return one JSON object."
        }
        $state = [string](Get-OptionalProperty -Object $value -Name 'state')
        $expectedExit = switch ($state) {
            'refused' { 2 } 'preview_changed' { 3 } 'partial' { 4 } 'failed' { 1 } 'prune_failed' { 1 } 'check_failed' { 1 }
            'kept_backup_missing' { 1 } default { 0 }
        }
        if ([string]::IsNullOrEmpty($state) -or $process.ExitCode -ne $expectedExit) {
            throw "The clean-up step $Step answered $state with exit code $($process.ExitCode)."
        }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; State = $state; Value = $value }
    }
    finally { $process.Dispose() }
}

function Assert-ProtectedManagerHost {
    if (-not [Environment]::Is64BitOperatingSystem -or -not [Environment]::Is64BitProcess) {
        throw 'Clean-up of old backups requires 64-bit Windows PowerShell.'
    }
    if ($isTestMode) {
        if (Test-Administrator) { throw 'Disposable clean-up manager tests must run without an elevated token.' }
    }
    elseif (-not (Test-Administrator)) { throw 'Clean-up of old backups must run elevated.' }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $script:currentSid = $identity.User.Value
    if ([string]::IsNullOrWhiteSpace($ExpectedUserSid) -or
        -not [string]::Equals($ExpectedUserSid, $currentSid, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Approve clean-up with the same Windows account that asked for it.'
    }
    if ([string]::IsNullOrWhiteSpace($PSCommandPath) -or
        -not (Test-PathEqual -Left ([IO.Path]::GetFullPath($PSCommandPath)) -Right $managerPath)) {
        throw 'Clean-up of old backups must run from the installed manager script.'
    }
    $parsedPlan = [Guid]::Empty
    if (-not [Guid]::TryParseExact($ExpectedPlanId, 'D', [ref]$parsedPlan) -or
        $parsedPlan.ToString('D') -cne $ExpectedPlanId -or $ExpectedConfigGeneration -le 0) {
        throw 'The clean-up request has an invalid plan identity or generation.'
    }
}

function Assert-Count {
    param([string]$Value, [string]$Kind)
    $bounds = $countBounds[$Kind]
    if ($Value -cnotmatch '^[1-9][0-9]{0,2}$' -or [int]$Value -lt $bounds[0] -or [int]$Value -gt $bounds[1]) {
        throw "The number of $Kind backups to keep must be a whole number from $($bounds[0]) to $($bounds[1])."
    }
}

function Assert-RetentionRequestShape {
    # Which arguments belong to which action. One that does not belong is a refusal, never ignored.
    foreach ($value in @($RequestNonce, $RequestDigest, $ExpectedConfigSha256)) {
        if ($value -cnotmatch '^[0-9a-f]{64}$') { throw 'The clean-up request has an invalid binding.' }
    }
    $countsGiven = @($KeepDaily, $KeepWeekly, $KeepMonthly) -ne ''
    $applyGiven = @($ExpectedPreviewSha256, $ExpectedRemoveSetSha256, $ExpectedRemoveCount, $ConfirmEarlierChanges) -ne ''
    switch ($Action) {
        'configure' {
            if ($Enabled -cnotin @('0', '1')) { throw 'Say whether clean-up is turned on or off.' }
            if ($applyGiven.Count -ne 0) { throw 'Turning clean-up on or off takes no list to remove.' }
            if ($Enabled -ceq '1') {
                Assert-Count -Value $KeepDaily -Kind 'daily'
                Assert-Count -Value $KeepWeekly -Kind 'weekly'
                Assert-Count -Value $KeepMonthly -Kind 'monthly'
            }
            elseif ($countsGiven.Count -ne 0) { throw 'Turning clean-up off takes no counts.' }
        }
        'preview' {
            if ($Enabled -ne '' -or $countsGiven.Count -ne 0 -or $applyGiven.Count -ne 0) {
                throw 'Listing old backups takes no other arguments.'
            }
        }
        'apply' {
            if ($Enabled -ne '' -or $countsGiven.Count -ne 0) { throw 'Removing old backups does not change the setting.' }
            if ($ExpectedPreviewSha256 -cnotmatch '^[0-9a-f]{64}$' -or $ExpectedRemoveSetSha256 -cnotmatch '^[0-9a-f]{64}$') {
                throw 'Removing old backups needs the exact list that was confirmed.'
            }
            if ($ExpectedRemoveCount -cnotmatch '^(0|[1-9][0-9]{0,4})$' -or [int]$ExpectedRemoveCount -gt 10000) {
                throw 'The number of backups to remove is invalid.'
            }
            if ($ConfirmEarlierChanges -cnotin @('0', '1')) { throw 'Say whether the files were checked.' }
        }
    }
}

function Get-RetentionRequestDigest {
    $payload = @(
        $requestDomain, $currentSid, $Action, $ExpectedConfigSha256, $ExpectedPlanId,
        $ExpectedConfigGeneration.ToString([Globalization.CultureInfo]::InvariantCulture),
        $Enabled, $KeepDaily, $KeepWeekly, $KeepMonthly,
        $ExpectedPreviewSha256, $ExpectedRemoveSetSha256, $ExpectedRemoveCount, $ConfirmEarlierChanges, $RequestNonce
    ) -join "`n"
    return Get-Sha256Hex -Bytes $utf8.GetBytes($payload)
}

function Get-StepValue {
    param([object]$Step, [string]$Name)
    return Get-OptionalProperty -Object $Step.Value -Name $Name
}

function Save-RetentionRecord {
    # The history entry of this removal, then a fresh list. It runs whatever happened after the removal step, so the next
    # list knows what was removed and offers to finish freeing the space; if it fails, the result says so.
    param(
        [Collections.IDictionary]$Values,
        [string]$Outcome,
        [string]$StartedUtc,
        [int]$RemovedCount,
        [string]$RemovedSet,
        [object]$FreeBefore
    )
    $bit = { param([object]$Flag) if ([bool]$Flag) { '1' } else { '0' } }
    $arguments = @('--outcome', $Outcome, '--started-utc', $StartedUtc,
        '--confirmed-count', $ExpectedRemoveCount, '--removed-count', [string]$RemovedCount,
        '--removed-set-sha256', $RemovedSet,
        '--prune-completed', (& $bit $Values.prune_completed), '--check-completed', (& $bit $Values.check_completed),
        '--check-unfinished', (& $bit $Values.check_unfinished), '--removal-unverified', (& $bit $Values.removal_unverified),
        '--prune-mode', $(if ($Values.prune_mode -cin @('standard', 'unused_only')) { $Values.prune_mode } else { 'none' }),
        '--files-confirmed', $(if ($ConfirmEarlierChanges -ceq '1') { '1' } else { '0' }))
    if ($null -ne $FreeBefore) { $arguments += @('--free-bytes-before', [string][long]$FreeBefore) }
    try {
        $record = Invoke-RetentionStep -Step 'apply-record' -Extra $arguments
        $Values.history_recorded = $record.State -ceq 'recorded'
        if ($Values.history_recorded) {
            $previewSha = Get-StepValue -Step $record -Name 'preview_sha256'
            if ($previewSha -is [string] -and $previewSha -cmatch '^[0-9a-f]{64}$') { $Values.preview_sha256 = $previewSha }
            $Values.preview_state = [string](Get-StepValue -Step $record -Name 'preview_state')
        }
    }
    catch {
        if ($isTestMode) { [Console]::Error.WriteLine($_.Exception.Message) }
        $Values.history_recorded = $false
    }
}

function Complete-UnconfirmedRemoval {
    # The removal step started but gave no answer this manager can trust: it was stopped at its time limit, or what it
    # printed could not be read. Some backups on the list may have been removed, and nobody knows which. The result says
    # exactly that; the history records it without claiming a count, nothing more runs, and the next list shows what is
    # there (and offers to free the space).
    param([int]$Count, [string]$StartedUtc, [string]$Failure)
    if ($isTestMode) { [Console]::Error.WriteLine($Failure) }
    $emptySet = Get-Sha256Hex -Bytes $utf8.GetBytes($removeSetDomain)
    $values = [ordered]@{
        removed_count = 0; removed_set_sha256 = $emptySet; remove_count = $Count; kept_count = $null
        removal_unverified = $true; prune_completed = $false; check_completed = $false; check_unfinished = $false
        prune_mode = 'none'; history_recorded = $false; preview_sha256 = $null; preview_state = $null; policy_sha256 = $null
    }
    Save-RetentionRecord -Values $values -Outcome 'partial' -StartedUtc $StartedUtc -RemovedCount 0 -RemovedSet $emptySet -FreeBefore $null
    try { Write-ProgressResult -Stage 'failed' -Message 'Clean-up stopped.' -Percent 0 -Count $Count } catch { }
    Set-Outcome -State 'partial' -ExitCode 4 -Values $values -ErrorMessage $Failure -BackendExitCode -1
}

function Invoke-RetentionApply {
    $startedUtc = [DateTime]::UtcNow.ToString('o')
    $count = [int]$ExpectedRemoveCount
    # Until the removal step starts, nothing can have been removed: a failure up to there is reported as a plain failure.
    Write-ProgressResult -Stage 'checking' -Message 'Checking the list against the backups that are there now.' -Percent 15 -Count $count
    try {
        $forget = Invoke-RetentionStep -Step 'apply-forget' -Extra @(
            '--expected-preview-sha256', $ExpectedPreviewSha256, '--expected-remove-set-sha256', $ExpectedRemoveSetSha256,
            '--expected-remove-count', $ExpectedRemoveCount, '--confirm-earlier-changes', $ConfirmEarlierChanges)
    }
    catch {
        if (-not $stepStarted) { throw }
        Complete-UnconfirmedRemoval -Count $count -StartedUtc $startedUtc -Failure $_.Exception.Message
        return
    }
    switch ($forget.State) {
        'refused' {
            $code = [string](Get-StepValue -Step $forget -Name 'refusal_code')
            if ($code -cnotin $refusalCodes) { throw 'The clean-up helper refused for an unknown reason.' }
            try { Write-ProgressResult -Stage 'failed' -Message 'Nothing was removed.' -Percent 0 -Count $count } catch { }
            Set-Outcome -State 'refused' -ExitCode 2 -RefusalCode $code -BackendExitCode $forget.ExitCode
            return
        }
        'preview_changed' {
            try { Write-ProgressResult -Stage 'failed' -Message 'The list changed. Nothing was removed.' -Percent 0 -Count $count } catch { }
            Set-Outcome -State 'preview_changed' -ExitCode 3 -Values $forget.Value -BackendExitCode $forget.ExitCode
            return
        }
        'failed' {
            # The helper answers "failed" only for a stop before its first removal (after that it lists again and says
            # what went, as "partial").
            throw ('The clean-up helper stopped before removing anything: ' + [string](Get-StepValue -Step $forget -Name 'error'))
        }
    }

    # From here on backups on the list were removed, or may have been: every failure is reported as what it is, never as
    # a clean-up that removed nothing.
    try {
        if ($forget.State -cnotin @('removed', 'partial', 'nothing_to_remove', 'kept_backup_missing')) {
            throw "The clean-up helper answered an unknown state: $($forget.State)"
        }
        $removedCount = [int](Get-StepValue -Step $forget -Name 'removed_count')
        $removedSet = [string](Get-StepValue -Step $forget -Name 'removed_set_sha256')
        if ($removedSet -cnotmatch '^[0-9a-f]{64}$' -or $removedCount -lt 0 -or $removedCount -gt $count) {
            throw 'The clean-up helper reported an invalid removed list.'
        }
        $freeBefore = Get-StepValue -Step $forget -Name 'free_bytes_before'
        if ($null -ne $freeBefore) { $freeBefore = [long]$freeBefore }
        $unverified = [bool](Get-StepValue -Step $forget -Name 'removal_unverified')
        $prunePending = [bool](Get-StepValue -Step $forget -Name 'prune_pending')
        $values = [ordered]@{
            removed_count = $removedCount; removed_set_sha256 = $removedSet; remove_count = $count
            kept_count = Get-StepValue -Step $forget -Name 'kept_count'; removal_unverified = $unverified
            prune_completed = $false; check_completed = $false; check_unfinished = $false; prune_mode = 'none'
            history_recorded = $false; preview_sha256 = $null; preview_state = $null; policy_sha256 = $null
        }
    }
    catch {
        Complete-UnconfirmedRemoval -Count $count -StartedUtc $startedUtc -Failure $_.Exception.Message
        return
    }
    $needsPrune = -not $unverified -and ($removedCount -gt 0 -or ($forget.State -ceq 'nothing_to_remove' -and $prunePending))
    $finalState = $forget.State
    $failure = $null
    $checkFoundProblem = $false
    try {
        if ($unverified) {
            # The backups could not be listed again after removing: nothing more runs; the next clean-up frees the space.
            $finalState = 'partial'
        }
        elseif ($forget.State -ceq 'kept_backup_missing') {
            # A backup that should have stayed is gone: nothing more is done, and the person is sent to the recovery check.
            $finalState = 'check_failed'
        }
        elseif ($needsPrune) {
            Write-ProgressResult -Stage 'freeing' -Message 'Freeing space on the backup location.' -Percent $null -Count $removedCount
            $prune = Invoke-RetentionStep -Step 'apply-prune'
            $values.prune_completed = [bool](Get-StepValue -Step $prune -Name 'prune_completed')
            $values.prune_mode = [string](Get-StepValue -Step $prune -Name 'prune_mode')
            if ($values.prune_completed) {
                Write-ProgressResult -Stage 'verifying' -Message 'Checking the remaining backups.' -Percent 90 -Count $removedCount
                $check = Invoke-RetentionStep -Step 'apply-check'
                $values.check_completed = [bool](Get-StepValue -Step $check -Name 'check_completed')
                # Restic exit code 11: the backups were locked, so the check never ran and found nothing wrong. After a
                # partial removal that stays 'partial' (the dashboard takes this mark on 'check_failed' only). A check that
                # found a problem is said whatever the removal did.
                if (-not $values.check_completed) {
                    $locked = (Get-StepValue -Step $check -Name 'restic_exit_code') -eq 11
                    $checkFoundProblem = -not $locked
                    if ($locked -and $forget.State -cne 'partial') { $values.check_unfinished = $true }
                }
            }
            if ($forget.State -ceq 'partial' -and -not $checkFoundProblem) { $finalState = 'partial' }
            elseif (-not $values.prune_completed) { $finalState = 'space_pending' }
            elseif (-not $values.check_completed) { $finalState = 'check_failed' }
            elseif ($forget.State -ceq 'nothing_to_remove') { $finalState = 'nothing_to_remove' }
            else { $finalState = 'removed' }
        }
    }
    catch {
        # The backups were removed, then freeing their space or checking the rest stopped (it ran past its time limit, its
        # answer could not be read, or the progress for the dashboard could not be written). Say exactly how far it got.
        $failure = $_.Exception.Message
        if ($isTestMode) { [Console]::Error.WriteLine($failure) }
        if ($forget.State -ceq 'partial') { $finalState = 'partial' }
        elseif (-not $values.prune_completed) { $finalState = 'space_pending' }
        else {
            $values.check_completed = $false
            $values.check_unfinished = $true
            $finalState = 'check_failed'
        }
    }
    Save-RetentionRecord -Values $values -Outcome $finalState -StartedUtc $startedUtc -RemovedCount $removedCount `
        -RemovedSet $removedSet -FreeBefore $freeBefore
    $exitCode = switch ($finalState) {
        'removed' { 0 } 'nothing_to_remove' { 0 } 'partial' { 4 } 'space_pending' { 5 } 'check_failed' { 6 } default { 1 }
    }
    try {
        Write-ProgressResult -Stage $(if ($exitCode -eq 0) { 'complete' } else { 'failed' }) -Message 'Clean-up finished.' `
            -Percent $(if ($exitCode -eq 0) { 100 } else { 0 }) -Count $removedCount
    }
    catch { }
    Set-Outcome -State $finalState -ExitCode $exitCode -Values $values -ErrorMessage $failure -BackendExitCode $forget.ExitCode
}

function Invoke-RetentionOperation {
    # The protected work of one validated request, under the global run lock. The outcome is left in $outcome; the run lock
    # is released before this returns.
    $lockStream = $null
    try {
        Write-ProgressResult -Stage 'preflight' -Message 'Checking the backup plan.' -Percent 5 -Count $null
        $lockStream = Enter-RunLock
        if ($null -eq $lockStream) {
            Set-Outcome -State 'refused' -ExitCode 2 -RefusalCode 'busy'
            return
        }
        # Removing and tidying up can take hours; the person may walk away meanwhile.
        Set-SystemKeptAwake -Awake $true
        $disabling = $Action -ceq 'configure' -and $Enabled -ceq '0'
        $configuration = Get-ValidatedConfiguration -Light:$disabling
        if (-not $disabling) {
            # Turning clean-up off is the safe direction: neither a Google Drive backup location nor a pending journal stops it.
            if ($configuration.RepositoryStorageMode -cne $localNtfsMode) {
                Set-Outcome -State 'refused' -ExitCode 2 -RefusalCode 'google_drive_not_supported'
                return
            }
            if (Test-PendingJournal) {
                Set-Outcome -State 'refused' -ExitCode 2 -RefusalCode 'pending_change'
                return
            }
            if (-not $configuration.LocationAvailable) {
                Set-Outcome -State 'refused' -ExitCode 2 -RefusalCode 'backup_location_unavailable'
                return
            }
        }
        Assert-RuntimeManifest
        if ($Action -ceq 'apply') {
            Invoke-RetentionApply
            return
        }
        $extra = [string[]]@()
        if ($disabling) { $extra = [string[]]@('--enabled', '0') }
        elseif ($Action -ceq 'configure') {
            $extra = [string[]]@('--enabled', '1', '--keep-daily', $KeepDaily, '--keep-weekly', $KeepWeekly,
                '--keep-monthly', $KeepMonthly)
        }
        $step = Invoke-RetentionStep -Step $(if ($Action -ceq 'preview') { 'preview' } else { 'configure' }) -Extra $extra
        $expected = if ($Action -ceq 'preview') { 'previewed' } elseif ($disabling) { 'disabled' } else { 'configured' }
        if ($step.State -ceq 'refused') {
            $code = [string](Get-StepValue -Step $step -Name 'refusal_code')
            if ($code -cnotin $refusalCodes) { throw 'The clean-up helper refused for an unknown reason.' }
            Set-Outcome -State 'refused' -ExitCode 2 -RefusalCode $code -BackendExitCode $step.ExitCode
            return
        }
        if ($step.State -cne $expected) {
            throw ('The clean-up helper did not finish: ' + [string](Get-StepValue -Step $step -Name 'error'))
        }
        # The step is done; the dashboard's progress note is only a convenience.
        try { Write-ProgressResult -Stage 'complete' -Message 'Done.' -Percent 100 -Count $null } catch { }
        Set-Outcome -State $expected -ExitCode 0 -Values $step.Value -BackendExitCode $step.ExitCode
    }
    catch {
        $failure = $_.Exception.Message
        try { Write-ProgressResult -Stage 'failed' -Message (Get-SanitizedError -Message $failure) -Percent 0 -Count $null } catch { }
        if ($isTestMode) { [Console]::Error.WriteLine($failure); [Console]::Error.WriteLine($_.ScriptStackTrace) }
        Set-Outcome -State 'failed' -ExitCode 1 -ErrorMessage $failure -BackendExitCode -1
    }
    finally {
        if ($null -ne $lockStream) {
            Set-SystemKeptAwake -Awake $false
            Exit-RunLock -Stream $lockStream
        }
    }
}

try {
    Assert-ProtectedManagerHost
    Assert-RetentionRequestShape
    if ((Get-RetentionRequestDigest) -cne $RequestDigest) {
        throw 'The clean-up request digest does not match the requested operation.'
    }
    Assert-NormalDirectoryChain -Directory $installRoot
    Assert-NormalDirectoryChain -Directory $stateRoot
    Initialize-ResultChannel
    Invoke-RetentionOperation
    Write-FinalResult
    exit $outcome.ExitCode
}
catch {
    $failure = $_.Exception.Message
    if ($null -eq $outcome) { Set-Outcome -State 'failed' -ExitCode 1 -ErrorMessage $failure -BackendExitCode -1 }
    try { Write-ProgressResult -Stage 'failed' -Message (Get-SanitizedError -Message $failure) -Percent 0 -Count $null } catch { }
    try { Write-FinalResult } catch { }
    if ($isTestMode) { [Console]::Error.WriteLine($failure); [Console]::Error.WriteLine($_.ScriptStackTrace) }
    elseif (-not $resultChannelReady) { [Console]::Error.WriteLine((Get-SanitizedError -Message $failure)) }
    exit 1
}
