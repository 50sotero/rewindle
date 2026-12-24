using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace ResticBackuper.Dashboard
{
    internal sealed class RepositoryProgress
    {
        public string Stage { get; private set; }
        public string Message { get; private set; }
        public double? Percent { get; private set; }
        public long? BytesCopied { get; private set; }
        public long? BytesTotal { get; private set; }
        public long? FilesCopied { get; private set; }
        public long? FilesTotal { get; private set; }
        public double? ThroughputBytesPerSecond { get; private set; }
        public double? EstimatedSecondsRemaining { get; private set; }
        public bool Cancellable { get; private set; }

        internal RepositoryProgress(
            string stage,
            string message,
            double? percent,
            long? bytesCopied,
            long? bytesTotal,
            long? filesCopied,
            long? filesTotal,
            double? throughputBytesPerSecond,
            double? estimatedSecondsRemaining,
            bool cancellable)
        {
            Stage = stage ?? string.Empty;
            Message = message ?? string.Empty;
            Percent = percent;
            BytesCopied = bytesCopied;
            BytesTotal = bytesTotal;
            FilesCopied = filesCopied;
            FilesTotal = filesTotal;
            ThroughputBytesPerSecond = throughputBytesPerSecond;
            EstimatedSecondsRemaining = estimatedSecondsRemaining;
            Cancellable = cancellable;
        }
    }

    internal sealed class RepositoryManagerResult
    {
        public bool Succeeded { get; private set; }
        public bool UserCancelled { get; private set; }
        public bool Changed { get; private set; }
        public bool OldRepositoryRetained { get; private set; }
        public int ExitCode { get; private set; }
        public string OldRepository { get; private set; }
        public string NewRepository { get; private set; }
        public string PlanId { get; private set; }
        public long PreviousConfigGeneration { get; private set; }
        public long ConfigGeneration { get; private set; }
        public string ErrorMessage { get; private set; }
        // The backup folder was found on its own drive under a new letter, so nothing was copied.
        public bool Reconnected { get; internal set; }
        // Where a repair may have left part of a copy, because the drive the move wrote to is not connected.
        public string LeftoverPath { get; internal set; }

        internal static RepositoryManagerResult Success(
            bool changed,
            string oldRepository,
            string newRepository,
            bool oldRepositoryRetained,
            string planId,
            long previousConfigGeneration,
            long configGeneration)
        {
            return new RepositoryManagerResult
            {
                Succeeded = true,
                Changed = changed,
                OldRepository = oldRepository,
                NewRepository = newRepository,
                PlanId = planId,
                PreviousConfigGeneration = previousConfigGeneration,
                ConfigGeneration = configGeneration,
                OldRepositoryRetained = oldRepositoryRetained,
                ExitCode = 0
            };
        }

        internal static RepositoryManagerResult Cancelled()
        {
            return new RepositoryManagerResult { UserCancelled = true, ExitCode = 1223 };
        }

        internal static RepositoryManagerResult Failure(string message, int exitCode)
        {
            return new RepositoryManagerResult
            {
                ErrorMessage = string.IsNullOrWhiteSpace(message)
                    ? "Moving the backup location failed."
                    : message,
                ExitCode = exitCode
            };
        }
    }

    internal sealed class RepositoryRecoveryStatus
    {
        public bool Exists { get; private set; }
        public bool IsRecoverable { get; private set; }
        // A move of the backup location that is still running. Its record exists for the whole move, so Exists stays true
        // and every protected change stays blocked, but nothing was interrupted and there is nothing to repair.
        public bool IsMoveRunning { get; private set; }
        public string Message { get; private set; }

        private RepositoryRecoveryStatus(bool exists, bool isRecoverable, string message)
        {
            Exists = exists;
            IsRecoverable = isRecoverable;
            Message = message ?? string.Empty;
        }

        internal static RepositoryRecoveryStatus None()
        {
            return new RepositoryRecoveryStatus(false, false, string.Empty);
        }

        internal static RepositoryRecoveryStatus Recoverable()
        {
            return new RepositoryRecoveryStatus(
                true,
                true,
                "Moving your backups to the new location was interrupted. Choose Repair interrupted move before the next backup.");
        }

        internal static RepositoryRecoveryStatus Blocked(string message)
        {
            return new RepositoryRecoveryStatus(true, false, message);
        }

        internal static RepositoryRecoveryStatus MoveRunning(string message)
        {
            RepositoryRecoveryStatus status = new RepositoryRecoveryStatus(true, false, message);
            status.IsMoveRunning = true;
            return status;
        }
    }

    internal static class RepositoryManagerLauncher
    {
        private static string RequestDomain
        {
            get { return EngineProfile.Current.RepositoryRequestDomain; }
        }

        private static string RecoveryRequestDomain
        {
            get { return EngineProfile.Current.RepositoryRecoveryRequestDomain; }
        }

        private const string ResultDirectoryName = "RepositoryManagerResults";
        private const string JournalFileName = "repository-relocation.journal.json";
        private const int MaximumJsonBytes = 128 * 1024;

        internal const string OwnMoveRunningMessage =
            "Moving your backups to the new location. No backup starts until the move has finished.";
        internal const string MoveRunningMessage =
            "Your backups are being moved to a new backup location. No backup starts until the move has finished; this page updates by itself.";

        // The record of a move (the journal) exists from its first copy to its commit, so its presence alone can't tell a
        // running move from an interrupted one. Moves this dashboard started and still waits for are counted here; for a
        // move started elsewhere (or before this dashboard restarted) the manager names its own process in the record.
        private static int ownMovesInFlight;
        private static readonly object moveOwnerGate = new object();
        private static int rememberedMoveOwnerProcessId;
        private static long rememberedMoveOwnerCreationFileTimeUtc;

        internal static bool OwnMoveInFlight
        {
            get { return Thread.VolatileRead(ref ownMovesInFlight) > 0; }
        }

        internal static void BeginOwnMove()
        {
            Interlocked.Increment(ref ownMovesInFlight);
        }

        internal static void EndOwnMove()
        {
            Interlocked.Decrement(ref ownMovesInFlight);
        }

        internal static RepositoryManagerResult Run(
            SourceConfiguration configuration,
            string newRepository,
            Action onElevatedProcessStarted,
            Action<RepositoryProgress> onProgress)
        {
            if (configuration == null)
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle can't read its backup settings right now, so nothing was changed.",
                    -1);
            }

            string currentRepository;
            string requestedRepository;
            try
            {
                currentRepository = CanonicalizeRepository(configuration.RepositoryPath);
                requestedRepository = CanonicalizeRepository(newRepository);
            }
            catch (Exception error)
            {
                return RepositoryManagerResult.Failure(
                    "That folder can't be used as a backup location: " + SanitizeError(error.Message),
                    -1);
            }
            if (string.Equals(currentRepository, requestedRepository, StringComparison.OrdinalIgnoreCase))
            {
                return RepositoryManagerResult.Failure(
                    "That is already your backup location. Choose a different folder.",
                    -1);
            }
            if (IsWithin(requestedRepository, currentRepository) ||
                IsWithin(currentRepository, requestedRepository))
            {
                return RepositoryManagerResult.Failure(
                    "The new backup location and the current one can't be inside each other. Choose a separate folder.",
                    -1);
            }

            string managerPath = Path.Combine(
                configuration.InstallRoot,
                EngineProfile.Current.RepositoryManagerFileName);
            if (!IsRegularFile(managerPath))
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle's backup-location tool is missing or isn't a normal file, so nothing was changed. " + EngineProfile.Current.ReinstallAdvice(),
                    -1);
            }
            if (!IsRegularFile(configuration.ConfigurationPath))
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle's backup settings file is missing or isn't a normal file, so nothing was changed. " + EngineProfile.Current.ReinstallAdvice(),
                    -1);
            }

            string configSha256;
            try
            {
                configSha256 = ComputeFileSha256(configuration.ConfigurationPath);
            }
            catch (Exception error)
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle couldn't check its backup settings file: " +
                        SanitizeError(error.Message),
                    -1);
            }

            WindowsIdentity identity = WindowsIdentity.GetCurrent();
            string userSid = identity.User == null ? null : identity.User.Value;
            if (string.IsNullOrWhiteSpace(userSid))
            {
                return RepositoryManagerResult.Failure(
                    "The current Windows user SID could not be determined.",
                    -1);
            }

            string powerShell = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.System),
                "WindowsPowerShell",
                "v1.0",
                "powershell.exe");
            if (!IsRegularFile(powerShell))
            {
                return RepositoryManagerResult.Failure(
                    "Windows PowerShell is unavailable in System32.",
                    -1);
            }

            string nonce = ElevatedRequestSecurity.CreateNonce();
            string digest = ComputeRequestDigest(
                userSid,
                currentRepository,
                requestedRepository,
                configSha256,
                nonce);
            string resultRoot = EngineProfile.Current.StateResultDirectory(ResultDirectoryName);
            string resultPath = Path.Combine(resultRoot, nonce + ".json");
            string progressPath = resultPath + ".progress.json";
            if (File.Exists(resultPath) || Directory.Exists(resultPath) ||
                File.Exists(progressPath) || Directory.Exists(progressPath))
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle couldn't start this change safely. Nothing was changed; try again.",
                    -1);
            }

            string[] arguments =
            {
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-ExecutionPolicy",
                "Bypass",
                "-WindowStyle",
                "Hidden",
                "-File",
                managerPath,
                "-Relocate",
                "-NewRepository",
                requestedRepository,
                "-ExpectedUserSid",
                userSid,
                "-ExpectedCurrentRepository",
                currentRepository,
                "-ExpectedConfigSha256",
                configSha256,
                "-ResultPath",
                resultPath,
                "-RequestNonce",
                nonce,
                "-RequestDigest",
                digest
            };

            ProcessStartInfo startInfo = new ProcessStartInfo();
            startInfo.FileName = powerShell;
            startInfo.Arguments = ElevatedRequestSecurity.BuildArgumentString(arguments);
            startInfo.WorkingDirectory = configuration.InstallRoot;
            startInfo.UseShellExecute = true;
            startInfo.Verb = "runas";
            startInfo.WindowStyle = ProcessWindowStyle.Hidden;
            startInfo.ErrorDialog = false;

            bool ownMoveBegun = false;
            try
            {
                int exitCode;
                using (Process process = Process.Start(startInfo))
                {
                    if (process == null)
                    {
                        return RepositoryManagerResult.Failure(
                            "Windows didn't start the change. Nothing was changed.",
                            -1);
                    }
                    // From here until the manager has exited and its answer was read, the record of this move
                    // belongs to a running move (EndOwnMove in the finally below).
                    BeginOwnMove();
                    ownMoveBegun = true;
                    InvokeSafely(onElevatedProcessStarted);
                    string lastProgressFingerprint = string.Empty;
                    while (!process.WaitForExit(500))
                    {
                        PublishProgress(
                            progressPath,
                            nonce,
                            digest,
                            userSid,
                            currentRepository,
                            requestedRepository,
                            configSha256,
                            configuration.PlanId,
                            configuration.ConfigGeneration,
                            onProgress,
                            ref lastProgressFingerprint);
                    }
                    process.WaitForExit();
                    exitCode = process.ExitCode;
                    PublishProgress(
                        progressPath,
                        nonce,
                        digest,
                        userSid,
                        currentRepository,
                        requestedRepository,
                        configSha256,
                        configuration.PlanId,
                        configuration.ConfigGeneration,
                        onProgress,
                        ref lastProgressFingerprint);
                }
                return ReadBoundResult(
                    resultPath,
                    nonce,
                    digest,
                    userSid,
                    currentRepository,
                    requestedRepository,
                    configSha256,
                    configuration.PlanId,
                    configuration.ConfigGeneration,
                    exitCode);
            }
            catch (Win32Exception error)
            {
                if (error.NativeErrorCode == 1223)
                {
                    return RepositoryManagerResult.Cancelled();
                }
                return RepositoryManagerResult.Failure(
                    SanitizeError(error.Message),
                    error.NativeErrorCode);
            }
            catch (Exception error)
            {
                return RepositoryManagerResult.Failure(SanitizeError(error.Message), -1);
            }
            finally
            {
                if (ownMoveBegun)
                {
                    EndOwnMove();
                }
            }
        }

        internal static RepositoryRecoveryStatus GetRecoveryStatus()
        {
            // This dashboard's own move is running. Its record is the manager's working state, so nothing is read here
            // and nothing can get in the way of the manager replacing it.
            if (OwnMoveInFlight)
            {
                return RepositoryRecoveryStatus.MoveRunning(OwnMoveRunningMessage);
            }
            RepositoryRecoveryStatus status = ReadRecordedRecoveryStatus();
            if (!status.IsMoveRunning && RememberedMoveOwnerIsRunning())
            {
                // The process a trusted record named a moment ago is still running: the manager is replacing the record
                // (for an instant it can be missing or unreadable) or has just removed it as the move finished.
                return RepositoryRecoveryStatus.MoveRunning(MoveRunningMessage);
            }
            return status;
        }

        private static RepositoryRecoveryStatus ReadRecordedRecoveryStatus()
        {
            string journalPath = GetRecoveryJournalPath();
            if (!File.Exists(journalPath) && !Directory.Exists(journalPath))
            {
                return RepositoryRecoveryStatus.None();
            }

            try
            {
                WindowsIdentity identity = WindowsIdentity.GetCurrent();
                string userSid = identity.User == null ? null : identity.User.Value;
                if (string.IsNullOrWhiteSpace(userSid) ||
                    !IsRegularFile(journalPath) ||
                    !ElevatedRequestSecurity.HasProtectedResultAcl(journalPath, userSid, false))
                {
                    return RepositoryRecoveryStatus.Blocked(
                        "Rewindle can't trust the record of the unfinished move (its permissions look wrong). Backups remain paused.");
                }
                FileInfo journal = new FileInfo(journalPath);
                if (journal.Length <= 0 || journal.Length > MaximumJsonBytes)
                {
                    return RepositoryRecoveryStatus.Blocked(
                        "The record of the unfinished move has an unexpected size. Backups remain paused.");
                }
                return ClassifyRecovery(TryReadSharedText(journalPath));
            }
            catch (Exception error)
            {
                return RepositoryRecoveryStatus.Blocked(
                    "Rewindle could not check the record of the unfinished move: " +
                        SanitizeError(error.Message));
            }
        }

        // What the record of an unfinished move says once its permissions and size were checked. Rewindle's manager names
        // the process running the move (owner_process_id and owner_process_creation_filetime_utc); while that same
        // process runs, the move is running, not interrupted. A record without these fields (the earlier edition writes
        // none), or one they can't be read from, means what it always did: an interrupted move to repair.
        internal static RepositoryRecoveryStatus ClassifyRecovery(string journalJson)
        {
            int ownerProcessId;
            long ownerCreationFileTimeUtc;
            if (TryReadMoveOwner(journalJson, out ownerProcessId, out ownerCreationFileTimeUtc) &&
                ProcessLiveness.IsSameProcessAlive(ownerProcessId, ownerCreationFileTimeUtc))
            {
                RememberMoveOwner(ownerProcessId, ownerCreationFileTimeUtc);
                return RepositoryRecoveryStatus.MoveRunning(MoveRunningMessage);
            }
            return RepositoryRecoveryStatus.Recoverable();
        }

        private static bool TryReadMoveOwner(
            string journalJson,
            out int processId,
            out long creationFileTimeUtc)
        {
            processId = 0;
            creationFileTimeUtc = 0;
            if (string.IsNullOrEmpty(journalJson) || journalJson.Length > MaximumJsonBytes)
            {
                return false;
            }
            try
            {
                IDictionary<string, object> document =
                    new JavaScriptSerializer().DeserializeObject(journalJson) as IDictionary<string, object>;
                object idValue;
                object creationValue;
                if (document == null ||
                    !document.TryGetValue("owner_process_id", out idValue) ||
                    !(idValue is int) ||
                    (int)idValue <= 0 ||
                    !document.TryGetValue("owner_process_creation_filetime_utc", out creationValue))
                {
                    return false;
                }
                // An exact unsigned decimal string, as status.json writes its FILETIMEs: no sign, no leading zero.
                string creationText = creationValue as string;
                if (string.IsNullOrEmpty(creationText) || creationText.Length > 19 || creationText[0] == '0')
                {
                    return false;
                }
                foreach (char character in creationText)
                {
                    if (character < '0' || character > '9')
                    {
                        return false;
                    }
                }
                long creation;
                if (!long.TryParse(creationText, NumberStyles.None, CultureInfo.InvariantCulture, out creation) ||
                    creation <= 0)
                {
                    return false;
                }
                processId = (int)idValue;
                creationFileTimeUtc = creation;
                return true;
            }
            catch
            {
                return false;
            }
        }

        // Shares reading, writing and deletion: the manager replaces this record while a move runs, and a reader that did
        // not share deletion would make that replacement, and with it the move, fail. Any failure reads as "no owner".
        private static string TryReadSharedText(string path)
        {
            try
            {
                using (FileStream stream = new FileStream(
                    path,
                    FileMode.Open,
                    FileAccess.Read,
                    FileShare.ReadWrite | FileShare.Delete,
                    4096,
                    FileOptions.SequentialScan))
                {
                    if (stream.Length <= 0 || stream.Length > MaximumJsonBytes)
                    {
                        return null;
                    }
                    using (StreamReader reader = new StreamReader(
                        stream,
                        new UTF8Encoding(false, true),
                        true,
                        4096,
                        true))
                    {
                        return reader.ReadToEnd();
                    }
                }
            }
            catch
            {
                return null;
            }
        }

        private static void RememberMoveOwner(int processId, long creationFileTimeUtc)
        {
            lock (moveOwnerGate)
            {
                rememberedMoveOwnerProcessId = processId;
                rememberedMoveOwnerCreationFileTimeUtc = creationFileTimeUtc;
            }
        }

        private static bool RememberedMoveOwnerIsRunning()
        {
            int processId;
            long creationFileTimeUtc;
            lock (moveOwnerGate)
            {
                processId = rememberedMoveOwnerProcessId;
                creationFileTimeUtc = rememberedMoveOwnerCreationFileTimeUtc;
            }
            if (processId <= 0)
            {
                return false;
            }
            if (ProcessLiveness.IsSameProcessAlive(processId, creationFileTimeUtc))
            {
                return true;
            }
            lock (moveOwnerGate)
            {
                if (rememberedMoveOwnerProcessId == processId &&
                    rememberedMoveOwnerCreationFileTimeUtc == creationFileTimeUtc)
                {
                    rememberedMoveOwnerProcessId = 0;
                    rememberedMoveOwnerCreationFileTimeUtc = 0;
                }
            }
            return false;
        }

        internal static RepositoryManagerResult Recover(
            Action onElevatedProcessStarted,
            Action<RepositoryProgress> onProgress)
        {
            RepositoryRecoveryStatus status = GetRecoveryStatus();
            if (!status.Exists)
            {
                return RepositoryManagerResult.Failure(
                    "Nothing to repair: no move of the backup location was interrupted.",
                    -1);
            }
            if (status.IsMoveRunning)
            {
                return RepositoryManagerResult.Failure(
                    "Nothing to repair: the move of your backup location is still running. Wait for it to finish.",
                    -1);
            }
            if (!status.IsRecoverable)
            {
                return RepositoryManagerResult.Failure(status.Message, -1);
            }

            string managerPath;
            try
            {
                managerPath = EngineProfile.Current.ManagerPath(
                    EngineProfile.Current.RepositoryManagerFileName);
            }
            catch (InvalidOperationException error)
            {
                return RepositoryManagerResult.Failure(error.Message, -1);
            }
            if (!IsRegularFile(managerPath))
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle's backup-location tool is missing or isn't a normal file, so nothing was changed. " + EngineProfile.Current.ReinstallAdvice(),
                    -1);
            }

            WindowsIdentity identity = WindowsIdentity.GetCurrent();
            string userSid = identity.User == null ? null : identity.User.Value;
            if (string.IsNullOrWhiteSpace(userSid))
            {
                return RepositoryManagerResult.Failure(
                    "The current Windows user SID could not be determined.",
                    -1);
            }

            string journalPath = GetRecoveryJournalPath();
            string journalSha256;
            try
            {
                journalSha256 = ComputeFileSha256(journalPath);
            }
            catch (Exception error)
            {
                return RepositoryManagerResult.Failure(
                    "The interrupted-move journal could not be fingerprinted: " +
                        SanitizeError(error.Message),
                    -1);
            }

            string powerShell = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.System),
                "WindowsPowerShell",
                "v1.0",
                "powershell.exe");
            if (!IsRegularFile(powerShell))
            {
                return RepositoryManagerResult.Failure(
                    "Windows PowerShell is unavailable in System32.",
                    -1);
            }

            string nonce = ElevatedRequestSecurity.CreateNonce();
            string digest = ComputeRecoveryRequestDigest(userSid, journalSha256, nonce);
            string resultRoot = EngineProfile.Current.StateResultDirectory(ResultDirectoryName);
            string resultPath = Path.Combine(resultRoot, nonce + ".json");
            string progressPath = resultPath + ".progress.json";
            if (File.Exists(resultPath) || Directory.Exists(resultPath) ||
                File.Exists(progressPath) || Directory.Exists(progressPath))
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle couldn't start this change safely. Nothing was changed; try again.",
                    -1);
            }

            string[] arguments =
            {
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-ExecutionPolicy",
                "Bypass",
                "-WindowStyle",
                "Hidden",
                "-File",
                managerPath,
                "-Recover",
                "-ExpectedUserSid",
                userSid,
                "-ExpectedJournalSha256",
                journalSha256,
                "-ResultPath",
                resultPath,
                "-RequestNonce",
                nonce,
                "-RequestDigest",
                digest
            };

            ProcessStartInfo startInfo = new ProcessStartInfo();
            startInfo.FileName = powerShell;
            startInfo.Arguments = ElevatedRequestSecurity.BuildArgumentString(arguments);
            startInfo.WorkingDirectory = Path.GetDirectoryName(managerPath);
            startInfo.UseShellExecute = true;
            startInfo.Verb = "runas";
            startInfo.WindowStyle = ProcessWindowStyle.Hidden;
            startInfo.ErrorDialog = false;

            try
            {
                int exitCode;
                using (Process process = Process.Start(startInfo))
                {
                    if (process == null)
                    {
                        return RepositoryManagerResult.Failure(
                            "Windows didn't start the repair. Nothing was changed.",
                            -1);
                    }
                    InvokeSafely(onElevatedProcessStarted);
                    string lastProgressFingerprint = string.Empty;
                    while (!process.WaitForExit(500))
                    {
                        PublishRecoveryProgress(
                            progressPath,
                            nonce,
                            digest,
                            userSid,
                            journalSha256,
                            onProgress,
                            ref lastProgressFingerprint);
                    }
                    process.WaitForExit();
                    exitCode = process.ExitCode;
                    PublishRecoveryProgress(
                        progressPath,
                        nonce,
                        digest,
                        userSid,
                        journalSha256,
                        onProgress,
                        ref lastProgressFingerprint);
                }
                return ReadBoundRecoveryResult(
                    resultPath,
                    nonce,
                    digest,
                    userSid,
                    journalSha256,
                    exitCode);
            }
            catch (Win32Exception error)
            {
                if (error.NativeErrorCode == 1223)
                {
                    return RepositoryManagerResult.Cancelled();
                }
                return RepositoryManagerResult.Failure(
                    SanitizeError(error.Message),
                    error.NativeErrorCode);
            }
            catch (Exception error)
            {
                return RepositoryManagerResult.Failure(SanitizeError(error.Message), -1);
            }
        }

        internal static string ComputeRequestDigest(
            string userSid,
            string currentRepository,
            string newRepository,
            string configSha256,
            string nonce)
        {
            string payload = RequestDomain + "\n" + userSid + "\nrelocate\n" +
                currentRepository + "\n" + newRepository + "\n" +
                configSha256.ToLowerInvariant() + "\n" + nonce.ToLowerInvariant();
            using (SHA256 algorithm = SHA256.Create())
            {
                return ToLowerHex(
                    algorithm.ComputeHash(new UTF8Encoding(false).GetBytes(payload)));
            }
        }

        internal static string ComputeRecoveryRequestDigest(
            string userSid,
            string journalSha256,
            string nonce)
        {
            string payload = RecoveryRequestDomain + "\n" + userSid + "\nrecover\n" +
                journalSha256.ToLowerInvariant() + "\n" + nonce.ToLowerInvariant();
            using (SHA256 algorithm = SHA256.Create())
            {
                return ToLowerHex(
                    algorithm.ComputeHash(new UTF8Encoding(false).GetBytes(payload)));
            }
        }

        internal static string CanonicalizeRepository(string value)
        {
            if (string.IsNullOrWhiteSpace(value) || !Path.IsPathRooted(value))
            {
                throw new ArgumentException("A fully qualified folder is required.");
            }
            string fullPath = Path.GetFullPath(value);
            string root = Path.GetPathRoot(fullPath);
            if (string.Equals(fullPath, root, StringComparison.OrdinalIgnoreCase))
            {
                throw new ArgumentException("A whole drive can't be the backup location. Choose a folder on it.");
            }
            return fullPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        }

        private static RepositoryManagerResult ReadBoundResult(
            string resultPath,
            string nonce,
            string digest,
            string userSid,
            string currentRepository,
            string newRepository,
            string configSha256,
            string planId,
            long configGeneration,
            int exitCode)
        {
            for (int attempt = 0; attempt < 20 && !File.Exists(resultPath); attempt++)
            {
                Thread.Sleep(50);
            }
            if (!File.Exists(resultPath))
            {
                return RepositoryManagerResult.Failure(
                    "Windows didn't finish the change (code " +
                        exitCode.ToString(CultureInfo.InvariantCulture) +
                        "). If it keeps failing, choose Save problem report in Settings and ask for help.",
                    exitCode);
            }
            string resultRoot = Path.GetDirectoryName(resultPath);
            string stateRoot = string.IsNullOrWhiteSpace(resultRoot)
                ? null
                : Path.GetDirectoryName(resultRoot);
            if (string.IsNullOrWhiteSpace(stateRoot) ||
                !string.Equals(Path.GetFileName(stateRoot), EngineProfile.Current.ProductDirectoryName, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFileName(resultRoot), ResultDirectoryName, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFileName(resultPath), nonce + ".json", StringComparison.Ordinal) ||
                !IsRegularFile(resultPath) ||
                !ElevatedRequestSecurity.HasProtectedResultAcl(stateRoot, userSid, true) ||
                !ElevatedRequestSecurity.HasProtectedResultAcl(resultRoot, userSid, true))
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle's data folder looks unsafe, so the result of the change was not accepted. " + EngineProfile.Current.ReinstallAdvice(),
                    exitCode);
            }

            try
            {
                using (FileStream stream = new FileStream(
                    resultPath,
                    FileMode.Open,
                    FileAccess.Read,
                    FileShare.Read,
                    4096,
                    FileOptions.SequentialScan))
                {
                    if (!ElevatedRequestSecurity.HasProtectedResultAcl(stream.GetAccessControl(), userSid) ||
                        stream.Length <= 0 || stream.Length > MaximumJsonBytes)
                    {
                        return RepositoryManagerResult.Failure(
                            "Rewindle's data folder looks unsafe, so the result of the change was not accepted. " + EngineProfile.Current.ReinstallAdvice(),
                            exitCode);
                    }
                    using (StreamReader reader = new StreamReader(
                        stream,
                        new UTF8Encoding(false, true),
                        true,
                        4096,
                        true))
                    {
                        IDictionary<string, object> document =
                            new JavaScriptSerializer().DeserializeObject(reader.ReadToEnd()) as
                                IDictionary<string, object>;
                        return ValidateResult(
                            document,
                            nonce,
                            digest,
                            userSid,
                            currentRepository,
                            newRepository,
                            configSha256,
                            planId,
                            configGeneration,
                            exitCode);
                    }
                }
            }
            catch (Exception error)
            {
                return RepositoryManagerResult.Failure(
                    "Rewindle couldn't verify Windows' answer, so it was not used: " +
                        SanitizeError(error.Message),
                    exitCode);
            }
        }

        private static RepositoryManagerResult ValidateResult(
            IDictionary<string, object> document,
            string nonce,
            string digest,
            string userSid,
            string currentRepository,
            string newRepository,
            string configSha256,
            string planId,
            long configGeneration,
            int exitCode)
        {
            if (document == null || ReadInteger(document, "schema_version") != 1 ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_nonce"), nonce) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_digest"), digest) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_user_sid"), userSid) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "action"), "relocate") ||
                !PathEquals(ReadString(document, "current_repository"), currentRepository) ||
                !PathEquals(ReadString(document, "new_repository"), newRepository) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "expected_config_sha256"), configSha256))
            {
                return RepositoryManagerResult.Failure(
                    "The protected repository-manager result did not match this request.",
                    exitCode);
            }

            bool ok = ReadBoolean(document, "ok");
            bool changed = ReadBoolean(document, "changed");
            bool retained = ReadBoolean(document, "old_repository_retained");
            string oldRepository = ReadString(document, "old_repository");
            string reportedNewRepository = ReadString(document, "new_repository");
            string reportedPlanId = ReadOptionalString(document, "plan_id");
            long? reportedPreviousGeneration =
                ReadOptionalLong(document, "previous_config_generation");
            long? reportedGeneration = ReadOptionalLong(document, "config_generation");
            string error = ReadOptionalString(document, "error");
            bool planTransitionMatches =
                ElevatedRequestSecurity.FixedEquals(reportedPlanId, planId) &&
                reportedPreviousGeneration.HasValue &&
                reportedPreviousGeneration.Value == configGeneration &&
                configGeneration < long.MaxValue &&
                reportedGeneration.HasValue &&
                reportedGeneration.Value == configGeneration + 1;
            bool hasAnyPlanField = reportedPlanId != null ||
                reportedPreviousGeneration.HasValue || reportedGeneration.HasValue;
            if (hasAnyPlanField && !planTransitionMatches)
            {
                return RepositoryManagerResult.Failure(
                    "The protected repository-manager result reported an invalid plan generation transition.",
                    exitCode);
            }
            if (ok && exitCode == 0 && changed && retained &&
                PathEquals(oldRepository, currentRepository) &&
                PathEquals(reportedNewRepository, newRepository) &&
                planTransitionMatches)
            {
                RepositoryManagerResult success = RepositoryManagerResult.Success(
                    changed,
                    oldRepository,
                    reportedNewRepository,
                    retained,
                    reportedPlanId,
                    reportedPreviousGeneration.Value,
                    reportedGeneration.Value);
                object reconnected;
                success.Reconnected = document.TryGetValue("reconnected", out reconnected) &&
                    reconnected is bool && (bool)reconnected;
                return success;
            }
            if (!ok && exitCode != 0)
            {
                return RepositoryManagerResult.Failure(SanitizeError(error), exitCode);
            }
            return RepositoryManagerResult.Failure(
                "The protected repository-manager result disagreed with the process result or retention policy.",
                exitCode);
        }

        private static RepositoryManagerResult ReadBoundRecoveryResult(
            string resultPath,
            string nonce,
            string digest,
            string userSid,
            string journalSha256,
            int exitCode)
        {
            for (int attempt = 0; attempt < 20 && !File.Exists(resultPath); attempt++)
            {
                Thread.Sleep(50);
            }
            if (!File.Exists(resultPath))
            {
                return RepositoryManagerResult.Failure(
                    "Protected repository recovery returned exit code " +
                        exitCode.ToString(CultureInfo.InvariantCulture) +
                        " without a validated result.",
                    exitCode);
            }
            string resultRoot = Path.GetDirectoryName(resultPath);
            string stateRoot = string.IsNullOrWhiteSpace(resultRoot)
                ? null
                : Path.GetDirectoryName(resultRoot);
            if (string.IsNullOrWhiteSpace(stateRoot) ||
                !string.Equals(Path.GetFileName(stateRoot), EngineProfile.Current.ProductDirectoryName, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFileName(resultRoot), ResultDirectoryName, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFileName(resultPath), nonce + ".json", StringComparison.Ordinal) ||
                !IsRegularFile(resultPath) ||
                !ElevatedRequestSecurity.HasProtectedResultAcl(stateRoot, userSid, true) ||
                !ElevatedRequestSecurity.HasProtectedResultAcl(resultRoot, userSid, true))
            {
                return RepositoryManagerResult.Failure(
                    "The protected repository-recovery result path is not trustworthy.",
                    exitCode);
            }

            try
            {
                using (FileStream stream = new FileStream(
                    resultPath,
                    FileMode.Open,
                    FileAccess.Read,
                    FileShare.Read,
                    4096,
                    FileOptions.SequentialScan))
                {
                    if (!ElevatedRequestSecurity.HasProtectedResultAcl(stream.GetAccessControl(), userSid) ||
                        stream.Length <= 0 || stream.Length > MaximumJsonBytes)
                    {
                        return RepositoryManagerResult.Failure(
                            "The protected repository-recovery result file is not trustworthy.",
                            exitCode);
                    }
                    using (StreamReader reader = new StreamReader(
                        stream,
                        new UTF8Encoding(false, true),
                        true,
                        4096,
                        true))
                    {
                        IDictionary<string, object> document =
                            new JavaScriptSerializer().DeserializeObject(reader.ReadToEnd()) as
                                IDictionary<string, object>;
                        return ValidateRecoveryResult(
                            document,
                            nonce,
                            digest,
                            userSid,
                            journalSha256,
                            exitCode);
                    }
                }
            }
            catch (Exception error)
            {
                return RepositoryManagerResult.Failure(
                    "The protected repository-recovery result could not be validated: " +
                        SanitizeError(error.Message),
                    exitCode);
            }
        }

        private static RepositoryManagerResult ValidateRecoveryResult(
            IDictionary<string, object> document,
            string nonce,
            string digest,
            string userSid,
            string journalSha256,
            int exitCode)
        {
            if (document == null || ReadInteger(document, "schema_version") != 1 ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_nonce"), nonce) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_digest"), digest) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_user_sid"), userSid) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "action"), "recover") ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "expected_journal_sha256"), journalSha256))
            {
                return RepositoryManagerResult.Failure(
                    "The protected repository-recovery result did not match this request.",
                    exitCode);
            }

            bool ok = ReadBoolean(document, "ok");
            string error = ReadOptionalString(document, "error");
            if (!ok && exitCode != 0)
            {
                return RepositoryManagerResult.Failure(SanitizeError(error), exitCode);
            }

            bool changed = ReadBoolean(document, "changed");
            bool retained = ReadBoolean(document, "old_repository_retained");
            string currentRepository = ReadString(document, "current_repository");
            string oldRepository = ReadString(document, "old_repository");
            string newRepository = ReadString(document, "new_repository");
            string repository = ReadString(document, "repository");
            string planId = ReadOptionalString(document, "plan_id");
            long? previousGeneration =
                ReadOptionalLong(document, "previous_config_generation");
            long? generation = ReadOptionalLong(document, "config_generation");
            long? abandonedGeneration =
                ReadOptionalLong(document, "abandoned_config_generation");
            Guid parsedPlanId;
            bool validPlanTransition = !string.IsNullOrWhiteSpace(planId) &&
                Guid.TryParseExact(planId, "D", out parsedPlanId) &&
                string.Equals(planId, parsedPlanId.ToString("D"), StringComparison.Ordinal) &&
                previousGeneration.HasValue && previousGeneration.Value > 0 &&
                generation.HasValue && generation.Value == previousGeneration.Value &&
                generation.Value < long.MaxValue && abandonedGeneration.HasValue &&
                abandonedGeneration.Value == generation.Value + 1;
            if (ok && exitCode == 0 && changed && retained &&
                PathEquals(currentRepository, oldRepository) &&
                PathEquals(repository, oldRepository) &&
                !PathEquals(newRepository, oldRepository) && validPlanTransition)
            {
                RepositoryManagerResult success = RepositoryManagerResult.Success(
                    changed,
                    oldRepository,
                    newRepository,
                    retained,
                    planId,
                    previousGeneration.Value,
                    generation.Value);
                success.LeftoverPath = ReadOptionalString(document, "leftover_path");
                return success;
            }
            return RepositoryManagerResult.Failure(
                "The protected repository-recovery result disagreed with the process result or retention policy.",
                exitCode);
        }

        private static void PublishRecoveryProgress(
            string progressPath,
            string nonce,
            string digest,
            string userSid,
            string journalSha256,
            Action<RepositoryProgress> callback,
            ref string lastFingerprint)
        {
            if (callback == null || !File.Exists(progressPath))
            {
                return;
            }
            try
            {
                FileInfo item = new FileInfo(progressPath);
                string fingerprint = item.Length.ToString(CultureInfo.InvariantCulture) + ":" +
                    item.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture);
                if (string.Equals(fingerprint, lastFingerprint, StringComparison.Ordinal))
                {
                    return;
                }
                if (item.Length <= 0 || item.Length > MaximumJsonBytes ||
                    (item.Attributes & FileAttributes.ReparsePoint) != 0 ||
                    !ElevatedRequestSecurity.HasProtectedResultAcl(progressPath, userSid, false))
                {
                    return;
                }
                // Read without locking the file against the manager, which replaces it as the work goes on.
                string json = TryReadSharedText(progressPath);
                if (json == null)
                {
                    return;
                }
                IDictionary<string, object> document =
                    new JavaScriptSerializer().DeserializeObject(json) as IDictionary<string, object>;
                if (document == null ||
                    ReadInteger(document, "schema_version") != 1 ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_nonce"), nonce) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_digest"), digest) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_user_sid"), userSid) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "action"), "recover") ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "expected_journal_sha256"), journalSha256))
                {
                    return;
                }
                string stage = ReadOptionalString(document, "stage") ?? string.Empty;
                if (stage != "preflight" && stage != "activating" &&
                    stage != "complete" && stage != "failed")
                {
                    return;
                }
                bool cancellable = ReadBoolean(document, "cancellable");
                if (cancellable)
                {
                    return;
                }
                lastFingerprint = fingerprint;
                callback(new RepositoryProgress(
                    stage,
                    ReadOptionalString(document, "message") ?? string.Empty,
                    ReadOptionalDouble(document, "percent"),
                    ReadOptionalLong(document, "bytes_copied"),
                    ReadOptionalLong(document, "bytes_total"),
                    ReadOptionalLong(document, "files_copied"),
                    ReadOptionalLong(document, "files_total"),
                    ReadOptionalDouble(document, "throughput_bytes_per_second"),
                    ReadOptionalDouble(document, "estimated_seconds_remaining"),
                    false));
            }
            catch
            {
                // Progress is advisory. The bound final result remains authoritative.
            }
        }

        private static void PublishProgress(
            string progressPath,
            string nonce,
            string digest,
            string userSid,
            string currentRepository,
            string newRepository,
            string configSha256,
            string planId,
            long configGeneration,
            Action<RepositoryProgress> callback,
            ref string lastFingerprint)
        {
            if (callback == null || !File.Exists(progressPath))
            {
                return;
            }
            try
            {
                FileInfo item = new FileInfo(progressPath);
                string fingerprint = item.Length.ToString(CultureInfo.InvariantCulture) + ":" +
                    item.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture);
                if (string.Equals(fingerprint, lastFingerprint, StringComparison.Ordinal))
                {
                    return;
                }
                if (item.Length <= 0 || item.Length > MaximumJsonBytes ||
                    (item.Attributes & FileAttributes.ReparsePoint) != 0 ||
                    !ElevatedRequestSecurity.HasProtectedResultAcl(progressPath, userSid, false))
                {
                    return;
                }
                // Read without locking the file against the manager, which replaces it as the work goes on.
                string json = TryReadSharedText(progressPath);
                if (json == null)
                {
                    return;
                }
                IDictionary<string, object> document =
                    new JavaScriptSerializer().DeserializeObject(json) as IDictionary<string, object>;
                if (document == null)
                {
                    return;
                }
                if (ReadInteger(document, "schema_version") != 1 ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_nonce"), nonce) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_digest"), digest) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_user_sid"), userSid) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "action"), "relocate") ||
                    !PathEquals(ReadString(document, "current_repository"), currentRepository) ||
                    !PathEquals(ReadString(document, "new_repository"), newRepository) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "expected_config_sha256"), configSha256))
                {
                    return;
                }
                string reportedPlanId = ReadOptionalString(document, "plan_id");
                long? reportedPreviousGeneration =
                    ReadOptionalLong(document, "previous_config_generation");
                long? reportedGeneration = ReadOptionalLong(document, "config_generation");
                bool hasAnyPlanField = reportedPlanId != null ||
                    reportedPreviousGeneration.HasValue || reportedGeneration.HasValue;
                if (hasAnyPlanField &&
                    (!ElevatedRequestSecurity.FixedEquals(reportedPlanId, planId) ||
                     !reportedPreviousGeneration.HasValue ||
                     reportedPreviousGeneration.Value != configGeneration ||
                     configGeneration == long.MaxValue ||
                     !reportedGeneration.HasValue ||
                     reportedGeneration.Value != configGeneration + 1))
                {
                    return;
                }
                string stage = ReadOptionalString(document, "stage") ?? string.Empty;
                if (stage != "preflight" && stage != "copying" &&
                    stage != "verifying" && stage != "activating" &&
                    stage != "complete" && stage != "failed")
                {
                    return;
                }
                string message = ReadOptionalString(document, "message") ?? string.Empty;
                double? percent = ReadOptionalDouble(document, "percent");
                long? copied = ReadOptionalLong(document, "bytes_copied");
                long? total = ReadOptionalLong(document, "bytes_total");
                long? filesCopied = ReadOptionalLong(document, "files_copied");
                long? filesTotal = ReadOptionalLong(document, "files_total");
                double? throughput = ReadOptionalDouble(document, "throughput_bytes_per_second");
                double? eta = ReadOptionalDouble(document, "estimated_seconds_remaining");
                bool cancellable = ReadBoolean(document, "cancellable");
                if (stage == "activating" && cancellable)
                {
                    return;
                }
                lastFingerprint = fingerprint;
                callback(new RepositoryProgress(
                    stage,
                    message,
                    percent,
                    copied,
                    total,
                    filesCopied,
                    filesTotal,
                    throughput,
                    eta,
                    cancellable));
            }
            catch
            {
                // Progress is advisory. The bound final result remains authoritative.
            }
        }

        private static string ComputeFileSha256(string path)
        {
            using (FileStream stream = new FileStream(
                path,
                FileMode.Open,
                FileAccess.Read,
                FileShare.Read,
                8192,
                FileOptions.SequentialScan))
            using (SHA256 algorithm = SHA256.Create())
            {
                if (stream.Length <= 0 || stream.Length > 1024 * 1024)
                {
                    throw new InvalidDataException("The configuration has an invalid size.");
                }
                return ToLowerHex(algorithm.ComputeHash(stream));
            }
        }

        private static string GetRecoveryJournalPath()
        {
            return Path.Combine(EngineProfile.Current.StateDirectory(), JournalFileName);
        }

        private static bool IsRegularFile(string path)
        {
            try
            {
                return File.Exists(path) &&
                    (File.GetAttributes(path) & FileAttributes.ReparsePoint) == 0;
            }
            catch
            {
                return false;
            }
        }

        private static bool IsWithin(string candidate, string parent)
        {
            string prefix = parent.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) +
                Path.DirectorySeparatorChar;
            return candidate.StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
        }

        private static string ToLowerHex(byte[] bytes)
        {
            StringBuilder value = new StringBuilder(bytes.Length * 2);
            foreach (byte item in bytes)
            {
                value.Append(item.ToString("x2", CultureInfo.InvariantCulture));
            }
            return value.ToString();
        }

        private static void InvokeSafely(Action callback)
        {
            if (callback == null)
            {
                return;
            }
            try { callback(); }
            catch { }
        }

        private static bool PathEquals(string left, string right)
        {
            try
            {
                return string.Equals(
                    CanonicalizeRepository(left),
                    CanonicalizeRepository(right),
                    StringComparison.OrdinalIgnoreCase);
            }
            catch
            {
                return false;
            }
        }

        private static string ReadString(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || !(value is string))
            {
                throw new InvalidDataException("Result field is missing or invalid: " + name);
            }
            return (string)value;
        }

        private static string ReadOptionalString(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || value == null)
            {
                return null;
            }
            if (!(value is string))
            {
                throw new InvalidDataException("Result field is invalid: " + name);
            }
            return (string)value;
        }

        private static int ReadInteger(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value))
            {
                throw new InvalidDataException("Result field is missing: " + name);
            }
            return Convert.ToInt32(value, CultureInfo.InvariantCulture);
        }

        private static bool ReadBoolean(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || !(value is bool))
            {
                throw new InvalidDataException("Result field is missing or invalid: " + name);
            }
            return (bool)value;
        }

        private static double? ReadOptionalDouble(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || value == null)
            {
                return null;
            }
            return Convert.ToDouble(value, CultureInfo.InvariantCulture);
        }

        private static long? ReadOptionalLong(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || value == null)
            {
                return null;
            }
            return Convert.ToInt64(value, CultureInfo.InvariantCulture);
        }

        private static string SanitizeError(string value)
        {
            if (string.IsNullOrWhiteSpace(value))
            {
                return "Moving the backup location failed.";
            }
            StringBuilder clean = new StringBuilder();
            foreach (char character in value)
            {
                if (!char.IsControl(character) || character == '\t')
                {
                    clean.Append(character);
                }
                if (clean.Length >= 2000)
                {
                    break;
                }
            }
            return clean.ToString().Trim();
        }
    }
}
