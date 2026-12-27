using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using Microsoft.Win32.SafeHandles;

namespace ResticBackuper.Dashboard
{
    internal sealed class RestoreSnapshot
    {
        public string Id { get; private set; }
        public string ShortId { get; private set; }
        public string Time { get; private set; }
        public string Hostname { get; private set; }
        public long ConfigGeneration { get; private set; }
        public long FileCount { get; private set; }
        public long ByteCount { get; private set; }
        public string SourceSummary { get; private set; }
        public string BindingState { get; private set; }
        public bool IsLegacyUnbound
        {
            get { return BindingState == "legacy_unbound"; }
        }

        public string WhenDisplay
        {
            get
            {
                DateTime parsed;
                return DateTime.TryParse(
                    Time,
                    CultureInfo.InvariantCulture,
                    DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
                    out parsed)
                    ? parsed.ToLocalTime().ToString("g", CultureInfo.CurrentCulture)
                    : Time;
            }
        }

        public string SizeDisplay
        {
            get { return FormatBytes(ByteCount); }
        }

        public string GenerationDisplay
        {
            get
            {
                return IsLegacyUnbound
                    ? "Legacy / unbound"
                    : "Generation " + ConfigGeneration.ToString(CultureInfo.InvariantCulture);
            }
        }

        internal RestoreSnapshot(
            string id,
            string shortId,
            string time,
            string hostname,
            long configGeneration,
            long fileCount,
            long byteCount,
            string sourceSummary,
            string bindingState)
        {
            Id = id;
            ShortId = shortId;
            Time = time;
            Hostname = hostname;
            ConfigGeneration = configGeneration;
            FileCount = fileCount;
            ByteCount = byteCount;
            SourceSummary = sourceSummary;
            BindingState = bindingState;
        }

        private static string FormatBytes(long value)
        {
            string[] units = { "B", "KiB", "MiB", "GiB", "TiB" };
            double size = Math.Max(0, value);
            int index = 0;
            while (size >= 1024 && index < units.Length - 1)
            {
                size /= 1024;
                index++;
            }
            return size.ToString(index == 0 ? "0" : "0.0", CultureInfo.CurrentCulture) + " " + units[index];
        }
    }

    internal sealed class RestoreTreeEntry
    {
        public string Name { get; private set; }
        public string EntryPath { get; private set; }
        public string EntryType { get; private set; }
        public long Size { get; private set; }
        // When the item was last changed, as the backup records it.
        public DateTimeOffset? Modified { get; private set; }

        public string SizeDisplay
        {
            get
            {
                if (EntryType == "dir")
                {
                    return "Folder";
                }
                string[] units = { "B", "KiB", "MiB", "GiB", "TiB" };
                double value = Math.Max(0, Size);
                int index = 0;
                while (value >= 1024 && index < units.Length - 1)
                {
                    value /= 1024;
                    index++;
                }
                return value.ToString(index == 0 ? "0" : "0.0", CultureInfo.CurrentCulture) + " " + units[index];
            }
        }

        internal RestoreTreeEntry(string name, string path, string type, long size)
        {
            Name = name;
            EntryPath = path;
            EntryType = type;
            Size = size;
        }

        internal RestoreTreeEntry(string name, string path, string type, long size, DateTimeOffset? modified)
            : this(name, path, type, size)
        {
            Modified = modified;
        }
    }

    internal sealed class ProtectedRestoreReport
    {
        public string Result { get; private set; }
        public string SnapshotId { get; private set; }
        public string Target { get; private set; }
        public bool Verified { get; private set; }
        public bool PartialTargetRetained { get; private set; }
        public int ResticExitCode { get; private set; }
        public string ErrorMessage { get; private set; }
        public string SnapshotBinding { get; private set; }
        // What restore.py kept of the items Restic could not restore: how many, the first of them, and why.
        public long FailedCount { get; internal set; }
        public IList<string> FailedItems { get; internal set; }
        public string FailureReason { get; internal set; }

        internal ProtectedRestoreReport(
            string result,
            string snapshotId,
            string target,
            bool verified,
            bool partialTargetRetained,
            int resticExitCode,
            string errorMessage,
            string snapshotBinding)
        {
            Result = result;
            SnapshotId = snapshotId;
            Target = target;
            Verified = verified;
            PartialTargetRetained = partialTargetRetained;
            ResticExitCode = resticExitCode;
            ErrorMessage = errorMessage;
            SnapshotBinding = snapshotBinding;
            FailedItems = new List<string>();
            FailureReason = string.Empty;
        }
    }

    internal sealed class RestoreManagerProgress
    {
        public string Stage { get; private set; }
        public string Message { get; private set; }
        public int Percent { get; private set; }

        internal RestoreManagerProgress(string stage, string message, int percent)
        {
            Stage = stage ?? string.Empty;
            Message = message ?? string.Empty;
            Percent = Math.Max(0, Math.Min(100, percent));
        }
    }

    // Files added, changed and removed between two backups, for one folder or for all of them.
    internal sealed class ChangedFolder
    {
        internal string Path = string.Empty;
        internal long Added;
        internal long Changed;
        internal long Removed;
    }

    // What changed from the last backup before unusual changes to the backup they were found in (show_changes).
    internal sealed class ChangeSummary
    {
        internal DateTime? FromUtc;
        internal DateTime? ToUtc;
        // False when the engine stopped at its time limit, so that the counts are of the part it had compared by then.
        internal bool Complete;
        internal ChangedFolder Total = new ChangedFolder();
        internal readonly List<ChangedFolder> Folders = new List<ChangedFolder>();
        // Folders with changes beyond those listed.
        internal long MoreFolders;
        internal readonly List<string> AddedFiles = new List<string>();
        internal readonly List<string> ChangedFiles = new List<string>();
        internal readonly List<string> RemovedFiles = new List<string>();
    }

    internal sealed class RestoreManagerResult
    {
        public bool Succeeded { get; private set; }
        public bool UserCancelled { get; private set; }
        public bool Partial { get; private set; }
        public int ExitCode { get; private set; }
        public string ErrorMessage { get; private set; }
        // A folder listing that failed because the backup does not hold the folder.
        public bool NotInBackup { get; private set; }
        public IList<RestoreSnapshot> Snapshots { get; private set; }
        // How many backups a list of backups leaves out, because their records cannot be read.
        public long UnreadableBackups { get; private set; }
        public IList<RestoreTreeEntry> Entries { get; private set; }
        public ProtectedRestoreReport Report { get; private set; }
        public bool? HistoryRecorded { get; private set; }
        public string HistoryError { get; private set; }
        public RestoreFileSearchPage FileSearch { get; private set; }
        internal ChangeSummary Changes { get; private set; }

        internal static RestoreManagerResult SuccessChanges(ChangeSummary changes)
        {
            return new RestoreManagerResult { Succeeded = true, ExitCode = 0, Changes = changes };
        }

        internal static RestoreManagerResult SuccessFileSearch(RestoreFileSearchPage page)
        {
            return new RestoreManagerResult { Succeeded = true, ExitCode = 0, FileSearch = page };
        }

        internal static RestoreManagerResult SuccessSnapshots(IList<RestoreSnapshot> snapshots, long unreadableBackups)
        {
            return new RestoreManagerResult
            {
                Succeeded = true,
                ExitCode = 0,
                Snapshots = snapshots ?? new List<RestoreSnapshot>(),
                UnreadableBackups = unreadableBackups
            };
        }

        internal static RestoreManagerResult SuccessTree(IList<RestoreTreeEntry> entries)
        {
            return new RestoreManagerResult
            {
                Succeeded = true,
                ExitCode = 0,
                Entries = entries ?? new List<RestoreTreeEntry>()
            };
        }

        internal static RestoreManagerResult SuccessRestore(
            ProtectedRestoreReport report,
            bool? historyRecorded,
            string historyError)
        {
            return new RestoreManagerResult
            {
                Succeeded = true,
                ExitCode = 0,
                Report = report,
                HistoryRecorded = historyRecorded,
                HistoryError = historyError
            };
        }

        internal static RestoreManagerResult PartialRestore(
            ProtectedRestoreReport report,
            string message,
            int exitCode,
            bool? historyRecorded,
            string historyError)
        {
            return new RestoreManagerResult
            {
                Partial = true,
                Report = report,
                ErrorMessage = message,
                ExitCode = exitCode,
                HistoryRecorded = historyRecorded,
                HistoryError = historyError
            };
        }

        internal static RestoreManagerResult EvidenceFailure(
            ProtectedRestoreReport report,
            string message,
            int exitCode,
            string historyError)
        {
            return new RestoreManagerResult
            {
                Report = report,
                ErrorMessage = message,
                ExitCode = exitCode,
                HistoryRecorded = false,
                HistoryError = historyError
            };
        }

        internal static RestoreManagerResult Cancelled()
        {
            return new RestoreManagerResult { UserCancelled = true, ExitCode = 1223 };
        }

        internal static RestoreManagerResult Failure(string message, int exitCode)
        {
            return new RestoreManagerResult
            {
                ErrorMessage = string.IsNullOrWhiteSpace(message)
                    ? "The restore step failed."
                    : message,
                ExitCode = exitCode
            };
        }

        internal static RestoreManagerResult FolderNotInBackup()
        {
            // The page puts "That folder could not be opened." before this.
            RestoreManagerResult result = Failure("It is not in this backup. Try another backup.", -1);
            result.NotInBackup = true;
            return result;
        }
    }

    internal static class RestoreManagerLauncher
    {
        private static string RequestDomain
        {
            get { return EngineProfile.Current.RestoreRequestDomain; }
        }

        private const string ResultDirectoryName = "RestoreManagerResults";
        private const int MaximumResultBytes = 8 * 1024 * 1024;

        internal static RestoreManagerResult ListSnapshots(
            SourceConfiguration configuration,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress)
        {
            return ListSnapshots(configuration, null, null, onElevatedProcessStarted, onProgress);
        }

        // With a restore approval session (see RestoreSessionHost) the request goes to its broker, which is started, with
        // one Windows approval, only when the flow has none that is still running; without one it is its own elevated
        // request. `onApprovalRequested` runs just before Windows asks for approval, `onElevatedProcessStarted` once it was
        // given (at once when a running session serves the request).
        internal static RestoreManagerResult ListSnapshots(
            SourceConfiguration configuration,
            RestoreSessionHost session,
            Action onApprovalRequested,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress)
        {
            return Run(
                configuration,
                "list_snapshots",
                string.Empty,
                string.Empty,
                string.Empty,
                new string[0],
                false,
                session,
                onApprovalRequested,
                onElevatedProcessStarted,
                onProgress);
        }

        internal static RestoreManagerResult ListTree(
            SourceConfiguration configuration,
            string snapshotId,
            string treePath,
            bool allowLegacyUnbound,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress)
        {
            return ListTree(
                configuration, snapshotId, treePath, allowLegacyUnbound, null, null, onElevatedProcessStarted, onProgress);
        }

        internal static RestoreManagerResult ListTree(
            SourceConfiguration configuration,
            string snapshotId,
            string treePath,
            bool allowLegacyUnbound,
            RestoreSessionHost session,
            Action onApprovalRequested,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress)
        {
            return Run(
                configuration,
                "list_tree",
                NormalizeSnapshotId(snapshotId),
                NormalizeTreePath(treePath),
                string.Empty,
                new string[0],
                allowLegacyUnbound,
                session,
                onApprovalRequested,
                onElevatedProcessStarted,
                onProgress);
        }

        internal static RestoreManagerResult Restore(
            SourceConfiguration configuration,
            string snapshotId,
            string target,
            IList<string> includes,
            bool allowLegacyUnbound,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress)
        {
            return Restore(
                configuration, snapshotId, target, includes, allowLegacyUnbound, null, null, onElevatedProcessStarted, onProgress);
        }

        internal static RestoreManagerResult Restore(
            SourceConfiguration configuration,
            string snapshotId,
            string target,
            IList<string> includes,
            bool allowLegacyUnbound,
            RestoreSessionHost session,
            Action onApprovalRequested,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress)
        {
            string normalizedTarget = SourceConfiguration.NormalizePath(target);
            return Run(
                configuration,
                "restore",
                NormalizeSnapshotId(snapshotId),
                string.Empty,
                normalizedTarget,
                includes ?? new string[0],
                allowLegacyUnbound,
                session,
                onApprovalRequested,
                onElevatedProcessStarted,
                onProgress);
        }

        // Looks for a file or folder by name in every backup the list shows (see RestoreFileSearch.cs). Only an approved restore
        // session serves a search, so without one (the earlier edition, or an engine that does not offer it) nothing is asked.
        internal static RestoreManagerResult FindFiles(
            SourceConfiguration configuration,
            RestoreSessionHost session,
            string text,
            string fromSnapshotId,
            Action onApprovalRequested,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress)
        {
            if (session == null)
            {
                return RestoreManagerResult.Failure(DashboardWindow.RestoreFlowSearchUnavailableMessage, -1);
            }
            return Run(
                configuration,
                "find_files",
                string.Empty,
                string.Empty,
                string.Empty,
                new string[0],
                false,
                session,
                onApprovalRequested,
                onElevatedProcessStarted,
                onProgress,
                text,
                fromSnapshotId);
        }

