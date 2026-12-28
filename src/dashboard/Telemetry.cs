using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace ResticBackuper.Dashboard
{
    public static class TelemetryFormat
    {
        public static string FormatBytes(long bytes)
        {
            if (bytes < 0)
            {
                return "\u2014";
            }

            string[] units = new string[] { "B", "KiB", "MiB", "GiB", "TiB", "PiB" };
            double value = bytes;
            int unit = 0;
            while (value >= 1024.0 && unit < units.Length - 1)
            {
                value /= 1024.0;
                unit++;
            }

            if (unit == 0)
            {
                return bytes.ToString("N0", CultureInfo.CurrentCulture) + " " + units[unit];
            }

            string format = value >= 100.0 ? "0" : (value >= 10.0 ? "0.0" : "0.00");
            return value.ToString(format, CultureInfo.CurrentCulture) + " " + units[unit];
        }

        public static string FormatDuration(TimeSpan duration)
        {
            if (duration < TimeSpan.Zero)
            {
                return "\u2014";
            }
            if (duration.TotalDays >= 1.0)
            {
                return ((int)duration.TotalDays).ToString(CultureInfo.CurrentCulture)
                    + "d " + duration.Hours.ToString(CultureInfo.CurrentCulture) + "h";
            }
            if (duration.TotalHours >= 1.0)
            {
                return ((int)duration.TotalHours).ToString(CultureInfo.CurrentCulture)
                    + "h " + duration.Minutes.ToString("00", CultureInfo.CurrentCulture) + "m";
            }
            if (duration.TotalMinutes >= 1.0)
            {
                return ((int)duration.TotalMinutes).ToString(CultureInfo.CurrentCulture)
                    + "m " + duration.Seconds.ToString("00", CultureInfo.CurrentCulture) + "s";
            }
            return Math.Max(0, (int)Math.Round(duration.TotalSeconds))
                .ToString(CultureInfo.CurrentCulture) + "s";
        }

        public static string FormatCount(long count)
        {
            return count < 0 ? "\u2014" : count.ToString("N0", CultureInfo.CurrentCulture);
        }

        // What a run that failed with drive_cache_low_space says about the disk, from status.json "failure_details" (cache_drive,
        // free_bytes, required_bytes). The sentence stands without the figures when a record doesn't hold them.
        public static string DescribeDriveCacheSpace(IDictionary<string, object> details)
        {
            object value;
            string drive = details != null && details.TryGetValue("cache_drive", out value) ? value as string : null;
            long free = ReadByteCount(details, "free_bytes");
            long required = ReadByteCount(details, "required_bytes");
            return (drive != null && drive.Length == 2 && char.IsLetter(drive[0]) && drive[1] == ':'
                    ? "Drive " + drive + " on this PC"
                    : "This PC\u2019s own drive")
                + ", where Google Drive for desktop keeps its cache, doesn\u2019t have enough free space"
                + (free >= 0 && required >= 0 ? " (" + FormatBytes(free) + " free, " + FormatBytes(required) + " needed)" : string.Empty)
                + ".";
        }

        private static long ReadByteCount(IDictionary<string, object> details, string name)
        {
            object value;
            if (details == null || !details.TryGetValue(name, out value) || !(value is int || value is long))
            {
                return -1;
            }
            return Convert.ToInt64(value, CultureInfo.InvariantCulture);
        }

        // What a backup found compared with the previous backup of the same folders ("312 new, 41 changed, 12,040 unchanged"):
        // always all three, in that order, or nothing when any of them is not known.
        public static string FormatChanges(long filesNew, long filesChanged, long filesUnmodified)
        {
            if (filesNew < 0 || filesChanged < 0 || filesUnmodified < 0)
            {
                return string.Empty;
            }
            return FormatCount(filesNew) + " new, " + FormatCount(filesChanged) + " changed, "
                + FormatCount(filesUnmodified) + " unchanged";
        }
    }

    public sealed class RunMetricView
    {
        public DateTime StartedLocal { get; set; }
        public string RunId { get; set; }
        public string TypeLabel { get; set; }
        public string StateLabel { get; set; }
        public bool Success { get; set; }
        public double DurationSeconds { get; set; }
        public long Files { get; set; }
        public long ProcessedBytes { get; set; }
        public long StoredBytes { get; set; }
        public string SnapshotShort { get; set; }
        // The run as the history file records it, for logic rather than display: "backup" or "dry_run", the state the run ended
        // in ("failed", "success_unchanged"...), and its start in UTC.
        public string TypeKey { get; set; }
        public string StateKey { get; set; }
        public DateTime StartedUtc { get; set; }
        // When the run finished (UTC), for the backup drive forecast (BackupSpace.cs), which reads only verified backups and needs
        // their finish times. Nothing new is kept in run-history.json for them.
        public DateTime FinishedUtc { get; set; }

        // What the backup step found compared with the previous backup of the same folders: new, changed and unchanged
        // files. All three are known, or all three are -1 (a check-only run, a run that stopped before it read the files, a
        // run recorded before these were kept).
        public long FilesNew { get; set; }
        public long FilesChanged { get; set; }
        public long FilesUnmodified { get; set; }

        // This backup changed far more than usual and was held for the person to look at.
        public bool UnusualChanges { get; set; }

        public RunMetricView()
        {
            FilesNew = -1;
            FilesChanged = -1;
            FilesUnmodified = -1;
        }

        public bool HasChangeCounts
        {
            get { return FilesNew >= 0 && FilesChanged >= 0 && FilesUnmodified >= 0; }
        }

        // "312 new, 41 changed, 12,040 unchanged", or empty when the counts are not known.
        public string ChangesDisplay
        {
            get { return TelemetryFormat.FormatChanges(FilesNew, FilesChanged, FilesUnmodified); }
        }

        // The year appears once a run is from an earlier year, so a history that spans years stays
        // unambiguous without lengthening every recent date.
        public string StartedDisplay
        {
            get
            {
                string pattern = StartedLocal.Year == DateTime.Now.Year
                    ? "ddd, d MMM HH:mm"
                    : "ddd, d MMM yyyy HH:mm";
                return StartedLocal.ToString(pattern, CultureInfo.CurrentCulture);
            }
        }

        public string DurationDisplay
        {
            get { return TelemetryFormat.FormatDuration(TimeSpan.FromSeconds(Math.Max(0, DurationSeconds))); }
        }

        public string FilesDisplay
        {
            get { return TelemetryFormat.FormatCount(Files); }
        }

        public string ProcessedBytesDisplay
        {
            get { return TelemetryFormat.FormatBytes(ProcessedBytes); }
        }

        public string ProcessedDisplay
        {
            get { return ProcessedBytesDisplay; }
        }

        public string StoredBytesDisplay
        {
            get { return TelemetryFormat.FormatBytes(StoredBytes); }
        }

        public string SnapshotDisplay
        {
            get { return string.IsNullOrEmpty(SnapshotShort) ? "\u2014" : SnapshotShort; }
        }

        public string OutcomeDisplay
        {
            get { return Success ? "Successful" : "Needs attention"; }
        }

        public string SummaryDisplay
        {
            get
            {
                return TelemetryFormat.FormatCount(Files) + " files \u2022 "
                    + TelemetryFormat.FormatBytes(ProcessedBytes) + " \u2022 "
                    + DurationDisplay;
            }
        }
    }

    public sealed class TelemetrySnapshot
    {
        public string StateKey { get; set; }
        public string StatusLabel { get; set; }
        public string StatusDetail { get; set; }
        public bool IsActive { get; set; }
        public bool IsFailure { get; set; }
        // There is no readable status to describe: the state folder is missing or refuses access, or status.json cannot be used
        // right now (see TelemetryReader.BuildTelemetryError). That says nothing about a backup, so it is not a failure and not a
        // success either. Whatever would take "not running, not failed, not verified" for a plan that is ready checks this first.
        public bool IsStatusUnavailable { get; set; }
        public bool IsSuccess { get; set; }
        public bool IsCancelled { get; set; }
        // What the latest verified backup lacks because the names end in a dot or a space: how many, and the first paths.
        public long NamesLeftOutCount { get; set; }
        public IList<string> NamesLeftOut { get; set; }
        public bool HasMaintenanceHold { get; set; }
        public bool AnomalyReviewAcknowledged { get; set; }
        public bool NeedsAnomalyReview
        {
            get { return HasMaintenanceHold && !AnomalyReviewAcknowledged; }
        }
        public string MaintenanceHoldDetail { get; set; }
        // The backup whose unusual changes are waiting: the run shown, or an earlier one when later backups have run since.
        public string ReviewRunId { get; set; }
        public string ReviewSnapshotId { get; set; }
        public bool ReviewIsEarlierRun { get; set; }
        // The last backup before the changes that are waiting, when the record of them names one.
        public string ReviewBeforeSnapshotId { get; set; }
        public string CancelOutcome { get; set; }
        public double Percent { get; set; }
        public bool ProgressIsEstimated { get; set; }
        public string ConfidenceLabel { get; set; }
        public long FilesDone { get; set; }
        public long EstimatedFiles { get; set; }
        public long BytesDone { get; set; }
        public long EstimatedBytes { get; set; }
        public long StoredBytes { get; set; }
        public double TransferRateBytesPerSecond { get; set; }
        public TimeSpan Elapsed { get; set; }
        public TimeSpan? Eta { get; set; }
        public DateTime? EstimatedCompletion { get; set; }
        public int ErrorCount { get; set; }
        public int PhaseIndex { get; set; }
        public string PhaseLabel { get; set; }
        public DateTime LastUpdatedLocal { get; set; }
        // When the run shown started, or null when the status doesn't say.
        public DateTime? StartedUtc { get; set; }
        // The run failed because the backup drive or folder wasn't there.
        public bool FailedForMissingDrive
        {
            get
            {
                return IsFailure &&
                    (FailureCode == "repository_storage_unavailable" ||
                        FailureCode == "volume_identity_mismatch" ||
                        FailureCode == "repository_missing");
            }
        }
        // The run is checking the backup location, which can take hours and reports no progress while it works.
        public bool IsCheckingBackups
        {
            get
            {
                return string.Equals(StateKey, "checking_repository", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(StateKey, "checking_data_subset", StringComparison.OrdinalIgnoreCase);
            }
        }
        public DateTime? LastVerifiedFinishedUtc { get; set; }
        // What the backups take on the backup location after the latest verified backup, or -1 when nothing recorded it (see
        // TelemetryReader.ReadBackupsBytes). Estimated: worked out from Google Drive's count before that backup plus what it saved.
        public long BackupsBytes { get; set; }
        public bool BackupsBytesEstimated { get; set; }
        // The failure_code of the run shown, when it failed (for example "repository_low_space"), or empty.
        public string FailureCode { get; set; }
        public string RunId { get; set; }
        public string SnapshotId { get; set; }
        public OffsiteStatusView OffsiteStatus { get; set; }
        public IList<RunMetricView> History { get; set; }
        // The local history file is intentionally bounded for predictable load
        // time. Surface whether that bound actually discarded older entries so
        // the dashboard can explain the visible window without implying that a
        // small history is incomplete.
        public bool HistoryTruncated { get; set; }
        // How far back the backups go, as the backup service counted them during the last verified backup, and as this
        // dashboard's Restore list last read them (each null when not known). TelemetryReader.ChooseBackupRange picks the one
        // that belongs to the plan and backup location in use.
        public BackupRangeView EngineBackupRange { get; set; }
        public BackupRangeView ListedBackupRange { get; set; }

        public TelemetrySnapshot()
        {
            StateKey = "unknown";
            StatusLabel = "Checking backup status";
            StatusDetail = "Waiting for telemetry.";
            ConfidenceLabel = "Waiting for data";
            PhaseIndex = -1;
            PhaseLabel = "Waiting";
            RunId = string.Empty;
            SnapshotId = string.Empty;
            CancelOutcome = string.Empty;
            MaintenanceHoldDetail = string.Empty;
            ReviewRunId = string.Empty;
            ReviewSnapshotId = string.Empty;
            BackupsBytes = -1;
            FailureCode = string.Empty;
            NamesLeftOut = new List<string>();
            OffsiteStatus = new OffsiteStatusView();
            History = new List<RunMetricView>();
            HistoryTruncated = false;
        }
    }

    // How many backups the backup location holds, and the oldest and newest, as one source counted them: "backup" (the backup
    // service, during the last verified backup) or "restore" (this dashboard, when the Restore list was last read). Bound to the
    // plan and backup location it was counted for. Display only: nothing is allowed, refused, kept or deleted because of it, and
    // a per-user copy that someone edited can only change what that same person is told about their own backups.
    public sealed class BackupRangeView
    {
        internal BackupRangeView(
            string source,
            string planId,
            string repositoryPath,
            long count,
            DateTime oldestUtc,
            DateTime newestUtc,
            DateTime countedUtc)
        {
            Source = source;
            PlanId = planId;
            RepositoryPath = repositoryPath;
            Count = count;
            OldestUtc = DateTime.SpecifyKind(oldestUtc, DateTimeKind.Utc);
            NewestUtc = DateTime.SpecifyKind(newestUtc, DateTimeKind.Utc);
            CountedUtc = DateTime.SpecifyKind(countedUtc, DateTimeKind.Utc);
        }

        public string Source { get; private set; }
        public string PlanId { get; private set; }
        public string RepositoryPath { get; private set; }
        public long Count { get; private set; }
        // DateTime.MinValue when Count is 0.
        public DateTime OldestUtc { get; private set; }
        public DateTime NewestUtc { get; private set; }
        public DateTime CountedUtc { get; private set; }
    }

    public enum OffsiteStatusKind
    {
        NotConfigured,
        StatusUnavailable,
        // The last check is of an earlier backup than the latest one (or from before a settings change). Nothing is wrong and
        // nothing is asked of the person: the next check covers the latest backup. Unless that check is long overdue
        // (OffsiteStatusView.CheckOverdue).
        Stale,
        Failed,
        InProgress,
        LocalVerifiedProviderPending,
        ProviderConfirmed,
        RestoreVerified
    }

    public sealed class OffsiteStatusView
    {
        public OffsiteStatusKind Kind { get; internal set; }
        public string StatusLabel { get; internal set; }
        public string StatusDetail { get; internal set; }
        public string PlanId { get; internal set; }
        public long ConfigGeneration { get; internal set; }
        public string RepositoryId { get; internal set; }
        public string RepositoryPath { get; internal set; }
        public string SnapshotId { get; internal set; }
        public string InventoryFingerprintSha256 { get; internal set; }
        public long FileCount { get; internal set; }
        public long ByteCount { get; internal set; }
        public DateTime? LastUpdatedLocal { get; internal set; }
        public bool ProviderUploadConfirmed { get; internal set; }
        public bool RestoreVerified { get; internal set; }
        // True for a check that is waiting (Stale) or shown as running (InProgress) when the last check that worked, or the
        // running one, is more than TelemetryReader.OffsiteCheckOverdueAfter old. The check runs every night, so this is no
        // longer a wait: a check that fails never writes a result, and this is how it shows. The kind stays the same.
        public bool CheckOverdue { get; internal set; }
        // True when the Google Drive check was set up but its task is gone or turned off (the kind is then StatusUnavailable), so
        // nothing checks the copy until it is scheduled again.
        public bool CheckNotScheduled { get; internal set; }
        // The provider the off-site evidence comes from ("Google Drive" for a direct My Drive proof), or empty when no
        // evidence names one. The page names a provider only when this does.
        public string ProviderLabel { get; internal set; }
        // What to do about the status, in a sentence, or empty when the status asks for nothing. Set for a check that failed (the
        // check's own next step, or ours): a failure is never shown without one.
        public string NextStep { get; internal set; }

        public string SnapshotShort
        {
            get
            {
                return string.IsNullOrEmpty(SnapshotId)
                    ? string.Empty
                    : SnapshotId.Substring(0, Math.Min(8, SnapshotId.Length));
            }
        }

        public OffsiteStatusView()
        {
            Kind = OffsiteStatusKind.NotConfigured;
            StatusLabel = "No off-site copy is set up";
            // Said for every backup, so it names no provider: most have no cloud copy at all, and one that does says which
            // it is in its own evidence.
            StatusDetail = "That is optional. Your backup on this computer works without one.";
            PlanId = string.Empty;
            ConfigGeneration = -1;
            RepositoryId = string.Empty;
            RepositoryPath = string.Empty;
            SnapshotId = string.Empty;
            InventoryFingerprintSha256 = string.Empty;
            FileCount = -1;
            ByteCount = -1;
            ProviderLabel = string.Empty;
            NextStep = string.Empty;
        }
    }

    public sealed class TelemetryReader
    {
        private const int MaximumJsonLength = 32 * 1024 * 1024;
        private const int MaximumOffsiteJsonLength = 1024 * 1024;
        private const int MaximumHistoryRuns = 400;
        // How many runs the history keeps, read-only, for the page to name (the dashboard sends it with the state).
        public const int HistoryLimit = MaximumHistoryRuns;
        private const double MaximumEtaSeconds = 14.0 * 24.0 * 60.0 * 60.0;
        private const double MissingProcessGraceSeconds = 120.0;
        private const double MaximumActiveStatusAgeSeconds = 24.0 * 60.0 * 60.0;
        private const string DirectCloudProofKind =
            "direct_my_drive_cloud_repository_verification";
        private const string DirectCloudVerificationMode =
            "google_drive_api_readonly_rclone_backend";
        private const string PostActivationVerificationPhase = "post_activation";
        private const string DriveFsStorageMode = "google_drivefs_stream";
        private const string BinaryStreamCaptureMode = "binary_stream_copy";
        // The provider a direct My Drive proof is evidence from: the DriveFS stream is Google Drive for desktop.
        private const string DriveFsProviderLabel = "Google Drive";
        // The record the nightly check writes beside its proof when it fails (see BuildOffsiteFailureStatus).
        private const string DirectCloudFailureRecordKind = "direct_my_drive_cloud_check_failure";
        private const string OffsiteFailedLabel = "The check of the Google Drive copy failed";
        private const string OffsiteDetailHidden =
            "The details of this problem are hidden because they may include sign-in information.";
        // What to do about a failed check whose record names no next step of its own.
        private const string OffsiteFailureDefaultNextStep =
            "Make sure Google Drive for desktop is running and this PC is online overnight. Rewindle checks again tonight.";
        // How old the last off-site check that worked may get before a waiting or running check is overdue. The check runs
        // every night at 03:00, so two days is a missed night and then some.
        internal static readonly TimeSpan OffsiteCheckOverdueAfter = TimeSpan.FromHours(48);
        // How long the last good reading of status.json may stand in for a read that cannot be used (see KeepStatusThroughGlitch).
        private const double StatusGlitchGraceSeconds = 10.0;
        // How many refreshes a run history that exists but cannot be read is given before it is set aside (see
        // EnsureLocalCacheLoaded). The dashboard refreshes about once a second.
        private const int MaximumHistoryLoadAttempts = 6;
        private const string LegacyEvidenceRetiredDetail =
            "An old off-site status record was found. It is retired and no longer counts as proof, so Rewindle needs a new check of the Google Drive copy.";
        // How far back the backups go (BackupRangeView): the most backups a count may name, and the largest backup-range.json read.
        private const long MaximumBackupRangeCount = 1000000;
        private const int MaximumBackupRangeJsonLength = 64 * 1024;
        private const string EngineBackupRangeRule = "restore_browse";

        private readonly string stateDirectory;
        private readonly string statusPath;
        private readonly string dryRunLatestPath;
        private readonly string lastSuccessPath;
        private readonly string pendingAnomalyPath;
        private readonly string anomalyAcknowledgementPath;
        private readonly string protectedOffsiteStatusPath;
        private readonly string directCloudVerificationPath;
        private readonly string offsiteFailureRecordPath;
        private readonly string legacyLocalOffsiteStatusPath;
        private readonly bool allowPersistence;
        private readonly string dashboardDirectory;
        private readonly string historyPath;
        private readonly string backupRangePath;
        private readonly JavaScriptSerializer serializer;
        private readonly object syncRoot = new object();
        // How far back the backups go, as this dashboard's Restore list last read them (RecordListedBackupRange), and whether that
        // still has to be written to backup-range.json. The Restore list records it on the window's thread, which must never wait
        // for a refresh, so it has its own lock. Load only reads it, since the dashboard also loads on the window's thread; the file
        // is written by WriteListedBackupRange, which only the background refresh calls (off the window's thread).
        private readonly object listedBackupRangeGate = new object();
        private BackupRangeView listedBackupRange;
        private bool listedBackupRangeWriteDue;

        private bool persistenceReady;
        private bool localCacheLoaded;
        private bool historyTruncated;
        private List<RunMetricRecord> historyRecords = new List<RunMetricRecord>();
        // run-history.json exists but could not be read yet. Nothing is written over it until that is settled; a write that was held
        // back for that reason is made as soon as it is.
        private bool historyLoadPending;
        private bool historyWriteDeferred;
        private int historyLoadAttempts;
        // run-history.json is not this build's to rewrite (a newer build wrote it, or it could not be set aside): it is read,
        // never written, for as long as this process runs.
        private bool historyReadOnly;
        // Records of kinds this build does not draw (a newer build's, say), exactly as they were read. They are written back
        // unchanged, so rewriting the history does not delete them, and they are never shown.
        private List<IDictionary<string, object>> preservedHistoryRecords = new List<IDictionary<string, object>>();
        // The last status.json that was read and understood, and when (a monotonic clock, so that a change of the system clock
        // cannot stretch or shorten the grace it is kept for).
        private JsonReadResult lastGoodStatus;
        private long lastGoodStatusTimestamp;

        // Whether the nightly Google Drive check is scheduled (false only when it was set up and its task is gone or turned off),
        // or null when that can't be told. Only the dashboard sets it; without it no scheduled task is read.
        internal Func<bool?> CloudCheckScheduled { get; set; }

        public TelemetryReader(string stateDirectory, bool allowPersistence)
            : this(stateDirectory, allowPersistence, null)
        {
        }

        internal TelemetryReader(
            string stateDirectory,
            bool allowPersistence,
            string localOffsiteStatusPathOverride)
        {
            if (string.IsNullOrWhiteSpace(stateDirectory))
            {
                throw new ArgumentException("A protected state directory is required.", "stateDirectory");
            }
            if (!Path.IsPathRooted(stateDirectory))
            {
                throw new ArgumentException("The protected state directory must be absolute.", "stateDirectory");
            }

            this.stateDirectory = TrimTrailingSeparators(Path.GetFullPath(stateDirectory));
            this.statusPath = Path.Combine(this.stateDirectory, "status.json");
            this.dryRunLatestPath = Path.Combine(this.stateDirectory, "dry-run-latest.json");
            this.lastSuccessPath = Path.Combine(this.stateDirectory, "last-success.json");
            this.pendingAnomalyPath = Path.Combine(this.stateDirectory, PendingAnomalyReviewName);
            this.anomalyAcknowledgementPath = Path.Combine(
                this.stateDirectory,
                "anomaly-acknowledgement.json");
            this.protectedOffsiteStatusPath = Path.Combine(
                this.stateDirectory,
                "google-drive-sync-status.json");
            this.allowPersistence = allowPersistence;

            if (!string.IsNullOrWhiteSpace(localOffsiteStatusPathOverride)
                && !Path.IsPathRooted(localOffsiteStatusPathOverride))
            {
                throw new ArgumentException(
                    "The off-site status override must be absolute.",
                    "localOffsiteStatusPathOverride");
            }
            // The active engine's protected direct-cloud proof, its retired per-user mirror status and the
            // dashboard's own folder (each empty when its Windows folder cannot be located).
            this.directCloudVerificationPath =
                !string.IsNullOrWhiteSpace(localOffsiteStatusPathOverride)
                    ? Path.GetFullPath(localOffsiteStatusPathOverride)
                    : EngineProfile.Current.CloudVerificationProofPath();
            // The failure record sits beside the proof (empty for an engine whose check writes none).
            this.offsiteFailureRecordPath =
                !string.IsNullOrWhiteSpace(localOffsiteStatusPathOverride)
                    ? EngineProfile.Current.CloudVerificationFailurePathBeside(this.directCloudVerificationPath)
                    : EngineProfile.Current.CloudVerificationFailurePath();
            this.legacyLocalOffsiteStatusPath = EngineProfile.Current.LegacyLocalSyncStatusPath();
            this.dashboardDirectory = EngineProfile.Current.DashboardDataDirectory();
            this.historyPath = string.IsNullOrEmpty(this.dashboardDirectory)
                ? string.Empty
                : Path.Combine(this.dashboardDirectory, "run-history.json");
            this.backupRangePath = string.IsNullOrEmpty(this.dashboardDirectory)
                ? string.Empty
                : Path.Combine(this.dashboardDirectory, "backup-range.json");

            this.serializer = new JavaScriptSerializer();
            this.serializer.MaxJsonLength = MaximumJsonLength;
            this.serializer.RecursionLimit = 100;

            if (allowPersistence)
            {
                InitializePersistenceDirectory();
            }
        }

        public TelemetrySnapshot Load()
        {
            lock (syncRoot)
            {
                EnsureLocalCacheLoaded();

                JsonReadResult statusRead = KeepStatusThroughGlitch(ReadJsonObject(statusPath));
                JsonReadResult dryRunRead = ReadJsonObject(dryRunLatestPath);
                JsonReadResult lastSuccessRead = ReadJsonObject(lastSuccessPath);
                JsonReadResult anomalyAcknowledgementRead = ReadJsonObject(
                    anomalyAcknowledgementPath);
                JsonReadResult offsiteStatusRead = ReadPreferredOffsiteStatus();
                JsonReadResult offsiteFailureRead = ReadJsonObject(
                    offsiteFailureRecordPath,
                    MaximumOffsiteJsonLength);
                bool historyChanged = false;

                if (dryRunRead.Document != null)
                {
                    RunMetricRecord dryMetric = CreateDryRunMetric(dryRunRead.Document);
                    if (dryMetric != null)
                    {
                        historyChanged |= UpsertMetric(dryMetric);
                    }
                }
                if (statusRead.Document != null)
                {
                    RunMetricRecord backupMetric = CreateBackupMetric(statusRead.Document);
                    if (backupMetric != null)
                    {
                        historyChanged |= UpsertMetric(backupMetric);
                    }
                }

                TelemetrySnapshot snapshot = BuildSnapshot(statusRead, dryRunRead);
                historyChanged |= RecordInterruptedRuns(snapshot, statusRead.Document);
                snapshot.OffsiteStatus = BuildOffsiteStatus(
                    offsiteStatusRead,
                    offsiteFailureRead,
                    StoppedBeforeStart(statusRead.Document) ? null : statusRead.Document,
                    lastSuccessRead.Document);
                IDictionary<string, object> acknowledgement =
                    TrustedAcknowledgement(anomalyAcknowledgementRead.Document);
                ApplyAnomalyAcknowledgement(
                    snapshot,
                    statusRead.Document,
                    lastSuccessRead,
                    acknowledgement);
                JsonReadResult pendingRead = ReadJsonObject(pendingAnomalyPath);
                ApplyPendingAnomalyReview(
                    snapshot,
                    pendingRead,
                    lastSuccessRead.Document,
                    acknowledgement);
                historyChanged |= MarkUnusualChanges(pendingRead.Document);
                DateTime lastVerifiedFinishedUtc;
                snapshot.LastVerifiedFinishedUtc = TryReadLastVerifiedFinishedUtc(
                    lastSuccessRead.Document,
                    out lastVerifiedFinishedUtc)
                    ? lastVerifiedFinishedUtc
                    : (DateTime?)null;
                bool backupsBytesEstimated;
                snapshot.BackupsBytes = ReadBackupsBytes(lastSuccessRead.Document, out backupsBytesEstimated);
                snapshot.BackupsBytesEstimated = backupsBytesEstimated;
                snapshot.EngineBackupRange = TryReadEngineBackupRange(lastSuccessRead.Document);
                IList<string> namesLeftOut;
                snapshot.NamesLeftOutCount = ReadNamesLeftOut(lastSuccessRead.Document, out namesLeftOut);
                snapshot.NamesLeftOut = namesLeftOut;
                snapshot.History = BuildHistoryViews();
                snapshot.HistoryTruncated = historyTruncated;

                if (historyChanged || historyWriteDeferred)
                {
                    TryPersistHistory();
                }

                // Only read here: Load also runs on the window's thread, and the file is written by WriteListedBackupRange.
                lock (listedBackupRangeGate)
                {
                    snapshot.ListedBackupRange = listedBackupRange;
                }

                return snapshot;
            }
        }

        public string SelfTestJson()
        {
            lock (syncRoot)
            {
                JsonReadResult statusRead = ReadJsonObject(statusPath);
                JsonReadResult dryRunRead = ReadJsonObject(dryRunLatestPath);
                JsonReadResult lastSuccessRead = ReadJsonObject(lastSuccessPath);
                JsonReadResult anomalyAcknowledgementRead = ReadJsonObject(
                    anomalyAcknowledgementPath);
                JsonReadResult offsiteStatusRead = ReadPreferredOffsiteStatus();
                JsonReadResult offsiteFailureRead = ReadJsonObject(
                    offsiteFailureRecordPath,
                    MaximumOffsiteJsonLength);
                JsonReadResult historyRead = string.IsNullOrEmpty(historyPath)
                    ? JsonReadResult.Missing()
                    : ReadJsonObject(historyPath);

                bool protectedTelemetryAvailable = statusRead.Document != null
                    || dryRunRead.Document != null
                    || lastSuccessRead.Document != null;
                DateTime lastVerifiedFinishedUtc;
                bool lastSuccessSemanticallyValid = TryReadLastVerifiedFinishedUtc(
                    lastSuccessRead.Document,
                    out lastVerifiedFinishedUtc);
                bool protectedTelemetryValid = (!statusRead.Exists || statusRead.Document != null)
                    && (!dryRunRead.Exists || dryRunRead.Document != null)
                    && (!lastSuccessRead.Exists || lastSuccessSemanticallyValid);

                Dictionary<string, object> result = new Dictionary<string, object>();
                result["schema_version"] = 2;
                result["ok"] = Directory.Exists(stateDirectory)
                    && protectedTelemetryAvailable
                    && protectedTelemetryValid;
                result["checked_utc"] = FormatUtc(DateTime.UtcNow);
                result["state_directory"] = stateDirectory;
                result["state_directory_exists"] = Directory.Exists(stateDirectory);
                result["allowed_protected_files"] = new string[] {
                    "status.json", "dry-run-latest.json", "last-success.json",
                    "anomaly-acknowledgement.json", "google-drive-sync-status.json"
                };
                result["status"] = SelfTestFileResult(statusRead);
                result["dry_run_latest"] = SelfTestFileResult(dryRunRead);
                Dictionary<string, object> lastSuccessResult = SelfTestFileResult(lastSuccessRead);
                lastSuccessResult["verified_success_record"] = lastSuccessSemanticallyValid;
                lastSuccessResult["verified_finished_utc"] = lastSuccessSemanticallyValid
                    ? FormatUtc(lastVerifiedFinishedUtc)
                    : null;
                result["last_success"] = lastSuccessResult;
                result["anomaly_acknowledgement"] = SelfTestFileResult(
                    anomalyAcknowledgementRead);
                result["offsite_status"] = SelfTestFileResult(offsiteStatusRead);
                OffsiteStatusView offsite = BuildOffsiteStatus(
                    offsiteStatusRead,
                    offsiteFailureRead,
                    statusRead.Document,
                    lastSuccessRead.Document);
                result["offsite_model"] = new Dictionary<string, object>
                {
                    { "kind", offsite.Kind.ToString() },
                    { "provider_upload_confirmed", offsite.ProviderUploadConfirmed },
                    { "restore_verified", offsite.RestoreVerified },
                    { "plan_id", offsite.PlanId },
                    { "config_generation", offsite.ConfigGeneration },
                    { "repository_id", offsite.RepositoryId },
                    { "repository_path", offsite.RepositoryPath },
                    { "snapshot_id", offsite.SnapshotId },
                    { "inventory_fingerprint_sha256", offsite.InventoryFingerprintSha256 },
                    { "files", offsite.FileCount },
                    { "bytes", offsite.ByteCount }
                };
                result["local_history"] = SelfTestFileResult(historyRead);
                result["persistence_configured"] = allowPersistence;
                result["self_test_write_operations"] = 0;
                result["restic_invocations"] = 0;
                result["secret_reads"] = 0;
                return serializer.Serialize(result);
            }
        }

        private Dictionary<string, object> SelfTestFileResult(JsonReadResult read)
        {
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["exists"] = read.Exists;
            result["valid_json_object"] = read.Document != null;
            result["bytes"] = read.Length;
            result["error"] = string.IsNullOrEmpty(read.Error) ? null : read.Error;
            return result;
        }

        private void InitializePersistenceDirectory()
        {
            persistenceReady = false;
            if (string.IsNullOrEmpty(dashboardDirectory))
            {
                return;
            }
            if (PathsOverlap(dashboardDirectory, stateDirectory))
            {
                return;
            }

            try
            {
                Directory.CreateDirectory(dashboardDirectory);
                FileAttributes attributes = File.GetAttributes(dashboardDirectory);
                if ((attributes & FileAttributes.ReparsePoint) != 0)
                {
                    return;
                }
                persistenceReady = true;
            }
            catch (Exception error)
            {
                if (!IsExpectedIoException(error))
                {
                    throw;
                }
            }
        }

        private void EnsureLocalCacheLoaded()
        {
            if (localCacheLoaded)
            {
                return;
            }
            localCacheLoaded = true;

            if (string.IsNullOrEmpty(dashboardDirectory) || !Directory.Exists(dashboardDirectory))
            {
                return;
            }
            try
            {
                if ((File.GetAttributes(dashboardDirectory) & FileAttributes.ReparsePoint) != 0)
                {
                    return;
                }
            }
            catch (Exception error)
            {
                if (IsExpectedIoException(error))
                {
                    return;
                }
                throw;
            }

            // How far back the backups went when the Restore list was last read. Read before the history, which can ask to be
            // read again; a count the Restore list recorded since this process started is newer and is kept. A file that cannot
            // be used is left alone: the next listing writes a new one.
            BackupRangeView storedRange = ParseListedBackupRange(
                ReadJsonObject(backupRangePath, MaximumBackupRangeJsonLength).Document);
            lock (listedBackupRangeGate)
            {
                if (listedBackupRange == null)
                {
                    listedBackupRange = storedRange;
                }
            }

            JsonReadResult historyRead = ReadJsonObject(historyPath);
            if (historyRead.Exists && historyRead.Document == null)
            {
                // A history is there but cannot be read just now: another program holds it for longer than a read waits, or a
                // writer left it cut short. Starting over would replace what it holds, so nothing is written until this is
                // settled. It is read again on the next refreshes, and only a file that stays unreadable is set aside.
                historyLoadAttempts++;
                if (historyLoadAttempts < MaximumHistoryLoadAttempts)
                {
                    historyLoadPending = true;
                    localCacheLoaded = false;
                    return;
                }
                historyLoadPending = false;
                historyReadOnly = !TrySetUnreadableHistoryAside();
            }
            else
            {
                historyLoadPending = false;
                if (historyRead.Document != null)
                {
                    historyRecords = ParseHistory(historyRead.Document);
                    // Only a history this build wrote (schema 1) is rewritten. A newer build's is read for what it can tell
                    // and left exactly as it is.
                    historyReadOnly = GetLong(historyRead.Document, "schema_version", -1) != 1;
                }
            }

            TryRemoveRetiredLiveSamples();
        }

        // A history that stays unreadable is kept, not overwritten: it is moved, under a name nothing else has, beside where the
        // new one will be written. Only a plain file in the dashboard's own folder is moved (never a link, and never over
        // anything, since File.Move refuses an existing target). True when nothing is in the way any more; false when it could
        // not be moved, and then nothing is written for as long as this process runs.
        private bool TrySetUnreadableHistoryAside()
        {
            if (!persistenceReady || string.IsNullOrEmpty(historyPath))
            {
                return false;
            }
            try
            {
                string parent = TrimTrailingSeparators(Path.GetDirectoryName(Path.GetFullPath(historyPath)));
                if (!string.Equals(parent, TrimTrailingSeparators(dashboardDirectory), StringComparison.OrdinalIgnoreCase)
                    || (File.GetAttributes(dashboardDirectory) & FileAttributes.ReparsePoint) != 0)
                {
                    return false;
                }
                FileAttributes attributes = File.GetAttributes(historyPath);
                if ((attributes & (FileAttributes.ReparsePoint | FileAttributes.Directory)) != 0)
                {
                    return false;
                }
                File.Move(
                    historyPath,
                    historyPath + ".corrupt-"
                        + DateTime.UtcNow.ToString("yyyyMMdd'T'HHmmss'Z'", CultureInfo.InvariantCulture)
                        + "-" + Guid.NewGuid().ToString("N"));
                return true;
            }
            catch (FileNotFoundException)
            {
                return true;
            }
            catch (DirectoryNotFoundException)
            {
                return true;
            }
            catch (Exception error)
            {
                if (!IsExpectedIoException(error))
                {
                    throw;
                }
                return false;
            }
        }

        // status.json is replaced by every run, and a read can land on a moment when it cannot be used: the writer has it open, a
        // scanner holds it, a half-written copy is still being swapped for the real one. The last good reading stands in for such a
        // gap for a few seconds, so a one-second glitch is neither shown nor announced as a problem. It never outlives the gap: every
        // good read replaces it (a new run is never described by an old run's reading), a file that is gone clears it, and what a
        // gap of any length is reported as is BuildSnapshot's to say. Refusals (a link, a size limit, a permission) are not glitches.
        private JsonReadResult KeepStatusThroughGlitch(JsonReadResult read)
        {
            long now = Stopwatch.GetTimestamp();
            if (read.Document != null)
            {
                lastGoodStatus = read;
                lastGoodStatusTimestamp = now;
                return read;
            }
            if (!read.Exists)
            {
                lastGoodStatus = null;
                return read;
            }
            if (lastGoodStatus != null
                && read.IsTransient
                && (now - lastGoodStatusTimestamp) < (long)(StatusGlitchGraceSeconds * Stopwatch.Frequency))
            {
                return lastGoodStatus;
            }
            return read;
        }

        // Earlier versions kept a sample of every run in live-samples.json, rewritten and flushed to disk every ten
        // seconds while a backup ran, and nothing ever read it back. What they left behind (up to a few megabytes) is
        // removed here, once per start. Only that one name in the dashboard's own folder, and only a plain file: never
        // a link, a folder, or anything outside it. Without persistence nothing on disk is touched.
        private void TryRemoveRetiredLiveSamples()
        {
            if (!persistenceReady)
            {
                return;
            }
            try
            {
                string path = Path.Combine(dashboardDirectory, "live-samples.json");
                FileAttributes attributes = File.GetAttributes(path);
                if ((attributes & (FileAttributes.ReparsePoint | FileAttributes.Directory)) != 0)
                {
                    return;
                }
                File.Delete(path);
            }
            catch (Exception error)
            {
                // Not there is the usual answer; a file that is in use or cannot be deleted is left for the next start.
                if (!IsExpectedIoException(error))
                {
                    throw;
                }
            }
        }

        private TelemetrySnapshot BuildSnapshot(
            JsonReadResult statusRead,
            JsonReadResult dryRunRead)
        {
            if (statusRead.Document != null)
            {
                return BuildBackupSnapshot(statusRead.Document, statusRead.LastWriteUtc);
            }
            if (statusRead.Exists)
            {
                return BuildUnreadableSnapshot("status.json", statusRead);
            }
            if (dryRunRead.Document != null)
            {
                return BuildDryRunSnapshot(dryRunRead.Document, dryRunRead.LastWriteUtc);
            }
            if (dryRunRead.Exists)
            {
                return BuildUnreadableSnapshot("dry-run-latest.json", dryRunRead);
            }
            if (StateFolderMissing())
            {
                // Neither file is there because the folder they belong in is not: nothing is installed to report on, which is
                // not the same as an installation that has not made its first backup yet.
                return BuildTelemetryError(
                    "not_installed",
                    "Backup service not installed",
                    "Rewindle reads backup status from " + stateDirectory + ", and that folder does not exist, so the backup "
                        + "service does not seem to be installed. Open Rewindle Setup and choose Reinstall or repair, or start "
                        + "Rewindle with --state-dir to read another folder (see Requirements in the README).",
                    DateTime.MinValue);
            }

            TelemetrySnapshot waiting = new TelemetrySnapshot();
            waiting.StateKey = "waiting";
            waiting.StatusLabel = "Waiting for the first backup";
            waiting.StatusDetail = "Nothing has been backed up yet. Choose Back up now to make the first backup.";
            waiting.PhaseLabel = "Ready";
            waiting.LastUpdatedLocal = DateTime.Now;
            waiting.ProgressIsEstimated = true;
            return waiting;
        }

        // True when the state folder itself is not there. Asked of the folder, not with Directory.Exists, which says false for a
        // folder it may not look at as well: a folder that refuses access shows up as a refused file (see BuildUnreadableSnapshot),
        // and only a folder that is really missing means nothing is installed. Read-only, and nothing is created.
        private bool StateFolderMissing()
        {
            try
            {
                return (File.GetAttributes(stateDirectory) & FileAttributes.Directory) == 0;
            }
            catch (FileNotFoundException)
            {
                return true;
            }
            catch (DirectoryNotFoundException)
            {
                return true;
            }
            catch (Exception error)
            {
                if (!IsExpectedIoException(error))
                {
                    throw;
                }
                return false;
            }
        }

        // A protected file that is there and cannot be used: a state of its own, not a backup that failed. A refusal by Windows
        // gets its own key, because it is fixed by changing who may read the folder and not by waiting.
        private TelemetrySnapshot BuildUnreadableSnapshot(string fileName, JsonReadResult read)
        {
            bool denied = string.Equals(read.Reason, JsonReadResult.ReasonAccessDenied, StringComparison.Ordinal);
            return BuildTelemetryError(
                denied ? "access_denied" : "telemetry_error",
                "Backup status unavailable",
                DescribeUnreadable(fileName, read),
                read.LastWriteUtc);
        }

        // Why a file could not be read, as one fixed sentence. It names the file and never the exception's own words, which can
        // quote a path or a fragment of the file.
        private static string DescribeUnreadable(string fileName, JsonReadResult read)
        {
            switch (read.Reason)
            {
                case JsonReadResult.ReasonLocked:
                    return fileName + " is in use by another program, so Rewindle can\u2019t read it yet. It tries again every second.";
                case JsonReadResult.ReasonChanging:
                    return fileName + " was still being written when Rewindle read it. It tries again every second.";
                case JsonReadResult.ReasonInvalid:
                    return fileName + " is damaged, so Rewindle can\u2019t read it. The next backup writes a fresh one.";
                case JsonReadResult.ReasonTooLarge:
                    return fileName + " is larger than Rewindle expects, so it was not read.";
                case JsonReadResult.ReasonLink:
                    return fileName + " is a shortcut (a link), which Rewindle does not follow, so it was not read.";
                case JsonReadResult.ReasonAccessDenied:
                    return "Windows did not let Rewindle read " + fileName + " (access denied). Check that your Windows "
                        + "account is allowed to read Rewindle\u2019s status folder.";
                default:
                    return fileName + " could not be read right now. Rewindle tries again every second.";
            }
        }

        private JsonReadResult ReadPreferredOffsiteStatus()
        {
            JsonReadResult directCloudProof = ReadJsonObject(
                directCloudVerificationPath,
                MaximumOffsiteJsonLength);
            if (directCloudProof.Exists)
            {
                return directCloudProof;
            }

            JsonReadResult protectedStatus = ReadJsonObject(
                protectedOffsiteStatusPath,
                MaximumOffsiteJsonLength);
            if (protectedStatus.Exists)
            {
                return protectedStatus;
            }
            // The old local-mirror status file lives under the user's own profile, where anything running as this user can write
            // it, and the values a proof is checked against (plan, generation, repository, snapshot) are all readable by the
            // same user. It is retired evidence and no longer stands for protection: it is noticed, never interpreted, so a
            // file left over from an old build (or put there by something else) reads as "needs a direct verification" and can
            // not turn the Off-site copy card green.
            if (PlainFileExists(legacyLocalOffsiteStatusPath))
            {
                return JsonReadResult.Invalid(
                    true,
                    0,
                    DateTime.MinValue,
                    LegacyEvidenceRetiredDetail,
                    JsonReadResult.ReasonRetired);
            }
            return JsonReadResult.Missing();
        }

        // Whether there is something at the path, without opening it. Read-only.
        private static bool PlainFileExists(string path)
        {
            if (string.IsNullOrEmpty(path))
            {
                return false;
            }
            try
            {
                return (File.GetAttributes(path) & FileAttributes.Directory) == 0;
            }
            catch (FileNotFoundException)
            {
                return false;
            }
            catch (DirectoryNotFoundException)
            {
                return false;
            }
            catch (Exception error)
            {
                if (!IsExpectedIoException(error))
                {
                    throw;
                }
                // Something is there that cannot be looked at: it is still not a place proof is taken from.
                return error is UnauthorizedAccessException;
            }
        }

        private OffsiteStatusView BuildOffsiteStatus(
            JsonReadResult read,
            JsonReadResult failureRead,
            IDictionary<string, object> currentStatus,
            IDictionary<string, object> lastSuccess)
        {
            SourceConfiguration plan = ReadInstalledPlan();
            // Backups moved off Google Drive have no Google Drive copy: what an earlier check left says nothing about them.
            if (plan != null && plan.RepositoryDeclaredLocal)
            {
                return new OffsiteStatusView();
            }
            bool? checkScheduled = plan != null
                && string.Equals(plan.RepositoryStorageMode, DriveFsStorageMode, StringComparison.Ordinal)
                && CloudCheckScheduled != null
                    ? CloudCheckScheduled()
                    : null;
            if (checkScheduled == false)
            {
                return CheckNotScheduledStatus(read);
            }
            OffsiteStatusView status = BuildOffsiteEvidenceStatus(read, failureRead, currentStatus, lastSuccess);
            // A scheduled check that has left neither a proof nor a failure record is set up, not missing.
            return checkScheduled == true && status.Kind == OffsiteStatusKind.NotConfigured
                ? FirstCheckStatus()
                : status;
        }

        // A check that is set up and has no result yet waits for its first run. The list of its assets says when it was set up,
        // so a first result that never comes is overdue as a later one is.
        private OffsiteStatusView FirstCheckStatus()
        {
            OffsiteStatusView result = new OffsiteStatusView();
            result.Kind = OffsiteStatusKind.Stale;
            result.ProviderLabel = DriveFsProviderLabel;
            result.StatusLabel = "The Google Drive copy is waiting for its first check";
            result.StatusDetail = "Rewindle checks it every night, and the first result appears here.";
            JsonReadResult assets = ReadJsonObject(
                EngineProfile.Current.CloudVerificationAssetsManifestPath(),
                MaximumOffsiteJsonLength);
            DateTime setUpUtc;
            if (assets.Document != null
                && TryGetUtc(assets.Document, "created_utc", out setUpUtc)
                && IsOffsiteCheckOverdue(setUpUtc))
            {
                result.CheckOverdue = true;
                result.StatusLabel = "The Google Drive copy hasn\u2019t been checked yet";
                result.StatusDetail = "The check was set up on " + FormatOffsiteTime(setUpUtc)
                    + ", and none has worked since.\n" + OffsiteCheckOverdueNextStep;
            }
            return result;
        }

        // Whatever an earlier check left, nothing checks the copy until the task is back.
        private static OffsiteStatusView CheckNotScheduledStatus(JsonReadResult proofRead)
        {
            OffsiteStatusView result = new OffsiteStatusView();
            result.Kind = OffsiteStatusKind.StatusUnavailable;
            result.CheckNotScheduled = true;
            result.ProviderLabel = DriveFsProviderLabel;
            result.StatusLabel = "The Google Drive check isn\u2019t scheduled";
            result.StatusDetail = "Nothing checks the copy in Google Drive, so a problem with it would go unnoticed.";
            DateTime verifiedUtc;
            if (proofRead.Document != null && TryGetUtc(proofRead.Document, "verified_utc", out verifiedUtc))
            {
                result.StatusDetail += " The last check that worked was on " + FormatOffsiteTime(verifiedUtc) + ".";
                result.LastUpdatedLocal = verifiedUtc.ToLocalTime();
            }
            result.NextStep = EngineProfile.Current.ReinstallAdvice()
                + " That schedules the check again. If it still isn\u2019t scheduled, set the check up again as Rewindle\u2019s "
                + "guide to Google Drive describes.";
            return result;
        }

        private OffsiteStatusView BuildOffsiteEvidenceStatus(
            JsonReadResult read,
            JsonReadResult failureRead,
            IDictionary<string, object> currentStatus,
            IDictionary<string, object> lastSuccess)
        {
            // A check that failed after the last one that worked is what the card is about, whatever the proof still says.
            OffsiteStatusView failed = BuildOffsiteFailureStatus(read, failureRead);
            if (failed != null)
            {
                return failed;
            }

            OffsiteStatusView result = new OffsiteStatusView();
            if (!read.Exists)
            {
                return result;
            }
            if (read.Document == null)
            {
                result.Kind = OffsiteStatusKind.StatusUnavailable;
                if (string.Equals(read.Reason, JsonReadResult.ReasonRetired, StringComparison.Ordinal))
                {
                    // The words an old-format proof has always been given (below), now for the retired local file as well.
                    result.StatusLabel = "A new Google Drive check is needed";
                    result.StatusDetail = LegacyEvidenceRetiredDetail;
                    return result;
                }
                result.StatusLabel = "Off-site status can\u2019t be read";
                result.StatusDetail = DescribeUnreadable("The off-site status file", read);
                return result;
            }

            IDictionary<string, object> document = read.Document;
            long schemaVersion = GetLong(document, "schema_version", -1);
            string proofKind = GetString(document, "proof_kind", string.Empty);
            if (schemaVersion != 2
                || !string.Equals(
                    proofKind,
                    DirectCloudProofKind,
                    StringComparison.Ordinal))
            {
                result.Kind = OffsiteStatusKind.StatusUnavailable;
                result.StatusLabel = "A new Google Drive check is needed";
                result.StatusDetail = LegacyEvidenceRetiredDetail;
                return result;
            }
            // From here on the evidence is a direct My Drive proof, whatever it goes on to say, so its provider is known.
            result.ProviderLabel = DriveFsProviderLabel;
            if (!string.Equals(
                    GetString(document, "verification_phase", string.Empty),
                    PostActivationVerificationPhase,
                    StringComparison.Ordinal))
            {
                result.Kind = OffsiteStatusKind.StatusUnavailable;
                result.StatusLabel = "A new Google Drive check is needed";
                result.StatusDetail =
                    "The last check was made before the Google Drive copy was switched on, so it does not count.";
                return result;
            }

            string state = GetString(document, "state", string.Empty)
                .Trim()
                .ToLowerInvariant();

            DateTime updatedUtc;
            if (TryGetUtc(document, "verified_utc", out updatedUtc))
            {
                result.LastUpdatedLocal = updatedUtc.ToLocalTime();
            }
            else if (read.LastWriteUtc != DateTime.MinValue)
            {
                result.LastUpdatedLocal = read.LastWriteUtc.ToLocalTime();
            }

            string statusMessage = GetString(document, "message", string.Empty);
            string errorMessage = GetString(document, "error", string.Empty);
            if (state == "failed")
            {
                result.Kind = OffsiteStatusKind.Failed;
                result.StatusLabel = OffsiteFailedLabel;
                string failedDetail = CleanOffsiteDetail(
                    string.IsNullOrWhiteSpace(errorMessage)
                        ? statusMessage
                        : errorMessage);
                result.StatusDetail = string.IsNullOrEmpty(failedDetail)
                    ? "The check did not succeed. Rewindle checks again automatically."
                    : failedDetail;
                return result;
            }

            if (state == "starting" || state == "waiting" || state == "copying"
                || state == "verifying" || state == "uploading"
                || state == "committing" || state == "restoring")
            {
                result.Kind = OffsiteStatusKind.InProgress;
                result.StatusLabel = state == "restoring"
                    ? "Testing a restore from Google Drive"
                    : "Checking the Google Drive copy";
                string progressDetail = CleanOffsiteDetail(statusMessage);
                result.StatusDetail = string.IsNullOrEmpty(progressDetail)
                    ? "Rewindle is comparing the Google Drive copy with your backups."
                    : progressDetail;
                // A check is never that long. One that still says it is running two days on was stopped part way (the
                // PC was turned off, or the check was ended) and never wrote a result.
                if (result.LastUpdatedLocal.HasValue &&
                    IsOffsiteCheckOverdue(result.LastUpdatedLocal.Value.ToUniversalTime()))
                {
                    result.CheckOverdue = true;
                    result.StatusLabel = "The check of the Google Drive copy didn\u2019t finish";
                    result.StatusDetail =
                        "A check has been shown as running since " +
                        FormatOffsiteTime(result.LastUpdatedLocal.Value.ToUniversalTime()) +
                        " and never finished.\n" + OffsiteCheckOverdueNextStep;
                }
                return result;
            }

            if (state != "verified")
            {
                result.Kind = OffsiteStatusKind.StatusUnavailable;
                result.StatusLabel = "Off-site status can\u2019t be read";
                result.StatusDetail =
                    "The latest check of the Google Drive copy reported a result that Rewindle does not recognise.";
                return result;
            }

            string verificationMode = GetString(
                document,
                "verification_mode",
                string.Empty);
            string storageMode = GetString(
                document,
                "repository_storage_mode",
                string.Empty);
            string localRepository = CanonicalWindowsPath(
                GetString(document, "local_repository", string.Empty));
            string myDriveRoot = CanonicalWindowsPath(
                GetString(document, "my_drive_root", string.Empty));
            string cloudRootFolderId = GetString(
                document,
                "cloud_root_folder_id",
                string.Empty);
            string cloudRepositoryPath = GetString(
                document,
                "cloud_repository_path",
                string.Empty);
            string planId = CanonicalPlanId(
                GetString(document, "plan_id", string.Empty));
            long configGeneration = -1;
            string repositoryId = CanonicalSnapshotId(
                GetString(document, "repository_id", string.Empty));
            string localRepositoryId = CanonicalSnapshotId(
                GetString(document, "local_repository_id", string.Empty));
            string cloudRepositoryId = CanonicalSnapshotId(
                GetString(document, "cloud_repository_id", string.Empty));
            string snapshotId = CanonicalSnapshotId(
                GetString(document, "snapshot_id", string.Empty));
            string inventoryFingerprint = CanonicalSnapshotId(
                GetString(
                    document,
                    "inventory_fingerprint_sha256",
                    string.Empty));
            string cloudInventoryHash = CanonicalSnapshotId(
                GetString(
                    document,
                    "cloud_inventory_document_sha256",
                    string.Empty));
            string backupConfigHash = CanonicalSnapshotId(
                GetString(document, "backup_config_sha256", string.Empty));
            string canaryHash = CanonicalSnapshotId(
                GetString(document, "canary_sha256", string.Empty));
            string immutableProofHash = CanonicalSnapshotId(
                GetString(document, "immutable_proof_sha256", string.Empty));
            string cloudAssetsManifestHash = CanonicalSnapshotId(
                GetString(
                    document,
                    "cloud_verification_assets_manifest_sha256",
                    string.Empty));
            long files = -1;
            long bytes = -1;
            long missingFiles = -1;
            long extraFiles = -1;
            long mismatchedFiles = -1;
            long cloudObjectsWithIds = -1;
            long canaryBytes = -1;
            bool typedInventory =
                TryGetJsonInteger(document, "config_generation", 1, out configGeneration)
                && TryGetJsonInteger(document, "files", 1, out files)
                && TryGetJsonInteger(document, "bytes", 1, out bytes)
                && TryGetJsonInteger(document, "missing_files", 0, out missingFiles)
                && TryGetJsonInteger(document, "extra_files", 0, out extraFiles)
                && TryGetJsonInteger(document, "mismatched_files", 0, out mismatchedFiles)
                && TryGetJsonInteger(
                    document,
                    "cloud_objects_with_ids",
                    1,
                    out cloudObjectsWithIds)
                && TryGetJsonInteger(document, "canary_bytes", 0, out canaryBytes);
            // The paths are bound to the protected plan, for both engines: the proof's repository must be the repository
            // of the installed backup configuration, the My Drive root it names must be an ancestor of that repository,
            // and the cloud path must be that repository's own path below the root. No drive letter or repository name
            // is assumed. The repository is bound to the backup telemetry further down as well.
            string configuredRepository = CanonicalWindowsPath(ReadConfiguredRepository());
            bool planRepositoryBound =
                !string.IsNullOrEmpty(configuredRepository)
                && string.Equals(
                    localRepository,
                    configuredRepository,
                    StringComparison.OrdinalIgnoreCase);
            string expectedCloudPath = planRepositoryBound
                ? CloudPathForLocalRepository(configuredRepository, myDriveRoot)
                : string.Empty;
            bool exactPathBinding =
                !string.IsNullOrEmpty(expectedCloudPath)
                && string.Equals(
                    cloudRootFolderId,
                    "root",
                    StringComparison.Ordinal)
                && string.Equals(
                    cloudRepositoryPath,
                    expectedCloudPath,
                    StringComparison.Ordinal);
            // The Rewindle verifier also binds each proof to its immutable evidence copy, the verification asset
            // manifest and the binary-stream capture it used; a proof without them is incomplete.
            bool assetBinding =
                !EngineProfile.Current.CloudProofRequiresAssetBinding
                || (!string.IsNullOrEmpty(immutableProofHash)
                    && !string.IsNullOrEmpty(cloudAssetsManifestHash)
                    && string.Equals(
                        GetString(document, "native_capture_mode", string.Empty),
                        BinaryStreamCaptureMode,
                        StringComparison.Ordinal));
            bool identityBinding =
                !string.IsNullOrEmpty(repositoryId)
                && repositoryId == localRepositoryId
                && repositoryId == cloudRepositoryId;
            bool inventoryBinding =
                typedInventory
                && files > 0
                && bytes > 0
                && missingFiles == 0
                && extraFiles == 0
                && mismatchedFiles == 0
                && cloudObjectsWithIds == files
                && GetBool(document, "repository_identity_verified", false)
                && GetBool(document, "exact_file_inventory_verified", false)
                // A check run before it went by Restic's content names, and the earlier personal edition's check, record
                // the flag under the older name.
                && (GetBool(document, "path_case_size_sha256_verified", false)
                    || GetBool(document, "path_case_size_md5_sha256_verified", false))
                && !string.IsNullOrEmpty(inventoryFingerprint)
                && !string.IsNullOrEmpty(cloudInventoryHash)
                && !string.IsNullOrEmpty(backupConfigHash);
            bool restoreBinding =
                GetBool(document, "direct_cloud_restore_verified", false)
                && string.Equals(
                    GetString(
                        document,
                        "provider_upload_state",
                        string.Empty),
                    "fully_synced",
                    StringComparison.Ordinal)
                && string.Equals(
                    GetString(
                        document,
                        "restore_verification_state",
                        string.Empty),
                    "verified",
                    StringComparison.Ordinal)
                && !string.IsNullOrEmpty(canaryHash)
                && canaryBytes >= 0;

            if (!string.Equals(
                    verificationMode,
                    DirectCloudVerificationMode,
                    StringComparison.Ordinal)
                || !string.Equals(
                    storageMode,
                    DriveFsStorageMode,
                    StringComparison.Ordinal)
                || string.IsNullOrEmpty(planId)
                || string.IsNullOrEmpty(snapshotId)
                || !exactPathBinding
                || !identityBinding
                || !inventoryBinding
                || !restoreBinding
                || !assetBinding)
            {
                result.Kind = OffsiteStatusKind.StatusUnavailable;
                result.StatusLabel = "The Google Drive check is incomplete";
                result.StatusDetail =
                    "The latest check does not fully match your current backup (its backup location, file list or test restore), so it can\u2019t be counted yet.";
                return result;
            }

            DateTime verifiedUtc;
            if (!TryGetUtc(document, "verified_utc", out verifiedUtc))
            {
                result.Kind = OffsiteStatusKind.StatusUnavailable;
                result.StatusLabel = "The Google Drive check is incomplete";
                result.StatusDetail =
                    "The latest check has no valid time recorded, so it can\u2019t be counted yet.";
                return result;
            }

            // The check goes by the last verified backup. The backup in status.json is compared only when that run is a verified
            // one too: a run that saved a backup and then failed its own checks, or was stopped, leaves that backup's ID there, and
            // no later check moves to it.
            DateTime lastSuccessFinishedUtc;
            DateTime currentVerifiedUtc;
            if (!TryReadLastVerifiedFinishedUtc(
                    lastSuccess,
                    out lastSuccessFinishedUtc)
                || !BackupBindingMatches(
                    lastSuccess,
                    planId,
                    configGeneration,
                    localRepository,
                    repositoryId,
                    snapshotId,
                    true)
                || (TryReadLastVerifiedFinishedUtc(currentStatus, out currentVerifiedUtc)
                    && CanonicalSnapshotId(GetString(currentStatus, "snapshot_id", string.Empty)) != snapshotId))
            {
                return StaleOffsiteStatus(
                    result,
                    verifiedUtc,
                    "The last check does not cover your latest backup yet. The next check will.",
                    "The last check that worked, on {0}, does not cover your latest backup.");
            }

            if (currentStatus != null
                && !BackupBindingMatches(
                    currentStatus,
                    planId,
                    configGeneration,
                    localRepository,
                    repositoryId,
                    snapshotId,
                    false))
            {
                return StaleOffsiteStatus(
                    result,
                    verifiedUtc,
                    "The last check was made before your backup settings changed. The next check will use the new settings.",
                    "The last check that worked, on {0}, was made before your backup settings changed.");
            }

            DateTime currentTelemetryUtc;
            bool currentHasTimestamp = TryGetUtc(
                currentStatus,
                "finished_utc",
                out currentTelemetryUtc)
                || TryGetUtc(
                    currentStatus,
                    "started_utc",
                    out currentTelemetryUtc);
            if (verifiedUtc < lastSuccessFinishedUtc
                || (currentHasTimestamp && verifiedUtc < currentTelemetryUtc))
            {
                return StaleOffsiteStatus(
                    result,
                    verifiedUtc,
                    "Your latest backup is newer than the last check of the Google Drive copy. The next check will include it.",
                    "Your latest backup is newer than the last check of the Google Drive copy that worked, on {0}.");
            }

            // A proof that covers the latest backup is good for OffsiteCheckOverdueAfter, not for ever: the check runs every night, so
            // one that has not worked for two days is not running or keeps failing, and "verified" would be a claim nobody has checked
            // lately. It then reads as a check that is overdue, with what to do.
            if (IsOffsiteCheckOverdue(verifiedUtc))
            {
                return OverdueOffsiteStatus(
                    result,
                    verifiedUtc,
                    "The last check that worked, on {0}, covered your latest backup.");
            }

            result.PlanId = planId;
            result.ConfigGeneration = configGeneration;
            result.RepositoryId = repositoryId;
            result.RepositoryPath = localRepository;
            result.SnapshotId = snapshotId;
            result.InventoryFingerprintSha256 = inventoryFingerprint;
            result.FileCount = files;
            result.ByteCount = bytes;
            result.LastUpdatedLocal = verifiedUtc.ToLocalTime();
            result.ProviderUploadConfirmed = true;
            result.RestoreVerified = true;
            result.Kind = OffsiteStatusKind.RestoreVerified;
            result.StatusLabel = "Google Drive copy verified";
            result.StatusDetail =
                "Google Drive holds a complete copy of your backups, and a test restore from Google Drive worked.";
            return result;
        }

        // The nightly check's failure record (latest-failure.json beside the proof), as the card shows it: the check failed, why, where it
        // stopped, and what to do. Null when there is nothing to show: no record, one that is not exactly the record (it shows no error:
        // the proof stands alone), one that is not newer than the last check that worked, or one about a plan other than the installed
        // one. The check deletes the record after a pass, but a delete can fail, so the times are compared and a pass after the failure
        // wins. The time of the last check that worked is the proof's verified_utc whenever the proof is a direct proof that has one,
        // whatever its other bindings say.
        private static OffsiteStatusView BuildOffsiteFailureStatus(JsonReadResult proofRead, JsonReadResult failureRead)
        {
            if (failureRead == null || failureRead.Document == null)
            {
                return null;
            }
            IDictionary<string, object> record = failureRead.Document;
            long schemaVersion;
            DateTime failedUtc;
            if (!TryGetJsonInteger(record, "schema_version", 1, out schemaVersion)
                || schemaVersion != 1
                || !string.Equals(ExactText(record, "record_kind"), DirectCloudFailureRecordKind, StringComparison.Ordinal)
                || !string.Equals(ExactText(record, "state"), "failed", StringComparison.Ordinal)
                || !TryGetUtc(record, "failed_utc", out failedUtc))
            {
                return null;
            }

            DateTime verifiedUtc = DateTime.MinValue;
            bool proofHasTime = false;
            bool lastCheckWorked = false;
            if (proofRead != null && proofRead.Document != null)
            {
                IDictionary<string, object> proof = proofRead.Document;
                if (GetLong(proof, "schema_version", -1) == 2
                    && string.Equals(GetString(proof, "proof_kind", string.Empty), DirectCloudProofKind, StringComparison.Ordinal)
                    && TryGetUtc(proof, "verified_utc", out verifiedUtc))
                {
                    proofHasTime = true;
                    lastCheckWorked = GetString(proof, "state", string.Empty).Trim().ToLowerInvariant() == "verified";
                }
            }
            else if (proofRead != null
                && proofRead.Exists
                && (proofRead.Reason == JsonReadResult.ReasonLocked || proofRead.Reason == JsonReadResult.ReasonChanging))
            {
                // The proof is held or being replaced for a moment, so when the last check worked is not known and a failure is not
                // claimed to be the newer one. The card says it can't read the status yet, and the next refresh settles it.
                return null;
            }
            if (proofHasTime && failedUtc <= verifiedUtc)
            {
                return null;
            }
            // Last, because it reads the installed plan: the card is refreshed every second, and a record the proof already
            // answers is left out without reading it.
            if (!FailureRecordIsForInstalledPlan(record))
            {
                return null;
            }

            string reason = CleanOffsiteFailureText(ExactText(record, "reason"));
            string stepLabel = CleanOffsiteFailureText(ExactText(record, "step_label")).TrimEnd('.', ' ');
            string nextStep = CleanOffsiteFailureText(ExactText(record, "next_step"));
            // A step or a next step that would have to be hidden is left out: "while (details hidden)" says nothing.
            bool namesStep = stepLabel.Length > 0 && stepLabel != OffsiteDetailHidden.TrimEnd('.');
            bool namesNextStep = nextStep.Length > 0 && nextStep != OffsiteDetailHidden;

            OffsiteStatusView failed = new OffsiteStatusView();
            failed.Kind = OffsiteStatusKind.Failed;
            failed.ProviderLabel = DriveFsProviderLabel;
            failed.LastUpdatedLocal = failedUtc.ToLocalTime();
            failed.StatusLabel = OffsiteFailedLabel;
            failed.StatusDetail =
                (reason.Length == 0 ? "The check did not succeed." : reason) +
                "\nIt stopped on " + FormatOffsiteTime(failedUtc) +
                (namesStep ? " while " + stepLabel : string.Empty) + "." +
                (proofHasTime && lastCheckWorked
                    ? " The last check that worked was on " + FormatOffsiteTime(verifiedUtc) + "."
                    : " No check of the Google Drive copy has worked yet.");
            failed.NextStep = namesNextStep ? nextStep : OffsiteFailureDefaultNextStep;
            return failed;
        }

        // Whether a failure record is about the installed backup plan. The record names the plan_id and config_generation the check
        // read. After Rewindle is set up again, the backup moves or its settings change, an older record is about a plan that is gone,
        // and its failure is not this plan's. A record that names neither (the check stopped before it read the plan) still counts.
        // The plan is read the way the proof's repository is (SourceConfiguration.Load); without a readable plan, a record that names
        // one is not shown.
        private static bool FailureRecordIsForInstalledPlan(IDictionary<string, object> record)
        {
            object planValue;
            object generationValue;
            bool namesPlan = record.TryGetValue("plan_id", out planValue) && planValue != null;
            bool namesGeneration = record.TryGetValue("config_generation", out generationValue) && generationValue != null;
            if (!namesPlan && !namesGeneration)
            {
                return true;
            }
            SourceConfiguration plan;
            try
            {
                plan = SourceConfiguration.Load();
            }
            catch (Exception)
            {
                return false;
            }
            if (namesPlan)
            {
                string recordPlanText = planValue as string;
                Guid recordPlan;
                Guid installedPlan;
                if (recordPlanText == null
                    || !Guid.TryParse(recordPlanText, out recordPlan)
                    || !Guid.TryParse(plan.PlanId ?? string.Empty, out installedPlan)
                    || recordPlan != installedPlan)
                {
                    return false;
                }
            }
            if (namesGeneration)
            {
                long recordGeneration;
                if (!TryGetJsonInteger(record, "config_generation", 0, out recordGeneration)
                    || recordGeneration != plan.ConfigGeneration)
                {
                    return false;
                }
            }
            return true;
        }

        // What to do about an off-site check that is overdue: the check runs at night as the signed-in person, and gives way to
        // a backup that is running.
        private const string OffsiteCheckOverdueNextStep =
            "Leave this PC on and signed in overnight, with Google Drive running, so Rewindle can check the copy again.";

        // An off-site copy whose last check does not cover the latest backup (or settings). That is a wait for the next nightly
        // check, said calmly, until the last check that worked is OffsiteCheckOverdueAfter old: then no check has worked for a
        // night or more, and the words say so, with what to do (the first line says why, the second what to do).
        private static OffsiteStatusView StaleOffsiteStatus(
            OffsiteStatusView result,
            DateTime verifiedUtc,
            string waitingDetail,
            string overdueReasonFormat)
        {
            if (IsOffsiteCheckOverdue(verifiedUtc))
            {
                return OverdueOffsiteStatus(result, verifiedUtc, overdueReasonFormat);
            }
            result.Kind = OffsiteStatusKind.Stale;
            result.StatusLabel = "The Google Drive copy is waiting for its next check";
            result.StatusDetail = waitingDetail;
            return result;
        }

        // An off-site copy whose last check that worked is OffsiteCheckOverdueAfter old: no check has worked for a night or more,
        // and the words say so (the first line says why, the second what to do).
        private static OffsiteStatusView OverdueOffsiteStatus(
            OffsiteStatusView result,
            DateTime verifiedUtc,
            string reasonFormat)
        {
            result.Kind = OffsiteStatusKind.Stale;
            result.CheckOverdue = true;
            result.StatusLabel = "The Google Drive copy hasn\u2019t been checked lately";
            result.StatusDetail =
                string.Format(CultureInfo.CurrentCulture, reasonFormat, FormatOffsiteTime(verifiedUtc)) +
                " No check has worked since.\n" + OffsiteCheckOverdueNextStep;
            return result;
        }

        // A moment in the future (a clock that was put back) is never overdue.
        private static bool IsOffsiteCheckOverdue(DateTime checkUtc)
        {
            return DateTime.UtcNow - DateTime.SpecifyKind(checkUtc, DateTimeKind.Utc) > OffsiteCheckOverdueAfter;
        }

        private static string FormatOffsiteTime(DateTime utc)
        {
            return DateTime.SpecifyKind(utc, DateTimeKind.Utc)
                .ToLocalTime()
                .ToString("ddd, d MMM HH:mm", CultureInfo.CurrentCulture);
        }

        // The repository of the installed backup plan: backup-config.json under the active engine's protected install
        // root, read and validated by SourceConfiguration.Load (the same read every protected action starts from). An
        // empty string when it cannot be read, which no proof matches: a proof is never accepted without a plan to
        // bind it to.
        private static string ReadConfiguredRepository()
        {
            try
            {
                return SourceConfiguration.Load().RepositoryPath ?? string.Empty;
            }
            catch (Exception)
            {
                return string.Empty;
            }
        }

        // The installed backup plan, or null when it cannot be read.
        private static SourceConfiguration ReadInstalledPlan()
        {
            try
            {
                return SourceConfiguration.Load();
            }
            catch (Exception)
            {
                return null;
            }
        }

        // The repository's path below the My Drive root, with forward slashes, or an empty string when the
        // repository is not strictly below that root or the relative path has an empty, "." or ".." part.
        private static string CloudPathForLocalRepository(
            string repository,
            string myDriveRoot)
        {
            if (string.IsNullOrEmpty(repository)
                || string.IsNullOrEmpty(myDriveRoot)
                || !repository.StartsWith(
                    myDriveRoot + Path.DirectorySeparatorChar,
                    StringComparison.OrdinalIgnoreCase))
            {
                return string.Empty;
            }
            string relative = repository.Substring(myDriveRoot.Length)
                .TrimStart(Path.DirectorySeparatorChar)
                .Replace(Path.DirectorySeparatorChar, '/');
            if (string.IsNullOrEmpty(relative)
                || relative.StartsWith("/", StringComparison.Ordinal)
                || relative.EndsWith("/", StringComparison.Ordinal)
                || relative.Split('/').Any(part =>
                    string.IsNullOrEmpty(part)
                    || part == "."
                    || part == ".."))
            {
                return string.Empty;
            }
            return relative;
        }

        private static bool BackupBindingMatches(
            IDictionary<string, object> document,
            string planId,
            long configGeneration,
            string repositoryPath,
            string repositoryId,
            string snapshotId,
            bool requireSnapshot)
        {
            if (document == null)
            {
                return false;
            }
            long recordedGeneration;
            if (CanonicalPlanId(GetString(document, "plan_id", string.Empty))
                    != planId
                || !TryGetJsonInteger(
                    document,
                    "config_generation",
                    1,
                    out recordedGeneration)
                || recordedGeneration != configGeneration
                || !string.Equals(
                    CanonicalWindowsPath(
                        GetString(document, "repository", string.Empty)),
                    repositoryPath,
                    StringComparison.OrdinalIgnoreCase)
                || !string.Equals(
                    GetString(
                        document,
                        "repository_storage_mode",
                        string.Empty),
                    DriveFsStorageMode,
                    StringComparison.Ordinal)
                || CanonicalSnapshotId(
                    GetString(document, "repository_id", string.Empty))
                    != repositoryId)
            {
                return false;
            }
            return !requireSnapshot
                || CanonicalSnapshotId(
                    GetString(document, "snapshot_id", string.Empty)) == snapshotId;
        }

        private static bool TryGetJsonInteger(
            IDictionary<string, object> source,
            string key,
            long minimum,
            out long result)
        {
            result = -1;
            if (source == null)
            {
                return false;
            }
            object value;
            if (!source.TryGetValue(key, out value)
                || value == null
                || value is bool
                || value is string)
            {
                return false;
            }
            try
            {
                if (value is double)
                {
                    double number = (double)value;
                    if (double.IsNaN(number)
                        || double.IsInfinity(number)
                        || Math.Truncate(number) != number
                        || number > long.MaxValue
                        || number < minimum)
                    {
                        return false;
                    }
                }
                if (value is decimal)
                {
                    decimal number = (decimal)value;
                    if (decimal.Truncate(number) != number
                        || number > long.MaxValue
                        || number < minimum)
                    {
                        return false;
                    }
                }
                result = Convert.ToInt64(value, CultureInfo.InvariantCulture);
                return result >= minimum;
            }
            catch (Exception error)
            {
                if (error is FormatException
                    || error is InvalidCastException
                    || error is OverflowException)
                {
                    return false;
                }
                throw;
            }
        }

        private static string CanonicalPlanId(string value)
        {
            Guid parsed;
            if (!Guid.TryParse(value, out parsed) || parsed == Guid.Empty)
            {
                return string.Empty;
            }
            string canonical = parsed.ToString("D");
            return string.Equals(value, canonical, StringComparison.Ordinal)
                ? canonical
                : string.Empty;
        }

        private static string CanonicalWindowsPath(string value)
        {
            if (string.IsNullOrWhiteSpace(value) || !Path.IsPathRooted(value))
            {
                return string.Empty;
            }
            try
            {
                return TrimTrailingSeparators(Path.GetFullPath(value));
            }
            catch (Exception error)
            {
                if (error is ArgumentException
                    || error is NotSupportedException
                    || error is PathTooLongException)
                {
                    return string.Empty;
                }
                throw;
            }
        }

        private static string CanonicalSnapshotId(string value)
        {
            if (string.IsNullOrWhiteSpace(value) || value.Length != 64)
            {
                return string.Empty;
            }
            foreach (char item in value)
            {
                if (!((item >= '0' && item <= '9')
                    || (item >= 'a' && item <= 'f')
                    || (item >= 'A' && item <= 'F')))
                {
                    return string.Empty;
                }
            }
            return value.ToLowerInvariant();
        }

        private static string CleanOffsiteDetail(string value)
        {
            if (!string.IsNullOrEmpty(value)
                && (value.IndexOf("password", StringComparison.OrdinalIgnoreCase) >= 0
                    || value.IndexOf("dpapi", StringComparison.OrdinalIgnoreCase) >= 0
                    || value.IndexOf("RESTIC_", StringComparison.OrdinalIgnoreCase) >= 0
                    || value.IndexOf("recovery key", StringComparison.OrdinalIgnoreCase) >= 0))
            {
                return OffsiteDetailHidden;
            }
            return CleanDisplayText(value, 320);
        }

        // Text taken from the check's failure record, as one bounded line: control characters and Unicode line breaks become spaces,
        // and what is left goes through CleanOffsiteDetail (which keeps credential details out and cuts it to a few lines' worth).
        // Empty when there is nothing to show.
        private static string CleanOffsiteFailureText(string value)
        {
            if (string.IsNullOrEmpty(value))
            {
                return string.Empty;
            }
            // Only the start of it can be shown, so only the start is looked at.
            int length = Math.Min(value.Length, 2048);
            char[] plain = new char[length];
            for (int index = 0; index < length; index++)
            {
                char character = value[index];
                bool control = character < ' '
                    || (character >= '\u007f' && character <= '\u009f')
                    || character == '\u2028'
                    || character == '\u2029';
                plain[index] = control ? ' ' : character;
            }
            string text = new string(plain);
            return string.IsNullOrWhiteSpace(text) ? string.Empty : CleanOffsiteDetail(text);
        }

        // No readable status: nothing is known about a backup, so none is called failed (a file that cannot be read for a moment
        // is not a failed run, and used to be announced as one) and none is called verified. `detail` is a fixed sentence, never
        // an exception's own text, which can name a path or quote the file.
        private TelemetrySnapshot BuildTelemetryError(
            string stateKey,
            string label,
            string detail,
            DateTime lastWriteUtc)
        {
            TelemetrySnapshot snapshot = new TelemetrySnapshot();
            snapshot.StateKey = stateKey;
            snapshot.StatusLabel = label;
            snapshot.StatusDetail = CleanDisplayText(detail, 400);
            snapshot.IsStatusUnavailable = true;
            snapshot.ProgressIsEstimated = true;
            snapshot.ConfidenceLabel = "Status unavailable";
            snapshot.PhaseLabel = "Unavailable";
            snapshot.LastUpdatedLocal = ToLocalOrNow(lastWriteUtc);
            return snapshot;
        }

        private TelemetrySnapshot BuildDryRunSnapshot(
            IDictionary<string, object> document,
            DateTime lastWriteUtc)
        {
            string state = GetString(document, "state", "unknown").ToLowerInvariant();
            IDictionary<string, object> summary = GetDictionary(document, "summary");
            IDictionary<string, object> progress = GetDictionary(document, "progress");
            long files = FirstNonNegative(
                GetLong(summary, "total_files_processed", -1),
                GetLong(progress, "files_done", 0));
            long bytes = FirstNonNegative(
                GetLong(summary, "total_bytes_processed", -1),
                GetLong(progress, "bytes_done", 0));
            double duration = GetDouble(summary, "total_duration", -1);
            if (duration < 0)
            {
                duration = DurationBetween(document);
            }

            TelemetrySnapshot snapshot = new TelemetrySnapshot();
            snapshot.RunId = GetString(document, "run_id", string.Empty);
            snapshot.SnapshotId = GetString(document, "snapshot_id", string.Empty);
            snapshot.FilesDone = Math.Max(0, files);
            snapshot.EstimatedFiles = Math.Max(0, files);
            snapshot.BytesDone = Math.Max(0, bytes);
            snapshot.EstimatedBytes = Math.Max(0, bytes);
            snapshot.StoredBytes = Math.Max(0, GetLong(summary, "data_added_packed", 0));
            snapshot.Elapsed = SafeTimeSpan(duration);
            snapshot.TransferRateBytesPerSecond = duration > 0 && bytes > 0
                ? bytes / duration
                : 0;
            snapshot.ErrorCount = SafeInt(GetLong(document, "error_count", 0));
            snapshot.LastUpdatedLocal = ToLocalOrNow(lastWriteUtc);
            snapshot.PhaseIndex = -1;
            snapshot.PhaseLabel = "Test scan";

            if (state == "clean")
            {
                snapshot.StateKey = "ready";
                snapshot.StatusLabel = "Ready for the first backup";
                snapshot.StatusDetail = "The test scan passed: "
                    + TelemetryFormat.FormatCount(snapshot.FilesDone) + " files ("
                    + TelemetryFormat.FormatBytes(snapshot.BytesDone)
                    + ") were looked at and no problems were found. No backup has been made yet.";
                snapshot.IsSuccess = false;
                snapshot.Percent = 0;
                snapshot.ProgressIsEstimated = true;
                snapshot.ConfidenceLabel = "Test scan complete";
            }
            else
            {
                snapshot.StateKey = state;
                snapshot.StatusLabel = state == "source_errors"
                    ? "The test scan found files it can\u2019t read"
                    : "The test scan did not finish cleanly";
                snapshot.StatusDetail = snapshot.ErrorCount > 0
                    ? TelemetryFormat.FormatCount(snapshot.ErrorCount) + " files or folders could not be read during the test scan."
                    : "The test scan stopped before it finished. Run it again, or start the first backup.";
                snapshot.IsFailure = true;
                snapshot.ProgressIsEstimated = false;
                snapshot.ConfidenceLabel = "Final test scan result";
            }
            return snapshot;
        }

        // An acknowledgement silences the warning about unusual changes, so it counts only when nothing running as the
        // person could have written it. The legacy personal edition's helper leaves its record for the person to change.
        private IDictionary<string, object> TrustedAcknowledgement(IDictionary<string, object> acknowledgement)
        {
            if (acknowledgement == null)
            {
                return null;
            }
            return !EngineProfile.Current.ProtectsAcknowledgements ||
                ElevatedRequestSecurity.IsAdminOnlyWritableRecord(anomalyAcknowledgementPath)
                ? acknowledgement
                : null;
        }

        private static void ApplyAnomalyAcknowledgement(
            TelemetrySnapshot snapshot,
            IDictionary<string, object> status,
            JsonReadResult lastSuccessRead,
            IDictionary<string, object> acknowledgement)
        {
            if (snapshot == null || !snapshot.HasMaintenanceHold ||
                status == null || lastSuccessRead == null ||
                lastSuccessRead.Document == null || acknowledgement == null)
            {
                return;
            }
            IDictionary<string, object> evidence = lastSuccessRead.Document;
            IEnumerable<string> scopes = GetCollection(acknowledgement, "scope")
                .Select(item => Convert.ToString(item, CultureInfo.InvariantCulture));
            // The schema and scope the active engine writes (an acknowledgement for Rewindle, an off-site promotion
            // approval for the legacy personal edition); every binding below is the same for both.
            bool exact = GetString(acknowledgement, "schema", string.Empty)
                    == EngineProfile.Current.AnomalyReviewSchema
                && GetLong(acknowledgement, "schema_version", 0) == 1
                && GetString(acknowledgement, "decision", string.Empty) == "approved"
                && GetBool(acknowledgement, "maintenance_hold_remains", false)
                && scopes.Any(EngineProfile.Current.IsAnomalyReviewScope)
                && GetString(acknowledgement, "plan_id", string.Empty)
                    == GetString(status, "plan_id", string.Empty)
                && GetLong(acknowledgement, "config_generation", -1)
                    == GetLong(status, "config_generation", -2)
                && GetString(acknowledgement, "repository_id", string.Empty)
                    == GetString(status, "repository_id", string.Empty)
                && GetString(acknowledgement, "run_id", string.Empty)
                    == GetString(status, "run_id", string.Empty)
                && GetString(acknowledgement, "snapshot_id", string.Empty)
                    == GetString(status, "snapshot_id", string.Empty)
                && (GetString(evidence, "state", string.Empty) == "success"
                    || GetString(evidence, "state", string.Empty) == "success_unchanged")
                && GetBool(evidence, "verification_complete", false)
                && GetBool(evidence, "maintenance_hold", false)
                && GetString(evidence, "plan_id", string.Empty)
                    == GetString(status, "plan_id", string.Empty)
                && GetLong(evidence, "config_generation", -1)
                    == GetLong(status, "config_generation", -2)
                && GetString(evidence, "repository_id", string.Empty)
                    == GetString(status, "repository_id", string.Empty)
                && GetString(evidence, "run_id", string.Empty)
                    == GetString(status, "run_id", string.Empty)
                && GetString(evidence, "snapshot_id", string.Empty)
                    == GetString(status, "snapshot_id", string.Empty)
                && !string.IsNullOrEmpty(lastSuccessRead.Sha256)
                && GetString(acknowledgement, "backup_evidence_sha256", string.Empty)
                    == lastSuccessRead.Sha256;
            if (!exact)
            {
                return;
            }
            ShowAsReviewed(snapshot);
        }

        internal const string PendingAnomalyReviewName = "anomaly-pending.json";
        internal const string PendingAnomalyReviewSchema = "ResticBackuper.PendingAnomalyReview.v1";

        // A run that stopped before it could begin (a missing program file, a setting that can't be read) is a failed run, but
        // says nothing about where the backups are or how they are set up.
        private static bool StoppedBeforeStart(IDictionary<string, object> status)
        {
            return status != null && GetBool(status, "stopped_before_start", false);
        }

        // Unusual changes stay a question until the person confirms them. The backup keeps its own record of them
        // (anomaly-pending.json), so a later backup, which compares itself with the changed files and finds nothing
        // unusual, does not make the warning go away.
        private static void ApplyPendingAnomalyReview(
            TelemetrySnapshot snapshot,
            JsonReadResult pendingRead,
            IDictionary<string, object> lastSuccess,
            IDictionary<string, object> acknowledgement)
        {
            IDictionary<string, object> pending = pendingRead == null ? null : pendingRead.Document;
            if (snapshot == null || pending == null || lastSuccess == null
                || GetString(pending, "schema", string.Empty) != PendingAnomalyReviewSchema
                || GetLong(pending, "schema_version", 0) != 1
                || GetString(pending, "plan_id", string.Empty) != GetString(lastSuccess, "plan_id", string.Empty)
                || GetString(pending, "repository_id", string.Empty) != GetString(lastSuccess, "repository_id", string.Empty))
            {
                return;
            }
            string runId = GetString(pending, "run_id", string.Empty);
            string snapshotId = GetString(pending, "snapshot_id", string.Empty);
            if (runId.Length == 0 || snapshotId.Length == 0)
            {
                return;
            }

            bool confirmed = acknowledgement != null
                && GetString(acknowledgement, "schema", string.Empty) == EngineProfile.Current.AnomalyReviewSchema
                && GetString(acknowledgement, "decision", string.Empty) == "approved"
                && GetCollection(acknowledgement, "scope").Any(item => EngineProfile.Current.IsAnomalyReviewScope(
                    Convert.ToString(item, CultureInfo.InvariantCulture)))
                && GetString(acknowledgement, "plan_id", string.Empty) == GetString(pending, "plan_id", string.Empty)
                && GetString(acknowledgement, "repository_id", string.Empty)
                    == GetString(pending, "repository_id", string.Empty)
                && ((GetString(acknowledgement, "run_id", string.Empty) == runId
                        && GetString(acknowledgement, "snapshot_id", string.Empty) == snapshotId)
                    || (!string.IsNullOrEmpty(pendingRead.Sha256)
                        && GetString(acknowledgement, "backup_evidence_sha256", string.Empty) == pendingRead.Sha256));
            if (confirmed)
            {
                if (snapshot.HasMaintenanceHold && snapshot.RunId == runId && !snapshot.AnomalyReviewAcknowledged)
                {
                    ShowAsReviewed(snapshot);
                }
                return;
            }

            bool earlier = runId != GetString(lastSuccess, "run_id", string.Empty);
            snapshot.HasMaintenanceHold = true;
            snapshot.AnomalyReviewAcknowledged = false;
            snapshot.ReviewRunId = runId;
            snapshot.ReviewSnapshotId = snapshotId;
            snapshot.ReviewIsEarlierRun = earlier;
            snapshot.ReviewBeforeSnapshotId = GetString(GetDictionary(pending, "before"), "snapshot_id", string.Empty);
            snapshot.MaintenanceHoldDetail = BuildChangeAnomalyDetail(pending, earlier);
            // A backup that is running or failed, and a check-only run, keep saying so; the review stays on offer beside them.
            if (snapshot.StateKey == "success" || snapshot.StateKey == "success_unchanged")
            {
                snapshot.StatusLabel = "Backup verified \u2014 review changes";
                snapshot.StatusDetail = snapshot.MaintenanceHoldDetail;
                snapshot.PhaseLabel = "Review changes";
            }
        }

        private static void ShowAsReviewed(TelemetrySnapshot snapshot)
        {
            snapshot.AnomalyReviewAcknowledged = true;
            snapshot.StatusLabel = EngineProfile.Current.AnomalyReview.StatusLabel;
            snapshot.StatusDetail = EngineProfile.Current.AnomalyReview.StatusDetail;
            snapshot.PhaseLabel = "Reviewed";
        }

        // A backup that was cut short (a shutdown, a power cut) never writes a result. Once it is judged interrupted it is
        // listed as that; a result written for the same run replaces it, and a run that turns out to be alive takes it back.
        private bool RecordInterruptedRuns(
            TelemetrySnapshot snapshot,
            IDictionary<string, object> status)
        {
            if (status == null)
            {
                return false;
            }
            bool changed = false;
            // The backup after a cut-short one names it (interrupted_run), for a dashboard that wasn't open to see it. It
            // carries no counts, so a run this history already has is left as it was recorded.
            IDictionary<string, object> before = GetDictionary(status, "interrupted_run");
            string beforeId = CleanIdentifier(GetString(before, "run_id", string.Empty), 100);
            DateTime startedUtc;
            DateTime lastUpdateUtc;
            if (before != null && TryGetUtc(before, "started_utc", out startedUtc)
                && !historyRecords.Any(item => item.TypeKey == "backup"
                    && string.Equals(item.RunId, beforeId, StringComparison.OrdinalIgnoreCase)))
            {
                changed |= RecordInterrupted(before, TryGetUtc(before, "last_update_utc", out lastUpdateUtc)
                    ? (lastUpdateUtc - startedUtc).TotalSeconds
                    : 0);
            }
            if (snapshot.StateKey == "interrupted")
            {
                changed |= RecordInterrupted(status, snapshot.Elapsed.TotalSeconds);
            }
            else if (snapshot.IsActive)
            {
                changed |= historyRecords.RemoveAll(item => item.TypeKey == "backup" && item.StateKey == "interrupted"
                    && string.Equals(item.RunId, snapshot.RunId, StringComparison.OrdinalIgnoreCase)) > 0;
            }
            return changed;
        }

        private bool RecordInterrupted(IDictionary<string, object> document, double seconds)
        {
            RunMetricRecord metric = CreateMetric(document, "backup", "interrupted", false);
            if (metric == null || historyRecords.Any(item => item.TypeKey == "backup" && item.StateKey != "interrupted"
                && string.Equals(item.RunId, metric.RunId, StringComparison.OrdinalIgnoreCase)))
            {
                return false;
            }
            metric.DurationSeconds = Clamp(seconds, 0, MaximumEtaSeconds * 2);
            metric.FinishedUtc = metric.StartedUtc.AddSeconds(metric.DurationSeconds);
            return UpsertMetric(metric);
        }

        // The run whose changes are waiting keeps its mark in Activity, also when its own status was never read here.
        private bool MarkUnusualChanges(IDictionary<string, object> pending)
        {
            string runId = pending == null ? string.Empty : GetString(pending, "run_id", string.Empty);
            bool changed = false;
            foreach (RunMetricRecord record in historyRecords)
            {
                if (runId.Length > 0 && record.TypeKey == "backup" && !record.UnusualChanges
                    && string.Equals(record.RunId, runId, StringComparison.OrdinalIgnoreCase))
                {
                    record.UnusualChanges = true;
                    changed = true;
                }
            }
            return changed;
        }

        private TelemetrySnapshot BuildBackupSnapshot(
            IDictionary<string, object> document,
            DateTime lastWriteUtc)
        {
            string state = GetString(document, "state", "unknown").ToLowerInvariant();
            IDictionary<string, object> progress = GetDictionary(document, "progress");
            IDictionary<string, object> summary = GetDictionary(document, "summary");
            bool terminalSuccess = state == "success" || state == "success_unchanged";
            bool terminalCancelled = state == "cancelled";
            bool recordedTerminalFailure = state == "failed" || state == "partial"
                || state == "cancel_failed";
            string phaseState = (state == "cancelling" || terminalCancelled)
                ? GetString(document, "phase_at_cancel_request", "backing_up").ToLowerInvariant()
                : state;
            PhaseInfo phase = recordedTerminalFailure
                ? InferFailurePhase(document, state)
                : GetPhase(phaseState);
            bool active = !terminalSuccess && !terminalCancelled && !recordedTerminalFailure
                && state != "unknown" && state != "waiting";

            DateTime startedUtc;
            bool hasStarted = TryGetUtc(document, "started_utc", out startedUtc);
            bool interrupted = active && IsStaleActiveStatus(document, startedUtc, hasStarted, lastWriteUtc);
            if (interrupted)
            {
                active = false;
                state = "interrupted";
            }
            bool terminalFailure = recordedTerminalFailure || interrupted;
            DateTime finishedUtc;
            bool hasFinished = TryGetUtc(document, "finished_utc", out finishedUtc);
            DateTime effectiveEndUtc = hasFinished
                ? finishedUtc
                : interrupted && lastWriteUtc != DateTime.MinValue
                    ? lastWriteUtc
                    : DateTime.UtcNow;
            double wrapperElapsed = hasStarted
                ? (effectiveEndUtc - startedUtc).TotalSeconds
                : 0;
            wrapperElapsed = Clamp(wrapperElapsed, 0, MaximumEtaSeconds * 2);
            double resticElapsed = GetDouble(progress, "seconds_elapsed", -1);
            double elapsedForRate = resticElapsed > 0 ? resticElapsed : wrapperElapsed;

            long progressFiles = Math.Max(0, GetLong(progress, "files_done", 0));
            long progressBytes = Math.Max(0, GetLong(progress, "bytes_done", 0));
            long summaryFiles = Math.Max(0, GetLong(summary, "total_files_processed", 0));
            long summaryBytes = Math.Max(0, GetLong(summary, "total_bytes_processed", 0));
            long filesDone = terminalSuccess || terminalCancelled || terminalFailure
                ? Math.Max(progressFiles, summaryFiles)
                : progressFiles;
            long bytesDone = terminalSuccess || terminalCancelled || terminalFailure
                ? Math.Max(progressBytes, summaryBytes)
                : progressBytes;

            EstimateBaseline baseline = BuildBaseline(
                GetString(document, "run_id", string.Empty),
                BuildSourceFingerprint(document));
            long exactFiles = Math.Max(0, GetLong(progress, "total_files", 0));
            long exactBytes = Math.Max(0, GetLong(progress, "total_bytes", 0));
            long estimatedFiles = exactFiles > 0 ? exactFiles : baseline.Files;
            long estimatedBytes = exactBytes > 0 ? exactBytes : baseline.Bytes;
            if (estimatedFiles > 0 && filesDone > estimatedFiles)
            {
                estimatedFiles = filesDone;
            }
            if (estimatedBytes > 0 && bytesDone > estimatedBytes)
            {
                estimatedBytes = bytesDone;
            }

            double resticPercent;
            bool hasExactPercent = TryGetResticPercent(progress, out resticPercent);
            List<double> exactFractions = new List<double>();
            if (hasExactPercent)
            {
                exactFractions.Add(resticPercent);
            }
            if (exactFiles > 0 && filesDone > 0)
            {
                exactFractions.Add(Clamp((double)filesDone / exactFiles, 0, 1));
            }
            if (exactBytes > 0 && bytesDone > 0)
            {
                exactFractions.Add(Clamp((double)bytesDone / exactBytes, 0, 1));
            }

            bool exactProgress = exactFractions.Count > 0;
            double backupFraction;
            if (exactProgress)
            {
                backupFraction = Median(exactFractions);
            }
            else
            {
                List<double> estimatedFractions = new List<double>();
                if (estimatedFiles > 0 && filesDone > 0)
                {
                    estimatedFractions.Add((double)filesDone / estimatedFiles);
                }
                if (estimatedBytes > 0 && bytesDone > 0)
                {
                    estimatedFractions.Add((double)bytesDone / estimatedBytes);
                }
                if (estimatedFractions.Count > 0)
                {
                    backupFraction = Median(estimatedFractions);
                }
                else
                {
                    double expectedBackupSeconds = baseline.ResticDurationSeconds;
                    backupFraction = expectedBackupSeconds > 0
                        ? elapsedForRate / expectedBackupSeconds
                        : 0;
                }
            }
            if (!exactProgress && baseline.UsesComparableRuns)
            {
                double comparableExpectedSeconds = ComparableExpectedResticSeconds(
                    baseline,
                    filesDone,
                    bytesDone,
                    elapsedForRate);
                backupFraction = comparableExpectedSeconds > 0
                    ? elapsedForRate / comparableExpectedSeconds
                    : 0;
            }
            backupFraction = Clamp(
                backupFraction,
                0,
                active || interrupted || terminalCancelled ? 0.985 : 1);

            TelemetrySnapshot snapshot = new TelemetrySnapshot();
            snapshot.StateKey = state;
            snapshot.StatusLabel = interrupted
                ? "Backup appears interrupted"
                : state == "cancelling"
                    ? "Cancelling backup safely"
                    : phase.StatusLabel;
            snapshot.IsActive = active;
            snapshot.IsFailure = terminalFailure;
            snapshot.FailureCode = terminalFailure
                ? CleanIdentifier(GetString(document, "failure_code", string.Empty), 100).Trim().ToLowerInvariant()
                : string.Empty;
            snapshot.IsSuccess = terminalSuccess;
            snapshot.IsCancelled = terminalCancelled;
            snapshot.HasMaintenanceHold = terminalSuccess
                && GetBool(document, "maintenance_hold", false);
            snapshot.MaintenanceHoldDetail = snapshot.HasMaintenanceHold
                ? BuildChangeAnomalyDetail(document, false)
                : string.Empty;
            snapshot.CancelOutcome = CleanIdentifier(
                GetString(document, "cancel_outcome", string.Empty),
                100);
            snapshot.FilesDone = filesDone;
            snapshot.EstimatedFiles = Math.Max(0, estimatedFiles);
            snapshot.BytesDone = bytesDone;
            snapshot.EstimatedBytes = Math.Max(0, estimatedBytes);
            snapshot.StoredBytes = Math.Max(0, GetLong(summary, "data_added_packed", 0));
            snapshot.TransferRateBytesPerSecond = elapsedForRate > 0
                ? bytesDone / elapsedForRate
                : 0;
            snapshot.Elapsed = SafeTimeSpan(wrapperElapsed);
            snapshot.ErrorCount = Math.Max(
                SafeInt(GetLong(document, "error_count", 0)),
                GetCollectionCount(document, "errors"));
            snapshot.PhaseIndex = phase.Index;
            snapshot.PhaseLabel = phase.PhaseLabel;
            snapshot.LastUpdatedLocal = ToLocalOrNow(lastWriteUtc);
            snapshot.RunId = GetString(document, "run_id", string.Empty);
            snapshot.StartedUtc = hasStarted ? startedUtc : (DateTime?)null;
            snapshot.SnapshotId = GetString(document, "snapshot_id", string.Empty);
            if (snapshot.HasMaintenanceHold)
            {
                snapshot.ReviewRunId = snapshot.RunId;
                snapshot.ReviewSnapshotId = snapshot.SnapshotId;
                snapshot.StatusLabel = "Backup verified — review changes";
                snapshot.PhaseLabel = "Review changes";
            }

            if (terminalSuccess)
            {
                snapshot.Percent = 1;
                snapshot.ProgressIsEstimated = false;
                snapshot.ConfidenceLabel = "Final run result";
            }
            else if (terminalCancelled)
            {
                snapshot.Percent = OverallPercent(phase.Stage, backupFraction);
                snapshot.ProgressIsEstimated = true;
                snapshot.ConfidenceLabel = "Progress when the backup stopped";
                snapshot.PhaseLabel = "Cancelled";
                snapshot.StatusLabel = "Backup cancelled";
            }
            else if (terminalFailure)
            {
                snapshot.Percent = OverallPercent(phase.Stage, backupFraction);
                snapshot.ProgressIsEstimated = true;
                snapshot.ConfidenceLabel = interrupted
                    ? "Last progress before the interruption"
                    : "Last progress before the backup stopped";
            }
            else
            {
                snapshot.Percent = OverallPercent(phase.Stage, backupFraction);
                snapshot.ProgressIsEstimated = phase.Stage != 1 || !exactProgress;
                snapshot.ConfidenceLabel = BuildConfidenceLabel(
                    exactProgress && phase.Stage == 1,
                    baseline);
            }

            if (active)
            {
                double? etaSeconds = EstimateEtaSeconds(
                    document,
                    progress,
                    phase.Stage,
                    backupFraction,
                    filesDone,
                    estimatedFiles,
                    bytesDone,
                    estimatedBytes,
                    elapsedForRate,
                    wrapperElapsed,
                    baseline);
                if (etaSeconds.HasValue)
                {
                    snapshot.Eta = SafeTimeSpan(etaSeconds.Value);
                    snapshot.EstimatedCompletion = DateTime.Now.Add(snapshot.Eta.Value);
                }
            }

            snapshot.StatusDetail = BuildStatusDetail(snapshot, document);
            return snapshot;
        }

        private string BuildStatusDetail(
            TelemetrySnapshot snapshot,
            IDictionary<string, object> document)
        {
            if (snapshot.HasMaintenanceHold)
            {
                return snapshot.MaintenanceHoldDetail;
            }
            if (snapshot.StateKey == "interrupted")
            {
                return "The backup stopped partway and no result was saved. Your earlier backups are not affected.";
            }
            if (snapshot.StateKey == "success")
            {
                return "Verified: " + TelemetryFormat.FormatCount(snapshot.FilesDone)
                    + " files checked, " + TelemetryFormat.FormatBytes(snapshot.StoredBytes)
                    + " of new data saved.";
            }
            if (snapshot.StateKey == "success_unchanged")
            {
                return "Nothing has changed since your last verified backup, so there was nothing new to save.";
            }
            if (snapshot.StateKey == "cancelled")
            {
                return "This backup was stopped safely. Your earlier backups are untouched, and this one does not count as complete.";
            }
            if (snapshot.StateKey == "cancelling")
            {
                return "Rewindle asked the backup to stop, and it is finishing up safely.";
            }
            if (snapshot.IsFailure)
            {
                // The run's own record says how its backups are opened (repository_access, absent in every older record); it is
                // informational, so a record without it reads as a backup with a password, as it always has.
                string described = DescribeFailureCode(
                    GetString(document, "failure_code", string.Empty),
                    SourceConfiguration.ReadRepositoryAccess(document),
                    EngineProfile.Current.OffersCleanUp(GetString(document, "repository_storage_mode", "local_ntfs")),
                    GetDictionary(document, "failure_details"));
                if (described.Length > 0)
                {
                    return described;
                }
                return snapshot.ErrorCount > 0
                    ? TelemetryFormat.FormatCount(snapshot.ErrorCount) + " problems were recorded during this backup, so it does not count as complete."
                    : "The backup stopped before it finished, so it does not count as complete. Your earlier backups are not affected.";
            }
            if (snapshot.StateKey == "backing_up")
            {
                string detail = TelemetryFormat.FormatCount(snapshot.FilesDone) + " files \u2022 "
                    + TelemetryFormat.FormatBytes(snapshot.BytesDone) + " read";
                if (snapshot.TransferRateBytesPerSecond > 0)
                {
                    detail += " \u2022 "
                        + TelemetryFormat.FormatBytes((long)snapshot.TransferRateBytesPerSecond)
                        + "/s";
                }
                return detail;
            }
            if (snapshot.StateKey == "starting")
            {
                return "Getting ready: opening the backup location and listing your protected folders.";
            }
            if (snapshot.StateKey == "checking_repository_storage")
            {
                return "Checking that the backup drive and folder are ready.";
            }
            if (snapshot.StateKey == "preflighting_sources")
            {
                return "Checking your protected folders before reading them.";
            }
            if (snapshot.StateKey == "authenticating_repository")
            {
                return "Opening your backups before reading your files.";
            }
            if (snapshot.StateKey == "verifying_repository_storage")
            {
                return "Checking the saved backup once more.";
            }
            if (snapshot.StateKey == "verifying_snapshot")
            {
                return "Making sure the new backup was saved correctly.";
            }
            if (snapshot.StateKey == "checking_repository")
            {
                return "Checking the backup location before this backup is counted as verified.";
            }
            if (snapshot.StateKey == "restoring_canary")
            {
                return "Restoring a small test file to prove your files can be recovered.";
            }
            if (snapshot.StateKey == "checking_data_subset")
            {
                return "Reading a sample of the saved data to check that it is intact.";
            }
            return "The backup is running, but Rewindle does not recognise its current step yet.";
        }

        // A failed run in plain words, by the stable failure_code the backup engine records (src/backup.py classify_failure), so the
        // sentence never depends on an exception's own text, which can name a path. Each says what happened and, where the person can do
        // something about it, what. Empty for a code this version does not know; the run's recorded failure stays in its details.
        // repositoryAccess is how the run's backups are opened ("password", "no_password", or null when not known): only a backup with
        // a password has anything to unlock, so every other value gets the words that claim nothing about one. offersCleanUp is
        // whether Old backups can make room on this run's backup location.
        private static string DescribeFailureCode(string code, string repositoryAccess, bool offersCleanUp,
            IDictionary<string, object> details)
        {
            switch ((code ?? string.Empty).Trim().ToLowerInvariant())
            {
                case "source_data_unreadable":
                    return "Some files couldn\u2019t be read (a program may have had them open), so this backup is incomplete. The next backup tries again." +
                        (EngineProfile.Current.LeavesItemsOut
                            ? " If a file can never be read, you can leave it out with Leave something out\u2026 on Protection."
                            : string.Empty);
                case "repository_low_space":
                    return offersCleanUp
                        ? "The backup drive doesn\u2019t have enough free space. Free up some space on it by removing other files (never anything inside the backup folder), or remove old backups under Old backups in Settings, then try again."
                        : "The backup drive doesn\u2019t have enough free space. Free up some space on it by removing other files (never anything inside the backup folder), then try again.";
                case "volume_identity_mismatch":
                    return "The drive that holds your backups is not the one Rewindle expects. Plug in the original backup drive.";
                case "repository_storage_unavailable":
                    return "Rewindle couldn\u2019t reach the backup location. Check that the backup drive is plugged in (for Google Drive, that Google Drive for desktop is running and signed in), then try again.";
                case "source_preflight_failed":
                    return "One of the protected folders couldn\u2019t be opened. Check that each protected folder still exists.";
                case "source_folder_is_link":
                    return "A protected folder, or a folder above it, is now a link to another place, so nothing was backed up. Rewindle doesn\u2019t back up through links.";
                case "source_volume_mismatch":
                    return "A protected folder is on a different drive than before (the drive was replaced or reformatted, or another one has its letter), so nothing was backed up. On Protection, choose This is the new drive, or plug the original drive back in.";
                case "source_whole_drive":
                    return "A whole drive is protected, and some folders on it can\u2019t be opened (Windows keeps folders there that no backup can read), so nothing was backed up. On Protection, stop backing up the drive, then add the folders on it instead.";
                case "source_online_only":
                    return "Some files in your protected folders are only in the cloud (OneDrive or a similar app), so nothing was backed up. In that app, choose Always keep on this device for them, then try again.";
                case "drive_cache_low_space":
                    return TelemetryFormat.DescribeDriveCacheSpace(details) + " Free up space on it, then try again. Your backup location doesn\u2019t need changing.";
                case "repository_authentication_failed":
                    if (!string.Equals(repositoryAccess, "password", StringComparison.Ordinal))
                        return "Rewindle couldn\u2019t open your backups, so the backup stopped before it began. Check that the backup drive or Google Drive folder is connected, then try again. Your earlier backups are not affected.";
                    return "Rewindle couldn\u2019t unlock the backup location, so the backup stopped before it began. Your earlier backups are not affected.";
                case "repository_locked":
                    return "The backups were locked, so this backup couldn\u2019t finish. Another task may still be using them, or one that was cut off left its lock behind. The next backup tries again.";
                case "repository_open_failed":
                    return "Rewindle couldn\u2019t open your backups, so the backup stopped before it began. Check that the backup drive or Google Drive folder is connected, then try again. Your earlier backups are not affected.";
                case "repository_access_mismatch":
                    return "These backups now ask for a password that Rewindle doesn\u2019t have, usually because they were changed outside Rewindle. Rewindle can\u2019t carry on with them. To keep backing up, start new backups in another place.";
                case "restic_backup_failed":
                    return "The backup stopped before it finished. Your earlier backups are not affected.";
                case "snapshot_verification_failed":
                    return "The new backup was saved, but Rewindle couldn\u2019t confirm it is complete, so it does not count as verified.";
                case "repository_structure_check_failed":
                    return "The check of the backup location found a problem, so this backup does not count as verified.";
                case "restore_canary_failed":
                    return "The restore test failed, so this backup does not count as verified.";
                case "repository_data_check_failed":
                    return "The check of a sample of the saved data found a problem, so this backup does not count as verified.";
                case "wrapper_interrupted":
                    return "The backup was stopped before it finished. Your earlier backups are not affected.";
                case "wrapper_failed":
                    return "The backup stopped because of an unexpected problem. Your earlier backups are not affected.";
                case "cooperative_cancellation_failed":
                    return "Rewindle couldn\u2019t stop the backup cleanly, so it ended without a result. Your earlier backups are not affected.";
                case "repository_missing":
                    return "Rewindle couldn\u2019t find your backups where they belong. If their folder was renamed or moved, put it back, then try again.";
                case "state_low_space":
                    return "The drive where Rewindle keeps its working files is almost full. Free up some space on it, then try again.";
                case "program_file_missing":
                    return "A file Rewindle needs is missing, so the backup couldn\u2019t start. Antivirus software sometimes removes one. "
                        + EngineProfile.Current.ReinstallAdvice();
                case "configuration_unavailable":
                    return "Rewindle couldn\u2019t get its backup settings ready, so the backup didn\u2019t start. Check that your drives are connected and unlocked, then try again.";
                case "unfinished_change":
                    return "An earlier change to your backup setup was cut short, so backups wait until it is repaired. Choose the repair Rewindle offers, or save a problem report in Settings.";
                case "unfinished_folder_change":
                    return "A change to your protected folders was cut short, so backups wait until it is repaired. Choose Repair interrupted folder change on Protection.";
                default:
                    return string.Empty;
            }
        }

        // `earlier` says the backup the changes were found in is not the latest one.
        private static string BuildChangeAnomalyDetail(
            IDictionary<string, object> document,
            bool earlier)
        {
            IDictionary<string, object> anomaly = GetDictionary(document, "change_anomaly");
            IDictionary<string, object> measurements = GetDictionary(anomaly, "measurements");
            List<string> evidence = new List<string>();
            double deletionRatio = GetDouble(measurements, "deletion_ratio", -1);
            double changeRatio = GetDouble(measurements, "file_change_ratio", -1);
            double dataRatio = GetDouble(measurements, "data_added_ratio", -1);
            if (deletionRatio >= 0)
            {
                evidence.Add("about " + (deletionRatio * 100).ToString("0.#", CultureInfo.CurrentCulture)
                    + "% of files look deleted");
            }
            if (changeRatio >= 0)
            {
                evidence.Add((changeRatio * 100).ToString("0.#", CultureInfo.CurrentCulture)
                    + "% of files are new or changed");
            }
            if (dataRatio >= 0)
            {
                evidence.Add("the backup grew by " + (dataRatio * 100).ToString("0.#", CultureInfo.CurrentCulture)
                    + "% of its previous size");
            }
            string measurementsText = evidence.Count == 0
                ? "an unusually large number of changes"
                : string.Join(", ", evidence.Take(3).ToArray());
            DateTime finishedUtc;
            string subject = !earlier ? "This backup"
                : TryGetUtc(document, "finished_utc", out finishedUtc)
                    ? "The backup of " + FormatOffsiteTime(finishedUtc)
                    : "An earlier backup";
            DateTime beforeUtc;
            string lastBefore = TryGetUtc(GetDictionary(document, "before"), "finished_utc", out beforeUtc)
                ? " The last backup before these changes finished " + FormatOffsiteTime(beforeUtc) + "."
                : string.Empty;
            return subject + " was saved and checked, but much more changed than usual (" + measurementsText + ")."
                + lastBefore + EngineProfile.Current.AnomalyReview.HoldDetailSuffix;
        }

        private static string BuildSourceFingerprint(IDictionary<string, object> document)
        {
            List<string> normalizedSources = GetCollection(document, "sources")
                .Select(item => Convert.ToString(item, CultureInfo.InvariantCulture))
                .Where(item => !string.IsNullOrWhiteSpace(item))
                .Select(NormalizeFingerprintValue)
                .OrderBy(item => item, StringComparer.Ordinal)
                .ToList();
            string canonical = "v1\n"
                + NormalizeFingerprintValue(GetString(document, "repository", string.Empty)) + "\n"
                + NormalizeFingerprintValue(GetString(document, "repository_volume_serial", string.Empty)) + "\n"
                + NormalizeFingerprintValue(GetString(document, "exclude_file_sha256", string.Empty)) + "\n"
                + string.Join("\n", normalizedSources.ToArray());
            using (SHA256 sha256 = SHA256.Create())
            {
                byte[] hash = sha256.ComputeHash(Encoding.UTF8.GetBytes(canonical));
                StringBuilder result = new StringBuilder(hash.Length * 2);
                foreach (byte value in hash)
                {
                    result.Append(value.ToString("x2", CultureInfo.InvariantCulture));
                }
                return result.ToString();
            }
        }

        private static string NormalizeFingerprintValue(string value)
        {
            return (value ?? string.Empty)
                .Trim()
                .Replace('/', '\\')
                .TrimEnd('\\')
                .ToUpperInvariant();
        }

        private EstimateBaseline BuildBaseline(string currentRunId, string sourceFingerprint)
        {
            List<RunMetricRecord> backups = historyRecords
                .Where(item => item.Success
                    && item.TypeKey == "backup"
                    && string.Equals(item.SourceFingerprint, sourceFingerprint, StringComparison.Ordinal)
                    && !string.Equals(item.RunId, currentRunId, StringComparison.OrdinalIgnoreCase))
                .OrderByDescending(item => item.StartedUtc)
                .Take(20)
                .ToList();
            List<RunMetricRecord> source = backups;
            bool dryRunOnly = false;
            bool usesComparableRuns = false;
            if (source.Count == 0)
            {
                source = historyRecords
                    .Where(item => item.Success
                        && item.TypeKey == "dry_run"
                        && string.Equals(item.SourceFingerprint, sourceFingerprint, StringComparison.Ordinal))
                    .OrderByDescending(item => item.StartedUtc)
                    .Take(5)
                    .ToList();
                dryRunOnly = source.Count > 0;
            }
            if (source.Count == 0)
            {
                source = historyRecords
                    .Where(item => item.Success
                        && item.TypeKey == "backup"
                        && !string.Equals(item.RunId, currentRunId, StringComparison.OrdinalIgnoreCase))
                    .OrderByDescending(item => item.StartedUtc)
                    .Take(10)
                    .ToList();
                usesComparableRuns = source.Count > 0;
            }

            EstimateBaseline baseline = new EstimateBaseline();
            baseline.SampleCount = source.Count;
            baseline.DryRunOnly = dryRunOnly;
            baseline.UsesComparableRuns = usesComparableRuns;
            baseline.Files = MedianLong(source.Where(item => item.Files > 0).Select(item => item.Files));
            baseline.Bytes = MedianLong(source.Where(item => item.ProcessedBytes > 0).Select(item => item.ProcessedBytes));
            baseline.TotalDurationSeconds = Median(
                source.Where(item => item.DurationSeconds > 0)
                    .Select(item => item.DurationSeconds));
            baseline.ResticDurationSeconds = Median(
                source.Where(item => item.ResticDurationSeconds > 0)
                    .Select(item => item.ResticDurationSeconds));
            if (baseline.ResticDurationSeconds <= 0)
            {
                baseline.ResticDurationSeconds = baseline.TotalDurationSeconds;
            }

            IEnumerable<RunMetricRecord> overheadSource = usesComparableRuns ? source : backups;
            List<double> overheads = overheadSource
                .Where(item => item.DurationSeconds > item.ResticDurationSeconds
                    && item.ResticDurationSeconds > 0)
                .Select(item => item.DurationSeconds - item.ResticDurationSeconds)
                .ToList();
            baseline.PostProcessingSeconds = overheads.Count > 0 ? Median(overheads) : 240;
            if (dryRunOnly)
            {
                baseline.TotalDurationSeconds += baseline.PostProcessingSeconds;
            }
            return baseline;
        }

        private double? EstimateEtaSeconds(
            IDictionary<string, object> document,
            IDictionary<string, object> progress,
            int phaseIndex,
            double backupFraction,
            long filesDone,
            long estimatedFiles,
            long bytesDone,
            long estimatedBytes,
            double resticElapsed,
            double wrapperElapsed,
            EstimateBaseline baseline)
        {
            if (phaseIndex == 1)
            {
                if (baseline.UsesComparableRuns)
                {
                    double expectedResticSeconds = ComparableExpectedResticSeconds(
                        baseline,
                        filesDone,
                        bytesDone,
                        resticElapsed);
                    if (expectedResticSeconds > 0)
                    {
                        double comparableRemaining = Math.Max(
                            baseline.PostProcessingSeconds,
                            expectedResticSeconds - resticElapsed
                                + baseline.PostProcessingSeconds);
                        return Clamp(comparableRemaining, 0, MaximumEtaSeconds);
                    }
                }

                List<double> candidates = new List<double>();
                double exactRemaining = GetDouble(progress, "seconds_remaining", -1);
                if (exactRemaining >= 0)
                {
                    candidates.Add(exactRemaining);
                }
                if (resticElapsed > 1 && filesDone > 0 && estimatedFiles > filesDone)
                {
                    candidates.Add((estimatedFiles - filesDone) / (filesDone / resticElapsed));
                }
                if (resticElapsed > 1 && bytesDone > 0 && estimatedBytes > bytesDone)
                {
                    candidates.Add((estimatedBytes - bytesDone) / (bytesDone / resticElapsed));
                }
                if (resticElapsed > 1 && backupFraction > 0.002 && backupFraction < 1)
                {
                    candidates.Add(resticElapsed * (1 - backupFraction) / backupFraction);
                }
                if (candidates.Count == 0 && baseline.ResticDurationSeconds > resticElapsed)
                {
                    candidates.Add(baseline.ResticDurationSeconds - resticElapsed);
                }
                if (candidates.Count == 0)
                {
                    return null;
                }
                return Clamp(Median(candidates) + baseline.PostProcessingSeconds, 0, MaximumEtaSeconds);
            }

            if (phaseIndex == 0)
            {
                double expected = baseline.TotalDurationSeconds;
                return expected > wrapperElapsed
                    ? (double?)Clamp(expected - wrapperElapsed, 0, MaximumEtaSeconds)
                    : null;
            }

            List<double> historicDurations = historyRecords
                .Where(item => item.Success
                    && item.TypeKey == "backup"
                    && item.DurationSeconds > 0
                    && !string.Equals(item.RunId, GetString(document, "run_id", string.Empty),
                        StringComparison.OrdinalIgnoreCase))
                .OrderByDescending(item => item.StartedUtc)
                .Take(20)
                .Select(item => item.DurationSeconds)
                .ToList();
            if (historicDurations.Count > 0)
            {
                double historicRemaining = Median(historicDurations) - wrapperElapsed;
                if (historicRemaining > 0)
                {
                    return Clamp(historicRemaining, 0, MaximumEtaSeconds);
                }
            }

            double fallback;
            switch (phaseIndex)
            {
                case 2:
                    fallback = 90;
                    break;
                case 3:
                    fallback = 300;
                    break;
                case 4:
                    fallback = 45;
                    break;
                case 5:
                    fallback = 600;
                    break;
                default:
                    return null;
            }
            return fallback;
        }

        private static double ComparableExpectedResticSeconds(
            EstimateBaseline baseline,
            long filesDone,
            long bytesDone,
            double resticElapsed)
        {
            if (baseline == null || baseline.ResticDurationSeconds <= 0)
            {
                return 0;
            }

            double observedWorkScale = 1;
            if (baseline.Files > 0 && filesDone > 0)
            {
                observedWorkScale = Math.Max(
                    observedWorkScale,
                    (double)filesDone / baseline.Files);
            }
            if (baseline.Bytes > 0 && bytesDone > 0)
            {
                observedWorkScale = Math.Max(
                    observedWorkScale,
                    (double)bytesDone / baseline.Bytes);
            }

            // A different folder set has an unknown amount of work. Once it exceeds
            // comparable history, reserve headroom instead of implying it is done.
            double scaleWithHeadroom = observedWorkScale > 1
                ? observedWorkScale * 1.25
                : 1;
            double expected = baseline.ResticDurationSeconds * scaleWithHeadroom;
            if (expected <= resticElapsed)
            {
                expected = resticElapsed + Math.Max(
                    baseline.PostProcessingSeconds,
                    baseline.ResticDurationSeconds * 0.25);
            }
            return Clamp(expected, 0, MaximumEtaSeconds);
        }

        private string BuildConfidenceLabel(bool exactProgress, EstimateBaseline baseline)
        {
            if (exactProgress)
            {
                return "Based on the progress reported so far";
            }
            if (baseline.DryRunOnly)
            {
                return "Estimated from the test scan";
            }
            if (baseline.UsesComparableRuns)
            {
                return "Rough estimate from similar recent backups";
            }
            if (baseline.SampleCount >= 5)
            {
                return "Estimated from your recent backups of these folders";
            }
            if (baseline.SampleCount > 0)
            {
                return "Estimated from earlier backups of these folders";
            }
            return "Learning from this run";
        }

        private static double OverallPercent(int phaseIndex, double backupFraction)
        {
            switch (phaseIndex)
            {
                case 0:
                    return 0.015;
                case 1:
                    return Clamp(0.04 + 0.72 * backupFraction, 0.04, 0.75);
                case 2:
                    return 0.80;
                case 3:
                    return 0.86;
                case 4:
                    return 0.94;
                case 5:
                    return 0.97;
                case 6:
                    return 1;
                default:
                    return 0;
            }
        }

        private static PhaseInfo GetPhase(string state)
        {
            switch (state)
            {
                case "starting":
                    return new PhaseInfo(0, 0, "Preparing", "Preparing backup");
                // The wrappers' preflight phases: the backup storage, the protected folders and the repository key are
                // checked before Restic reads anything.
                case "checking_repository_storage":
                    return new PhaseInfo(0, 0, "Preparing", "Checking the backup location");
                case "preflighting_sources":
                    return new PhaseInfo(0, 0, "Preparing", "Checking protected folders");
                case "authenticating_repository":
                    return new PhaseInfo(0, 0, "Preparing", "Unlocking the backup location");
                // The legacy personal edition checks its streamed storage again after the snapshot is verified.
                case "verifying_repository_storage":
                    return new PhaseInfo(2, 3, "Repository", "Checking the saved backup");
                case "backing_up":
                    return new PhaseInfo(0, 1, "Backing up", "Backing up files");
                case "verifying_snapshot":
                    return new PhaseInfo(1, 2, "Snapshot", "Confirming the new backup");
                case "checking_repository":
                    return new PhaseInfo(2, 3, "Repository", "Checking the saved backup");
                case "restoring_canary":
                    return new PhaseInfo(3, 4, "Recovery test", "Running restore test");
                case "checking_data_subset":
                    return new PhaseInfo(3, 5, "Data sample", "Reading a sample of backup data");
                case "cancelling":
                    return new PhaseInfo(0, 1, "Cancelling", "Stopping backup safely");
                case "cancelled":
                    return new PhaseInfo(0, 1, "Cancelled", "Backup cancelled");
                case "success":
                    return new PhaseInfo(4, 6, "Complete", "Backup complete");
                case "success_unchanged":
                    return new PhaseInfo(4, 6, "Complete", "Everything is up to date");
                default:
                    return new PhaseInfo(-1, -1, "Unknown", "Checking backup status");
            }
        }

        private static PhaseInfo InferFailurePhase(
            IDictionary<string, object> document,
            string state)
        {
            long backupExitCode = GetLong(document, "backup_exit_code", -1);
            if (state == "partial" || backupExitCode > 0)
            {
                return new PhaseInfo(0, 1, "Backing up", "Backup incomplete");
            }
            if (backupExitCode < 0)
            {
                return new PhaseInfo(0, 0, "Preparing", "Backup couldn\u2019t get started");
            }

            string snapshotId = GetString(document, "snapshot_id", string.Empty);
            if (string.IsNullOrEmpty(snapshotId))
            {
                return new PhaseInfo(1, 2, "Snapshot", "Couldn\u2019t confirm the new backup");
            }

            IDictionary<string, object> verification = GetDictionary(document, "verification");
            if (!GetBool(verification, "repository_structure", false))
            {
                return new PhaseInfo(2, 3, "Repository", "The backup location check failed");
            }

            IDictionary<string, object> canary = GetDictionary(verification, "canary");
            if (!GetBool(canary, "verified", false))
            {
                return new PhaseInfo(3, 4, "Recovery test", "Restore test failed");
            }
            if (!string.IsNullOrEmpty(GetString(verification, "data_subset", string.Empty)))
            {
                return new PhaseInfo(3, 5, "Data sample", "Backup data check failed");
            }
            return new PhaseInfo(3, 4, "Verification", "Backup verification failed");
        }

        private static bool IsStaleActiveStatus(
            IDictionary<string, object> document,
            DateTime startedUtc,
            bool hasStarted,
            DateTime lastWriteUtc)
        {
            DateTime nowUtc = DateTime.UtcNow;
            double statusAgeSeconds = lastWriteUtc == DateTime.MinValue
                ? MaximumActiveStatusAgeSeconds + 1
                : Math.Max(0, (nowUtc - lastWriteUtc).TotalSeconds);
            if (statusAgeSeconds > MaximumActiveStatusAgeSeconds)
            {
                return true;
            }

            if (hasStarted)
            {
                DateTime bootUtc = nowUtc - TimeSpan.FromMilliseconds(GetTickCount64());
                if (startedUtc < bootUtc.AddMinutes(-2))
                {
                    return true;
                }
            }

            long processIdValue = GetLong(document, "wrapper_pid", -1);
            if (processIdValue <= 0 || processIdValue > int.MaxValue)
            {
                return statusAgeSeconds > MissingProcessGraceSeconds;
            }

            // The engine records the wrapper's exact creation time, so the run is alive only while that very process is. A
            // process ID alone is not enough: the wrapper runs elevated, Process.HasExited is refused on it, and a refusal used
            // to count as running, so an ID that a SYSTEM or elevated process took over after a sign-out showed the backup as
            // running for up to a day.
            long wrapperStartFileTime;
            if (TryGetProcessFileTime(document, "wrapper_start_filetime", out wrapperStartFileTime))
            {
                return !ProcessLiveness.IsSameProcessAlive((int)processIdValue, wrapperStartFileTime)
                    && statusAgeSeconds > MissingProcessGraceSeconds;
            }

            // A status without that time (an older engine build) keeps the check by ID and start time, which leans towards
            // running when Windows refuses to answer.
            try
            {
                using (Process process = Process.GetProcessById((int)processIdValue))
                {
                    if (process.HasExited)
                    {
                        return statusAgeSeconds > MissingProcessGraceSeconds;
                    }
                    if (hasStarted)
                    {
                        try
                        {
                            DateTime processStartUtc = process.StartTime.ToUniversalTime();
                            if (Math.Abs((processStartUtc - startedUtc).TotalMinutes) > 5)
                            {
                                return statusAgeSeconds > MissingProcessGraceSeconds;
                            }
                        }
                        catch (System.ComponentModel.Win32Exception)
                        {
                        }
                        catch (InvalidOperationException)
                        {
                            return statusAgeSeconds > MissingProcessGraceSeconds;
                        }
                    }
                    return false;
                }
            }
            catch (ArgumentException)
            {
                return statusAgeSeconds > MissingProcessGraceSeconds;
            }
            catch (InvalidOperationException)
            {
                return statusAgeSeconds > MissingProcessGraceSeconds;
            }
            catch (System.ComponentModel.Win32Exception)
            {
                return false;
            }
        }

        // A process creation time as the engine writes it: a FILETIME as a canonical decimal string (or, leniently, a JSON
        // integer), above zero and within a signed 64-bit value. Anything else is treated as absent.
        private static bool TryGetProcessFileTime(IDictionary<string, object> document, string key, out long fileTime)
        {
            fileTime = 0;
            object value;
            if (document == null || !document.TryGetValue(key, out value) || value == null)
            {
                return false;
            }
            string text = value as string;
            if (text != null)
            {
                if (text.Length == 0 || text.Length > 19 || text[0] == '0')
                {
                    return false;
                }
                foreach (char character in text)
                {
                    if (character < '0' || character > '9')
                    {
                        return false;
                    }
                }
                return long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out fileTime) && fileTime > 0;
            }
            if (value is int)
            {
                fileTime = (int)value;
            }
            else if (value is long)
            {
                fileTime = (long)value;
            }
            return fileTime > 0;
        }

        [DllImport("kernel32.dll")]
        private static extern ulong GetTickCount64();

        private bool UpsertMetric(RunMetricRecord candidate)
        {
            RunMetricRecord existing = historyRecords.FirstOrDefault(item =>
                string.Equals(item.RunId, candidate.RunId, StringComparison.OrdinalIgnoreCase)
                && string.Equals(item.TypeKey, candidate.TypeKey, StringComparison.Ordinal));
            if (existing != null)
            {
                if (MetricEquals(existing, candidate))
                {
                    return false;
                }
                historyRecords.Remove(existing);
            }
            historyRecords.Add(candidate);
            if (historyRecords.Count > MaximumHistoryRuns)
            {
                historyTruncated = true;
            }
            historyRecords = historyRecords
                .OrderByDescending(item => item.StartedUtc)
                .Take(MaximumHistoryRuns)
                .ToList();
            // The cap can drop the record that was just added: a dry-run baseline older than every kept
            // run is offered again on every refresh. Only a change to the kept set needs persisting, or the
            // whole history is rewritten (and flushed to disk) once a second.
            return existing != null || historyRecords.Any(item => ReferenceEquals(item, candidate));
        }

        private static bool MetricEquals(RunMetricRecord left, RunMetricRecord right)
        {
            return left.RunId == right.RunId
                && left.TypeKey == right.TypeKey
                && left.StateKey == right.StateKey
                && left.Success == right.Success
                && left.StartedUtc == right.StartedUtc
                && left.FinishedUtc == right.FinishedUtc
                && Math.Abs(left.DurationSeconds - right.DurationSeconds) < 0.001
                && Math.Abs(left.ResticDurationSeconds - right.ResticDurationSeconds) < 0.001
                && left.Files == right.Files
                && left.ProcessedBytes == right.ProcessedBytes
                && left.StoredBytes == right.StoredBytes
                && left.SnapshotId == right.SnapshotId
                && left.SourceFingerprint == right.SourceFingerprint
                && left.FilesNew == right.FilesNew
                && left.FilesChanged == right.FilesChanged
                && left.FilesUnmodified == right.FilesUnmodified
                && left.UnusualChanges == right.UnusualChanges;
        }

        private RunMetricRecord CreateBackupMetric(IDictionary<string, object> document)
        {
            string state = GetString(document, "state", string.Empty).ToLowerInvariant();
            if (state != "success" && state != "success_unchanged"
                && state != "failed" && state != "partial"
                && state != "cancelled" && state != "cancel_failed")
            {
                return null;
            }
            return CreateMetric(document, "backup", state,
                state == "success" || state == "success_unchanged");
        }

        private RunMetricRecord CreateDryRunMetric(IDictionary<string, object> document)
        {
            string state = GetString(document, "state", string.Empty).ToLowerInvariant();
            if (state != "clean" && state != "source_errors" && state != "failed")
            {
                return null;
            }
            return CreateMetric(document, "dry_run", state, state == "clean");
        }

        private RunMetricRecord CreateMetric(
            IDictionary<string, object> document,
            string typeKey,
            string stateKey,
            bool success)
        {
            string runId = CleanIdentifier(GetString(document, "run_id", string.Empty), 100);
            DateTime startedUtc;
            if (string.IsNullOrEmpty(runId) || !TryGetUtc(document, "started_utc", out startedUtc))
            {
                return null;
            }
            DateTime finishedUtc;
            bool hasFinished = TryGetUtc(document, "finished_utc", out finishedUtc);
            IDictionary<string, object> summary = GetDictionary(document, "summary");
            IDictionary<string, object> progress = GetDictionary(document, "progress");

            RunMetricRecord metric = new RunMetricRecord();
            metric.RunId = runId;
            metric.TypeKey = typeKey;
            metric.StateKey = stateKey;
            metric.Success = success;
            metric.SourceFingerprint = BuildSourceFingerprint(document);
            metric.StartedUtc = startedUtc;
            metric.FinishedUtc = hasFinished ? finishedUtc : startedUtc;
            metric.DurationSeconds = hasFinished
                ? Clamp((finishedUtc - startedUtc).TotalSeconds, 0, MaximumEtaSeconds * 2)
                : Math.Max(0, GetDouble(summary, "total_duration", 0));
            metric.ResticDurationSeconds = Math.Max(0,
                GetDouble(summary, "total_duration", 0));
            metric.Files = Math.Max(0, FirstNonNegative(
                GetLong(summary, "total_files_processed", -1),
                GetLong(progress, "files_done", 0)));
            metric.ProcessedBytes = Math.Max(0, FirstNonNegative(
                GetLong(summary, "total_bytes_processed", -1),
                GetLong(progress, "bytes_done", 0)));
            metric.StoredBytes = Math.Max(0, FirstNonNegative(
                GetLong(summary, "data_added_packed", -1),
                GetLong(summary, "data_added", 0)));
            metric.SnapshotId = CleanIdentifier(
                FirstNonEmpty(
                    GetString(document, "snapshot_id", string.Empty),
                    GetString(summary, "snapshot_id", string.Empty)),
                128);
            long filesNew;
            long filesChanged;
            long filesUnmodified;
            // What the backup step found, compared with the previous backup of the same folders: all three, or none. Both
            // engines keep Restic's whole summary; a check-only run's figures are what a backup would do, so they are not used.
            if (string.Equals(typeKey, "backup", StringComparison.Ordinal)
                && TryGetJsonInteger(summary, "files_new", 0, out filesNew)
                && TryGetJsonInteger(summary, "files_changed", 0, out filesChanged)
                && TryGetJsonInteger(summary, "files_unmodified", 0, out filesUnmodified))
            {
                metric.FilesNew = filesNew;
                metric.FilesChanged = filesChanged;
                metric.FilesUnmodified = filesUnmodified;
            }
            metric.UnusualChanges = string.Equals(typeKey, "backup", StringComparison.Ordinal)
                && GetBool(document, "maintenance_hold", false);
            return metric;
        }

        private IList<RunMetricView> BuildHistoryViews()
        {
            return historyRecords
                .OrderByDescending(item => item.StartedUtc)
                .Select(item => new RunMetricView
                {
                    StartedLocal = item.StartedUtc.ToLocalTime(),
                    RunId = item.RunId,
                    TypeLabel = item.TypeKey == "dry_run" ? "Dry run" : "Backup",
                    StateLabel = MetricStateLabel(item.StateKey),
                    Success = item.Success,
                    DurationSeconds = item.DurationSeconds,
                    Files = item.Files,
                    ProcessedBytes = item.ProcessedBytes,
                    StoredBytes = item.StoredBytes,
                    SnapshotShort = ShortSnapshot(item.SnapshotId),
                    TypeKey = item.TypeKey,
                    StateKey = item.StateKey,
                    StartedUtc = DateTime.SpecifyKind(item.StartedUtc, DateTimeKind.Utc),
                    FinishedUtc = item.FinishedUtc,
                    FilesNew = item.FilesNew,
                    FilesChanged = item.FilesChanged,
                    FilesUnmodified = item.FilesUnmodified,
                    UnusualChanges = item.UnusualChanges
                })
                .ToList();
        }

        private static string MetricStateLabel(string state)
        {
            switch (state)
            {
                case "success":
                    return "Verified";
                case "success_unchanged":
                    return "Unchanged";
                case "clean":
                    return "Clean baseline";
                case "partial":
                    return "Incomplete";
                case "source_errors":
                    return "Source errors";
                case "failed":
                    return "Failed";
                case "cancelled":
                    return "Cancelled";
                case "cancel_failed":
                    return "Cancellation failed";
                case "interrupted":
                    return "Interrupted";
                default:
                    return state;
            }
        }

        private void TryPersistHistory()
        {
            // Nothing is written while the file on disk is unsettled (it exists but could not be read yet) or is not this build's
            // to rewrite. What was learned meanwhile stays in memory, and is written once it is safe to.
            if (!persistenceReady || historyReadOnly)
            {
                return;
            }
            if (historyLoadPending)
            {
                historyWriteDeferred = true;
                return;
            }
            historyWriteDeferred = false;
            List<object> runs = new List<object>();
            foreach (RunMetricRecord metric in historyRecords)
            {
                runs.Add(SerializeMetric(metric));
            }
            // Written back as they were read: a record of a kind this build does not draw is somebody else's data.
            foreach (IDictionary<string, object> preserved in preservedHistoryRecords)
            {
                runs.Add(preserved);
            }
            Dictionary<string, object> root = new Dictionary<string, object>();
            root["schema_version"] = 1;
            root["updated_utc"] = FormatUtc(DateTime.UtcNow);
            root["history_truncated"] = historyTruncated;
            root["runs"] = runs;
            TryAtomicWriteJson(historyPath, root);
        }

        private Dictionary<string, object> SerializeMetric(RunMetricRecord metric)
        {
            Dictionary<string, object> value = new Dictionary<string, object>();
            value["run_id"] = metric.RunId;
            value["type"] = metric.TypeKey;
            value["state"] = metric.StateKey;
            value["success"] = metric.Success;
            value["started_utc"] = FormatUtc(metric.StartedUtc);
            value["finished_utc"] = FormatUtc(metric.FinishedUtc);
            value["duration_seconds"] = metric.DurationSeconds;
            value["restic_duration_seconds"] = metric.ResticDurationSeconds;
            value["files"] = metric.Files;
            value["processed_bytes"] = metric.ProcessedBytes;
            value["stored_bytes"] = metric.StoredBytes;
            value["snapshot_id"] = metric.SnapshotId;
            value["source_fingerprint"] = metric.SourceFingerprint;
            // Optional and additive (the schema stays 1): written only when known, so an older build reads the file as before
            // and a run without them reads back as not known, never as zero.
            if (metric.HasChangeCounts)
            {
                value["files_new"] = metric.FilesNew;
                value["files_changed"] = metric.FilesChanged;
                value["files_unmodified"] = metric.FilesUnmodified;
            }
            if (metric.UnusualChanges)
            {
                value["unusual_changes"] = true;
            }
            return value;
        }

        private List<RunMetricRecord> ParseHistory(IDictionary<string, object> root)
        {
            if (GetBool(root, "history_truncated", false))
            {
                historyTruncated = true;
            }
            List<RunMetricRecord> result = new List<RunMetricRecord>();
            List<IDictionary<string, object>> preserved = new List<IDictionary<string, object>>();
            foreach (object item in GetCollection(root, "runs"))
            {
                IDictionary<string, object> value = item as IDictionary<string, object>;
                if (value == null)
                {
                    continue;
                }

                string runId = CleanIdentifier(GetString(value, "run_id", string.Empty), 100);
                string type = GetString(value, "type", string.Empty);
                string state = CleanIdentifier(GetString(value, "state", string.Empty), 50);
                if (type.Length > 0 && type != "backup" && type != "dry_run")
                {
                    // A kind of record this build does not draw. It stays out of every list and chart, but it is kept as it
                    // was read so that writing the history back does not delete it.
                    if (preserved.Count < MaximumHistoryRuns)
                    {
                        preserved.Add(value);
                    }
                    continue;
                }
                DateTime startedUtc;
                DateTime finishedUtc;
                if (string.IsNullOrEmpty(runId)
                    || (type != "backup" && type != "dry_run")
                    || !TryGetUtc(value, "started_utc", out startedUtc))
                {
                    continue;
                }
                if (!TryGetUtc(value, "finished_utc", out finishedUtc))
                {
                    finishedUtc = startedUtc;
                }

                RunMetricRecord metric = new RunMetricRecord();
                metric.RunId = runId;
                metric.TypeKey = type;
                metric.StateKey = state;
                metric.Success = GetBool(value, "success", false);
                metric.StartedUtc = startedUtc;
                metric.FinishedUtc = finishedUtc;
                metric.DurationSeconds = Clamp(
                    GetDouble(value, "duration_seconds", 0), 0, MaximumEtaSeconds * 2);
                metric.ResticDurationSeconds = Clamp(
                    GetDouble(value, "restic_duration_seconds", 0), 0, MaximumEtaSeconds * 2);
                metric.Files = Math.Max(0, GetLong(value, "files", 0));
                metric.ProcessedBytes = Math.Max(0, GetLong(value, "processed_bytes", 0));
                metric.StoredBytes = Math.Max(0, GetLong(value, "stored_bytes", 0));
                metric.SnapshotId = CleanIdentifier(
                    GetString(value, "snapshot_id", string.Empty), 128);
                metric.SourceFingerprint = CleanIdentifier(
                    GetString(value, "source_fingerprint", string.Empty), 128);
                long filesNew;
                long filesChanged;
                long filesUnmodified;
                if (type == "backup"
                    && TryGetJsonInteger(value, "files_new", 0, out filesNew)
                    && TryGetJsonInteger(value, "files_changed", 0, out filesChanged)
                    && TryGetJsonInteger(value, "files_unmodified", 0, out filesUnmodified))
                {
                    metric.FilesNew = filesNew;
                    metric.FilesChanged = filesChanged;
                    metric.FilesUnmodified = filesUnmodified;
                }
                metric.UnusualChanges = GetBool(value, "unusual_changes", false);
                result.Add(metric);
            }
            preservedHistoryRecords = preserved;

            List<RunMetricRecord> normalized = result
                .GroupBy(item => item.TypeKey + "\n" + item.RunId,
                    StringComparer.OrdinalIgnoreCase)
                .Select(group => group.OrderByDescending(item => item.FinishedUtc).First())
                .OrderByDescending(item => item.StartedUtc)
                .ToList();
            if (normalized.Count > MaximumHistoryRuns)
            {
                historyTruncated = true;
            }
            return normalized
                .Take(MaximumHistoryRuns)
                .ToList();
        }

        private void TryAtomicWriteJson(string targetPath, object value)
        {
            if (!persistenceReady || string.IsNullOrEmpty(targetPath))
            {
                return;
            }

            string targetFullPath;
            try
            {
                targetFullPath = Path.GetFullPath(targetPath);
                string parent = TrimTrailingSeparators(Path.GetDirectoryName(targetFullPath));
                if (!string.Equals(parent, TrimTrailingSeparators(dashboardDirectory),
                    StringComparison.OrdinalIgnoreCase)
                    || IsPathInside(targetFullPath, stateDirectory)
                    || (File.GetAttributes(dashboardDirectory) & FileAttributes.ReparsePoint) != 0)
                {
                    persistenceReady = false;
                    return;
                }
            }
            catch (Exception error)
            {
                if (IsExpectedIoException(error))
                {
                    persistenceReady = false;
                    return;
                }
                throw;
            }

            string temporaryPath = Path.Combine(
                dashboardDirectory,
                "." + Path.GetFileName(targetFullPath) + "."
                    + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                string json;
                try
                {
                    json = serializer.Serialize(value);
                }
                catch (InvalidOperationException)
                {
                    // Too large, or nested too deeply, to be written back (records kept from a newer build can be either): the
                    // file on disk stays exactly as it is.
                    return;
                }
                byte[] bytes = new UTF8Encoding(false).GetBytes(json);
                using (FileStream stream = new FileStream(
                    temporaryPath,
                    FileMode.CreateNew,
                    FileAccess.Write,
                    FileShare.None,
                    4096,
                    FileOptions.WriteThrough))
                {
                    stream.Write(bytes, 0, bytes.Length);
                    stream.Flush(true);
                }

                if (File.Exists(targetFullPath))
                {
                    AtomicFile.ReplaceExisting(temporaryPath, targetFullPath);
                }
                else
                {
                    try
                    {
                        File.Move(temporaryPath, targetFullPath);
                    }
                    catch (IOException)
                    {
                        if (!File.Exists(targetFullPath))
                        {
                            throw;
                        }
                        AtomicFile.ReplaceExisting(temporaryPath, targetFullPath);
                    }
                }
            }
            catch (Exception error)
            {
                if (!IsExpectedIoException(error))
                {
                    throw;
                }
            }
            finally
            {
                try
                {
                    if (File.Exists(temporaryPath))
                    {
                        File.Delete(temporaryPath);
                    }
                }
                catch (Exception error)
                {
                    if (!IsExpectedIoException(error))
                    {
                        throw;
                    }
                }
            }
        }

        private JsonReadResult ReadJsonObject(string path)
        {
            return ReadJsonObject(path, MaximumJsonLength);
        }

        private JsonReadResult ReadJsonObject(string path, int maximumLength)
        {
            if (string.IsNullOrEmpty(path))
            {
                return JsonReadResult.Missing();
            }

            Exception lastError = null;
            bool observedExisting = false;
            for (int attempt = 0; attempt < 3; attempt++)
            {
                try
                {
                    // Asked of the file itself: File.Exists says false for a file it may not look at as well as for one that is
                    // not there. A file that is missing (or whose folder is) is nothing to report; one that is refused is a state
                    // of its own, and Windows' answer is not going to change on a second try.
                    FileAttributes attributes;
                    try
                    {
                        attributes = File.GetAttributes(path);
                    }
                    catch (FileNotFoundException)
                    {
                        return JsonReadResult.Missing();
                    }
                    catch (DirectoryNotFoundException)
                    {
                        return JsonReadResult.Missing();
                    }
                    catch (UnauthorizedAccessException)
                    {
                        return JsonReadResult.Invalid(true, 0, DateTime.MinValue,
                            "Access to the telemetry file was denied.", JsonReadResult.ReasonAccessDenied);
                    }
                    if ((attributes & FileAttributes.Directory) != 0)
                    {
                        return JsonReadResult.Missing();
                    }
                    observedExisting = true;
                    if ((attributes & FileAttributes.ReparsePoint) != 0)
                    {
                        return JsonReadResult.Invalid(true, 0, DateTime.MinValue,
                            "Refusing to follow a reparse-point telemetry file.", JsonReadResult.ReasonLink);
                    }

                    string json;
                    string sha256;
                    long length;
                    using (FileStream stream = new FileStream(
                        path,
                        FileMode.Open,
                        FileAccess.Read,
                        FileShare.ReadWrite | FileShare.Delete))
                    {
                        length = stream.Length;
                        if (length > maximumLength)
                        {
                            return JsonReadResult.Invalid(true, length, DateTime.MinValue,
                                "Telemetry JSON exceeds the safety limit.", JsonReadResult.ReasonTooLarge);
                        }
                        byte[] payload = new byte[(int)length];
                        int offset = 0;
                        while (offset < payload.Length)
                        {
                            int read = stream.Read(payload, offset, payload.Length - offset);
                            if (read <= 0)
                            {
                                throw new EndOfStreamException(
                                    "Telemetry JSON changed while it was read.");
                            }
                            offset += read;
                        }
                        using (SHA256 algorithm = SHA256.Create())
                        {
                            byte[] digest = algorithm.ComputeHash(payload);
                            StringBuilder hash = new StringBuilder(64);
                            foreach (byte value in digest)
                            {
                                hash.Append(value.ToString(
                                    "x2",
                                    CultureInfo.InvariantCulture));
                            }
                            sha256 = hash.ToString();
                        }
                        using (MemoryStream memory = new MemoryStream(payload, false))
                        using (StreamReader reader = new StreamReader(
                            memory,
                            new UTF8Encoding(false, true),
                            true,
                            4096,
                            false))
                        {
                            json = reader.ReadToEnd();
                        }
                    }
                    object parsed = serializer.DeserializeObject(json);
                    IDictionary<string, object> document = parsed as IDictionary<string, object>;
                    if (document == null)
                    {
                        return JsonReadResult.Invalid(true, length, DateTime.MinValue,
                            "Telemetry JSON root is not an object.", JsonReadResult.ReasonInvalid);
                    }
                    DateTime lastWriteUtc;
                    try
                    {
                        lastWriteUtc = File.GetLastWriteTimeUtc(path);
                    }
                    catch (IOException)
                    {
                        lastWriteUtc = DateTime.MinValue;
                    }
                    return JsonReadResult.Valid(document, length, lastWriteUtc, sha256);
                }
                catch (Exception error)
                {
                    if (!IsExpectedReadException(error))
                    {
                        throw;
                    }
                    lastError = error;
                    if (attempt < 2)
                    {
                        Thread.Sleep(15 * (attempt + 1));
                    }
                }
            }

            return JsonReadResult.Invalid(
                observedExisting || File.Exists(path),
                0,
                DateTime.MinValue,
                lastError == null ? "Telemetry could not be read." : lastError.Message,
                ClassifyReadFailure(lastError));
        }

        // What a read that failed after its tries says went wrong, as a code the caller words. The exception's own text is kept
        // only for the self-test, which is for people who are debugging the reader.
        private static string ClassifyReadFailure(Exception error)
        {
            if (error is UnauthorizedAccessException || error is SecurityException)
            {
                return JsonReadResult.ReasonAccessDenied;
            }
            if (error is EndOfStreamException)
            {
                return JsonReadResult.ReasonChanging;
            }
            if (error is PathTooLongException)
            {
                return JsonReadResult.ReasonUnreadable;
            }
            if (error is IOException)
            {
                return JsonReadResult.ReasonLocked;
            }
            if (error is ArgumentException || error is InvalidOperationException || error is FormatException)
            {
                return JsonReadResult.ReasonInvalid;
            }
            return JsonReadResult.ReasonUnreadable;
        }

        private static bool TryGetResticPercent(
            IDictionary<string, object> progress,
            out double percent)
        {
            percent = 0;
            if (progress == null || !progress.ContainsKey("percent_done"))
            {
                return false;
            }
            double value = GetDouble(progress, "percent_done", -1);
            if (value > 1 && value <= 100)
            {
                value /= 100.0;
            }
            if (value <= 0 || value > 1 || double.IsNaN(value) || double.IsInfinity(value))
            {
                return false;
            }
            percent = value;
            return true;
        }

        // What the backups take on the backup location after the latest verified backup (last-success.json). The Rewindle engine measures
        // it after each verified backup (repository_bytes_after). Otherwise, for a backup location in Google Drive, both engines count every
        // object before the run (repository_readiness, or the legacy engine's repository_storage_preflight, total_bytes), and the run's own
        // saved data is added to it: an estimate. Anything else is -1, so the page leaves the size out rather than guess.
        internal static long ReadBackupsBytes(IDictionary<string, object> lastSuccess, out bool estimated)
        {
            estimated = false;
            if (lastSuccess == null)
            {
                return -1;
            }
            long measured = ReadByteCount(lastSuccess, "repository_bytes_after");
            if (measured >= 0)
            {
                return measured;
            }
            long counted = ReadByteCount(GetDictionary(lastSuccess, "repository_readiness"), "total_bytes");
            if (counted < 0)
            {
                counted = ReadByteCount(GetDictionary(lastSuccess, "repository_storage_preflight"), "total_bytes");
            }
            if (counted < 0)
            {
                return -1;
            }
            IDictionary<string, object> summary = GetDictionary(lastSuccess, "summary");
            long saved = ReadByteCount(summary, "data_added_packed");
            if (saved < 0)
            {
                saved = ReadByteCount(summary, "data_added");
            }
            if (saved > 0 && counted > long.MaxValue - saved)
            {
                return -1;
            }
            estimated = true;
            return counted + Math.Max(0, saved);
        }

        // A byte count as the engines write it: a whole number, 0 or more. A string, a fraction, true or false, or a number too large is
        // not one (GetLong would read true as 1 and "123" as 123), so it is -1.
        private static long ReadByteCount(IDictionary<string, object> source, string key)
        {
            object value;
            if (source == null || !source.TryGetValue(key, out value) || value == null)
            {
                return -1;
            }
            if (value is int)
            {
                return Math.Max(-1, (int)value);
            }
            if (value is long)
            {
                return Math.Max(-1L, (long)value);
            }
            if (value is decimal)
            {
                decimal number = (decimal)value;
                if (number < 0 || number > long.MaxValue || decimal.Truncate(number) != number)
                {
                    return -1;
                }
                return (long)number;
            }
            return -1;
        }

        private static IDictionary<string, object> GetDictionary(
            IDictionary<string, object> source,
            string key)
        {
            if (source == null)
            {
                return null;
            }
            object value;
            return source.TryGetValue(key, out value)
                ? value as IDictionary<string, object>
                : null;
        }

        private static IEnumerable<object> GetCollection(
            IDictionary<string, object> source,
            string key)
        {
            if (source == null)
            {
                return Enumerable.Empty<object>();
            }
            object value;
            if (!source.TryGetValue(key, out value) || value == null || value is string)
            {
                return Enumerable.Empty<object>();
            }
            object[] array = value as object[];
            if (array != null)
            {
                return array;
            }
            ArrayList list = value as ArrayList;
            if (list != null)
            {
                return list.Cast<object>();
            }
            IEnumerable enumerable = value as IEnumerable;
            return enumerable == null
                ? Enumerable.Empty<object>()
                : enumerable.Cast<object>();
        }

        private static int GetCollectionCount(
            IDictionary<string, object> source,
            string key)
        {
            return GetCollection(source, key).Take(100000).Count();
        }

        private static string GetString(
            IDictionary<string, object> source,
            string key,
            string fallback)
        {
            if (source == null)
            {
                return fallback;
            }
            object value;
            if (!source.TryGetValue(key, out value) || value == null)
            {
                return fallback;
            }
            string text = value as string;
            return text ?? Convert.ToString(value, CultureInfo.InvariantCulture) ?? fallback;
        }

        private static long GetLong(
            IDictionary<string, object> source,
            string key,
            long fallback)
        {
            if (source == null)
            {
                return fallback;
            }
            object value;
            if (!source.TryGetValue(key, out value) || value == null)
            {
                return fallback;
            }
            try
            {
                if (value is double)
                {
                    double number = (double)value;
                    if (double.IsNaN(number) || double.IsInfinity(number)
                        || number > long.MaxValue || number < long.MinValue)
                    {
                        return fallback;
                    }
                    return (long)number;
                }
                if (value is decimal)
                {
                    decimal number = (decimal)value;
                    if (number > long.MaxValue || number < long.MinValue)
                    {
                        return fallback;
                    }
                    return (long)number;
                }
                return Convert.ToInt64(value, CultureInfo.InvariantCulture);
            }
            catch (Exception error)
            {
                if (error is FormatException || error is InvalidCastException
                    || error is OverflowException)
                {
                    return fallback;
                }
                throw;
            }
        }

        private static double GetDouble(
            IDictionary<string, object> source,
            string key,
            double fallback)
        {
            if (source == null)
            {
                return fallback;
            }
            object value;
            if (!source.TryGetValue(key, out value) || value == null)
            {
                return fallback;
            }
            try
            {
                double number = Convert.ToDouble(value, CultureInfo.InvariantCulture);
                return double.IsNaN(number) || double.IsInfinity(number) ? fallback : number;
            }
            catch (Exception error)
            {
                if (error is FormatException || error is InvalidCastException
                    || error is OverflowException)
                {
                    return fallback;
                }
                throw;
            }
        }

        private static bool GetBool(
            IDictionary<string, object> source,
            string key,
            bool fallback)
        {
            if (source == null)
            {
                return fallback;
            }
            object value;
            if (!source.TryGetValue(key, out value) || value == null)
            {
                return fallback;
            }
            if (value is bool)
            {
                return (bool)value;
            }
            bool parsed;
            return bool.TryParse(Convert.ToString(value, CultureInfo.InvariantCulture), out parsed)
                ? parsed
                : fallback;
        }

        private static bool TryGetUtc(
            IDictionary<string, object> source,
            string key,
            out DateTime utc)
        {
            utc = DateTime.MinValue;
            string value = GetString(source, key, string.Empty);
            if (string.IsNullOrWhiteSpace(value))
            {
                return false;
            }
            DateTimeOffset parsed;
            if (!DateTimeOffset.TryParse(
                value,
                CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
                out parsed))
            {
                return false;
            }
            utc = parsed.UtcDateTime;
            return true;
        }

        private static bool TryReadLastVerifiedFinishedUtc(
            IDictionary<string, object> document,
            out DateTime finishedUtc)
        {
            finishedUtc = DateTime.MinValue;
            if (document == null)
            {
                return false;
            }
            string state = GetString(document, "state", string.Empty).ToLowerInvariant();
            if ((state != "success" && state != "success_unchanged") ||
                !GetBool(document, "verification_complete", false))
            {
                return false;
            }
            return TryGetUtc(document, "finished_utc", out finishedUtc);
        }

        // Restic can't read a name that ends in a dot or a space. A verified backup records what it lacks for that reason
        // (unreadable_names in last-success.json, written by backup.py): the count, zero when none, and the first paths.
        private static long ReadNamesLeftOut(IDictionary<string, object> lastSuccess, out IList<string> paths)
        {
            paths = new List<string>();
            DateTime verifiedUtc;
            if (!TryReadLastVerifiedFinishedUtc(lastSuccess, out verifiedUtc))
            {
                return 0;
            }
            IDictionary<string, object> record = GetDictionary(lastSuccess, "unreadable_names");
            foreach (string path in GetCollection(record, "samples").OfType<string>().Take(20))
            {
                paths.Add(path);
            }
            return Math.Max(0, GetLong(record, "count", 0));
        }

        // How far back the backups go, as the backup service counted them during the last verified backup (snapshot_inventory in
        // last-success.json, written by backup.py; the earlier personal edition does not write it). Bound to the plan and backup
        // location that verified backup names. Null for anything that is not exactly that record: it is only ever shown.
        // No comparison with the current time, so a clock that is wrong cannot hide a true count.
        private static BackupRangeView TryReadEngineBackupRange(IDictionary<string, object> lastSuccess)
        {
            DateTime verifiedUtc;
            if (!TryReadLastVerifiedFinishedUtc(lastSuccess, out verifiedUtc))
            {
                return null;
            }
            IDictionary<string, object> inventory = GetDictionary(lastSuccess, "snapshot_inventory");
            long schema;
            long count;
            DateTime oldestUtc;
            DateTime newestUtc;
            DateTime countedUtc;
            if (inventory == null
                || !TryGetJsonInteger(inventory, "schema_version", 1, out schema) || schema != 1
                || !string.Equals(ExactText(inventory, "rule"), EngineBackupRangeRule, StringComparison.Ordinal)
                || !TryGetJsonInteger(inventory, "count", 1, out count) || count > MaximumBackupRangeCount
                || !TryGetUtc(inventory, "oldest_utc", out oldestUtc)
                || !TryGetUtc(inventory, "newest_utc", out newestUtc)
                || !TryGetUtc(inventory, "counted_utc", out countedUtc)
                || oldestUtc > newestUtc)
            {
                return null;
            }
            string planId = CanonicalPlanId(ExactText(lastSuccess, "plan_id"));
            string repositoryPath = CanonicalWindowsPath(ExactText(lastSuccess, "repository"));
            if (string.IsNullOrEmpty(planId) || string.IsNullOrEmpty(repositoryPath))
            {
                return null;
            }
            return new BackupRangeView("backup", planId, repositoryPath, count, oldestUtc, newestUtc, countedUtc);
        }

        // backup-range.json, written by RecordListedBackupRange. It sits in the person's own folder, so it is read as defensively
        // as anything else there and is only ever shown: a file that is not exactly this shape is null and is left alone.
        private static BackupRangeView ParseListedBackupRange(IDictionary<string, object> document)
        {
            long schema;
            long count;
            DateTime countedUtc;
            if (document == null
                || !TryGetJsonInteger(document, "schema_version", 1, out schema) || schema != 1
                || !string.Equals(ExactText(document, "source"), "restore", StringComparison.Ordinal)
                || !TryGetJsonInteger(document, "count", 0, out count) || count > MaximumBackupRangeCount
                || !TryGetUtc(document, "counted_utc", out countedUtc))
            {
                return null;
            }
            string repository = ExactText(document, "repository");
            string planId = CanonicalPlanId(ExactText(document, "plan_id"));
            string repositoryPath = repository == null || repository.Length > 1024
                ? string.Empty
                : CanonicalWindowsPath(repository);
            if (string.IsNullOrEmpty(planId) || string.IsNullOrEmpty(repositoryPath))
            {
                return null;
            }
            DateTime oldestUtc = DateTime.MinValue;
            DateTime newestUtc = DateTime.MinValue;
            if (count > 0
                && (!TryGetUtc(document, "oldest_utc", out oldestUtc)
                    || !TryGetUtc(document, "newest_utc", out newestUtc)
                    || oldestUtc > newestUtc))
            {
                return null;
            }
            return new BackupRangeView("restore", planId, repositoryPath, count, oldestUtc, newestUtc, countedUtc);
        }

        private static Dictionary<string, object> SerializeListedBackupRange(BackupRangeView range)
        {
            Dictionary<string, object> value = new Dictionary<string, object>();
            value["schema_version"] = 1;
            value["source"] = "restore";
            value["plan_id"] = range.PlanId;
            value["repository"] = range.RepositoryPath;
            value["count"] = range.Count;
            if (range.Count > 0)
            {
                value["oldest_utc"] = FormatUtc(range.OldestUtc);
                value["newest_utc"] = FormatUtc(range.NewestUtc);
            }
            value["counted_utc"] = FormatUtc(range.CountedUtc);
            return value;
        }

        // What the Restore list just read says about how far back the backups go, for the plan and backup location it was read
        // for. Called on the window's thread, so it only keeps the count in memory: the background refresh writes backup-range.json
        // (WriteListedBackupRange, when this reader may write at all). Anything out of range is not recorded. Display only.
        internal void RecordListedBackupRange(
            string planId,
            string repositoryPath,
            long count,
            DateTime oldestUtc,
            DateTime newestUtc)
        {
            string canonicalPlan = CanonicalPlanId(planId ?? string.Empty);
            string canonicalPath = repositoryPath == null || repositoryPath.Length > 1024
                ? string.Empty
                : CanonicalWindowsPath(repositoryPath);
            if (string.IsNullOrEmpty(canonicalPlan) || string.IsNullOrEmpty(canonicalPath)
                || count < 0 || count > MaximumBackupRangeCount
                || (count > 0 && oldestUtc.ToUniversalTime() > newestUtc.ToUniversalTime()))
            {
                return;
            }
            BackupRangeView range = new BackupRangeView(
                "restore",
                canonicalPlan,
                canonicalPath,
                count,
                count > 0 ? oldestUtc.ToUniversalTime() : DateTime.MinValue,
                count > 0 ? newestUtc.ToUniversalTime() : DateTime.MinValue,
                DateTime.UtcNow);
            lock (listedBackupRangeGate)
            {
                listedBackupRange = range;
                listedBackupRangeWriteDue = true;
            }
        }

        // Writes the count the Restore list last kept to backup-range.json, once per listing. Only the dashboard's background
        // refresh calls this, inside its Task.Run after Load, so the file is never written on the window's thread. The count is
        // only ever shown, so nothing here may stop that refresh: a count that cannot be written is not kept, and the next
        // listing records it again.
        internal void WriteListedBackupRange()
        {
            try
            {
                lock (syncRoot)
                {
                    BackupRangeView listed;
                    lock (listedBackupRangeGate)
                    {
                        listed = listedBackupRangeWriteDue ? listedBackupRange : null;
                        listedBackupRangeWriteDue = false;
                    }
                    if (listed != null)
                    {
                        TryAtomicWriteJson(backupRangePath, SerializeListedBackupRange(listed));
                    }
                }
            }
            catch (Exception)
            {
                // Not kept this time; the refresh goes on without it.
            }
        }

        // Which count to show for the plan and backup location in use: the engine's and the Restore list's, whichever belongs to
        // them and was counted later (the engine's on a tie). Null when neither belongs to them, or when the later one found no
        // backups (a Restore list that found nothing hides an older count for the same location instead of contradicting it).
        internal static BackupRangeView ChooseBackupRange(
            BackupRangeView engine,
            BackupRangeView listed,
            string planId,
            string repositoryPath)
        {
            string canonicalPlan = CanonicalPlanId(planId ?? string.Empty);
            string canonicalPath = CanonicalWindowsPath(repositoryPath);
            if (string.IsNullOrEmpty(canonicalPlan) || string.IsNullOrEmpty(canonicalPath))
            {
                return null;
            }
            BackupRangeView chosen = null;
            foreach (BackupRangeView candidate in new[] { engine, listed })
            {
                if (candidate == null
                    || !string.Equals(candidate.PlanId, canonicalPlan, StringComparison.Ordinal)
                    || !string.Equals(candidate.RepositoryPath, canonicalPath, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }
                if (chosen == null || candidate.CountedUtc > chosen.CountedUtc)
                {
                    chosen = candidate;
                }
            }
            return chosen == null || chosen.Count < 1 ? null : chosen;
        }

        // A value that is a JSON string, or null: never a number or a flag written as text.
        private static string ExactText(IDictionary<string, object> source, string key)
        {
            object value;
            return source != null && source.TryGetValue(key, out value) ? value as string : null;
        }

        private static double DurationBetween(IDictionary<string, object> source)
        {
            DateTime start;
            DateTime finish;
            if (!TryGetUtc(source, "started_utc", out start)
                || !TryGetUtc(source, "finished_utc", out finish))
            {
                return 0;
            }
            return Math.Max(0, (finish - start).TotalSeconds);
        }

        private static long MedianLong(IEnumerable<long> values)
        {
            List<long> sorted = values.OrderBy(value => value).ToList();
            if (sorted.Count == 0)
            {
                return 0;
            }
            int middle = sorted.Count / 2;
            if ((sorted.Count & 1) == 1)
            {
                return sorted[middle];
            }
            return (long)(((decimal)sorted[middle - 1] + sorted[middle]) / 2m);
        }

        private static double Median(IEnumerable<double> values)
        {
            List<double> sorted = values
                .Where(value => !double.IsNaN(value) && !double.IsInfinity(value) && value >= 0)
                .OrderBy(value => value)
                .ToList();
            if (sorted.Count == 0)
            {
                return 0;
            }
            int middle = sorted.Count / 2;
            return (sorted.Count & 1) == 1
                ? sorted[middle]
                : (sorted[middle - 1] + sorted[middle]) / 2.0;
        }

        private static double Clamp(double value, double minimum, double maximum)
        {
            return Math.Max(minimum, Math.Min(maximum, value));
        }

        private static TimeSpan SafeTimeSpan(double seconds)
        {
            return TimeSpan.FromSeconds(Clamp(seconds, 0, MaximumEtaSeconds * 2));
        }

        private static int SafeInt(long value)
        {
            if (value > int.MaxValue)
            {
                return int.MaxValue;
            }
            if (value < int.MinValue)
            {
                return int.MinValue;
            }
            return (int)value;
        }

        private static long FirstNonNegative(long first, long second)
        {
            return first >= 0 ? first : Math.Max(0, second);
        }

        private static string FirstNonEmpty(string first, string second)
        {
            return string.IsNullOrEmpty(first) ? second : first;
        }

        private static string ShortSnapshot(string snapshotId)
        {
            if (string.IsNullOrEmpty(snapshotId))
            {
                return string.Empty;
            }
            return snapshotId.Length <= 8 ? snapshotId : snapshotId.Substring(0, 8);
        }

        private static string CleanIdentifier(string value, int maximumLength)
        {
            if (string.IsNullOrEmpty(value))
            {
                return string.Empty;
            }
            StringBuilder clean = new StringBuilder();
            foreach (char character in value)
            {
                if (character >= 32 && character != 127)
                {
                    clean.Append(character);
                }
                if (clean.Length >= maximumLength)
                {
                    break;
                }
            }
            return clean.ToString();
        }

        private static string CleanDisplayText(string value, int maximumLength)
        {
            if (string.IsNullOrWhiteSpace(value))
            {
                return "No additional detail is available.";
            }
            string clean = value.Replace('\r', ' ').Replace('\n', ' ').Trim();
            while (clean.Contains("  "))
            {
                clean = clean.Replace("  ", " ");
            }
            return clean.Length <= maximumLength
                ? clean
                : clean.Substring(0, Math.Max(0, maximumLength - 1)) + "\u2026";
        }

        private static string FormatUtc(DateTime value)
        {
            DateTime utc = value.Kind == DateTimeKind.Utc ? value : value.ToUniversalTime();
            return utc.ToString("o", CultureInfo.InvariantCulture);
        }

        private static DateTime ToLocalOrNow(DateTime utc)
        {
            return utc == DateTime.MinValue ? DateTime.Now : utc.ToLocalTime();
        }

        private static string TrimTrailingSeparators(string path)
        {
            if (string.IsNullOrEmpty(path))
            {
                return path;
            }
            string root = Path.GetPathRoot(path);
            while (path.Length > root.Length
                && (path[path.Length - 1] == Path.DirectorySeparatorChar
                    || path[path.Length - 1] == Path.AltDirectorySeparatorChar))
            {
                path = path.Substring(0, path.Length - 1);
            }
            return path;
        }

        private static bool PathsOverlap(string first, string second)
        {
            return IsPathInside(first, second) || IsPathInside(second, first);
        }

        private static bool IsPathInside(string candidate, string directory)
        {
            if (string.IsNullOrEmpty(candidate) || string.IsNullOrEmpty(directory))
            {
                return false;
            }
            string fullCandidate = TrimTrailingSeparators(Path.GetFullPath(candidate));
            string fullDirectory = TrimTrailingSeparators(Path.GetFullPath(directory));
            if (string.Equals(fullCandidate, fullDirectory, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            return fullCandidate.StartsWith(
                fullDirectory + Path.DirectorySeparatorChar,
                StringComparison.OrdinalIgnoreCase);
        }

        private static bool IsExpectedReadException(Exception error)
        {
            return IsExpectedIoException(error)
                || error is InvalidOperationException
                || error is FormatException;
        }

        private static bool IsExpectedIoException(Exception error)
        {
            return error is IOException
                || error is UnauthorizedAccessException
                || error is SecurityException
                || error is NotSupportedException
                || error is ArgumentException;
        }
    }

    internal sealed class JsonReadResult
    {
        // Why a file that is there could not be used, as a code for the caller to word. The exception's own text (in Error) can
        // name a path or quote a fragment of the file, so it is never what a person is shown.
        public const string ReasonLocked = "locked";
        public const string ReasonChanging = "changing";
        public const string ReasonInvalid = "invalid_json";
        public const string ReasonTooLarge = "too_large";
        public const string ReasonLink = "reparse_point";
        public const string ReasonAccessDenied = "access_denied";
        public const string ReasonUnreadable = "unreadable";
        // Evidence that is there but is no longer read at all (the old local-mirror off-site status).
        public const string ReasonRetired = "retired";

        public bool Exists { get; private set; }
        public IDictionary<string, object> Document { get; private set; }
        public long Length { get; private set; }
        public DateTime LastWriteUtc { get; private set; }
        public string Sha256 { get; private set; }
        public string Error { get; private set; }
        public string Reason { get; private set; }

        // A failure that is usually over by the next read (a file held for a moment, or still being written), as opposed to a
        // refusal (a link, a size limit, a permission) or a file that is simply not what it should be.
        public bool IsTransient
        {
            get
            {
                return Reason == ReasonLocked || Reason == ReasonChanging
                    || Reason == ReasonInvalid || Reason == ReasonUnreadable;
            }
        }

        public static JsonReadResult Missing()
        {
            return new JsonReadResult
            {
                Exists = false,
                Length = 0,
                LastWriteUtc = DateTime.MinValue,
                Sha256 = string.Empty,
                Error = string.Empty,
                Reason = string.Empty
            };
        }

        public static JsonReadResult Valid(
            IDictionary<string, object> document,
            long length,
            DateTime lastWriteUtc,
            string sha256)
        {
            return new JsonReadResult
            {
                Exists = true,
                Document = document,
                Length = length,
                LastWriteUtc = lastWriteUtc,
                Sha256 = sha256 ?? string.Empty,
                Error = string.Empty,
                Reason = string.Empty
            };
        }

        public static JsonReadResult Invalid(
            bool exists,
            long length,
            DateTime lastWriteUtc,
            string error)
        {
            return Invalid(exists, length, lastWriteUtc, error, ReasonUnreadable);
        }

        public static JsonReadResult Invalid(
            bool exists,
            long length,
            DateTime lastWriteUtc,
            string error,
            string reason)
        {
            return new JsonReadResult
            {
                Exists = exists,
                Length = length,
                LastWriteUtc = lastWriteUtc,
                Sha256 = string.Empty,
                Error = error ?? "Telemetry JSON is invalid.",
                Reason = reason ?? ReasonUnreadable
            };
        }
    }

    internal sealed class PhaseInfo
    {
        public int Index { get; private set; }
        public int Stage { get; private set; }
        public string PhaseLabel { get; private set; }
        public string StatusLabel { get; private set; }

        public PhaseInfo(int index, int stage, string phaseLabel, string statusLabel)
        {
            Index = index;
            Stage = stage;
            PhaseLabel = phaseLabel;
            StatusLabel = statusLabel;
        }
    }

    internal sealed class EstimateBaseline
    {
        public int SampleCount { get; set; }
        public bool DryRunOnly { get; set; }
        public bool UsesComparableRuns { get; set; }
        public long Files { get; set; }
        public long Bytes { get; set; }
        public double TotalDurationSeconds { get; set; }
        public double ResticDurationSeconds { get; set; }
        public double PostProcessingSeconds { get; set; }
    }

    internal sealed class RunMetricRecord
    {
        public string RunId { get; set; }
        public string TypeKey { get; set; }
        public string StateKey { get; set; }
        public bool Success { get; set; }
        public DateTime StartedUtc { get; set; }
        public DateTime FinishedUtc { get; set; }
        public double DurationSeconds { get; set; }
        public double ResticDurationSeconds { get; set; }
        public long Files { get; set; }
        public long ProcessedBytes { get; set; }
        public long StoredBytes { get; set; }
        public string SnapshotId { get; set; }
        public string SourceFingerprint { get; set; }
        // New, changed and unchanged files the backup step found: all three known, or all three -1.
        public long FilesNew { get; set; }
        public long FilesChanged { get; set; }
        public long FilesUnmodified { get; set; }
        public bool UnusualChanges { get; set; }

        public RunMetricRecord()
        {
            FilesNew = -1;
            FilesChanged = -1;
            FilesUnmodified = -1;
        }

        public bool HasChangeCounts
        {
            get { return FilesNew >= 0 && FilesChanged >= 0 && FilesUnmodified >= 0; }
        }
    }
}