        // What changed between the backup that unusual changes were found in and the last backup before them. The manager takes
        // that earlier backup from its own record of those changes. Only an approved restore session serves it.
        internal static RestoreManagerResult ShowChanges(
            SourceConfiguration configuration,
            RestoreSessionHost session,
            string snapshotId,
            Action onElevatedProcessStarted)
        {
            return Run(
                configuration,
                "show_changes",
                NormalizeSnapshotId(snapshotId),
                string.Empty,
                string.Empty,
                new string[0],
                false,
                session,
                null,
                onElevatedProcessStarted,
                null);
        }

        internal static RestoreManagerResult RunRecoveryDrill(
            SourceConfiguration configuration,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress)
        {
            return Run(
                configuration,
                "restore_drill",
                string.Empty,
                string.Empty,
                string.Empty,
                new string[0],
                false,
                null,
                null,
                onElevatedProcessStarted,
                onProgress);
        }

        private static RestoreManagerResult Run(
            SourceConfiguration configuration,
            string action,
            string snapshotId,
            string treePath,
            string target,
            IList<string> includes,
            bool allowLegacyUnbound,
            RestoreSessionHost session,
            Action onApprovalRequested,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress,
            string findText = null,
            string findFromSnapshotId = null)
        {
            if (configuration == null)
            {
                return RestoreManagerResult.Failure(
                    "Your backup settings are unavailable.",
                    -1);
            }
            string managerPath = Path.Combine(
                configuration.InstallRoot,
                EngineProfile.Current.RestoreManagerFileName);
            if (!IsRegularFile(managerPath) || !IsRegularFile(configuration.ConfigurationPath))
            {
                return RestoreManagerResult.Failure(
                    "A part of Rewindle that restoring needs is missing. " + EngineProfile.Current.ReinstallAdvice(),
                    -1);
            }
            if (configuration.ConfigGeneration <= 0 ||
                string.IsNullOrWhiteSpace(configuration.PlanId))
            {
                return RestoreManagerResult.Failure(
                    "Your backup settings need to be updated before you can restore. Update or repair Rewindle, then try again.",
                    -1);
            }

            try
            {
                ValidateRequestFields(
                    action, snapshotId, treePath, target, includes, allowLegacyUnbound);
                RestoreFileSearch.ValidateRequest(action, findText, findFromSnapshotId);
                if (action == "find_files" && session == null)
                {
                    throw new ArgumentException("A file search is only served by a restore session.");
                }
                if (action == "show_changes" && session == null)
                {
                    throw new ArgumentException("A comparison of backups is only served by a restore session.");
                }
                string configHash = ComputeFileSha256(configuration.ConfigurationPath);
                string includesJson = new JavaScriptSerializer().Serialize(includes);
                byte[] includeBytes = new UTF8Encoding(false).GetBytes(includesJson);
                string includesHash = ComputeSha256(includeBytes);
                string includesBase64 = Convert.ToBase64String(includeBytes);
                WindowsIdentity identity = WindowsIdentity.GetCurrent();
                string userSid = identity.User == null ? null : identity.User.Value;
                if (string.IsNullOrWhiteSpace(userSid))
                {
                    return RestoreManagerResult.Failure(
                        "Rewindle could not tell which Windows account is signed in. Sign out and back in, then try again.",
                        -1);
                }
                if (session != null)
                {
                    if (action == "restore_drill")
                    {
                        throw new ArgumentException("A recovery drill is never served by a restore session.");
                    }
                    return RunInSession(
                        session,
                        configuration,
                        action,
                        snapshotId,
                        treePath,
                        target,
                        includesBase64,
                        includesHash,
                        configHash,
                        userSid,
                        allowLegacyUnbound,
                        onApprovalRequested,
                        onElevatedProcessStarted,
                        onProgress,
                        findText,
                        findFromSnapshotId);
                }
                string nonce = ElevatedRequestSecurity.CreateNonce();
                if (action == "restore_drill")
                {
                    target = BuildRecoveryDrillTarget(nonce);
                }
                string digest = ComputeRequestDigest(
                    userSid,
                    action,
                    configHash,
                    configuration.PlanId,
                    configuration.ConfigGeneration,
                    allowLegacyUnbound,
                    snapshotId,
                    treePath,
                    target,
                    includesHash,
                    nonce);
                string resultRoot = EngineProfile.Current.StateResultDirectory(ResultDirectoryName);
                string resultPath = Path.Combine(resultRoot, nonce + ".json");
                string progressPath = resultPath + ".progress.json";
                if (File.Exists(resultPath) || Directory.Exists(resultPath) ||
                    File.Exists(progressPath) || Directory.Exists(progressPath))
                {
                    return RestoreManagerResult.Failure(
                        "Rewindle could not start this step safely. Close Restore, open it again and try once more.",
                        -1);
                }
                string powerShell = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.System),
                    "WindowsPowerShell",
                    "v1.0",
                    "powershell.exe");
                if (!IsRegularFile(powerShell))
                {
                    return RestoreManagerResult.Failure(
                        "Windows PowerShell could not be found, and Restore needs it.",
                        -1);
                }

                List<string> arguments = new List<string>(new[]
                {
                    "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                    "-WindowStyle", "Hidden", "-File", managerPath,
                    "-Action", action,
                    "-IncludesBase64", includesBase64,
                    "-ExpectedUserSid", userSid,
                    "-ExpectedConfigSha256", configHash,
                    "-ExpectedPlanId", configuration.PlanId,
                    "-ExpectedConfigGeneration", configuration.ConfigGeneration.ToString(CultureInfo.InvariantCulture),
                    "-AllowLegacyUnbound", allowLegacyUnbound ? "1" : "0",
                    "-ResultPath", resultPath,
                    "-RequestNonce", nonce,
                    "-RequestDigest", digest
                });
                if (snapshotId.Length > 0)
                {
                    arguments.Add("-SnapshotId");
                    arguments.Add(snapshotId);
                }
                if (treePath.Length > 0)
                {
                    arguments.Add("-TreePath");
                    arguments.Add(treePath);
                }
                if (target.Length > 0 && action != "restore_drill")
                {
                    arguments.Add("-Target");
                    arguments.Add(target);
                }

                ProcessStartInfo start = new ProcessStartInfo();
                start.FileName = powerShell;
                start.Arguments = ElevatedRequestSecurity.BuildArgumentString(arguments);
                start.WorkingDirectory = configuration.InstallRoot;
                start.UseShellExecute = true;
                start.Verb = "runas";
                start.WindowStyle = ProcessWindowStyle.Hidden;
                start.ErrorDialog = false;
                int exitCode;
                InvokeSafely(onApprovalRequested);
                using (Process process = Process.Start(start))
                {
                    if (process == null)
                    {
                        return RestoreManagerResult.Failure(
                            "Windows did not start the restore. Try again and choose Yes on the Windows permission prompt.",
                            -1);
                    }
                    InvokeSafely(onElevatedProcessStarted);
                    string lastProgressFingerprint = string.Empty;
                    while (!process.WaitForExit(400))
                    {
                        PublishProgress(
                            progressPath,
                            nonce,
                            digest,
                            userSid,
                            action,
                            configuration.PlanId,
                            configuration.ConfigGeneration,
                            allowLegacyUnbound,
                            snapshotId,
                            target,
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
                        action,
                        configuration.PlanId,
                        configuration.ConfigGeneration,
                        allowLegacyUnbound,
                        snapshotId,
                        target,
                        onProgress,
                        ref lastProgressFingerprint);
                }
                return ReadBoundResult(
                    resultPath,
                    nonce,
                    digest,
                    userSid,
                    action,
                    configHash,
                    configuration.PlanId,
                    configuration.ConfigGeneration,
                    allowLegacyUnbound,
                    snapshotId,
                    treePath,
                    target,
                    includesHash,
                    exitCode,
                    configuration.RepositoryAccess);
            }
            catch (Win32Exception error)
            {
                return error.NativeErrorCode == 1223
                    ? RestoreManagerResult.Cancelled()
                    : RestoreManagerResult.Failure(Sanitize(error.Message), error.NativeErrorCode);
            }
            catch (Exception error)
            {
                return RestoreManagerResult.Failure(Sanitize(error.Message), -1);
            }
        }

        // One request through the flow's restore approval session. Its result is the document a single request writes to its
        // protected file, bound to the session's nonce and digest, and is checked by the same ValidateResult. A session that
        // had already ended (idle, lifetime, a changed plan) before it read the request is replaced once, with a new approval;
        // a session that ends while serving a request is never asked again for it.
        private static RestoreManagerResult RunInSession(
            RestoreSessionHost session,
            SourceConfiguration configuration,
            string action,
            string snapshotId,
            string treePath,
            string target,
            string includesBase64,
            string includesHash,
            string configHash,
            string userSid,
            bool allowLegacyUnbound,
            Action onApprovalRequested,
            Action onElevatedProcessStarted,
            Action<RestoreManagerProgress> onProgress,
            string findText,
            string findFromSnapshotId)
        {
            for (int attempt = 0; attempt < 2; attempt++)
            {
                RestoreSessionClient client = session.Acquire(
                    configuration,
                    configHash,
                    userSid,
                    onApprovalRequested,
                    onElevatedProcessStarted);
                RestoreSessionExchange exchange = client.Execute(
                    action,
                    snapshotId,
                    treePath,
                    target,
                    includesBase64,
                    allowLegacyUnbound,
                    onProgress,
                    findText,
                    findFromSnapshotId);
                if (exchange.EndedBeforeRequest)
                {
                    continue;
                }
                if (exchange.Result == null)
                {
                    return RestoreManagerResult.Failure(SanitizeAnswer(exchange.Error, action), -1);
                }
                return ValidateResult(
                    exchange.Result,
                    client.Nonce,
                    client.Digest,
                    userSid,
                    action,
                    configHash,
                    configuration.PlanId,
                    configuration.ConfigGeneration,
                    allowLegacyUnbound,
                    snapshotId,
                    treePath,
                    target,
                    includesHash,
                    exchange.ExitCode,
                    configuration.RepositoryAccess,
                    findText,
                    findFromSnapshotId);
            }
            return RestoreManagerResult.Failure(
                "The connection used for restoring ended before this step finished. Try again.",
                -1);
        }

        internal static string ComputeRequestDigest(
            string userSid,
            string action,
            string configHash,
            string planId,
            long configGeneration,
            bool allowLegacyUnbound,
            string snapshotId,
            string treePath,
            string target,
            string includesHash,
            string nonce)
        {
            string payload = string.Join("\n", new[]
            {
                RequestDomain,
                userSid,
                action,
                configHash.ToLowerInvariant(),
                planId,
                configGeneration.ToString(CultureInfo.InvariantCulture),
                allowLegacyUnbound ? "1" : "0",
                snapshotId ?? string.Empty,
                treePath ?? string.Empty,
                target ?? string.Empty,
                includesHash.ToLowerInvariant(),
                nonce.ToLowerInvariant()
            });
            return ComputeSha256(new UTF8Encoding(false).GetBytes(payload));
        }

        private static string BuildRecoveryDrillTarget(string nonce)
        {
            if (string.IsNullOrWhiteSpace(nonce) || nonce.Length != 64)
            {
                throw new ArgumentException("The recovery-drill nonce is invalid.");
            }
            string root = EngineProfile.Current.RestoreDrillsDirectory();
            return SourceConfiguration.NormalizePath(Path.Combine(root, "drill-" + nonce));
        }

        private static RestoreManagerResult ReadBoundResult(
            string resultPath,
            string nonce,
            string digest,
            string userSid,
            string action,
            string configHash,
            string planId,
            long generation,
            bool allowLegacyUnbound,
            string snapshotId,
            string treePath,
            string target,
            string includesHash,
            int exitCode,
            string repositoryAccess)
        {
            for (int attempt = 0; attempt < 20 && !File.Exists(resultPath); attempt++)
            {
                Thread.Sleep(50);
            }
            string resultRoot = Path.GetDirectoryName(resultPath);
            string stateRoot = string.IsNullOrWhiteSpace(resultRoot)
                ? null
                : Path.GetDirectoryName(resultRoot);
            if (!File.Exists(resultPath) || string.IsNullOrWhiteSpace(stateRoot) ||
                !string.Equals(Path.GetFileName(stateRoot), EngineProfile.Current.ProductDirectoryName, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFileName(resultRoot), ResultDirectoryName, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFileName(resultPath), nonce + ".json", StringComparison.Ordinal) ||
                !IsRegularFile(resultPath) ||
                !ElevatedRequestSecurity.HasProtectedResultAcl(stateRoot, userSid, true) ||
                !ElevatedRequestSecurity.HasProtectedResultAcl(resultRoot, userSid, true))
            {
                return RestoreManagerResult.Failure(
                    UnusedResultMessage(action, "Rewindle could not confirm the result of this step, so it was not used."),
                    exitCode);
            }
            try
            {
                using (FileStream stream = new FileStream(
                    resultPath,
                    FileMode.Open,
                    FileAccess.Read,
                    FileShare.Read,
                    8192,
                    FileOptions.SequentialScan))
                {
                    if (!ElevatedRequestSecurity.HasProtectedResultAcl(stream.GetAccessControl(), userSid) ||
                        stream.Length <= 0 || stream.Length > MaximumResultBytes)
                    {
                        return RestoreManagerResult.Failure(
                            UnusedResultMessage(action, "Rewindle could not confirm the result of this step, so it was not used."),
                            exitCode);
                    }
                    using (StreamReader reader = new StreamReader(
                        stream,
                        new UTF8Encoding(false, true),
                        true,
                        8192,
                        true))
                    {
                        JavaScriptSerializer serializer = new JavaScriptSerializer();
                        serializer.MaxJsonLength = MaximumResultBytes;
                        IDictionary<string, object> document =
                            serializer.DeserializeObject(reader.ReadToEnd()) as
                                IDictionary<string, object>;
                        return ValidateResult(
                            document,
                            nonce,
                            digest,
                            userSid,
                            action,
                            configHash,
                            planId,
                            generation,
                            allowLegacyUnbound,
                            snapshotId,
                            treePath,
                            target,
                            includesHash,
                            exitCode,
                            repositoryAccess);
                    }
                }
            }
            catch (Exception error)
            {
                return RestoreManagerResult.Failure(
                    UnusedResultMessage(
                        action,
                        "Rewindle could not confirm the result of this step (" + Sanitize(error.Message).TrimEnd('.') + "), so it was not used."),
                    exitCode);
            }
        }

        // A restore may already have put files in the chosen folder before its result is found wanting, so a result that is not used
        // never says that nothing changed there. Listing backups only reads, and the recovery drill restores into Rewindle's own folder.
        private static string UnusedResultMessage(string action, string reason)
        {
            return action == "restore"
                ? reason + " Some files may already be in the folder you chose, so check it before you try again. Your backups were not changed."
                : reason + " Your files and backups were not changed. Try again.";
        }

        private static RestoreManagerResult ValidateResult(
            IDictionary<string, object> document,
            string nonce,
            string digest,
            string userSid,
            string action,
            string configHash,
            string planId,
            long generation,
            bool allowLegacyUnbound,
            string snapshotId,
            string treePath,
            string target,
            string includesHash,
            int exitCode,
            string repositoryAccess,
            string findText = null,
            string findFromSnapshotId = null)
        {
            if (document == null || !FileSearchFieldsMatch(document, action, findText, findFromSnapshotId) ||
                ReadLong(document, "schema_version") != 1 ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_nonce"), nonce) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_digest"), digest) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_user_sid"), userSid) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "action"), action) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "expected_config_sha256"), configHash) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "plan_id"), planId) ||
                ReadLong(document, "config_generation") != generation ||
                ReadBoolean(document, "allow_legacy_unbound") != allowLegacyUnbound ||
                (action != "restore_drill" &&
                    !ElevatedRequestSecurity.FixedEquals(NullToEmpty(ReadOptionalString(document, "snapshot_id")), snapshotId)) ||
                !ElevatedRequestSecurity.FixedEquals(NullToEmpty(ReadOptionalString(document, "tree_path")), treePath) ||
                !PathOrEmptyEquals(ReadOptionalString(document, "target"), target) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(document, "includes_sha256"), includesHash))
            {
                return RestoreManagerResult.Failure(
                    UnusedResultMessage(action, "The result did not match what was asked for, so it was not used."),
                    exitCode);
            }
            bool ok = ReadBoolean(document, "ok");
            int backendExitCode = checked((int)ReadLong(document, "backend_exit_code"));
            string error = ReadOptionalString(document, "error");
            IDictionary<string, object> payload = ReadOptionalObject(document, "payload");
            bool? historyRecorded = ReadOptionalBoolean(document, "history_recorded");
            string historyError = ReadOptionalString(document, "history_error");
            if (action == "list_snapshots" && ok && exitCode == 0 && backendExitCode == 0)
            {
                return RestoreManagerResult.SuccessSnapshots(
                    ParseSnapshots(payload, planId),
                    ReadOptionalLong(payload, "unreadable_backups") ?? 0);
            }
            if (action == "list_tree" && ok && exitCode == 0 && backendExitCode == 0)
            {
                IList<RestoreTreeEntry> entries = ParseTree(payload, snapshotId, planId, allowLegacyUnbound, treePath);
                return entries == null
                    ? RestoreManagerResult.FolderNotInBackup()
                    : RestoreManagerResult.SuccessTree(entries);
            }
            if (action == "show_changes" && ok && exitCode == 0 && backendExitCode == 0)
            {
                return RestoreManagerResult.SuccessChanges(ParseChanges(payload, planId, snapshotId));
            }
            if (action == "find_files" && ok && exitCode == 0 && backendExitCode == 0)
            {
                try
                {
                    return RestoreManagerResult.SuccessFileSearch(
                        RestoreFileSearch.Parse(payload, planId, findText, findFromSnapshotId));
                }
                catch (InvalidDataException)
                {
                    return RestoreManagerResult.Failure(
                        UnusedResultMessage(action, "Rewindle could not confirm the result of this step, so it was not used."),
                        exitCode);
                }
            }
            if ((action == "restore" || action == "restore_drill") && payload != null)
            {
                string actualSnapshotId = action == "restore_drill"
                    ? NullToEmpty(ReadOptionalString(document, "snapshot_id"))
                    : snapshotId;
                if (!IsExactSnapshotId(actualSnapshotId))
                {
                    return RestoreManagerResult.Failure(
                        UnusedResultMessage(action, "The result named a different backup than the one you chose, so it was not used."),
                        exitCode);
                }
                ProtectedRestoreReport report = ParseReport(
                    payload, actualSnapshotId, planId, target, allowLegacyUnbound);
                if (action == "restore_drill" && ok && exitCode == 0 &&
                    backendExitCode == 0 && report.Verified && report.Result == "verified")
                {
                    ValidateRecoveryDrillReport(payload, report, generation, repositoryAccess);
                }
                if (ok && exitCode == 0 && backendExitCode == 0 && report.Verified &&
                    report.Result == "verified")
                {
                    if (action == "restore_drill" && historyRecorded != true)
                    {
                        return RestoreManagerResult.EvidenceFailure(
                            report,
                            "The sample was restored and verified, but readiness evidence was not recorded.",
                            exitCode,
                            Sanitize(historyError));
                    }
                    return RestoreManagerResult.SuccessRestore(
                        report, historyRecorded, Sanitize(historyError));
                }
                if (action == "restore_drill" && !ok && exitCode != 0 &&
                    backendExitCode == 0 && report.Verified && report.Result == "verified" &&
                    historyRecorded == false)
                {
                    return RestoreManagerResult.EvidenceFailure(
                        report,
                        Sanitize(error),
                        exitCode,
                        Sanitize(historyError));
                }
                if (!ok && exitCode != 0 &&
                    (report.Result == "partial" || report.PartialTargetRetained))
                {
                    return RestoreManagerResult.PartialRestore(
                        report,
                        SanitizeAnswer(DescribeResticFailure(error ?? report.ErrorMessage, report), action),
                        exitCode,
                        historyRecorded,
                        Sanitize(historyError));
                }
            }
            if (!ok && exitCode != 0)
            {
                // A search's refusals keep the service's words, which the window reads, and a restore's never say nothing changed
                // (see SanitizeAnswer).
                return RestoreManagerResult.Failure(SanitizeAnswer(error, action), exitCode);
            }
            return RestoreManagerResult.Failure(
                "Rewindle could not confirm the result of this step. Try again.",
                exitCode);
        }

        // A search's result also says which search it answers (a hash of the text, and where it started); no other result
        // carries either field.
        private static bool FileSearchFieldsMatch(
            IDictionary<string, object> document,
            string action,
            string findText,
            string findFromSnapshotId)
        {
            string textHash = ReadOptionalString(document, "find_text_sha256");
            string from = ReadOptionalString(document, "find_from_snapshot_id");
            if (action != "find_files")
            {
                return textHash == null && from == null;
            }
            return ElevatedRequestSecurity.FixedEquals(textHash, RestoreFileSearchText.Sha256(findText)) &&
                ElevatedRequestSecurity.FixedEquals(from, findFromSnapshotId);
        }

        private static IList<RestoreSnapshot> ParseSnapshots(
            IDictionary<string, object> payload,
            string planId)
        {
            if (payload == null || ReadString(payload, "schema") !=
                    EngineProfile.Current.SnapshotListSchema)
            {
                throw new InvalidDataException("The snapshot-list payload schema is invalid.");
            }
            IDictionary<string, object> binding = ReadObject(payload, "binding");
            if (!ElevatedRequestSecurity.FixedEquals(ReadString(binding, "plan_id"), planId) ||
                ReadString(binding, "legacy_match_policy") !=
                    "exact-host-scheduled-tags-and-sources")
            {
                throw new InvalidDataException("The snapshot list belongs to another backup plan.");
            }
            List<RestoreSnapshot> result = new List<RestoreSnapshot>();
            foreach (object item in ReadItems(payload, "snapshots"))
            {
                IDictionary<string, object> snapshot = item as IDictionary<string, object>;
                if (snapshot == null)
                {
                    throw new InvalidDataException("The snapshot list contains a non-object item.");
                }
                string id = ReadString(snapshot, "id");
                string bindingState = ReadString(snapshot, "binding_state");
                long generation;
                if (!IsExactSnapshotId(id))
                {
                    throw new InvalidDataException("The snapshot list contains an invalid immutable ID.");
                }
                if (bindingState == "plan")
                {
                    generation = ReadLong(snapshot, "config_generation");
                    if (!ElevatedRequestSecurity.FixedEquals(ReadString(snapshot, "plan_id"), planId) || generation <= 0)
                    {
                        throw new InvalidDataException(
                            "The snapshot list contains invalid plan-binding metadata.");
                    }
                }
                else if (bindingState == "legacy_unbound")
                {
                    generation = 0;
                    if (ReadOptionalString(snapshot, "plan_id") != null ||
                        ReadOptionalLong(snapshot, "config_generation") != null)
                    {
                        throw new InvalidDataException(
                            "A legacy snapshot unexpectedly contains plan-binding metadata.");
                    }
                }
                else
                {
                    throw new InvalidDataException("The snapshot list contains an unknown binding.");
                }
                IDictionary<string, object> summary = ReadOptionalObject(snapshot, "summary");
                long files = summary == null ? 0 : ReadOptionalLong(summary, "total_files_processed") ?? 0;
                long bytes = summary == null ? 0 : ReadOptionalLong(summary, "total_bytes_processed") ?? 0;
                result.Add(new RestoreSnapshot(
                    id,
                    ReadOptionalString(snapshot, "short_id") ?? id.Substring(0, 8),
                    ReadOptionalString(snapshot, "time") ?? string.Empty,
                    ReadOptionalString(snapshot, "hostname") ?? string.Empty,
                    generation,
                    files,
                    bytes,
                    JoinStrings(ReadItems(snapshot, "paths")),
                    bindingState));
            }
            return result;
        }

        // Null when the backup does not hold the folder, which Restic lists as it does a folder with nothing in it.
        private static IList<RestoreTreeEntry> ParseTree(
            IDictionary<string, object> payload,
            string snapshotId,
            string planId,
            bool allowLegacyUnbound,
            string treePath)
        {
            if (payload == null || ReadString(payload, "schema") !=
                    EngineProfile.Current.SnapshotTreeSchema ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(payload, "snapshot_id"), snapshotId))
            {
                throw new InvalidDataException("The snapshot-tree payload binding is invalid.");
            }
            IDictionary<string, object> snapshot = ReadObject(payload, "snapshot");
            string expectedBinding = allowLegacyUnbound ? "legacy_unbound" : "plan";
            if (ReadString(payload, "snapshot_binding") != expectedBinding ||
                ReadString(snapshot, "binding_state") != expectedBinding ||
                (!allowLegacyUnbound && !ElevatedRequestSecurity.FixedEquals(ReadString(snapshot, "plan_id"), planId)) ||
                (allowLegacyUnbound &&
                    (ReadOptionalString(snapshot, "plan_id") != null ||
                     ReadOptionalLong(snapshot, "config_generation") != null)))
            {
                throw new InvalidDataException("The snapshot tree belongs to another backup plan.");
            }
            List<RestoreTreeEntry> entries = new List<RestoreTreeEntry>();
            string folder = (treePath ?? string.Empty).TrimEnd('/');
            bool sawSnapshotRecord = false;
            bool sawFolderRecord = false;
            foreach (object item in ReadItems(payload, "entries"))
            {
                IDictionary<string, object> entry = item as IDictionary<string, object>;
                if (entry == null)
                {
                    throw new InvalidDataException("The snapshot tree contains a non-object entry.");
                }
                // `restic ls` also prints a record that describes the backup, and the listed folder itself. restore.py leaves
                // both out, but the restore.py of an engine installed earlier passes on everything Restic printed.
                if (ReadOptionalString(entry, "struct_type") == "snapshot")
                {
                    sawSnapshotRecord = true;
                    continue;
                }
                if (folder.Length > 0 && string.Equals(ReadOptionalString(entry, "path"), folder, StringComparison.Ordinal))
                {
                    sawFolderRecord = true;
                    continue;
                }
                string type = ReadOptionalString(entry, "type") ?? string.Empty;
                if (type != "file" && type != "dir" && type != "symlink" && type != "socket" &&
                    type != "dev" && type != "fifo")
                {
                    throw new InvalidDataException("The snapshot tree contains an invalid entry type.");
                }
                entries.Add(new RestoreTreeEntry(
                    ReadOptionalString(entry, "name") ?? string.Empty,
                    ReadOptionalString(entry, "path") ?? string.Empty,
                    type,
                    ReadOptionalLong(entry, "size") ?? 0,
                    ReadOptionalTime(entry, "mtime")));
            }
            // Folders first, then names as Explorer orders them: without regard to capitals, and "file2" before "file10".
            entries.Sort(delegate(RestoreTreeEntry left, RestoreTreeEntry right)
            {
                int order = (left.EntryType == "dir" ? 0 : 1).CompareTo(right.EntryType == "dir" ? 0 : 1);
                if (order == 0)
                {
                    order = StrCmpLogicalW(left.Name, right.Name);
                }
                return order != 0 ? order : string.CompareOrdinal(left.Name, right.Name);
            });
            // restore.py says whether it found the folder. In what an earlier one passes on, a missing folder shows as the
            // snapshot's record with none for the folder.
            bool missing = ReadOptionalBoolean(payload, "folder_found") == false ||
                (folder.Length > 0 && sawSnapshotRecord && !sawFolderRecord);
            return missing ? null : entries;
        }

        [DllImport("shlwapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int StrCmpLogicalW(string left, string right);

        private static DateTimeOffset? ReadOptionalTime(IDictionary<string, object> document, string name)
        {
            object value;
            DateTimeOffset parsed;
            return document.TryGetValue(name, out value) && value is string &&
                DateTimeOffset.TryParse((string)value, CultureInfo.InvariantCulture, DateTimeStyles.None, out parsed) &&
                parsed.Year > 1
                    ? parsed
                    : (DateTimeOffset?)null;
        }

        internal static ChangeSummary ParseChanges(IDictionary<string, object> payload, string planId, string snapshotId)
        {
            if (payload == null || ReadString(payload, "schema") != EngineProfile.Current.ChangeSummarySchema ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(ReadObject(payload, "binding"), "plan_id"), planId) ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(payload, "to_snapshot_id"), snapshotId))
            {
                throw new InvalidDataException("The comparison is of other backups.");
            }
            ChangeSummary summary = new ChangeSummary();
            DateTimeOffset? from = ReadOptionalTime(payload, "from_time");
            DateTimeOffset? to = ReadOptionalTime(payload, "to_time");
            summary.FromUtc = from.HasValue ? from.Value.UtcDateTime : (DateTime?)null;
            summary.ToUtc = to.HasValue ? to.Value.UtcDateTime : (DateTime?)null;
            summary.Complete = ReadBoolean(payload, "complete");
            summary.Total = ReadChangedFolder(payload, string.Empty);
            summary.MoreFolders = ReadLong(payload, "more_folders");
            foreach (object item in ReadItems(payload, "folders"))
            {
                IDictionary<string, object> folder = item as IDictionary<string, object>;
                if (folder != null && summary.Folders.Count < 30)
                {
                    summary.Folders.Add(ReadChangedFolder(folder, PrintableText(ReadString(folder, "path"))));
                }
            }
            IDictionary<string, object> examples = ReadObject(payload, "examples");
            ReadExampleFiles(examples, "added", summary.AddedFiles);
            ReadExampleFiles(examples, "changed", summary.ChangedFiles);
            ReadExampleFiles(examples, "removed", summary.RemovedFiles);
            return summary;
        }

        private static ChangedFolder ReadChangedFolder(IDictionary<string, object> document, string path)
        {
            return new ChangedFolder
            {
                Path = path,
                Added = ReadLong(document, "added"),
                Changed = ReadLong(document, "changed"),
                Removed = ReadLong(document, "removed")
            };
        }

        private static void ReadExampleFiles(IDictionary<string, object> examples, string name, IList<string> files)
        {
            foreach (object item in ReadItems(examples, name))
            {
                string path = item as string;
                if (path != null && files.Count < 10)
                {
                    files.Add(PrintableText(path));
                }
            }
        }

        // A file name from a backup, which may hold characters that would break the line it is shown on.
        private static string PrintableText(string value)
        {
            return Regex.Replace(value, @"[\p{Cc}]", " ");
        }

        private static ProtectedRestoreReport ParseReport(
            IDictionary<string, object> payload,
            string snapshotId,
            string planId,
            string target,
            bool allowLegacyUnbound)
        {
            string expectedBinding = allowLegacyUnbound ? "legacy_unbound" : "plan";
            if (ReadString(payload, "schema") != EngineProfile.Current.RestoreReportSchema ||
                !ElevatedRequestSecurity.FixedEquals(ReadString(payload, "snapshot_id"), snapshotId) ||
                ReadString(payload, "snapshot_binding") != expectedBinding ||
                (!allowLegacyUnbound && !ElevatedRequestSecurity.FixedEquals(ReadString(payload, "plan_id"), planId)) ||
                (allowLegacyUnbound &&
                    (ReadOptionalString(payload, "plan_id") != null ||
                     ReadOptionalLong(payload, "snapshot_generation") != null)) ||
                !PathOrEmptyEquals(ReadString(payload, "target"), target))
            {
                throw new InvalidDataException("The protected restore report binding is invalid.");
            }
            string result = ReadString(payload, "result");
            if (result != "verified" && result != "partial" && result != "error")
            {
                throw new InvalidDataException("The protected restore report result is invalid.");
            }
            ProtectedRestoreReport report = new ProtectedRestoreReport(
                result,
                snapshotId,
                target,
                ReadBoolean(payload, "verified"),
                ReadBoolean(payload, "partial_target_retained"),
                checked((int)(ReadOptionalLong(payload, "restic_exit_code") ?? -1)),
                ReadOptionalString(payload, "error"),
                expectedBinding);
            report.FailedCount = Math.Max(0, ReadOptionalLong(payload, "failed_item_count") ?? 0);
            report.FailureReason = ReadOptionalString(payload, "failure_reason") ?? string.Empty;
            object listed;
            if (payload.TryGetValue("failed_items", out listed) && listed != null)
            {
                foreach (object item in ReadItems(payload, "failed_items"))
                {
                    string path = item as string;
                    if (path != null && report.FailedItems.Count < 10)
                    {
                        report.FailedItems.Add(Regex.Replace(path, @"[\p{Cc}]", " "));
                    }
                }
            }
            return report;
        }

        // The credential a restore drill used, by how the bound configuration opens its backups: a backup with a password is drilled with
        // its recovery key ("recovery_key"), a backup without one with no key at all ("none"). A report that names the other source, or a
        // configuration whose mode is not known (null), is not used.
        internal static string ExpectedDrillCredentialSource(string repositoryAccess)
        {
            if (string.Equals(repositoryAccess, "password", StringComparison.Ordinal))
            {
                return "recovery_key";
            }
            if (string.Equals(repositoryAccess, "no_password", StringComparison.Ordinal))
            {
                return "none";
            }
            return null;
        }

        private static void ValidateRecoveryDrillReport(
            IDictionary<string, object> payload,
            ProtectedRestoreReport report,
            long generation,
            string repositoryAccess)
        {
            string expectedSource = ExpectedDrillCredentialSource(repositoryAccess);
            long? sampleCount = ReadOptionalLong(payload, "sample_file_count");
            long? sampleBytes = ReadOptionalLong(payload, "sample_bytes");
            long? canaryBytes = ReadOptionalLong(payload, "canary_bytes");
            string canaryHash = ReadOptionalString(payload, "canary_sha256");
            string sampleHash = ReadOptionalString(payload, "sample_paths_sha256");
            if (ReadString(payload, "drill_kind") != "recovery_key_representative" ||
                expectedSource == null ||
                ReadString(payload, "credential_source") != expectedSource ||
                ReadLong(payload, "snapshot_generation") != generation ||
                !ReadBoolean(payload, "canary_verified") ||
                canaryBytes == null || canaryBytes.Value < 0 ||
                !IsLowerHex(canaryHash, 64) ||
                ReadString(payload, "sample_policy") !=
                    "one-or-two-bounded-files-per-source-v1" ||
                sampleCount == null || sampleCount.Value < 2 || sampleCount.Value > 8 ||
                sampleBytes == null || sampleBytes.Value <= 0 ||
                sampleBytes.Value > 32L * 1024L * 1024L ||
                !IsLowerHex(sampleHash, 64) ||
                report.PartialTargetRetained)
            {
                throw new InvalidDataException(
                    "The protected recovery-drill report is incomplete or invalid.");
            }
        }

        private static void PublishProgress(
            string progressPath,
            string nonce,
            string digest,
            string userSid,
            string action,
            string planId,
            long generation,
            bool allowLegacyUnbound,
            string snapshotId,
            string target,
            Action<RestoreManagerProgress> callback,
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
                if (fingerprint == lastFingerprint || item.Length <= 0 ||
                    item.Length > 256 * 1024 ||
                    (item.Attributes & FileAttributes.ReparsePoint) != 0 ||
                    !ElevatedRequestSecurity.HasProtectedResultAcl(progressPath, userSid, false))
                {
                    return;
                }
                IDictionary<string, object> document =
                    new JavaScriptSerializer().DeserializeObject(
                        File.ReadAllText(progressPath, Encoding.UTF8)) as IDictionary<string, object>;
                if (document == null || ReadLong(document, "schema_version") != 1 ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_nonce"), nonce) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_digest"), digest) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "request_user_sid"), userSid) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "action"), action) ||
                    !ElevatedRequestSecurity.FixedEquals(ReadString(document, "plan_id"), planId) ||
                    ReadLong(document, "config_generation") != generation ||
                    ReadBoolean(document, "allow_legacy_unbound") != allowLegacyUnbound ||
                    !ProgressSnapshotMatches(action, ReadOptionalString(document, "snapshot_id"), snapshotId) ||
                    !PathOrEmptyEquals(ReadOptionalString(document, "target"), target) ||
                    ReadBoolean(document, "cancellable"))
                {
                    return;
                }
                lastFingerprint = fingerprint;
                callback(new RestoreManagerProgress(
                    ReadString(document, "stage"),
                    ReadString(document, "message"),
                    checked((int)ReadLong(document, "percent"))));
            }
            catch
            {
                // Progress is advisory. The protected final result is authoritative.
            }
        }

        private static void ValidateRequestFields(
            string action,
            string snapshotId,
            string treePath,
            string target,
            IList<string> includes,
            bool allowLegacyUnbound)
        {
            if (action != "list_snapshots" && action != "list_tree" &&
                action != "restore" && action != "restore_drill" && action != "find_files" && action != "show_changes")
            {
                throw new ArgumentException("The protected restore action is invalid.");
            }
            if ((action == "list_tree" || action == "restore" || action == "show_changes") && !IsExactSnapshotId(snapshotId))
            {
                throw new ArgumentException("Choose one exact snapshot before continuing.");
            }
            // A file search names no backup or folder of its own: it starts from a backup it carries in its own fields.
            if ((action == "list_snapshots" || action == "restore_drill" || action == "find_files") && snapshotId.Length != 0)
            {
                throw new ArgumentException("Snapshot listing must not include a snapshot selector.");
            }
            if (action == "find_files" && (treePath.Length != 0 || target.Length != 0))
            {
                throw new ArgumentException("A file search takes no folder or destination.");
            }
            if (action == "show_changes" && (treePath.Length != 0 || target.Length != 0 || allowLegacyUnbound))
            {
                throw new ArgumentException("A comparison takes only the backup the changes were found in.");
            }
            if ((action == "list_snapshots" || action == "restore_drill" || action == "find_files") && allowLegacyUnbound)
            {
                throw new ArgumentException(
                    "Legacy snapshot access is not valid for a snapshot-list request.");
            }
            if (action == "list_tree" && treePath.Length > 0 &&
                (!treePath.StartsWith("/", StringComparison.Ordinal) || treePath.IndexOf('\\') >= 0 ||
                 treePath.Length > 1024))
            {
                throw new ArgumentException("The snapshot folder path is invalid.");
            }
            if (action == "restore" && string.IsNullOrWhiteSpace(target))
            {
                throw new ArgumentException("Choose a new or empty restore destination.");
            }
            if (action == "restore_drill" &&
                (treePath.Length != 0 || target.Length != 0 || includes.Count != 0))
            {
                throw new ArgumentException(
                    "The protected manager derives every recovery-drill selector and target.");
            }
            if (includes == null || includes.Count > 64)
            {
                throw new ArgumentException("The restore selection exceeds 64 paths.");
            }
            foreach (string include in includes)
            {
                if (string.IsNullOrWhiteSpace(include) || include.Length > 1024 ||
                    include.IndexOf('\0') >= 0)
                {
                    throw new ArgumentException("A restore include path is invalid.");
                }
            }
            if (action != "restore" && includes.Count != 0)
            {
                throw new ArgumentException("File selections are only valid for restore requests.");
            }
        }

        private static string NormalizeSnapshotId(string value)
        {
            string result = (value ?? string.Empty).Trim().ToLowerInvariant();
            if (!IsExactSnapshotId(result))
            {
                throw new ArgumentException("Choose one exact snapshot before continuing.");
            }
            return result;
        }

        private static string NormalizeTreePath(string value)
        {
            string result = (value ?? string.Empty).Trim();
            return result == "/" ? "/" : result.TrimEnd('/');
        }

        private static bool IsExactSnapshotId(string value)
        {
            if (value == null || value.Length != 64)
            {
                return false;
            }
            foreach (char item in value)
            {
                if (!((item >= '0' && item <= '9') || (item >= 'a' && item <= 'f')))
                {
                    return false;
                }
            }
            return true;
        }

        internal static bool IsLowerHex(string value, int length)
        {
            if (value == null || value.Length != length) return false;
            foreach (char item in value)
            {
                if (!((item >= '0' && item <= '9') || (item >= 'a' && item <= 'f')))
                {
                    return false;
                }
            }
            return true;
        }

        internal static string ComputeFileSha256(string path)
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
                    throw new InvalidDataException("The protected configuration has an invalid size.");
                }
                return ToLowerHex(algorithm.ComputeHash(stream));
            }
        }

        internal static string ComputeSha256(byte[] bytes)
        {
            using (SHA256 algorithm = SHA256.Create())
            {
                return ToLowerHex(algorithm.ComputeHash(bytes));
            }
        }

        private static string ToLowerHex(byte[] bytes)
        {
            StringBuilder builder = new StringBuilder(bytes.Length * 2);
            foreach (byte item in bytes)
            {
                builder.Append(item.ToString("x2", CultureInfo.InvariantCulture));
            }
            return builder.ToString();
        }

        internal static bool IsRegularFile(string path)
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

        internal static void InvokeSafely(Action callback)
        {
            if (callback == null)
            {
                return;
            }
            try { callback(); }
            catch { }
        }

        internal static string Sanitize(string value)
        {
            return SanitizeAnswer(value, null);
        }

        // `action` is the request the message answers. A listing that fails changes nothing, but a restore may already have copied
        // files before its channel failed, so for one the session's failures point at the chosen folder instead of saying nothing changed.
        internal static string SanitizeAnswer(string value, string action)
        {
            if (string.IsNullOrWhiteSpace(value))
            {
                return "The restore step failed.";
            }
            StringBuilder result = new StringBuilder();
            foreach (char item in value)
            {
                if (!char.IsControl(item) || item == '\t')
                {
                    result.Append(item);
                }
                if (result.Length >= 2000)
                {
                    break;
                }
            }
            string safe = result.ToString().Trim();
            // A search words this one itself (the window's DescribeRestoreFlowSearchFailure).
            if (action != "find_files" && safe.IndexOf("already holds the run lock", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return "A backup or another task is using your backups right now. Try again when it has finished.";
            }
            return safe.Length == 0 ? "The restore step failed." : PlainBackendMessage(safe, action == "restore");
        }

        // The restore backend's own refusals of a destination, in the words the destination step uses (it checks these first, so one
        // reaching here means the folder changed between the check and the restore). Anything else is shown as the backend wrote it.
        private static string PlainBackendMessage(string message, bool restoring)
        {
            string text = message.ToLowerInvariant();
            string outcome = restoring
                ? " Some files may already be in the folder you chose, so check it before you try again. If this keeps happening, restart Rewindle."
                : " Nothing was changed. Try again; if it keeps happening, restart Rewindle.";
            // The channel to the elevated restore step failed (the session host's own wording is for the log, not for a person).
            // The two that say something a person can act on come first: a restore step that is not Rewindle's own, and an answer that cannot be trusted.
            if (text.Contains("restore session") && text.Contains("could not be verified"))
            {
                return "Rewindle could not confirm that the restore step is its own, so nothing was sent to it. Try again; if it keeps happening, restart Rewindle.";
            }
            if (text.Contains("restore session") &&
                (text.Contains("size limit") || text.Contains("refused this dashboard") || text.Contains("not the one this dashboard asked for")))
            {
                return "The restore step did not answer the way Rewindle expected, so its answer was not used." + outcome;
            }
            if (text.Contains("restore session"))
            {
                return "Rewindle lost its connection to the restore step." + outcome;
            }
            // The restore tool refuses while a change is unfinished, naming that change's record.
            if (text.Contains("pending protected-operation journal"))
            {
                return text.Contains("credential-rotation")
                    ? "A key change didn’t finish, so your backups can’t be opened yet. Open Recovery readiness, choose Resume key rotation, then try again."
                    : text.Contains("repository-relocation")
                        ? "A move of your backup location didn’t finish, so your backups can’t be opened yet. Choose Repair interrupted move, then try again."
                        : "A change to your backup settings didn’t finish, so your backups can’t be opened yet. Restart Rewindle, then try again.";
            }
            if (text.Contains("restore target must be absent or an empty directory"))
            {
                return "That folder already has files in it. Choose a new or empty folder; Rewindle never overwrites files.";
            }
            if (text.Contains("restore target must not be inside a windows or program folder"))
            {
                return DashboardWindow.RestoreFlowSystemFolderMessage;
            }
            if (text.Contains("restore target must be on a drive that keeps folder permissions"))
            {
                return "That drive cannot keep restored files private while Rewindle restores them. Choose a folder on another drive.";
            }
            if (text.Contains("restore target changed while it was being prepared"))
            {
                return "That folder changed while Rewindle was getting it ready, so nothing was restored. Choose the folder again and try once more.";
            }
            if (text.Contains("restore target path is too long"))
            {
                return "The path to that folder is too long, so nothing was restored. Choose a folder closer to the top of a drive, for example a new folder named Rewindle restore.";
            }
            // Rare refusals from getting the folder ready, all before anything is restored.
            if (text.Contains("restore target contains an invalid folder name") ||
                text.Contains("windows and program folders could not be identified") ||
                text.Contains("the current windows account could not be identified"))
            {
                return "Rewindle could not get that folder ready safely, so nothing was restored. Try again or choose a different folder; if it keeps happening, restart Rewindle.";
            }
            if (text.Contains("the restore folder changed during the restore"))
            {
                return "Rewindle could not finish putting the restored files in place." + outcome;
            }
            // Restic finished without an error, but restore.py did not find every chosen item in the folder afterwards. Its count
            // ("2 of 2 missing") tells a restore that brought back none of them from one that left some out.
            if (text.Contains("without restoring every chosen item"))
            {
                int missing;
                int chosen;
                bool none = TryReadMissingChosenItems(text, out missing, out chosen) && missing == chosen;
                return (none ? "None of the items you chose were restored" : "Some of the items you chose were not restored") +
                    ", even though the restore finished without an error. To try again, choose the folder that holds them and a new empty folder to restore into.";
            }
            // restore.py refuses an item that is not one path as the backup lists it, before anything is restored. The dashboard
            // sends only items picked from the backup's own list, but the older restore window also takes typed paths.
            if (text.Contains("an include must be one item's path"))
            {
                return "One of the items to restore is not written the way the backup lists it, so nothing was restored. Choose the items again from the list of what is in the backup, or choose the folder that holds them, then try again.";
            }
            if (text.Contains("restore target must not overlap"))
            {
                return "That folder is part of what Rewindle backs up or where its backups are kept. Choose a different folder, for example a new folder on another drive.";
            }
            if (text.Contains("reparse point"))
            {
                return "This folder is inside OneDrive or is a shortcut or link, which Rewindle cannot restore into. Choose a folder that is not synced to OneDrive, for example a new folder on a local drive.";
            }
            if (text.Contains("restore target must be on a") && text.Contains("local drive"))
            {
                return "Choose a folder on a drive that is ready and connected to this computer. Network folders cannot be used.";
            }
            if (text.Contains("restore target must not be a drive root"))
            {
                return "Choose a folder on the drive, not the top of the drive itself. A new folder named Rewindle restore works well.";
            }
            // What stops a restore before it chooses a backup.
            if (text.Contains("the record of the backup you chose cannot be read"))
            {
                return "The record of the backup you chose cannot be read, so it may be damaged. Choose another backup.";
            }
            if (text.Contains("did not match a snapshot") || text.Contains("is not part of this backup plan"))
            {
                return "That backup is no longer there, so nothing was restored. Close Restore, open it again and choose a backup from the list.";
            }
            if (text.Contains("repository volume mismatch"))
            {
                return "The drive holding your backups is not the one Rewindle set them up on, so nothing was restored. Connect your usual backup drive and try again.";
            }
            if (text.Contains("not an initialized restic repository") || text.Contains("the backup location could not be opened"))
            {
                return "Rewindle could not open your backup location. Check that the backup drive or Google Drive folder is connected, then try again.";
            }
            return DescribeResticFailure(message, null);
        }

        private static readonly Regex ResticExitFailure = new Regex(
            @"^Restic (restore|restore check|repository query|snapshot query|tree query|comparison|bounded representative sample query) failed with exit code (\d{1,4})(; the alternate target was retained for inspection)?(; (.*))?$",
            RegexOptions.CultureInvariant | RegexOptions.IgnoreCase | RegexOptions.Singleline);

        // restore.py's words for a Restic that failed name an exit code. This says why in plain words, with how many items were
        // left out when restore.py counted them, and keeps what it wrote after that; anything else is returned as it is (for a
        // locked backup, exit code 11, restore.py says so itself in place of the code).
        internal static string DescribeResticFailure(string message, ProtectedRestoreReport report)
        {
            Match match = ResticExitFailure.Match((message ?? string.Empty).Trim());
            if (!match.Success)
            {
                return message;
            }
            int code = int.Parse(match.Groups[2].Value, NumberStyles.None, CultureInfo.InvariantCulture);
            bool restore = string.Equals(match.Groups[1].Value, "restore", StringComparison.OrdinalIgnoreCase);
            string text;
            switch (report == null ? string.Empty : report.FailureReason)
            {
                case "disk_full":
                    text = "The drive you restored to ran out of space.";
                    break;
                case "antivirus":
                    text = "Antivirus software stopped some files from being written.";
                    break;
                case "backup_unreadable":
                    text = "Some of your backup could not be read. Check that the backup drive or Google Drive folder is connected, then restore again.";
                    break;
                case "access_denied":
                    text = "Windows did not allow some items to be written.";
                    break;
                case "in_use":
                    text = "Another program was using some of the files.";
                    break;
                case "drive_error":
                    text = "A drive stopped responding. Check that it is still connected.";
                    break;
                default:
                    if (code == 10)
                    {
                        text = "Rewindle did not find your backups where it keeps them. Check that the backup drive or Google Drive folder is connected, then try again.";
                    }
                    else if (code == 12)
                    {
                        text = "Your backups did not accept their saved password or recovery key. Open the Restore page and choose Check recovery readiness.";
                    }
                    else
                    {
                        text = restore
                            ? "The restore stopped before it finished."
                            : "Rewindle could not read your backups. Check that the backup drive or Google Drive folder is connected, then try again.";
                    }
                    break;
            }
            if (report != null && report.FailedCount > 0)
            {
                text += report.FailedCount == 1
                    ? " 1 item could not be restored."
                    : " " + report.FailedCount.ToString("N0", CultureInfo.CurrentCulture) + " items could not be restored.";
            }
            string rest = match.Groups[5].Value.Trim();
            return rest.Length == 0 ? text : text + " " + rest;
        }

        private static readonly Regex MissingChosenItemsCount = new Regex(
            @"without restoring every chosen item \((\d{1,4}) of (\d{1,4}) missing\)",
            RegexOptions.CultureInvariant | RegexOptions.IgnoreCase);

        // restore.py's count of the chosen items that were not in the folder after Restic finished, "(N of M missing)".
        internal static bool TryReadMissingChosenItems(string message, out int missing, out int chosen)
        {
            missing = 0;
            chosen = 0;
            Match match = MissingChosenItemsCount.Match(message ?? string.Empty);
            if (!match.Success)
            {
                return false;
            }
            missing = int.Parse(match.Groups[1].Value, NumberStyles.None, CultureInfo.InvariantCulture);
            chosen = int.Parse(match.Groups[2].Value, NumberStyles.None, CultureInfo.InvariantCulture);
            return missing > 0 && missing <= chosen;
        }

        // A restore that Restic finished without bringing back any of the chosen items: none of them is in the folder, so nothing
        // that describes the result may say that some files were copied there. Nor may it when Restic could not open the backups
        // at all (locked, exit code 11, or their password refused, 12).
        internal static bool NoChosenItemRestored(ProtectedRestoreReport report)
        {
            int missing;
            int chosen;
            return report != null && (report.ResticExitCode == 11 || report.ResticExitCode == 12 || report.ResticExitCode == 0 &&
                TryReadMissingChosenItems(report.ErrorMessage, out missing, out chosen) && missing == chosen);
        }

        private static bool PathOrEmptyEquals(string left, string right)
        {
            string expected = right ?? string.Empty;
            string actual = left ?? string.Empty;
            if (expected.Length == 0 || actual.Length == 0)
            {
                return expected.Length == actual.Length;
            }
            return string.Equals(
                SourceConfiguration.NormalizePath(actual),
                SourceConfiguration.NormalizePath(expected),
                StringComparison.OrdinalIgnoreCase);
        }

        // A drill is requested without a snapshot (the manager picks the representative one), and both engines report
        // the snapshot they picked once they know it, as the final result does (checked there as an exact snapshot ID).
        // Progress is advisory and still bound to the nonce, digest, user, plan and generation.
        private static bool ProgressSnapshotMatches(string action, string reported, string requested)
        {
            string value = NullToEmpty(reported);
            string expected = NullToEmpty(requested);
            if (action == "restore_drill" && expected.Length == 0)
            {
                return value.Length == 0 || IsExactSnapshotId(value);
            }
            return ElevatedRequestSecurity.FixedEquals(value, expected);
        }

        private static string NullToEmpty(string value)
        {
            return value ?? string.Empty;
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

        private static long ReadLong(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) ||
                (!(value is int) && !(value is long)))
            {
                throw new InvalidDataException("Result field is missing or invalid: " + name);
            }
            return Convert.ToInt64(value, CultureInfo.InvariantCulture);
        }

        private static long? ReadOptionalLong(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || value == null)
            {
                return null;
            }
            if (!(value is int) && !(value is long))
            {
                throw new InvalidDataException("Result field is invalid: " + name);
            }
            return Convert.ToInt64(value, CultureInfo.InvariantCulture);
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

        private static bool? ReadOptionalBoolean(
            IDictionary<string, object> document,
            string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || value == null)
            {
                return null;
            }
            if (!(value is bool))
            {
                throw new InvalidDataException("Result field is invalid: " + name);
            }
            return (bool)value;
        }

        private static IDictionary<string, object> ReadObject(
            IDictionary<string, object> document,
            string name)
        {
            IDictionary<string, object> result = ReadOptionalObject(document, name);
            if (result == null)
            {
                throw new InvalidDataException("Result object is missing or invalid: " + name);
            }
            return result;
        }

        private static IDictionary<string, object> ReadOptionalObject(
            IDictionary<string, object> document,
            string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || value == null)
            {
                return null;
            }
            IDictionary<string, object> result = value as IDictionary<string, object>;
            if (result == null)
            {
                throw new InvalidDataException("Result object is invalid: " + name);
            }
            return result;
        }

        private static IEnumerable ReadItems(IDictionary<string, object> document, string name)
        {
            object value;
            if (!document.TryGetValue(name, out value) || value is string || !(value is IEnumerable))
            {
                throw new InvalidDataException("Result array is missing or invalid: " + name);
            }
            return (IEnumerable)value;
        }

        private static string JoinStrings(IEnumerable values)
        {
            List<string> result = new List<string>();
            foreach (object item in values)
            {
                string text = item as string;
                if (!string.IsNullOrWhiteSpace(text))
                {
                    result.Add(text);
                }
            }
            return string.Join(", ", result.ToArray());
        }
    }

    // ---- Restore approval session ---------------------------------------------------------------------------------------
    // One Windows approval per guided restore. Manage-Restore.ps1 -Operation session (RestoreRequest.v3) is started once,
    // with runas, and then serves any number of snapshot and folder listings and at most one restore over a named pipe:
    // only this account may open it, it has one instance, and the broker serves it only to this process (Windows' client
    // process ID and token) once it has proved the session token, whose hash alone is on the elevated command line. This
    // side uses the pipe only after Windows names its server as the process it started. Each request's result is the
    // document a single request writes to its protected file and is checked by the same RestoreManagerLauncher.ValidateResult.
    // See docs/engine-contract.md ("Restore approval session") and SECURITY.md.

    // Whether the installed engine serves restore approval sessions. The profile must have a broker and the protected
    // install root must hold the engine's capability document naming the same protocol, request domain and manager. Read
    // only and bounded; a link, a document that is too large, malformed or names anything else, or any error, is "no",
    // and the dashboard then asks for one approval per protected step, as before.
    internal static class RestoreSessionCapability
    {
        private const int MaximumBytes = 16 * 1024;

        internal static bool IsSupported(EngineProfile profile, string installRoot)
        {
            return ReadSession(profile, installRoot) != null;
        }

        // Whether the session also serves file searches: the document's restore_session names the profile's file-search
        // answer under find_files. An older engine has no such key; the legacy edition has no session at all.
        internal static bool SupportsFileSearch(EngineProfile profile, string installRoot)
        {
            return profile != null && Serves(profile, installRoot, "find_files", profile.FileSearchSchema);
        }

        // Whether the session also compares two backups (show_changes), named in the same way.
        internal static bool SupportsChanges(EngineProfile profile, string installRoot)
        {
            return profile != null && Serves(profile, installRoot, "show_changes", profile.ChangeSummarySchema);
        }

        private static bool Serves(EngineProfile profile, string installRoot, string key, string schema)
        {
            IDictionary<string, object> session = string.IsNullOrEmpty(schema) ? null : ReadSession(profile, installRoot);
            object value;
            return session != null && session.TryGetValue(key, out value) &&
                string.Equals(value as string, schema, StringComparison.Ordinal);
        }

        // The capability document's restore_session, when it names this profile's protocol, request domain and manager; else null.
        private static IDictionary<string, object> ReadSession(EngineProfile profile, string installRoot)
        {
            if (profile == null || string.IsNullOrEmpty(profile.RestoreSessionRequestDomain) ||
                string.IsNullOrEmpty(profile.RestoreSessionProtocol) || string.IsNullOrWhiteSpace(installRoot))
            {
                return null;
            }
            try
            {
                DirectoryInfo root = new DirectoryInfo(installRoot);
                string path = Path.Combine(root.FullName, EngineProfile.EngineCapabilitiesFileName);
                FileInfo file = new FileInfo(path);
                if (!root.Exists || (root.Attributes & FileAttributes.ReparsePoint) != 0 ||
                    !file.Exists || (file.Attributes & FileAttributes.ReparsePoint) != 0 ||
                    file.Length <= 0 || file.Length > MaximumBytes)
                {
                    return null;
                }
                byte[] bytes;
                using (FileStream stream = new FileStream(
                    path,
                    FileMode.Open,
                    FileAccess.Read,
                    FileShare.ReadWrite | FileShare.Delete))
                {
                    if (stream.Length <= 0 || stream.Length > MaximumBytes)
                    {
                        return null;
                    }
                    bytes = new byte[(int)stream.Length];
                    int offset = 0;
                    while (offset < bytes.Length)
                    {
                        int read = stream.Read(bytes, offset, bytes.Length - offset);
                        if (read <= 0)
                        {
                            return null;
                        }
                        offset += read;
                    }
                }
                IDictionary<string, object> document = new JavaScriptSerializer().DeserializeObject(
                    new UTF8Encoding(false, true).GetString(bytes)) as IDictionary<string, object>;
                object schemaVersion;
                object sessionValue;
                IDictionary<string, object> session = document != null &&
                    document.TryGetValue("restore_session", out sessionValue)
                        ? sessionValue as IDictionary<string, object>
                        : null;
                return document != null && session != null &&
                    string.Equals(document["schema"] as string, profile.EngineCapabilitiesSchema, StringComparison.Ordinal) &&
                    document.TryGetValue("schema_version", out schemaVersion) && schemaVersion is int && (int)schemaVersion == 1 &&
                    session.ContainsKey("protocol") && session.ContainsKey("request_domain") && session.ContainsKey("manager") &&
                    string.Equals(session["protocol"] as string, profile.RestoreSessionProtocol, StringComparison.Ordinal) &&
                    string.Equals(session["request_domain"] as string, profile.RestoreSessionRequestDomain, StringComparison.Ordinal) &&
                    string.Equals(session["manager"] as string, profile.RestoreManagerFileName, StringComparison.Ordinal)
                        ? session
                        : null;
            }
            catch
            {
                return null;
            }
        }
    }

    // What one session launch asks the broker for. The broker reads the same values from its elevated command line; the
    // launcher gets them too so the regression suite's stand-in broker can answer without parsing that line.
    internal sealed class RestoreSessionRequest
    {
        internal string Nonce;
        internal string Digest;
        internal string UserSid;
        internal string ConfigHash;
        internal string PlanId;
        internal long ConfigGeneration;
        internal int DashboardProcessId;
        internal string PipeName;
        internal string SessionTokenSha256;
        internal int IdleTimeoutSeconds;
        internal int LifetimeSeconds;
        internal int ConnectTimeoutSeconds;
        internal string ResultPath;
    }

    // Starts the broker. Production asks Windows (runas, which shows the approval prompt and throws a Win32Exception 1223
    // when it is declined); the regression suite passes a stand-in.
    internal delegate Process RestoreSessionLauncher(ProcessStartInfo start, RestoreSessionRequest request);

    internal sealed class RestoreSessionExchange
    {
        // The result document of the request, or null.
        internal IDictionary<string, object> Result;
        internal int ExitCode;
        // The session had already ended before it read the request, so the request was not served and may be sent to a
        // new session.
        internal bool EndedBeforeRequest;
        internal string Error;
    }

    internal static class RestoreSessionFraming
    {
        internal const int MaximumRequestBytes = 256 * 1024;
        // The protected result limit (Write-ProtectedJson, the result reader).
        internal const int MaximumResponseBytes = 8 * 1024 * 1024;

        internal static byte[] Encode(IDictionary<string, object> message, int maximumBytes)
        {
            byte[] body = new UTF8Encoding(false).GetBytes(new JavaScriptSerializer().Serialize(message));
            if (body.Length <= 0 || body.Length > maximumBytes)
            {
                throw new InvalidDataException("A restore-session message exceeds its size limit.");
            }
            byte[] frame = new byte[body.Length + 4];
            frame[0] = (byte)(body.Length & 0xFF);
            frame[1] = (byte)((body.Length >> 8) & 0xFF);
            frame[2] = (byte)((body.Length >> 16) & 0xFF);
            frame[3] = (byte)((body.Length >> 24) & 0xFF);
            Buffer.BlockCopy(body, 0, frame, 4, body.Length);
            return frame;
        }

        internal static void Write(Stream stream, byte[] frame, int timeoutMilliseconds)
        {
            Task task = stream.WriteAsync(frame, 0, frame.Length);
            if (!WaitFor(task, timeoutMilliseconds))
            {
                throw new TimeoutException("The restore session did not take the message in time.");
            }
        }

        // The next message, or null when the other side closed the channel between messages. A frame outside the limit, one
        // that ends early, invalid UTF-8 or anything but one JSON object ends the exchange.
        internal static IDictionary<string, object> Read(Stream stream, int maximumBytes, int timeoutMilliseconds)
        {
            byte[] header = new byte[4];
            int headerRead = ReadSome(stream, header, 0, 4, timeoutMilliseconds);
            if (headerRead == 0)
            {
                return null;
            }
            ReadExactly(stream, header, headerRead, 4 - headerRead, timeoutMilliseconds);
            long length = header[0] | ((long)header[1] << 8) | ((long)header[2] << 16) | ((long)header[3] << 24);
            if (length <= 0 || length > maximumBytes)
            {
                throw new InvalidDataException("A restore-session message is empty or exceeds its size limit.");
            }
            byte[] body = new byte[(int)length];
            ReadExactly(stream, body, 0, body.Length, timeoutMilliseconds);
            string text = new UTF8Encoding(false, true).GetString(body);
            if (text.Length == 0 || text[0] != '{')
            {
                throw new InvalidDataException("A restore-session message is not one JSON object.");
            }
            JavaScriptSerializer serializer = new JavaScriptSerializer();
            serializer.MaxJsonLength = MaximumResponseBytes;
            IDictionary<string, object> message = serializer.DeserializeObject(text) as IDictionary<string, object>;
            if (message == null)
            {
                throw new InvalidDataException("A restore-session message is not one JSON object.");
            }
            return message;
        }

        // Exactly these fields, with exactly these names.
        internal static void RequireFields(IDictionary<string, object> message, params string[] names)
        {
            bool valid = message != null && message.Count == names.Length;
            if (valid)
            {
                foreach (string name in names)
                {
                    if (!message.ContainsKey(name))
                    {
                        valid = false;
                        break;
                    }
                }
            }
            if (!valid)
            {
                throw new InvalidDataException("A restore-session message does not have exactly the expected fields.");
            }
        }

        internal static string TypeOf(IDictionary<string, object> message)
        {
            object value;
            if (message == null || !message.TryGetValue("type", out value) || !(value is string))
            {
                throw new InvalidDataException("A restore-session message has no valid type.");
            }
            return (string)value;
        }

        internal static long ReadInteger(IDictionary<string, object> message, string name)
        {
            object value;
            if (!message.TryGetValue(name, out value) || (!(value is int) && !(value is long)))
            {
                throw new InvalidDataException("A restore-session message has an invalid " + name + ".");
            }
            return Convert.ToInt64(value, CultureInfo.InvariantCulture);
        }

        internal static string ReadString(IDictionary<string, object> message, string name, int maximumLength)
        {
            object value;
            if (!message.TryGetValue(name, out value) || !(value is string) || ((string)value).Length > maximumLength)
            {
                throw new InvalidDataException("A restore-session message has an invalid " + name + ".");
            }
            return (string)value;
        }

        private static int ReadSome(Stream stream, byte[] buffer, int offset, int count, int timeoutMilliseconds)
        {
            Task<int> task = stream.ReadAsync(buffer, offset, count);
            if (!WaitFor(task, timeoutMilliseconds))
            {
                throw new TimeoutException("The restore session did not answer in time.");
            }
            return task.Result;
        }

        private static void ReadExactly(Stream stream, byte[] buffer, int offset, int count, int timeoutMilliseconds)
        {
            while (count > 0)
            {
                int read = ReadSome(stream, buffer, offset, count, timeoutMilliseconds);
                if (read <= 0)
                {
                    throw new EndOfStreamException("The restore session ended inside a message.");
                }
                offset += read;
                count -= read;
            }
        }

        private static bool WaitFor(Task task, int timeoutMilliseconds)
        {
            try
            {
                return task.Wait(timeoutMilliseconds);
            }
            catch (AggregateException error)
            {
                Exception inner = error.GetBaseException();
                throw new IOException(inner == null ? "The restore session channel failed." : inner.Message, inner);
            }
        }
    }

    internal static class RestoreSessionNativeMethods
    {
        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint serverProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern uint GetProcessId(IntPtr process);
    }

    // One running session: the broker process this dashboard started and the verified channel to it.
    internal sealed class RestoreSessionClient : IDisposable
    {
        internal const int IdleTimeoutSeconds = 600;
        internal const int LifetimeSeconds = 3600;
        internal const int ConnectTimeoutSeconds = 120;
        // Given up this long before the broker would end it, so that a request never races its idle or absolute limit.
        private const int ExpiryMarginSeconds = 30;
        private const int HandshakeTimeoutMilliseconds = 30000;
        private const int PipeWaitMilliseconds = 60000;

        private readonly object gate = new object();
        private Process broker;
        private NamedPipeClientStream pipe;
        private DateTime lastActivityUtc;
        private DateTime lifetimeEndUtc;
        private bool ended;
        private bool restoreUsed;
        private bool serving;
        // Set once the broker answered the hello as the session this dashboard asked for. Nothing (not even a close) is sent
        // on a channel that was not verified.
        private bool verified;
        private long nextRequestId = 1;

        private RestoreSessionClient()
        {
        }

        internal string Nonce { get; private set; }
        internal string Digest { get; private set; }
        internal string UserSid { get; private set; }
        internal string ConfigHash { get; private set; }
        internal string PlanId { get; private set; }
        internal long ConfigGeneration { get; private set; }
        internal int BrokerProcessId { get; private set; }

        internal static string ComputeSessionDigest(RestoreSessionRequest request)
        {
            string payload = string.Join("\n", new[]
            {
                EngineProfile.Current.RestoreSessionRequestDomain,
                request.UserSid,
                "session",
                request.ConfigHash.ToLowerInvariant(),
                request.PlanId,
                request.ConfigGeneration.ToString(CultureInfo.InvariantCulture),
                request.DashboardProcessId.ToString(CultureInfo.InvariantCulture),
                request.PipeName,
                request.SessionTokenSha256,
                request.IdleTimeoutSeconds.ToString(CultureInfo.InvariantCulture),
                request.LifetimeSeconds.ToString(CultureInfo.InvariantCulture),
                request.ConnectTimeoutSeconds.ToString(CultureInfo.InvariantCulture),
                request.Nonce
            });
            return RestoreManagerLauncher.ComputeSha256(new UTF8Encoding(false).GetBytes(payload));
        }

        // Starts a broker (one Windows approval) and opens its channel. Throws when Windows or the broker refuses, when the
        // channel cannot be verified, or when the approval prompt is declined (Win32Exception 1223).
        internal static RestoreSessionClient Open(
            SourceConfiguration configuration,
            string configHash,
            string userSid,
            RestoreSessionLauncher launcher,
            Action onApproved)
        {
            EngineProfile profile = EngineProfile.Current;
            if (launcher == null || configuration == null || string.IsNullOrEmpty(profile.RestoreSessionRequestDomain))
            {
                throw new InvalidOperationException("This backup engine does not serve restore sessions.");
            }
            string managerPath = Path.Combine(configuration.InstallRoot, profile.RestoreManagerFileName);
            string powerShell = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.System),
                "WindowsPowerShell",
                "v1.0",
                "powershell.exe");
            if (!RestoreManagerLauncher.IsRegularFile(managerPath) || !RestoreManagerLauncher.IsRegularFile(powerShell))
            {
                throw new InvalidOperationException("A part of Rewindle that restoring needs is missing. " + EngineProfile.Current.ReinstallAdvice());
            }
            string token = ElevatedRequestSecurity.CreateNonce();
            RestoreSessionRequest request = new RestoreSessionRequest();
            request.Nonce = ElevatedRequestSecurity.CreateNonce();
            request.UserSid = userSid;
            request.ConfigHash = configHash.ToLowerInvariant();
            request.PlanId = configuration.PlanId;
            request.ConfigGeneration = configuration.ConfigGeneration;
            using (Process current = Process.GetCurrentProcess())
            {
                request.DashboardProcessId = current.Id;
            }
            request.PipeName = profile.RestoreSessionPipePrefix + ElevatedRequestSecurity.CreateNonce();
            request.SessionTokenSha256 = RestoreManagerLauncher.ComputeSha256(new UTF8Encoding(false).GetBytes(token));
            request.IdleTimeoutSeconds = IdleTimeoutSeconds;
            request.LifetimeSeconds = LifetimeSeconds;
            request.ConnectTimeoutSeconds = ConnectTimeoutSeconds;
            request.ResultPath = Path.Combine(
                profile.StateResultDirectory("RestoreManagerResults"),
                request.Nonce + ".json");
            request.Digest = ComputeSessionDigest(request);
            if (File.Exists(request.ResultPath) || Directory.Exists(request.ResultPath))
            {
                throw new InvalidOperationException("Rewindle could not start this step safely. Close Restore, open it again and try once more.");
            }

            List<string> arguments = new List<string>(new[]
            {
                "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                "-WindowStyle", "Hidden", "-File", managerPath,
                "-Operation", "session",
                "-ExpectedUserSid", request.UserSid,
                "-ExpectedConfigSha256", request.ConfigHash,
                "-ExpectedPlanId", request.PlanId,
                "-ExpectedConfigGeneration", request.ConfigGeneration.ToString(CultureInfo.InvariantCulture),
                "-ResultPath", request.ResultPath,
                "-RequestNonce", request.Nonce,
                "-RequestDigest", request.Digest,
                "-DashboardProcessId", request.DashboardProcessId.ToString(CultureInfo.InvariantCulture),
                "-PipeName", request.PipeName,
                "-SessionTokenSha256", request.SessionTokenSha256,
                "-IdleTimeoutSeconds", request.IdleTimeoutSeconds.ToString(CultureInfo.InvariantCulture),
                "-LifetimeSeconds", request.LifetimeSeconds.ToString(CultureInfo.InvariantCulture),
                "-ConnectTimeoutSeconds", request.ConnectTimeoutSeconds.ToString(CultureInfo.InvariantCulture)
            });
            ProcessStartInfo start = new ProcessStartInfo();
            start.FileName = powerShell;
            start.Arguments = ElevatedRequestSecurity.BuildArgumentString(arguments);
            start.WorkingDirectory = configuration.InstallRoot;
            start.UseShellExecute = true;
            start.Verb = "runas";
            start.WindowStyle = ProcessWindowStyle.Hidden;
            start.ErrorDialog = false;

            DateTime launchedUtc = DateTime.UtcNow;
            Process process = launcher(start, request);
            if (process == null)
            {
                throw new InvalidOperationException("Windows did not start the protected restore session.");
            }
            RestoreSessionClient client = new RestoreSessionClient();
            client.broker = process;
            client.Nonce = request.Nonce;
            client.Digest = request.Digest;
            client.UserSid = request.UserSid;
            client.ConfigHash = request.ConfigHash;
            client.PlanId = request.PlanId;
            client.ConfigGeneration = request.ConfigGeneration;
            client.lifetimeEndUtc = launchedUtc.AddSeconds(LifetimeSeconds);
            try
            {
                client.BrokerProcessId = LaunchedProcessId(process);
                RestoreManagerLauncher.InvokeSafely(onApproved);
                client.Connect(request, token);
            }
            catch
            {
                client.Dispose();
                throw;
            }
            return client;
        }

        // The ID of the process Windows started. A handle from an elevated launch may not answer every query, so the handle
        // itself is asked when the managed property cannot be read.
        private static int LaunchedProcessId(Process process)
        {
            try
            {
                return process.Id;
            }
            catch (Exception)
            {
                uint id = RestoreSessionNativeMethods.GetProcessId(process.Handle);
                if (id == 0)
                {
                    throw new InvalidOperationException("Windows did not identify the protected restore session.");
                }
                return checked((int)id);
            }
        }

        private void Connect(RestoreSessionRequest request, string token)
        {
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(PipeWaitMilliseconds);
            while (pipe == null)
            {
                if (BrokerExited())
                {
                    throw new InvalidOperationException(
                        "The protected restore session stopped before it opened its channel.");
                }
                if (DateTime.UtcNow >= deadline)
                {
                    throw new TimeoutException("The protected restore session did not open its channel in time.");
                }
                NamedPipeClientStream candidate = new NamedPipeClientStream(
                    ".",
                    request.PipeName,
                    PipeDirection.InOut,
                    PipeOptions.Asynchronous,
                    System.Security.Principal.TokenImpersonationLevel.Identification);
                try
                {
                    candidate.Connect(250);
                    pipe = candidate;
                }
                catch (TimeoutException)
                {
                    candidate.Dispose();
                }
                catch (IOException)
                {
                    candidate.Dispose();
                }
                catch (UnauthorizedAccessException)
                {
                    // Someone else's pipe of that name: the broker cannot create its own and ends, which ends this wait.
                    candidate.Dispose();
                }
            }
            // Nothing is sent before Windows names the pipe's server as the broker this dashboard started: anyone could
            // have created a pipe with that name first.
            uint serverProcessId;
            if (!RestoreSessionNativeMethods.GetNamedPipeServerProcessId(pipe.SafePipeHandle, out serverProcessId) ||
                serverProcessId == 0 || serverProcessId != (uint)BrokerProcessId)
            {
                throw new InvalidOperationException(
                    "The protected restore session could not be verified, so nothing was sent to it.");
            }
            Dictionary<string, object> hello = new Dictionary<string, object>
            {
                { "type", "hello" },
                { "protocol", EngineProfile.Current.RestoreSessionProtocol },
                { "session_token", token },
                { "dashboard_process_id", request.DashboardProcessId }
            };
            RestoreSessionFraming.Write(
                pipe,
                RestoreSessionFraming.Encode(hello, RestoreSessionFraming.MaximumRequestBytes),
                HandshakeTimeoutMilliseconds);
            IDictionary<string, object> ready = RestoreSessionFraming.Read(
                pipe,
                RestoreSessionFraming.MaximumResponseBytes,
                HandshakeTimeoutMilliseconds);
            if (ready == null)
            {
                throw new InvalidOperationException("The protected restore session refused this dashboard.");
            }
            RestoreSessionFraming.RequireFields(
                ready,
                "type", "protocol", "request_nonce", "request_digest", "broker_process_id",
                "idle_timeout_seconds", "lifetime_seconds");
            if (RestoreSessionFraming.TypeOf(ready) != "ready" ||
                RestoreSessionFraming.ReadString(ready, "protocol", 128) != EngineProfile.Current.RestoreSessionProtocol ||
                !ElevatedRequestSecurity.FixedEquals(RestoreSessionFraming.ReadString(ready, "request_nonce", 64), Nonce) ||
                !ElevatedRequestSecurity.FixedEquals(RestoreSessionFraming.ReadString(ready, "request_digest", 64), Digest) ||
                RestoreSessionFraming.ReadInteger(ready, "broker_process_id") != BrokerProcessId ||
                RestoreSessionFraming.ReadInteger(ready, "idle_timeout_seconds") != request.IdleTimeoutSeconds ||
                RestoreSessionFraming.ReadInteger(ready, "lifetime_seconds") != request.LifetimeSeconds)
            {
                throw new InvalidDataException("The protected restore session is not the one this dashboard asked for.");
            }
            lock (gate)
            {
                lastActivityUtc = DateTime.UtcNow;
                verified = true;
            }
        }

        // A session that can take another request for this plan: not ended, its one restore not used, its broker running,
        // and well inside its idle and absolute limits.
        internal bool IsUsableFor(string configHash, string planId, long configGeneration, string userSid)
        {
            lock (gate)
            {
                DateTime now = DateTime.UtcNow;
                return verified && !ended && !restoreUsed && pipe != null && pipe.IsConnected && !BrokerExited() &&
                    now < lastActivityUtc.AddSeconds(IdleTimeoutSeconds - ExpiryMarginSeconds) &&
                    now < lifetimeEndUtc.AddSeconds(-ExpiryMarginSeconds) &&
                    string.Equals(ConfigHash, (configHash ?? string.Empty).ToLowerInvariant(), StringComparison.Ordinal) &&
                    string.Equals(PlanId, planId, StringComparison.Ordinal) &&
                    ConfigGeneration == configGeneration &&
                    string.Equals(UserSid, userSid, StringComparison.OrdinalIgnoreCase);
            }
        }

        internal bool IsLive
        {
            get
            {
                lock (gate)
                {
                    DateTime now = DateTime.UtcNow;
                    return verified && !ended && !restoreUsed && pipe != null && !BrokerExited() &&
                        now < lastActivityUtc.AddSeconds(IdleTimeoutSeconds - ExpiryMarginSeconds) &&
                        now < lifetimeEndUtc.AddSeconds(-ExpiryMarginSeconds);
                }
            }
        }

        internal RestoreSessionExchange Execute(
            string action,
            string snapshotId,
            string treePath,
            string target,
            string includesBase64,
            bool allowLegacyUnbound,
            Action<RestoreManagerProgress> onProgress,
            string findText = null,
            string findFromSnapshotId = null)
        {
            NamedPipeClientStream channel;
            long requestId;
            lock (gate)
            {
                if (serving)
                {
                    return new RestoreSessionExchange { Error = "The protected restore session is still serving a request." };
                }
                if (ended || restoreUsed || pipe == null || !verified)
                {
                    return new RestoreSessionExchange { EndedBeforeRequest = true };
                }
                if (action != "list_snapshots" && action != "list_tree" && action != "restore" && action != "find_files" &&
                    action != "show_changes")
                {
                    return new RestoreSessionExchange { Error = "A restore session serves only listings, file searches, comparisons and one restore." };
                }
                serving = true;
                channel = pipe;
                requestId = nextRequestId++;
                if (action == "restore")
                {
                    // At most one restore per session, whatever happens next.
                    restoreUsed = true;
                }
            }
            try
            {
                Dictionary<string, object> request = new Dictionary<string, object>
                {
                    { "type", "request" },
                    { "request_id", requestId },
                    { "action", action },
                    { "snapshot_id", snapshotId ?? string.Empty },
                    { "tree_path", treePath ?? string.Empty },
                    { "target", target ?? string.Empty },
                    { "includes_base64", includesBase64 ?? string.Empty },
                    { "allow_legacy_unbound", allowLegacyUnbound ? "1" : "0" }
                };
                if (action == "find_files")
                {
                    // Only a search carries these two, and the broker refuses them on any other request.
                    request["find_text"] = findText ?? string.Empty;
                    request["find_from_snapshot_id"] = findFromSnapshotId ?? string.Empty;
                }
                try
                {
                    RestoreSessionFraming.Write(
                        channel,
                        RestoreSessionFraming.Encode(request, RestoreSessionFraming.MaximumRequestBytes),
                        HandshakeTimeoutMilliseconds);
                }
                catch (IOException)
                {
                    // The broker had already gone: it never read this request.
                    End();
                    return new RestoreSessionExchange { EndedBeforeRequest = true };
                }
                catch (ObjectDisposedException)
                {
                    End();
                    return new RestoreSessionExchange { EndedBeforeRequest = true };
                }
                while (true)
                {
                    // A restore can run for hours; the broker going away closes the channel and ends the wait.
                    IDictionary<string, object> message = RestoreSessionFraming.Read(
                        channel,
                        RestoreSessionFraming.MaximumResponseBytes,
                        Timeout.Infinite);
                    if (message == null)
                    {
                        End();
                        return new RestoreSessionExchange
                        {
                            Error = "The protected restore session ended before it answered."
                        };
                    }
                    string type = RestoreSessionFraming.TypeOf(message);
                    if (type == "closed")
                    {
                        // The broker ended (idle, lifetime, a changed plan) before it read this request.
                        RestoreSessionFraming.RequireFields(message, "type", "reason");
                        RestoreSessionFraming.ReadString(message, "reason", 64);
                        End();
                        return new RestoreSessionExchange { EndedBeforeRequest = true };
                    }
                    if (type == "progress")
                    {
                        RestoreSessionFraming.RequireFields(message, "type", "request_id", "stage", "message", "percent");
                        if (RestoreSessionFraming.ReadInteger(message, "request_id") != requestId)
                        {
                            throw new InvalidDataException("The protected restore session reported progress for another request.");
                        }
                        RestoreManagerProgress progress = new RestoreManagerProgress(
                            RestoreSessionFraming.ReadString(message, "stage", 64),
                            RestoreSessionFraming.ReadString(message, "message", 2000),
                            checked((int)RestoreSessionFraming.ReadInteger(message, "percent")));
                        if (onProgress != null)
                        {
                            try { onProgress(progress); }
                            catch { }
                        }
                        continue;
                    }
                    if (type != "result")
                    {
                        throw new InvalidDataException("The protected restore session sent an unexpected message.");
                    }
                    RestoreSessionFraming.RequireFields(message, "type", "request_id", "exit_code", "result");
                    if (RestoreSessionFraming.ReadInteger(message, "request_id") != requestId)
                    {
                        throw new InvalidDataException("The protected restore session answered another request.");
                    }
                    object exitValue;
                    message.TryGetValue("exit_code", out exitValue);
                    if (!(exitValue is int) && !(exitValue is long))
                    {
                        throw new InvalidDataException("The protected restore session sent an invalid exit code.");
                    }
                    IDictionary<string, object> result = message["result"] as IDictionary<string, object>;
                    if (result == null)
                    {
                        throw new InvalidDataException("The protected restore session sent no result.");
                    }
                    lock (gate)
                    {
                        lastActivityUtc = DateTime.UtcNow;
                    }
                    if (action == "restore")
                    {
                        End();
                    }
                    return new RestoreSessionExchange
                    {
                        Result = result,
                        ExitCode = checked((int)Convert.ToInt64(exitValue, CultureInfo.InvariantCulture))
                    };
                }
            }
            catch (Exception error)
            {
                // Anything the channel or the broker got wrong ends this session; it is never asked again.
                End();
                return new RestoreSessionExchange
                {
                    Error = "The protected restore session failed: " + RestoreManagerLauncher.Sanitize(error.Message)
                };
            }
            finally
            {
                lock (gate)
                {
                    serving = false;
                }
            }
        }

        // Asks the broker to end (when it is not serving a request) and drops the channel. The broker cannot be stopped
        // from here (it is elevated); it ends on the close message, or on the closed channel, or when this process exits.
        internal void Close()
        {
            NamedPipeClientStream channel;
            bool idle;
            lock (gate)
            {
                channel = pipe;
                idle = verified && !serving && !ended;
                ended = true;
                pipe = null;
            }
            if (channel != null && idle)
            {
                try
                {
                    Dictionary<string, object> close = new Dictionary<string, object> { { "type", "close" } };
                    RestoreSessionFraming.Write(
                        channel,
                        RestoreSessionFraming.Encode(close, RestoreSessionFraming.MaximumRequestBytes),
                        1000);
                }
                catch
                {
                    // The channel is dropped below either way.
                }
            }
            if (channel != null)
            {
                try { channel.Dispose(); }
                catch { }
            }
            Process process;
            lock (gate)
            {
                process = broker;
                broker = null;
            }
            if (process != null)
            {
                try { process.Dispose(); }
                catch { }
            }
        }

        public void Dispose()
        {
            Close();
        }

        private void End()
        {
            NamedPipeClientStream channel;
            lock (gate)
            {
                ended = true;
                channel = pipe;
                pipe = null;
            }
            if (channel != null)
            {
                try { channel.Dispose(); }
                catch { }
            }
        }

        private bool BrokerExited()
        {
            try
            {
                return broker == null || broker.HasExited;
            }
            catch
            {
                // A handle that will not say is left to the channel, which closes with the broker.
                return false;
            }
        }
    }

    // The one restore approval session of one guided restore. It holds at most one running session and starts another
    // (with a new approval) only when the one it has can no longer serve: it ended, used its restore, reached its limits
    // or belongs to another plan. Closed with the flow, and on exit; a closed host starts nothing.
    internal sealed class RestoreSessionHost : IDisposable
    {
        private readonly object gate = new object();
        private readonly RestoreSessionLauncher launcher;
        private RestoreSessionClient client;
        private bool closed;
        private int launches;
        private int opened;

        internal RestoreSessionHost(RestoreSessionLauncher launcher)
        {
            if (launcher == null)
            {
                throw new ArgumentNullException("launcher");
            }
            this.launcher = launcher;
        }

        // Production: Windows shows its approval prompt for the broker (runas).
        internal static Process LaunchElevated(ProcessStartInfo start, RestoreSessionRequest request)
        {
            return Process.Start(start);
        }

        // How many brokers this flow asked Windows for, which is how many approval prompts it showed.
        internal int Launches
        {
            get
            {
                lock (gate)
                {
                    return launches;
                }
            }
        }

        // How many of those sessions were approved and opened.
        internal int Opened
        {
            get
            {
                lock (gate)
                {
                    return opened;
                }
            }
        }

        internal bool IsClosed
        {
            get
            {
                lock (gate)
                {
                    return closed;
                }
            }
        }

        // Whether a request now would be served without a new approval (for the page's wording only).
        internal bool HasLiveSession
        {
            get
            {
                RestoreSessionClient current;
                lock (gate)
                {
                    current = closed ? null : client;
                }
                return current != null && current.IsLive;
            }
        }

        internal RestoreSessionClient Acquire(
            SourceConfiguration configuration,
            string configHash,
            string userSid,
            Action onApprovalRequested,
            Action onApproved)
        {
            RestoreSessionClient current;
            RestoreSessionClient stale = null;
            lock (gate)
            {
                if (closed)
                {
                    throw new InvalidOperationException("Restore was closed, so no protected session is started for it.");
                }
                current = client;
                if (current != null && !current.IsUsableFor(
                    configHash,
                    configuration == null ? null : configuration.PlanId,
                    configuration == null ? 0 : configuration.ConfigGeneration,
                    userSid))
                {
                    stale = current;
                    current = null;
                    client = null;
                }
                if (current == null)
                {
                    launches++;
                }
            }
            if (stale != null)
            {
                stale.Close();
            }
            if (current != null)
            {
                RestoreManagerLauncher.InvokeSafely(onApproved);
                return current;
            }
            RestoreManagerLauncher.InvokeSafely(onApprovalRequested);
            RestoreSessionClient session = RestoreSessionClient.Open(configuration, configHash, userSid, launcher, onApproved);
            bool keep;
            lock (gate)
            {
                keep = !closed;
                if (keep)
                {
                    client = session;
                    opened++;
                }
            }
            if (!keep)
            {
                session.Close();
                throw new InvalidOperationException("Restore was closed, so no protected session is started for it.");
            }
            return session;
        }

        internal void Close()
        {
            RestoreSessionClient current;
            lock (gate)
            {
                closed = true;
                current = client;
                client = null;
            }
            if (current != null)
            {
                current.Close();
            }
        }

        public void Dispose()
        {
            Close();
        }
    }
}
