using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;
using Drawing = System.Drawing;
using Drawing2D = System.Drawing.Drawing2D;
using DrawingImaging = System.Drawing.Imaging;

// Backup alerts: when backups are overdue, paused, keep failing, never got started, or one isn't finishing, Rewindle says so once
// with a Windows notification and marks its icon in the notification area until the problem is put right. Everything here runs with the dashboard's standard rights and only
// reads: the run history, the freshness of the last verified backup, what Task Scheduler recorded for the task's last run, and
// whether someone is at the PC. The only thing it writes is alerts.json in the dashboard's own per-user settings folder (the
// notification choice, which problems were already told, and two moments the dashboard must remember across restarts). Nothing here names an engine or depends on the engine profile, except
// the reinstall and new drive letter advice, which come from EngineProfile.
namespace ResticBackuper.Dashboard
{
    internal enum BackupAlertLevel
    {
        None = 0,
        // Amber: something needs attention (overdue, no first backup, a run that isn't finishing, paused, the clock, a schedule
        // that can't be read).
        Attention = 1,
        // Red: backups keep failing.
        Failing = 2
    }

    internal enum BackupAlertReason
    {
        None = 0,
        Overdue = 1,
        Paused = 2,
        Failing = 3,
        Clock = 4,
        Schedule = 5,
        // No backup has ever been verified, though the schedule has had time to make one.
        Unverified = 6,
        // A backup is running and has stopped making progress, or has outlasted the slots after it.
        Unfinished = 7
    }

    // What is wrong with the run that is going on, if anything.
    internal enum BackupRunProblem
    {
        None = 0,
        Stalled = 1,
        Long = 2
    }

    // Why a scheduled backup did not happen. Unknown is the plain "it didn't happen" when nothing more can be said.
    internal enum MissedRunKind
    {
        None = 0,
        Unknown,
        DriveMissing,
        RepairPending,
        RanAndFailed,
        Cancelled,
        Busy,
        ProgramProblem,
        CouldNotStart,
        WaitingForPower,
        NoCatchUp,
        PcOff
    }

    // A change that stopped part-way and pauses backups until it is dealt with, other than a move of the backup location.
    internal enum PendingChangeKind
    {
        None = 0,
        Folders,
        Keys
    }

    internal enum MissedRunTone
    {
        Warning = 0,
        Danger = 1
    }

    internal static class BackupAlertPolicy
    {
        // How many failed backups in a row turn the mark red. One failure is often a locked file or an unplugged drive, two can be
        // a coincidence; three in a row will not fix itself. An overdue backup is amber long before that.
        internal const int FailingRunThreshold = 3;
        // How many told problems alerts.json remembers, so one that comes back (paused, resumed, still overdue) is not told twice.
        internal const int RememberedEpisodes = 8;
        // An amber problem is told only once it has lasted this long while Rewindle was running: the minutes after a sign-in or a
        // wake, when Windows starts a missed backup and the schedule is read again, are left alone.
        internal static readonly TimeSpan AttentionSettle = TimeSpan.FromMinutes(15);
        // A schedule that can't be read for this long, without a break, is an alert of its own: backups may have stopped.
        internal static readonly TimeSpan ScheduleUnreadableLimit = TimeSpan.FromMinutes(60);
        // No keyboard or mouse input for this long means nobody is at the PC, and a notification waits for them.
        internal static readonly TimeSpan PresenceIdleLimit = TimeSpan.FromMinutes(2);
        // A run that started this much before a slot still counts as the attempt for it (Windows can start a little early).
        internal static readonly TimeSpan AttemptTolerance = TimeSpan.FromMinutes(2);
        internal static readonly TimeSpan EpisodeMemory = TimeSpan.FromDays(30);
        // Due slots with no verified backup ever, counted from when that was first seen with the schedule on, before it is told.
        internal const int FirstBackupSlots = 2;
        // A run whose phase and counters have not changed for this long, while Rewindle watched, is stuck. The checks of the
        // backup location report no progress while they work, and can take hours on a large or a cloud drive.
        internal static readonly TimeSpan StallLimit = TimeSpan.FromHours(3);
        internal static readonly TimeSpan CheckStallLimit = TimeSpan.FromHours(12);
        // A run still going when this many later slots have fallen due holds them all back, whatever its counters say.
        internal const int LongRunSlots = 2;
        // Refreshes come every second; a gap this long means the PC or the app was stopped, which is not the run standing still.
        internal static readonly TimeSpan WatchGap = TimeSpan.FromMinutes(5);

        // The task launcher's own exit codes (src/task_launcher/launcher.cpp). 64, 65 and 66 mean the program itself is not as
        // installed (arguments, location, missing files); the others mean it could not start or watch the backup. 75 is the busy
        // code, which backup.py also returns (another protected job holds the run, or a folder change has not finished).
        internal static readonly int[] LauncherProgramCodes = { 64, 65, 66 };
        internal static readonly int[] LauncherStartCodes = { 67, 68, 69, 70, 71, 72, 73, 74, 76, 77, 78 };
        internal const int BusyCode = 75;

        // Task Scheduler's own results for the last run.
        internal const int TaskStillRunning = 0x00041301;
        internal const int TaskHasNotRun = 0x00041303;
        internal static readonly int[] BusyResults =
        {
            BusyCode,
            unchecked((int)0x8004131F), // An instance of the task is already running.
            unchecked((int)0x80070420)  // An instance is already running.
        };
        internal static readonly int ConditionsNotMet = unchecked((int)0x800710E0);
        internal static readonly int[] StoppedResults =
        {
            unchecked((int)0xC000013A), // Ended by a shutdown or a sign-out.
            0x00041306,                 // Terminated.
            unchecked((int)0x8007042B), // The process ended unexpectedly.
            unchecked((int)0x800704C7)  // Cancelled.
        };
        // The task runs only while its user is signed in; around a sign-out Windows records this. It is the same as not started.
        internal static readonly int NotSignedIn = unchecked((int)0x800704DD);
    }

    internal static class AlertWording
    {
        // A moment as a sentence says it: "today at 02:00", "yesterday at 2:00 AM", "on Wednesday at 02:00", "on 12 Sep at 02:00".
        // For the page the clock is a 24-hour HH:mm, which the page writes in the viewer's own clock; for a notification it is
        // the regional short time. Day and month names follow the regional format.
        internal static string FormatMoment(DateTime utc, DateTime nowUtc, TimeZoneInfo zone, bool forPage)
        {
            TimeZoneInfo timeZone = zone ?? TimeZoneInfo.Local;
            DateTime local = TimeZoneInfo.ConvertTimeFromUtc(ToUtc(utc), timeZone);
            DateTime localNow = TimeZoneInfo.ConvertTimeFromUtc(ToUtc(nowUtc), timeZone);
            string clock = forPage
                ? local.ToString("HH:mm", CultureInfo.InvariantCulture)
                : local.ToString("t", CultureInfo.CurrentCulture);
            int days = (localNow.Date - local.Date).Days;
            if (days == 0)
            {
                return "today at " + clock;
            }
            if (days == 1)
            {
                return "yesterday at " + clock;
            }
            if (days >= 2 && days <= 6)
            {
                return "on " + local.ToString("dddd", CultureInfo.CurrentCulture) + " at " + clock;
            }
            return "on " + local.ToString("d MMM", CultureInfo.CurrentCulture) + " at " + clock;
        }

        // "code 66" for an exit code, "error 0x800710E0" for one of Windows' own results.
        internal static string FormatCode(int value)
        {
            return TaskSchedule.DescribeTaskResult(value);
        }

        // The drive letter a backup location is on ("D:"), or "" for a network share or a path that names none.
        internal static string DriveOf(string path)
        {
            if (string.IsNullOrEmpty(path) || path.Length < 2 || path[1] != ':')
            {
                return string.Empty;
            }
            char letter = path[0];
            bool isLetter = (letter >= 'A' && letter <= 'Z') || (letter >= 'a' && letter <= 'z');
            return isLetter ? char.ToUpperInvariant(letter).ToString() + ":" : string.Empty;
        }

        // The last verified backup as a problem's key: one problem lasts until a new verified backup lands.
        internal static string VerifiedKey(DateTime? verifiedUtc)
        {
            return verifiedUtc.HasValue ? FormatUtc(verifiedUtc.Value) : "none";
        }

        internal static string FormatUtc(DateTime value)
        {
            return ToUtc(value).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
        }

        internal static DateTime ToUtc(DateTime value)
        {
            return value.Kind == DateTimeKind.Local
                ? value.ToUniversalTime()
                : DateTime.SpecifyKind(value, DateTimeKind.Utc);
        }

        // The names the page reads. One switch each, so a renamed enum value can never reach the page.
        internal static string LevelName(BackupAlertLevel level)
        {
            switch (level)
            {
                case BackupAlertLevel.Attention:
                    return "attention";
                case BackupAlertLevel.Failing:
                    return "failing";
                default:
                    return "none";
            }
        }

        internal static string ReasonName(BackupAlertReason reason)
        {
            switch (reason)
            {
                case BackupAlertReason.Overdue:
                    return "overdue";
                case BackupAlertReason.Paused:
                    return "paused";
                case BackupAlertReason.Failing:
                    return "failing";
                case BackupAlertReason.Clock:
                    return "clock";
                case BackupAlertReason.Schedule:
                    return "schedule";
                case BackupAlertReason.Unverified:
                    return "unverified";
                case BackupAlertReason.Unfinished:
                    return "unfinished";
                default:
                    return string.Empty;
            }
        }

        internal static string KindName(MissedRunKind kind)
        {
            switch (kind)
            {
                case MissedRunKind.DriveMissing:
                    return "driveMissing";
                case MissedRunKind.RepairPending:
                    return "repairPending";
                case MissedRunKind.RanAndFailed:
                    return "ranAndFailed";
                case MissedRunKind.Cancelled:
                    return "cancelled";
                case MissedRunKind.Busy:
                    return "busy";
                case MissedRunKind.ProgramProblem:
                    return "programProblem";
                case MissedRunKind.CouldNotStart:
                    return "couldNotStart";
                case MissedRunKind.WaitingForPower:
                    return "waitingForPower";
                case MissedRunKind.NoCatchUp:
                    return "noCatchUp";
                case MissedRunKind.PcOff:
                    return "pcOff";
                default:
                    return "unknown";
            }
        }

        internal static string ToneName(MissedRunTone tone)
        {
            return tone == MissedRunTone.Danger ? "danger" : "warning";
        }
    }

    // What is known when a backup is overdue, for MissedRunExplainer. Plain values: the explainer reads no clock, file, COM object
    // or window, so a test can build every case.
    internal sealed class MissedRunFacts
    {
        public BackupFreshnessState FreshnessState { get; set; }
        // The slot that was missed (the freshness check's latest due run), in UTC.
        public DateTime? LatestDueUtc { get; set; }
        public DateTime NowUtc { get; set; }
        // The zone Task Scheduler's last run time is in (the PC's own).
        public TimeZoneInfo Zone { get; set; }
        // The installed schedule with its last run, or null when it could not be read.
        public TaskSchedule Schedule { get; set; }
        public IList<RunMetricView> History { get; set; }
        public bool RunActive { get; set; }
        public bool? OnBattery { get; set; }
        // True when Rewindle saw the PC on and awake at the slot; null when that is not known.
        public bool? AwakeAtSlot { get; set; }
        public bool BackupDriveMissing { get; set; }
        public string BackupDrive { get; set; }
        // The backups are kept in Google Drive for desktop. Its drive is not unplugged: it is missing while the program is not
        // running or not signed in.
        public bool BackupDriveIsGoogle { get; set; }
        public bool RepairNeeded { get; set; }
        // The record of an unfinished move exists but can't be repaired (the repair banner then asks for a problem report).
        public bool RepairBlocked { get; set; }
        public PendingChangeKind UnfinishedChange { get; set; }
        // Whether the latest failed run has details the hero can open ("See what happened").
        public bool FailedRunHasDetails { get; set; }
    }

    internal sealed class MissedRunExplanation
    {
        internal static readonly MissedRunExplanation None =
            new MissedRunExplanation(MissedRunKind.None, MissedRunTone.Warning, null, null, null, false, false);

        internal MissedRunExplanation(
            MissedRunKind kind,
            MissedRunTone tone,
            DateTime? atUtc,
            int? resultCode,
            string backupDrive,
            bool repairBlocked,
            bool failedRunHasDetails)
        {
            Kind = kind;
            Tone = tone;
            AtUtc = atUtc.HasValue ? AlertWording.ToUtc(atUtc.Value) : (DateTime?)null;
            ResultCode = resultCode;
            Code = resultCode.HasValue ? AlertWording.FormatCode(resultCode.Value) : string.Empty;
            BackupDrive = backupDrive ?? string.Empty;
            RepairBlocked = repairBlocked;
            FailedRunHasDetails = failedRunHasDetails;
        }

        public MissedRunKind Kind { get; private set; }
        public MissedRunTone Tone { get; private set; }
        // The moment the sentence is about: the slot, or when Windows or the backup started.
        public DateTime? AtUtc { get; private set; }
        public int? ResultCode { get; private set; }
        public string Code { get; private set; }
        public string BackupDrive { get; private set; }
        // Only with DriveMissing: the missing drive is Google Drive for desktop's.
        public bool BackupDriveIsGoogle { get; internal set; }
        public bool RepairBlocked { get; private set; }
        public bool FailedRunHasDetails { get; private set; }
        // With RepairPending: None for an unfinished move, otherwise what else is waiting.
        public PendingChangeKind Change { get; internal set; }

        // Why the backup did not happen, in one sentence. The words never claim more than Windows records: it does not say whether
        // the PC was off or asleep, so neither does this.
        public string Reason(bool forPage, DateTime nowUtc, TimeZoneInfo zone)
        {
            // " today at 02:00", or nothing when the moment is not known; every sentence reads right either way.
            string at = AtUtc.HasValue
                ? " " + AlertWording.FormatMoment(AtUtc.Value, nowUtc, zone, forPage)
                : string.Empty;
            string drive = BackupDrive.Length > 0 ? " (" + BackupDrive + ")" : string.Empty;
            switch (Kind)
            {
                case MissedRunKind.DriveMissing:
                    return (BackupDriveIsGoogle
                            ? "Google Drive for desktop isn’t running"
                            : "The backup drive" + drive + " isn’t connected") + ", so the " +
                        (at.Length > 0 ? "backup due" + at : "scheduled backup") + " couldn’t run.";
                case MissedRunKind.RepairPending:
                    return Change == PendingChangeKind.Folders
                        ? "Backups can’t run until the unfinished folder change is repaired."
                        : Change == PendingChangeKind.Keys
                            ? "Backups can’t run until the unfinished key change is finished."
                            : "Backups can’t run until the unfinished move of your backup location is repaired.";
                case MissedRunKind.RanAndFailed:
                    return at.Length > 0
                        ? "The backup that started" + at + " didn’t finish."
                        : "The latest backup didn’t finish.";
                case MissedRunKind.Cancelled:
                    return at.Length > 0
                        ? "The backup that started" + at + " was stopped before it finished."
                        : "The latest backup was stopped before it finished.";
                case MissedRunKind.Busy:
                    return "Windows started the backup" + at + ", but Rewindle was busy with another job or a change it was making.";
                case MissedRunKind.ProgramProblem:
                    return "Windows couldn’t start the backup program" + at + (Code.Length > 0 ? " (" + Code + ")" : string.Empty) + ".";
                case MissedRunKind.CouldNotStart:
                    return "Windows tried to run the backup" + at +
                        (Code.Length > 0 ? ", but it stopped with " + Code + "." : ", but it didn’t start.");
                case MissedRunKind.WaitingForPower:
                    return "This PC is on battery, and the backup is set to wait for AC power.";
                case MissedRunKind.NoCatchUp:
                    return "The PC was off, asleep or signed out" + at + ", and the schedule waits for the next time " +
                        "instead of catching up.";
                case MissedRunKind.PcOff:
                    return "The PC was off, asleep or signed out" + at + ", and Windows hasn’t run the missed backup yet.";
                case MissedRunKind.Unknown:
                    return at.Length > 0
                        ? "The backup due" + at + " didn’t happen."
                        : "A scheduled backup didn’t happen.";
                default:
                    return string.Empty;
            }
        }

        // What to do, on the page. Empty when it is Back up now: the hero already offers that, and says so.
        public string PageNextStep()
        {
            switch (Kind)
            {
                case MissedRunKind.DriveMissing:
                    return BackupDriveIsGoogle
                        ? "Start Google Drive for desktop and sign in, then choose Back up now."
                        : "Plug it back in, then choose Back up now." + EngineProfile.Current.NewDriveLetterAdvice();
                case MissedRunKind.RepairPending:
                    if (Change == PendingChangeKind.Folders)
                    {
                        return "Choose Repair interrupted folder change.";
                    }
                    if (Change == PendingChangeKind.Keys)
                    {
                        return "Open Recovery readiness and choose Resume key rotation.";
                    }
                    return RepairBlocked
                        ? "Choose Save problem report in Settings."
                        : "Choose Repair interrupted move.";
                case MissedRunKind.RanAndFailed:
                    return FailedRunHasDetails
                        ? "Choose See what happened."
                        : "Open Activity and choose the failed backup.";
                case MissedRunKind.Busy:
                case MissedRunKind.CouldNotStart:
                    return "If it happens again, save a problem report in Settings.";
                case MissedRunKind.ProgramProblem:
                    return EngineProfile.Current.ReinstallAdvice();
                case MissedRunKind.WaitingForPower:
                    return "Plug the PC in, or choose “" + ScheduleOptionText.StartOnBattery + "” in Edit schedule.";
                case MissedRunKind.NoCatchUp:
                    return "To catch up by itself next time, turn on “" + ScheduleOptionText.RunMissed +
                        "” in Edit schedule.";
                default:
                    return string.Empty;
            }
        }

        // What to do, in a notification: open Rewindle and press one button, or the one thing to do when there is no button.
        public string NotificationNextStep()
        {
            switch (Kind)
            {
                case MissedRunKind.Busy:
                case MissedRunKind.CouldNotStart:
                    // Back up now can meet the same thing again (a folder change that hasn't finished answers busy again), so the
                    // page's fallback comes with it.
                    return "Open Rewindle and choose Back up now. If it happens again, save a problem report in Settings.";
                case MissedRunKind.DriveMissing:
                    return BackupDriveIsGoogle
                        ? "Start Google Drive for desktop and sign in, then open Rewindle and choose Back up now."
                        : "Plug it back in, then open Rewindle and choose Back up now.";
                case MissedRunKind.RepairPending:
                    if (Change == PendingChangeKind.Folders)
                    {
                        return "Open Rewindle and choose Repair interrupted folder change.";
                    }
                    if (Change == PendingChangeKind.Keys)
                    {
                        return "Open Rewindle and finish the key change from Recovery readiness.";
                    }
                    return RepairBlocked
                        ? "Open Rewindle and choose Save problem report in Settings."
                        : "Open Rewindle and choose Repair interrupted move.";
                case MissedRunKind.RanAndFailed:
                    return FailedRunHasDetails
                        ? "Open Rewindle and choose See what happened."
                        : "Open Rewindle and choose the failed backup in Activity.";
                case MissedRunKind.ProgramProblem:
                    return EngineProfile.Current.ReinstallAdvice();
                case MissedRunKind.WaitingForPower:
                    return "Plug the PC in, or open Rewindle and choose Edit schedule to let backups start on battery.";
                default:
                    return "Open Rewindle and choose Back up now.";
            }
        }
    }

    internal static class MissedRunExplainer
    {
        // Why the latest slot was missed, from what Rewindle and Task Scheduler recorded. Only while the backup is overdue; the
        // first rule that fits wins. A run record beats Task Scheduler's result: it says more, and it has details to open.
        internal static MissedRunExplanation Explain(MissedRunFacts facts)
        {
            if (facts == null || facts.FreshnessState != BackupFreshnessState.Overdue || !facts.LatestDueUtc.HasValue)
            {
                return MissedRunExplanation.None;
            }
            TaskSchedule schedule = facts.Schedule;
            if (facts.RunActive || (schedule != null && schedule.State == BackupTaskState.Running))
            {
                return MissedRunExplanation.None;
            }
            DateTime slot = AlertWording.ToUtc(facts.LatestDueUtc.Value);
            DateTime attemptFrom = slot - BackupAlertPolicy.AttemptTolerance;
            string drive = facts.BackupDrive ?? string.Empty;
            if (facts.BackupDriveMissing)
            {
                return Make(MissedRunKind.DriveMissing, MissedRunTone.Danger, slot, null, drive, facts);
            }
            if (facts.RepairNeeded || facts.RepairBlocked)
            {
                return Make(MissedRunKind.RepairPending, MissedRunTone.Danger, null, null, drive, facts);
            }
            if (facts.UnfinishedChange != PendingChangeKind.None)
            {
                MissedRunExplanation waiting = Make(MissedRunKind.RepairPending, MissedRunTone.Danger, null, null, drive, facts);
                waiting.Change = facts.UnfinishedChange;
                return waiting;
            }
            RunMetricView run = NewestBackupSince(facts.History, attemptFrom);
            if (run != null)
            {
                string state = run.StateKey ?? string.Empty;
                if (state == "failed" || state == "partial" || state == "interrupted")
                {
                    return Make(MissedRunKind.RanAndFailed, MissedRunTone.Danger, FailedBackupCounter.StartedUtc(run), null, drive, facts);
                }
                if (state == "cancelled" || state == "cancel_failed")
                {
                    return Make(MissedRunKind.Cancelled, MissedRunTone.Warning, FailedBackupCounter.StartedUtc(run), null, drive, facts);
                }
            }
            if (schedule == null || !schedule.LastRunKnown)
            {
                return Make(MissedRunKind.Unknown, MissedRunTone.Warning, slot, null, drive, facts);
            }
            DateTime? lastRunUtc = null;
            if (schedule.LastRunTime.HasValue)
            {
                lastRunUtc = ResolveLastRun(schedule.LastRunTime.Value, facts.NowUtc, facts.Zone);
                if (!lastRunUtc.HasValue)
                {
                    return Make(MissedRunKind.Unknown, MissedRunTone.Warning, slot, null, drive, facts);
                }
            }
            int? result = schedule.LastTaskResult;
            bool attempted = lastRunUtc.HasValue && lastRunUtc.Value >= attemptFrom &&
                !(result.HasValue && result.Value == BackupAlertPolicy.NotSignedIn);
            if (attempted)
            {
                return ExplainAttempt(facts, schedule, lastRunUtc.Value, result, slot, drive);
            }
            // Windows has not started the backup since the slot.
            if (!schedule.AllowStartOnBatteries && facts.OnBattery == true)
            {
                return Make(MissedRunKind.WaitingForPower, MissedRunTone.Warning, null, null, drive, facts);
            }
            if (facts.AwakeAtSlot == true)
            {
                // The PC was on, so "off, asleep or signed out" would be wrong; nothing more is known.
                return Make(MissedRunKind.Unknown, MissedRunTone.Warning, slot, null, drive, facts);
            }
            if (!schedule.StartWhenAvailable)
            {
                return Make(MissedRunKind.NoCatchUp, MissedRunTone.Warning, slot, null, drive, facts);
            }
            return Make(MissedRunKind.PcOff, MissedRunTone.Warning, slot, null, drive, facts);
        }

        // When Windows last started the backup, in UTC, for the schedule card. Null when Task Scheduler recorded no start, it can't
        // be placed or believed (see ResolveLastRun), or it was no start at all: 0x800704DD means the task waited for its user to
        // sign in, which the explanation counts as not started, so the card must not say it started then.
        internal static DateTime? LastStartUtc(TaskSchedule schedule, DateTime nowUtc, TimeZoneInfo zone)
        {
            if (schedule == null || !schedule.LastRunKnown || !schedule.LastRunTime.HasValue)
            {
                return null;
            }
            if (schedule.LastTaskResult.HasValue && schedule.LastTaskResult.Value == BackupAlertPolicy.NotSignedIn)
            {
                return null;
            }
            return ResolveLastRun(schedule.LastRunTime.Value, nowUtc, zone);
        }

        // Task Scheduler's last run time is a local time; in the hour that repeats when the clocks go back it is the later of its
        // two moments, as the freshness check takes it. Null for a time that doesn't exist there, or one more than a day ahead
        // of the clock, which is not believed.
        private static DateTime? ResolveLastRun(DateTime lastRunLocal, DateTime nowUtc, TimeZoneInfo zone)
        {
            DateTime resolved;
            DateTime ignored;
            if (!BackupFreshnessEvaluator.TryResolveLocalToUtc(
                DateTime.SpecifyKind(lastRunLocal, DateTimeKind.Unspecified),
                zone ?? TimeZoneInfo.Local,
                true,
                out resolved,
                out ignored))
            {
                return null;
            }
            if (resolved > AlertWording.ToUtc(nowUtc).AddDays(1))
            {
                return null;
            }
            return resolved;
        }

        private static MissedRunExplanation ExplainAttempt(
            MissedRunFacts facts,
            TaskSchedule schedule,
            DateTime lastRunUtc,
            int? result,
            DateTime slot,
            string drive)
        {
            if (!result.HasValue ||
                result.Value == 0 ||
                result.Value == BackupAlertPolicy.TaskStillRunning ||
                result.Value == BackupAlertPolicy.TaskHasNotRun)
            {
                return Make(MissedRunKind.Unknown, MissedRunTone.Warning, slot, null, drive, facts);
            }
            int code = result.Value;
            if (BackupAlertPolicy.BusyResults.Contains(code))
            {
                return Make(MissedRunKind.Busy, MissedRunTone.Warning, lastRunUtc, code, drive, facts);
            }
            if (BackupAlertPolicy.StoppedResults.Contains(code))
            {
                return Make(MissedRunKind.Cancelled, MissedRunTone.Warning, lastRunUtc, code, drive, facts);
            }
            if (code == BackupAlertPolicy.ConditionsNotMet)
            {
                // One of the task's run conditions held it back; on battery with "Wait for AC power" is the one that can be named.
                if (!schedule.AllowStartOnBatteries && facts.OnBattery == true)
                {
                    return Make(MissedRunKind.WaitingForPower, MissedRunTone.Warning, null, null, drive, facts);
                }
                return Make(MissedRunKind.CouldNotStart, MissedRunTone.Warning, lastRunUtc, code, drive, facts);
            }
            if (BackupAlertPolicy.LauncherProgramCodes.Contains(code))
            {
                return Make(MissedRunKind.ProgramProblem, MissedRunTone.Danger, lastRunUtc, code, drive, facts);
            }
            return Make(MissedRunKind.CouldNotStart, MissedRunTone.Warning, lastRunUtc, code, drive, facts);
        }

        private static MissedRunExplanation Make(
            MissedRunKind kind,
            MissedRunTone tone,
            DateTime? atUtc,
            int? code,
            string drive,
            MissedRunFacts facts)
        {
            MissedRunExplanation explanation = new MissedRunExplanation(
                kind,
                tone,
                atUtc,
                code,
                kind == MissedRunKind.DriveMissing ? drive : string.Empty,
                facts.RepairBlocked && !facts.RepairNeeded,
                facts.FailedRunHasDetails);
            explanation.BackupDriveIsGoogle = kind == MissedRunKind.DriveMissing && facts.BackupDriveIsGoogle;
            return explanation;
        }

        private static RunMetricView NewestBackupSince(IList<RunMetricView> history, DateTime fromUtc)
        {
            if (history == null)
            {
                return null;
            }
            RunMetricView newest = null;
            foreach (RunMetricView run in history)
            {
                if (run == null || !string.Equals(run.TypeKey, "backup", StringComparison.Ordinal))
                {
                    continue;
                }
                DateTime started = FailedBackupCounter.StartedUtc(run);
                if (started < fromUtc)
                {
                    continue;
                }
                if (newest == null || started > FailedBackupCounter.StartedUtc(newest))
                {
                    newest = run;
                }
            }
            return newest;
        }
    }

    // Why Back up now was accepted and no new run appeared, from what Task Scheduler recorded by the end of the wait.
    internal static class BackupRequestOutcome
    {
        internal const string StillStarting =
            "Windows started the backup, but it hasn’t reported any progress yet. It will show here when it does.";

        // Null when nothing shows Windows started the task for this request: the caller's "may be waiting" wording applies.
        internal static string Describe(
            TaskSchedule schedule,
            DateTime requestedUtc,
            DateTime nowUtc,
            TimeZoneInfo zone,
            bool driveMissing,
            string drive,
            bool googleDrive)
        {
            if (schedule == null)
            {
                return null;
            }
            int? result = schedule.LastTaskResult;
            DateTime? started = MissedRunExplainer.LastStartUtc(schedule, nowUtc, zone);
            // Task Scheduler keeps the last run time to the second; a minute covers that and a small clock step.
            bool startedForThis = started.HasValue &&
                started.Value >= AlertWording.ToUtc(requestedUtc) - TimeSpan.FromMinutes(1);
            if (schedule.State == BackupTaskState.Running)
            {
                return startedForThis
                    ? StillStarting
                    : "A backup that started earlier is still running, so Windows didn’t start another.";
            }
            if (!startedForThis || !result.HasValue ||
                result.Value == BackupAlertPolicy.ConditionsNotMet ||
                result.Value == BackupAlertPolicy.TaskHasNotRun ||
                result.Value == BackupAlertPolicy.TaskStillRunning)
            {
                return null;
            }
            int code = result.Value;
            if (BackupAlertPolicy.BusyResults.Contains(code))
            {
                return "Windows started the backup, but Rewindle was busy with another job, such as the Google Drive check or " +
                    "a folder change. Try again later.";
            }
            if (BackupAlertPolicy.LauncherProgramCodes.Contains(code))
            {
                return "Windows couldn’t start the backup program (" + AlertWording.FormatCode(code) + "). " +
                    EngineProfile.Current.ReinstallAdvice();
            }
            if (driveMissing && googleDrive)
            {
                return "Google Drive for desktop isn’t running, so the backup couldn’t run. Start it, sign in, then choose " +
                    "Back up now.";
            }
            if (driveMissing)
            {
                string letter = string.IsNullOrEmpty(drive) ? string.Empty : " (" + drive + ")";
                return "The backup drive" + letter + " isn’t connected, so the backup couldn’t run. Plug it in, then choose " +
                    "Back up now." + EngineProfile.Current.NewDriveLetterAdvice();
            }
            if (code == 0)
            {
                return "Windows ran the backup task, but no new backup appeared. Open Activity to check.";
            }
            return "The backup stopped with " + AlertWording.FormatCode(code) + " before it could report anything. If it " +
                "happens again, save a problem report in Settings.";
        }
    }

    internal static class FailedBackupCounter
    {
        // Failed backups in a row since the last verified one, newest first, as far as the run history shows (it keeps the runs
        // Rewindle saw, so this is a lower bound). Dry runs are not backups. A backup the person stopped is not the backup failing,
        // so it is stepped over. A verified backup, a run from before the last verified one, and a state this build does not know
        // end the count: an unknown state never makes the mark red.
        internal static int CountInARow(IList<RunMetricView> history, DateTime? lastVerifiedUtc)
        {
            if (history == null)
            {
                return 0;
            }
            List<RunMetricView> backups = history
                .Where(run => run != null && string.Equals(run.TypeKey, "backup", StringComparison.Ordinal))
                .OrderByDescending(run => StartedUtc(run))
                .ToList();
            DateTime? verified = lastVerifiedUtc.HasValue ? AlertWording.ToUtc(lastVerifiedUtc.Value) : (DateTime?)null;
            int count = 0;
            foreach (RunMetricView run in backups)
            {
                if (verified.HasValue && StartedUtc(run) < verified.Value)
                {
                    break;
                }
                string state = run.StateKey ?? string.Empty;
                if (state == "cancelled" || state == "cancel_failed")
                {
                    continue;
                }
                if (state == "failed" || state == "partial" || state == "interrupted")
                {
                    count++;
                    continue;
                }
                break;
            }
            return count;
        }

        internal static DateTime StartedUtc(RunMetricView run)
        {
            if (run.StartedUtc != default(DateTime))
            {
                return AlertWording.ToUtc(run.StartedUtc);
            }
            return DateTime.SpecifyKind(run.StartedLocal, DateTimeKind.Local).ToUniversalTime();
        }
    }

    internal sealed class BackupAlertInputs
    {
        // False when no status could be read: then nothing changes (an unknown is no news).
        public bool StatusReadable { get; set; }
        public bool ScheduleReadable { get; set; }
        public BackupFreshnessResult Freshness { get; set; }
        public DateTime? LastVerifiedUtc { get; set; }
        // A backup is running, being stopped, or the backup location is being moved: nothing changes until it ends.
        public bool RunActive { get; set; }
        public int FailedInARow { get; set; }
        public bool FailedRunHasDetails { get; set; }
        public MissedRunExplanation Explanation { get; set; }
        // Whether the backup drive and folder answer, or null while that is not known.
        public bool? DriveReady { get; set; }
        // The latest run failed because they did not.
        public bool LatestRunMissedDrive { get; set; }

        // For the first backup and the run that is going on. All optional: without them neither is ever reported.
        public TaskSchedule Schedule { get; set; }
        // When this PC was last back from being off, asleep or signed out, or null when not known.
        public DateTime? AvailableSinceUtc { get; set; }
        // The backup plan the status belongs to, so a new plan starts its own count.
        public string PlanId { get; set; }
        // A backup is running (not a move of the backup location).
        public bool BackupRunning { get; set; }
        // Changes whenever the run gets anywhere: its phase and counters.
        public string ProgressKey { get; set; }
        // The run is in a check of the backup location, which reports no progress while it works.
        public bool RunIsChecking { get; set; }
        public DateTime? RunStartedUtc { get; set; }
        // Cancel backup is offered for this run.
        public bool RunCanBeCancelled { get; set; }
        // The run has been asked to stop and hasn't yet.
        public bool RunIsStopping { get; set; }
        // Set by the monitor, which keeps the time these need.
        public bool FirstBackupOverdue { get; set; }
        public BackupRunProblem RunProblem { get; set; }
    }

    internal sealed class BackupAlertNotification
    {
        internal BackupAlertNotification(string title, string text, bool failing)
        {
            Title = title ?? string.Empty;
            Text = text ?? string.Empty;
            Failing = failing;
        }

        public string Title { get; private set; }
        public string Text { get; private set; }
        public bool Failing { get; private set; }
    }

    internal sealed class BackupAlert
    {
        internal static readonly BackupAlert Quiet = new BackupAlert(
            BackupAlertLevel.None,
            BackupAlertReason.None,
            string.Empty,
            0,
            null,
            MissedRunExplanation.None,
            false);

        internal BackupAlert(
            BackupAlertLevel level,
            BackupAlertReason reason,
            string episodeKey,
            int failedInARow,
            DateTime? lastVerifiedUtc,
            MissedRunExplanation explanation,
            bool failedRunHasDetails)
        {
            Level = level;
            Reason = reason;
            EpisodeKey = episodeKey ?? string.Empty;
            FailedInARow = failedInARow;
            LastVerifiedUtc = lastVerifiedUtc;
            Explanation = explanation ?? MissedRunExplanation.None;
            FailedRunHasDetails = failedRunHasDetails;
        }

        public BackupAlertLevel Level { get; private set; }
        public BackupAlertReason Reason { get; private set; }
        // One problem: the reason and the last verified backup. A new verified backup ends it.
        public string EpisodeKey { get; private set; }
        public int FailedInARow { get; private set; }
        public DateTime? LastVerifiedUtc { get; private set; }
        public MissedRunExplanation Explanation { get; private set; }
        public bool FailedRunHasDetails { get; private set; }
        // Only for a run that isn't finishing.
        public BackupRunProblem RunProblem { get; private set; }
        public DateTime? RunStartedUtc { get; private set; }
        public bool RunCanBeCancelled { get; private set; }
        public bool RunIsStopping { get; private set; }

        internal static BackupAlert ForRun(BackupAlertLevel level, string episodeKey, BackupAlertInputs inputs)
        {
            BackupAlert alert = new BackupAlert(
                level,
                BackupAlertReason.Unfinished,
                episodeKey,
                Math.Max(0, inputs.FailedInARow),
                inputs.LastVerifiedUtc,
                MissedRunExplanation.None,
                inputs.FailedRunHasDetails);
            alert.RunProblem = inputs.RunProblem;
            alert.RunStartedUtc = inputs.RunStartedUtc;
            alert.RunCanBeCancelled = inputs.RunCanBeCancelled;
            alert.RunIsStopping = inputs.RunIsStopping;
            return alert;
        }

        // What is wrong with the run, in one sentence; empty for any other alert.
        public string RunSentence(bool forPage, DateTime nowUtc, TimeZoneInfo zone)
        {
            if (Reason != BackupAlertReason.Unfinished)
            {
                return string.Empty;
            }
            string since = "for a long time";
            if (RunStartedUtc.HasValue)
            {
                // "since yesterday at 02:00", "since Wednesday at 02:00": the "on" of a dated moment is not said after "since".
                string moment = AlertWording.FormatMoment(RunStartedUtc.Value, nowUtc, zone, forPage);
                since = "since " + (moment.StartsWith("on ", StringComparison.Ordinal) ? moment.Substring(3) : moment);
            }
            return "A backup has been running " + since + (RunProblem == BackupRunProblem.Stalled
                ? " but hasn’t made progress for hours."
                : " and hasn’t finished.");
        }

        // What to do about it: on the page, or in a notification (which first has to get the person into Rewindle).
        public string RunNextStep(bool forPage)
        {
            if (Reason != BackupAlertReason.Unfinished)
            {
                return string.Empty;
            }
            if (RunProblem != BackupRunProblem.Stalled)
            {
                return forPage ? "Its progress is shown here." : "Open Rewindle to see how far it has got.";
            }
            if (RunIsStopping)
            {
                return "It has been asked to stop. If it doesn’t, restart your PC.";
            }
            if (!RunCanBeCancelled)
            {
                return "Restart your PC to stop it.";
            }
            return (forPage ? "Choose Cancel backup." : "Open Rewindle and choose Cancel backup.") +
                " If it won’t stop, restart your PC.";
        }

        public string NotificationTitle()
        {
            switch (Reason)
            {
                case BackupAlertReason.Overdue:
                    return "Backup overdue";
                case BackupAlertReason.Failing:
                    return "Backups keep failing";
                case BackupAlertReason.Paused:
                    return "Automatic backups are paused";
                case BackupAlertReason.Clock:
                    return "Check your PC’s clock";
                case BackupAlertReason.Schedule:
                    return "Rewindle can’t read the backup schedule";
                case BackupAlertReason.Unverified:
                    return "Your files aren’t backed up yet";
                case BackupAlertReason.Unfinished:
                    return "A backup isn’t finishing";
                default:
                    return string.Empty;
            }
        }

        // What the notification says: why, and the one thing to do. No path, folder or account name: Windows can show it on the
        // lock screen. Kept well under the 220 characters a balloon keeps.
        public string NotificationText(DateTime nowUtc, TimeZoneInfo zone)
        {
            switch (Reason)
            {
                case BackupAlertReason.Unfinished:
                    return RunSentence(false, nowUtc, zone) + " " + RunNextStep(false);
                case BackupAlertReason.Overdue:
                case BackupAlertReason.Unverified:
                    MissedRunExplanation explanation = Explanation.Kind == MissedRunKind.None
                        ? new MissedRunExplanation(MissedRunKind.Unknown, MissedRunTone.Warning, null, null, null, false, false)
                        : Explanation;
                    return explanation.Reason(false, nowUtc, zone) + " " + explanation.NotificationNextStep();
                case BackupAlertReason.Failing:
                    string count = FailedInARow.ToString(CultureInfo.CurrentCulture);
                    string next = FailedRunHasDetails
                        ? "Open Rewindle and choose See what happened."
                        : "Open Rewindle and choose the latest failed backup in Activity.";
                    return LastVerifiedUtc.HasValue
                        ? "The last " + count + " backups didn’t finish. " + next
                        : "The last " + count + " backups didn’t finish, so your files aren’t backed up yet. " + next;
                case BackupAlertReason.Paused:
                    return "Rewindle won’t back up on its own until the schedule is turned back on. " +
                        "Open Rewindle and choose Edit schedule.";
                case BackupAlertReason.Clock:
                    return "Your PC’s clock looks wrong, so Rewindle can’t tell how old your backups are. " +
                        "Set the date and time in Windows Settings > Time & language.";
                case BackupAlertReason.Schedule:
                    return "Rewindle can’t read the Windows backup schedule, so it can’t tell whether backups run. " +
                        "Open Rewindle and choose Try again.";
                default:
                    return string.Empty;
            }
        }

        internal BackupAlertNotification ToNotification(DateTime nowUtc, TimeZoneInfo zone)
        {
            return new BackupAlertNotification(
                NotificationTitle(),
                NotificationText(nowUtc, zone),
                Level == BackupAlertLevel.Failing);
        }
    }

    internal static class BackupAlertEvaluator
    {
        // The alert for this refresh. The first row that fits wins:
        //   a status that can't be read: the previous alert is kept, unchanged;
        //   a run in progress that isn't finishing (stuck, or outlasting the slots after it);
        //   any other run in progress: the previous alert is kept, except one about an earlier stretch of standing still;
        //   a schedule that can't be read: only the failing count is judged (it needs no schedule), the reasons that come from the
        //     schedule are kept as they were, and after an hour without a break the unreadable schedule is an alert of its own;
        //   paused (nothing runs until it is turned back on, so it is the first thing to do);
        //   failed backups in a row at the threshold (red);
        //   overdue; no first backup after the slots that should have made one; the clock;
        //   anything else, Catching up and a first backup still on its way included: no alert.
        internal static BackupAlert Evaluate(BackupAlertInputs inputs, BackupAlert previous, bool scheduleUnreadableTooLong)
        {
            BackupAlert held = previous ?? BackupAlert.Quiet;
            if (inputs == null || !inputs.StatusReadable)
            {
                return held;
            }
            string verified = AlertWording.VerifiedKey(inputs.LastVerifiedUtc);
            bool failing = inputs.FailedInARow >= BackupAlertPolicy.FailingRunThreshold;
            if (inputs.RunActive)
            {
                if (inputs.RunProblem != BackupRunProblem.None)
                {
                    // Each run is its own problem, told once. A red mark stays red.
                    string run = inputs.RunStartedUtc.HasValue
                        ? AlertWording.FormatUtc(inputs.RunStartedUtc.Value)
                        : verified;
                    return BackupAlert.ForRun(
                        failing || held.Level == BackupAlertLevel.Failing
                            ? BackupAlertLevel.Failing
                            : BackupAlertLevel.Attention,
                        AlertWording.ReasonName(BackupAlertReason.Unfinished) + "|" + run,
                        inputs);
                }
                if (held.Reason == BackupAlertReason.Unfinished)
                {
                    // It is getting somewhere again.
                    return failing
                        ? Make(BackupAlertLevel.Failing, BackupAlertReason.Failing, verified, inputs)
                        : BackupAlert.Quiet;
                }
                return held;
            }
            BackupFreshnessResult freshness = inputs.Freshness;
            bool scheduleReadable = inputs.ScheduleReadable &&
                freshness != null &&
                freshness.State != BackupFreshnessState.Unavailable;
            if (!scheduleReadable)
            {
                if (failing)
                {
                    return Make(BackupAlertLevel.Failing, BackupAlertReason.Failing, verified, inputs);
                }
                if (scheduleUnreadableTooLong)
                {
                    return Make(BackupAlertLevel.Attention, BackupAlertReason.Schedule, verified, inputs);
                }
                if (held.Reason == BackupAlertReason.Paused ||
                    held.Reason == BackupAlertReason.Overdue ||
                    held.Reason == BackupAlertReason.Unverified ||
                    held.Reason == BackupAlertReason.Clock)
                {
                    return held;
                }
                return BackupAlert.Quiet;
            }
            if (freshness.State == BackupFreshnessState.Paused)
            {
                return Make(BackupAlertLevel.Attention, BackupAlertReason.Paused, verified, inputs);
            }
            if (failing)
            {
                return Make(BackupAlertLevel.Failing, BackupAlertReason.Failing, verified, inputs);
            }
            if (freshness.State == BackupFreshnessState.Overdue)
            {
                return Make(BackupAlertLevel.Attention, BackupAlertReason.Overdue, verified, inputs);
            }
            if (freshness.State == BackupFreshnessState.NoVerifiedBackup && inputs.FirstBackupOverdue)
            {
                return Make(BackupAlertLevel.Attention, BackupAlertReason.Unverified, verified, inputs);
            }
            if (freshness.State == BackupFreshnessState.ClockAnomaly)
            {
                return Make(BackupAlertLevel.Attention, BackupAlertReason.Clock, verified, inputs);
            }
            return BackupAlert.Quiet;
        }

        private static BackupAlert Make(
            BackupAlertLevel level,
            BackupAlertReason reason,
            string verifiedKey,
            BackupAlertInputs inputs)
        {
            return new BackupAlert(
                level,
                reason,
                AlertWording.ReasonName(reason) + "|" + verifiedKey,
                Math.Max(0, inputs.FailedInARow),
                inputs.LastVerifiedUtc,
                reason == BackupAlertReason.Overdue || reason == BackupAlertReason.Unverified
                    ? inputs.Explanation
                    : MissedRunExplanation.None,
                inputs.FailedRunHasDetails);
        }
    }

    internal sealed class BackupAlertPresence
    {
        // Someone is at the PC: the session is not locked and there was keyboard or mouse input lately.
        public bool UserActive { get; set; }
        // Rewindle's window is open and in front, so the person is already looking at it (when someone is at the PC: a locked
        // session can keep it as the active window).
        public bool WindowInFront { get; set; }
        // The animation preview is on (a screenshot mode): nothing is told.
        public bool Quiet { get; set; }
    }

    // Decides, refresh by refresh, what the tray mark shows and whether to show a notification now. One notification per problem:
    // a problem told once (remembered in alerts.json) is never told again, an amber one waits until it has lasted 15 minutes, and
    // one that comes while nobody is at the PC waits for them. A pause made in Rewindle's own Edit schedule is never told while it
    // lasts (alerts.json keeps it until a schedule read shows backups on again). UI thread only; the clocks are passed in so a
    // test can drive them.
    internal sealed class BackupAlertMonitor
    {
        private readonly BackupAlertStore store;
        private readonly Func<long> monotonicTicks;
        private readonly long ticksPerSecond;
        private readonly Func<DateTime> utcNow;
        private readonly bool notificationsAllowed;
        private BackupAlert current = BackupAlert.Quiet;
        private MissedRunExplanation lastExplanation = MissedRunExplanation.None;
        private int lastFailedInARow;
        private string episodeKey = string.Empty;
        private long episodeStartedAt;
        private bool scheduleUnreadable;
        private long scheduleUnreadableSince;
        // The backup drive was seen missing and has not been told as back.
        private bool driveAway;
        // The run being watched: what it last showed (with whether it was checking, and when it started), since when it has
        // shown that, and when it was last looked at.
        private string runProgressKey;
        private bool runWasChecking;
        private DateTime? runStartedUtc;
        private DateTime? runAvailableSince;
        private long runProgressAt;
        private long runSeenAt;

        internal BackupAlertMonitor(BackupAlertStore store, bool notificationsAllowed)
            : this(
                store,
                Stopwatch.GetTimestamp,
                Stopwatch.Frequency,
                delegate { return DateTime.UtcNow; },
                notificationsAllowed)
        {
        }

        // notificationsAllowed is false for a second dashboard (an isolated presentation store, or another state folder): it
        // shows the mark but never notifies and never writes a told problem, so the installed dashboard is the only one that tells.
        internal BackupAlertMonitor(
            BackupAlertStore store,
            Func<long> monotonicTicks,
            long ticksPerSecond,
            Func<DateTime> utcNow,
            bool notificationsAllowed)
        {
            if (monotonicTicks == null)
            {
                throw new ArgumentNullException("monotonicTicks");
            }
            if (utcNow == null)
            {
                throw new ArgumentNullException("utcNow");
            }
            this.store = store ?? new BackupAlertStore(string.Empty);
            this.monotonicTicks = monotonicTicks;
            this.ticksPerSecond = Math.Max(1, ticksPerSecond);
            this.utcNow = utcNow;
            this.notificationsAllowed = notificationsAllowed;
        }

        internal BackupAlert Current
        {
            get { return current; }
        }

        // Why the latest scheduled backup was missed, from the latest readable refresh (None while not overdue).
        internal MissedRunExplanation LastExplanation
        {
            get { return lastExplanation; }
        }

        internal int LastFailedInARow
        {
            get { return lastFailedInARow; }
        }

        internal bool NotificationsOn
        {
            get { return store.Notify; }
        }

        // Whether "Backup started" and "Backup verified" are wanted too, not only problems.
        internal bool RunNoticesOn
        {
            get { return store.Notify && store.NotifyRuns; }
        }

        // Whether "Backup didn't finish" is wanted. Off chosen by an earlier version left it on, and still does until a choice
        // is made here.
        internal bool FailureNoticesOn
        {
            get { return store.Notify || store.EarlierOff; }
        }

        internal bool NotificationsAllowed
        {
            get { return notificationsAllowed; }
        }

        internal BackupAlertNotification Update(BackupAlertInputs inputs, BackupAlertPresence presence)
        {
            long now = monotonicTicks();
            bool scheduleReadable = inputs != null && inputs.ScheduleReadable;
            if (scheduleReadable)
            {
                scheduleUnreadable = false;
            }
            else if (!scheduleUnreadable)
            {
                scheduleUnreadable = true;
                scheduleUnreadableSince = now;
            }
            bool tooLong = scheduleUnreadable && Elapsed(scheduleUnreadableSince, now) >= BackupAlertPolicy.ScheduleUnreadableLimit;
            bool readable = inputs != null && inputs.StatusReadable;
            if (readable)
            {
                inputs.FirstBackupOverdue = IsFirstBackupOverdue(inputs);
                inputs.RunProblem = WatchRun(inputs, now);
            }
            current = BackupAlertEvaluator.Evaluate(inputs, current, tooLong);
            if (readable)
            {
                // A first backup that is still on its way was not missed yet.
                bool waiting = inputs.Freshness != null &&
                    inputs.Freshness.State == BackupFreshnessState.NoVerifiedBackup &&
                    !inputs.FirstBackupOverdue;
                lastExplanation = waiting ? MissedRunExplanation.None : inputs.Explanation ?? MissedRunExplanation.None;
                lastFailedInARow = Math.Max(0, inputs.FailedInARow);
            }
            if (scheduleReadable &&
                inputs.Freshness != null &&
                inputs.Freshness.State != BackupFreshnessState.Paused &&
                inputs.Freshness.State != BackupFreshnessState.Unavailable)
            {
                // The schedule reads as on: a pause the person made in Rewindle has ended, and a later pause, made anywhere, is news.
                store.SetUserPaused(false);
            }
            BackupAlertNotification back = NoteDrive(inputs, presence);
            if (back != null)
            {
                return back;
            }
            if (current.Level == BackupAlertLevel.None)
            {
                episodeKey = string.Empty;
                return null;
            }
            if (!string.Equals(episodeKey, current.EpisodeKey, StringComparison.Ordinal))
            {
                episodeKey = current.EpisodeKey;
                episodeStartedAt = now;
            }
            // Held while a run is going or the status can't be read: nothing is told about a state that may be changing. A run
            // that isn't finishing is the one thing said about a run.
            if (!notificationsAllowed || !readable ||
                (inputs.RunActive && current.Reason != BackupAlertReason.Unfinished) ||
                store.WasTold(current.EpisodeKey))
            {
                return null;
            }
            if (current.Reason == BackupAlertReason.Paused && store.UserPaused)
            {
                // The person turned the schedule off in Rewindle: not news to them, however long it lasts and whatever is verified
                // meanwhile (each verified backup is a new problem key). The amber mark stays as the reminder.
                return null;
            }
            if (current.Level == BackupAlertLevel.Attention &&
                Elapsed(episodeStartedAt, now) < BackupAlertPolicy.AttentionSettle)
            {
                return null;
            }
            if (presence == null || presence.Quiet)
            {
                return null;
            }
            if (!presence.UserActive)
            {
                // Nobody at the PC: it waits for them. Checked before the window, which can still be the active one on a locked
                // session, where nobody sees it.
                return null;
            }
            if (presence.WindowInFront || !store.Notify)
            {
                // Looking at Rewindle already, or notifications are off: told, so it does not come up later.
                RememberTold(current.EpisodeKey);
                return null;
            }
            RememberTold(current.EpisodeKey);
            return current.ToNotification(utcNow(), TimeZoneInfo.Local);
        }

        // The drive that was missing is back while a backup is waiting for it: say so once, so the person can run it now
        // instead of waiting for the next scheduled time.
        private BackupAlertNotification NoteDrive(BackupAlertInputs inputs, BackupAlertPresence presence)
        {
            if (inputs == null || !inputs.DriveReady.HasValue)
            {
                return null;
            }
            if (!inputs.DriveReady.Value)
            {
                driveAway = true;
                return null;
            }
            if (!driveAway || inputs.RunActive || !inputs.StatusReadable)
            {
                return null;
            }
            bool overdue = inputs.FirstBackupOverdue ||
                (inputs.Freshness != null && inputs.Freshness.State == BackupFreshnessState.Overdue);
            if (!overdue && !inputs.LatestRunMissedDrive)
            {
                driveAway = false;
                return null;
            }
            // Nobody at the PC: it waits for them.
            if (!notificationsAllowed || presence == null || presence.Quiet || !presence.UserActive)
            {
                return null;
            }
            driveAway = false;
            string key = "drive|" + AlertWording.VerifiedKey(inputs.LastVerifiedUtc);
            if (store.WasTold(key))
            {
                return null;
            }
            RememberTold(key);
            if (presence.WindowInFront || !store.Notify)
            {
                return null;
            }
            return new BackupAlertNotification(
                "Your backup drive is back",
                "A backup is waiting. Open Rewindle and choose Back up now.",
                false);
        }

        // Edit schedule just saved, and read back, the schedule turned off. The pause is the person's own until a schedule read
        // shows it on again. It is kept in alerts.json beside the told problems, not among them, so neither a restart, nor a
        // backup made by hand while paused, nor the end of the told list brings it up.
        internal void NoteUserPausedSchedule()
        {
            store.SetUserPaused(true);
        }

        internal bool UserPausedSchedule
        {
            get { return store.UserPaused; }
        }

        // The slot times the dashboard was last told were covered (see DashboardWindow.NoteScheduleReplaced), for one set of run
        // times, or null.
        internal DateTime? CoveredThrough(string runTimesKey)
        {
            return store.CoveredThrough(runTimesKey);
        }

        internal void NoteCoveredThrough(string runTimesKey, DateTime coveredThroughUtc)
        {
            store.SetCoveredThrough(runTimesKey, coveredThroughUtc);
        }

        // Turns notifications on or off, and with them the per-run ones; true when the choice was saved for next time. Turning
        // them on counts the problem shown now as told: the person is in Settings, one click from Protection.
        internal bool SetNotifications(bool on)
        {
            return SetNotifications(on, true);
        }

        internal bool SetNotifications(bool on, bool runNotices)
        {
            bool saved = store.TrySetNotify(on, runNotices);
            if (on && current.Level != BackupAlertLevel.None)
            {
                RememberTold(current.EpisodeKey);
            }
            return saved;
        }

        // No backup verified, ever, and the schedule has had FirstBackupSlots slots since that was first seen with it on. The
        // moment is kept in alerts.json, so restarting Rewindle or the PC does not start the wait again.
        private bool IsFirstBackupOverdue(BackupAlertInputs inputs)
        {
            if (inputs.LastVerifiedUtc.HasValue)
            {
                store.ClearUnverified();
                return false;
            }
            if (!inputs.ScheduleReadable || inputs.Freshness == null)
            {
                return false;
            }
            if (inputs.Freshness.State == BackupFreshnessState.Paused)
            {
                // Nothing is expected while the schedule is off; the wait starts again when it is back on.
                store.ClearUnverified();
                return false;
            }
            // The first refresh comes before the configuration is read. A wait recorded then would belong to no plan, and a
            // later, different plan could not be told from it.
            if (inputs.Freshness.State != BackupFreshnessState.NoVerifiedBackup || inputs.Schedule == null ||
                string.IsNullOrEmpty(inputs.PlanId))
            {
                return false;
            }
            DateTime nowUtc = utcNow();
            DateTime since = store.NoteUnverified(inputs.PlanId, nowUtc);
            DateTime? latestDue = inputs.Freshness.LatestDueUtc;
            if (latestDue.HasValue &&
                BackupFreshnessEvaluator.IsCatchingUp(
                    inputs.Schedule,
                    latestDue.Value,
                    AlertWording.ToUtc(nowUtc),
                    TimeZoneInfo.Local,
                    inputs.AvailableSinceUtc,
                    BackupFreshnessEvaluator.DefaultCatchUpWindow))
            {
                return false;
            }
            return BackupFreshnessEvaluator.CountDueSlotsSince(
                inputs.Schedule,
                since,
                nowUtc,
                TimeZoneInfo.Local,
                BackupAlertPolicy.FirstBackupSlots) >= BackupAlertPolicy.FirstBackupSlots;
        }

        // Whether the run going on is stuck, or has outlasted the slots after it. Standing still is judged only on what
        // Rewindle watched without a break, on the monotonic clock: a sleep, or a restart of the app, starts it again.
        private BackupRunProblem WatchRun(BackupAlertInputs inputs, long now)
        {
            if (!inputs.BackupRunning)
            {
                runProgressKey = null;
                return BackupRunProblem.None;
            }
            // No progress key means this look shows nothing new of the run (see DescribeRunForAlerts). What was last seen
            // of it stands, its start included, so it is still the same problem.
            bool nothingNew = inputs.ProgressKey == null && runProgressKey != null;
            bool moved = !nothingNew && !string.Equals(runProgressKey, inputs.ProgressKey ?? string.Empty, StringComparison.Ordinal);
            if (nothingNew)
            {
                inputs.RunIsChecking = runWasChecking;
                inputs.RunStartedUtc = runStartedUtc;
            }
            else
            {
                runProgressKey = inputs.ProgressKey ?? string.Empty;
                runWasChecking = inputs.RunIsChecking;
                runStartedUtc = inputs.RunStartedUtc;
            }
            if (moved ||
                runAvailableSince != inputs.AvailableSinceUtc ||
                Elapsed(runSeenAt, now) >= BackupAlertPolicy.WatchGap)
            {
                runAvailableSince = inputs.AvailableSinceUtc;
                runProgressAt = now;
            }
            runSeenAt = now;
            TimeSpan limit = inputs.RunIsChecking ? BackupAlertPolicy.CheckStallLimit : BackupAlertPolicy.StallLimit;
            if (Elapsed(runProgressAt, now) >= limit)
            {
                return BackupRunProblem.Stalled;
            }
            // A first backup may rightly take days, so only one that has a verified backup to fall back on is judged by slots.
            if (inputs.LastVerifiedUtc.HasValue && inputs.RunStartedUtc.HasValue && inputs.Schedule != null)
            {
                DateTime started = AlertWording.ToUtc(inputs.RunStartedUtc.Value);
                DateTime verified = AlertWording.ToUtc(inputs.LastVerifiedUtc.Value);
                if (BackupFreshnessEvaluator.CountDueSlotsSince(
                    inputs.Schedule,
                    started > verified ? started : verified,
                    utcNow(),
                    TimeZoneInfo.Local,
                    BackupAlertPolicy.LongRunSlots) >= BackupAlertPolicy.LongRunSlots)
                {
                    return BackupRunProblem.Long;
                }
            }
            return BackupRunProblem.None;
        }

        private void RememberTold(string key)
        {
            if (notificationsAllowed && !string.IsNullOrEmpty(key))
            {
                store.Remember(key, utcNow());
            }
        }

        private TimeSpan Elapsed(long since, long now)
        {
            long ticks = now - since;
            if (ticks <= 0)
            {
                return TimeSpan.Zero;
            }
            return TimeSpan.FromSeconds((double)ticks / ticksPerSecond);
        }
    }

    // alerts.json beside the dashboard's other preferences: whether notifications are on, the problems already told, and whether
    // the schedule is paused by the person's own choice in Rewindle (user_paused, optional, false when absent). Also optional:
    // notify_runs (true when absent; absent beside notify false means Off was chosen by a version whose Off left "Backup didn't
    // finish" on, so that one stays on, and notify_runs unwritten, until a choice is made), the moment "no backup verified yet"
    // was first seen with the schedule on and the plan it was seen for, and the moment backups were current up to when the run
    // times last moved, with those run times. Small, strict and written atomically. A file that is missing or damaged gives the
    // defaults (on, nothing told), so a damaged preference fails toward telling the person about a backup problem. A file that
    // can't be read just now (in use, refused) or that a newer Rewindle wrote is left alone: this run keeps its choices in
    // memory only, so the person's saved choice survives.
    internal sealed class BackupAlertStore
    {
        internal const string FileName = "alerts.json";
        internal const int SchemaVersion = 1;
        internal const int MaximumBytes = 16 * 1024;
        private const string TimeFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'";
        private static readonly Regex KeyPattern = new Regex(
            @"^(overdue|paused|failing|clock|schedule|drive|unverified|unfinished)\|[0-9A-Za-z:.\-]{1,64}$",
            RegexOptions.CultureInvariant);

        private enum LoadOutcome
        {
            Read,
            Malformed,
            Newer
        }

        private sealed class ToldEpisode
        {
            public string Key;
            public DateTime AtUtc;
        }

        private readonly string directory;
        private readonly Func<DateTime> utcNow;
        private List<ToldEpisode> told = new List<ToldEpisode>();
        private bool notify = true;
        private bool userPaused;
        private bool notifyRuns = true;
        private bool earlierOff;
        private DateTime? unverifiedSinceUtc;
        private string unverifiedPlan = string.Empty;
        private DateTime? coveredThroughUtc;
        private string coveredRunTimes = string.Empty;
        private bool fileWritable;

        // directory "" keeps everything in memory.
        internal BackupAlertStore(string directory)
            : this(directory, delegate { return DateTime.UtcNow; })
        {
        }

        internal BackupAlertStore(string directory, Func<DateTime> utcNow)
        {
            this.utcNow = utcNow ?? new Func<DateTime>(delegate { return DateTime.UtcNow; });
            this.directory = NormalizeDirectory(directory);
            Load();
        }

        internal bool Notify
        {
            get { return notify; }
        }

        // The person turned the schedule off in Rewindle's Edit schedule, and no read since has shown it on.
        internal bool UserPaused
        {
            get { return userPaused; }
        }

        internal bool NotifyRuns
        {
            get { return notifyRuns; }
        }

        internal bool EarlierOff
        {
            get { return earlierOff; }
        }

        // Whether choices reach the file (false: memory only for this run).
        internal bool Persists
        {
            get { return fileWritable; }
        }

        internal string FilePath
        {
            get { return directory.Length == 0 ? string.Empty : Path.Combine(directory, FileName); }
        }

        internal static bool IsValidKey(string key)
        {
            return !string.IsNullOrEmpty(key) && key.Length <= 120 && KeyPattern.IsMatch(key);
        }

        internal bool WasTold(string key)
        {
            return !string.IsNullOrEmpty(key) &&
                told.Any(item => string.Equals(item.Key, key, StringComparison.Ordinal));
        }

        internal void Remember(string key, DateTime atUtc)
        {
            if (!IsValidKey(key) || WasTold(key))
            {
                return;
            }
            told.Add(new ToldEpisode { Key = key, AtUtc = AlertWording.ToUtc(atUtc) });
            Trim();
            TrySave();
        }

        internal bool TrySetNotify(bool on)
        {
            return TrySetNotify(on, notifyRuns);
        }

        internal bool TrySetNotify(bool on, bool runs)
        {
            notify = on;
            notifyRuns = runs;
            earlierOff = false;
            return TrySave();
        }

        // When "no backup verified yet" was first seen for this plan; recorded as nowUtc when it was not, or when the record is
        // for another plan or from a clock that was ahead.
        internal DateTime NoteUnverified(string planId, DateTime nowUtc)
        {
            string plan = planId ?? string.Empty;
            DateTime now = AlertWording.ToUtc(nowUtc);
            if (unverifiedSinceUtc.HasValue &&
                unverifiedSinceUtc.Value <= now.AddMinutes(5) &&
                string.Equals(plan, unverifiedPlan, StringComparison.Ordinal))
            {
                return unverifiedSinceUtc.Value;
            }
            unverifiedSinceUtc = now;
            unverifiedPlan = plan;
            TrySave();
            return now;
        }

        internal void ClearUnverified()
        {
            if (!unverifiedSinceUtc.HasValue)
            {
                return;
            }
            unverifiedSinceUtc = null;
            unverifiedPlan = string.Empty;
            TrySave();
        }

        internal DateTime? CoveredThrough(string runTimesKey)
        {
            return !string.IsNullOrEmpty(runTimesKey) &&
                string.Equals(runTimesKey, coveredRunTimes, StringComparison.Ordinal)
                ? coveredThroughUtc
                : (DateTime?)null;
        }

        internal void SetCoveredThrough(string runTimesKey, DateTime atUtc)
        {
            if (string.IsNullOrEmpty(runTimesKey) || runTimesKey.Length > 120)
            {
                return;
            }
            coveredRunTimes = runTimesKey;
            coveredThroughUtc = AlertWording.ToUtc(atUtc);
            TrySave();
        }

        // Written only when it changes: every refresh with the schedule on asks to clear it.
        internal void SetUserPaused(bool paused)
        {
            if (userPaused == paused)
            {
                return;
            }
            userPaused = paused;
            TrySave();
        }

        private void Trim()
        {
            if (told.Count > BackupAlertPolicy.RememberedEpisodes)
            {
                told = told
                    .OrderByDescending(item => item.AtUtc)
                    .Take(BackupAlertPolicy.RememberedEpisodes)
                    .ToList();
            }
        }

        private void Load()
        {
            fileWritable = false;
            if (directory.Length == 0)
            {
                return;
            }
            string path = FilePath;
            try
            {
                if (Directory.Exists(directory) && IsReparsePoint(directory))
                {
                    return;
                }
                if (Directory.Exists(path))
                {
                    return;
                }
                if (!File.Exists(path))
                {
                    fileWritable = true;
                    return;
                }
                if (IsReparsePoint(path))
                {
                    return;
                }
                byte[] bytes;
                using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    if (stream.Length > MaximumBytes)
                    {
                        // Too big to be ours: damaged, so it may be written again from the defaults.
                        fileWritable = true;
                        return;
                    }
                    bytes = new byte[(int)stream.Length];
                    int offset = 0;
                    while (offset < bytes.Length)
                    {
                        int read = stream.Read(bytes, offset, bytes.Length - offset);
                        if (read <= 0)
                        {
                            break;
                        }
                        offset += read;
                    }
                }
                LoadOutcome outcome = Parse(bytes);
                fileWritable = outcome != LoadOutcome.Newer;
            }
            catch (Exception error)
            {
                if (IsFatal(error))
                {
                    throw;
                }
                notify = true;
                notifyRuns = true;
                earlierOff = false;
                told = new List<ToldEpisode>();
                userPaused = false;
                unverifiedSinceUtc = null;
                unverifiedPlan = string.Empty;
                coveredThroughUtc = null;
                coveredRunTimes = string.Empty;
                fileWritable = false;
            }
        }

        private LoadOutcome Parse(byte[] bytes)
        {
            IDictionary<string, object> document;
            try
            {
                string text = new UTF8Encoding(false, true).GetString(bytes);
                JavaScriptSerializer serializer = new JavaScriptSerializer();
                serializer.MaxJsonLength = MaximumBytes;
                serializer.RecursionLimit = 8;
                document = serializer.DeserializeObject(text) as IDictionary<string, object>;
            }
            catch (ArgumentException)
            {
                return LoadOutcome.Malformed;
            }
            catch (InvalidOperationException)
            {
                return LoadOutcome.Malformed;
            }
            object rawVersion;
            if (document == null || !document.TryGetValue("schema_version", out rawVersion) || !(rawVersion is int))
            {
                return LoadOutcome.Malformed;
            }
            int version = (int)rawVersion;
            if (version > SchemaVersion)
            {
                return LoadOutcome.Newer;
            }
            object rawNotify;
            if (version != SchemaVersion || !document.TryGetValue("notify", out rawNotify) || !(rawNotify is bool))
            {
                return LoadOutcome.Malformed;
            }
            bool loadedUserPaused = false;
            object rawUserPaused;
            if (document.TryGetValue("user_paused", out rawUserPaused))
            {
                if (!(rawUserPaused is bool))
                {
                    return LoadOutcome.Malformed;
                }
                loadedUserPaused = (bool)rawUserPaused;
            }
            bool loadedNotifyRuns = true;
            object rawNotifyRuns;
            bool hasNotifyRuns = document.TryGetValue("notify_runs", out rawNotifyRuns);
            if (hasNotifyRuns)
            {
                if (!(rawNotifyRuns is bool))
                {
                    return LoadOutcome.Malformed;
                }
                loadedNotifyRuns = (bool)rawNotifyRuns;
            }
            List<ToldEpisode> loaded = new List<ToldEpisode>();
            object rawTold;
            if (document.TryGetValue("told", out rawTold) && rawTold != null)
            {
                object[] items = rawTold as object[];
                if (items == null)
                {
                    return LoadOutcome.Malformed;
                }
                DateTime now = AlertWording.ToUtc(utcNow());
                foreach (object item in items)
                {
                    IDictionary<string, object> entry = item as IDictionary<string, object>;
                    object rawKey;
                    object rawAt;
                    if (entry == null ||
                        !entry.TryGetValue("key", out rawKey) || !(rawKey is string) ||
                        !entry.TryGetValue("at_utc", out rawAt) || !(rawAt is string))
                    {
                        continue;
                    }
                    string key = (string)rawKey;
                    DateTime at;
                    if (!IsValidKey(key) ||
                        !DateTime.TryParseExact(
                            (string)rawAt,
                            TimeFormat,
                            CultureInfo.InvariantCulture,
                            DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
                            out at))
                    {
                        continue;
                    }
                    at = DateTime.SpecifyKind(at, DateTimeKind.Utc);
                    // Long ago, or told "in the future" by a clock that was wrong: forgotten.
                    if (at < now - BackupAlertPolicy.EpisodeMemory || at > now.AddDays(1))
                    {
                        continue;
                    }
                    if (loaded.Any(existing => string.Equals(existing.Key, key, StringComparison.Ordinal)))
                    {
                        continue;
                    }
                    loaded.Add(new ToldEpisode { Key = key, AtUtc = at });
                }
            }
            notify = (bool)rawNotify;
            notifyRuns = loadedNotifyRuns;
            earlierOff = !notify && !hasNotifyRuns;
            userPaused = loadedUserPaused;
            told = loaded;
            // A moment that can't be read is left out: the wait, or the allowance, simply starts over.
            unverifiedSinceUtc = ReadMoment(document, "unverified_since_utc");
            unverifiedPlan = ReadText(document, "unverified_plan");
            coveredThroughUtc = ReadMoment(document, "covered_through_utc");
            coveredRunTimes = ReadText(document, "covered_run_times");
            Trim();
            return LoadOutcome.Read;
        }

        private static string ReadText(IDictionary<string, object> document, string name)
        {
            object value;
            string text = document.TryGetValue(name, out value) ? value as string : null;
            return text != null && text.Length <= 120 ? text : string.Empty;
        }

        private static DateTime? ReadMoment(IDictionary<string, object> document, string name)
        {
            DateTime moment;
            if (!DateTime.TryParseExact(
                ReadText(document, name),
                TimeFormat,
                CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
                out moment))
            {
                return null;
            }
            return DateTime.SpecifyKind(moment, DateTimeKind.Utc);
        }

        private string Serialize()
        {
            List<Dictionary<string, object>> entries = new List<Dictionary<string, object>>();
            foreach (ToldEpisode item in told.OrderBy(entry => entry.AtUtc))
            {
                Dictionary<string, object> entry = new Dictionary<string, object>();
                entry["key"] = item.Key;
                entry["at_utc"] = item.AtUtc.ToString(TimeFormat, CultureInfo.InvariantCulture);
                entries.Add(entry);
            }
            Dictionary<string, object> document = new Dictionary<string, object>();
            document["schema_version"] = SchemaVersion;
            document["notify"] = notify;
            document["user_paused"] = userPaused;
            if (!earlierOff)
            {
                document["notify_runs"] = notifyRuns;
            }
            if (unverifiedSinceUtc.HasValue)
            {
                document["unverified_since_utc"] = unverifiedSinceUtc.Value.ToString(TimeFormat, CultureInfo.InvariantCulture);
                document["unverified_plan"] = unverifiedPlan;
            }
            if (coveredThroughUtc.HasValue)
            {
                document["covered_through_utc"] = coveredThroughUtc.Value.ToString(TimeFormat, CultureInfo.InvariantCulture);
                document["covered_run_times"] = coveredRunTimes;
            }
            document["told"] = entries;
            return new JavaScriptSerializer().Serialize(document);
        }

        private bool TrySave()
        {
            if (!fileWritable || directory.Length == 0)
            {
                return false;
            }
            string temporaryPath = null;
            try
            {
                Directory.CreateDirectory(directory);
                string path = FilePath;
                if (IsReparsePoint(directory) || Directory.Exists(path) || (File.Exists(path) && IsReparsePoint(path)))
                {
                    return false;
                }
                byte[] bytes = new UTF8Encoding(false, true).GetBytes(Serialize());
                if (bytes.Length > MaximumBytes)
                {
                    return false;
                }
                temporaryPath = Path.Combine(directory, ".alerts." + Guid.NewGuid().ToString("N") + ".tmp");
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
                if (File.Exists(path))
                {
                    AtomicFile.ReplaceExisting(temporaryPath, path);
                }
                else
                {
                    File.Move(temporaryPath, path);
                }
                temporaryPath = null;
                return true;
            }
            catch (Exception error)
            {
                if (IsFatal(error))
                {
                    throw;
                }
                return false;
            }
            finally
            {
                if (!string.IsNullOrEmpty(temporaryPath))
                {
                    try
                    {
                        File.Delete(temporaryPath);
                    }
                    catch (Exception error)
                    {
                        if (IsFatal(error))
                        {
                            throw;
                        }
                    }
                }
            }
        }

        private static string NormalizeDirectory(string value)
        {
            if (string.IsNullOrWhiteSpace(value))
            {
                return string.Empty;
            }
            try
            {
                return Path.GetFullPath(value).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            }
            catch (Exception error)
            {
                if (IsFatal(error))
                {
                    throw;
                }
                return string.Empty;
            }
        }

        private static bool IsReparsePoint(string path)
        {
            return (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0;
        }

        private static bool IsFatal(Exception error)
        {
            return error is OutOfMemoryException ||
                error is StackOverflowException ||
                error is System.Threading.ThreadAbortException ||
                error is AccessViolationException;
        }
    }

    // A tray icon with a mark, holding the icon handle it owns (Bitmap.GetHicon makes one the caller must destroy).
    internal sealed class TrayBadgeIcon : IDisposable
    {
        private IntPtr handle;
        private Drawing.Icon icon;

        internal TrayBadgeIcon(IntPtr handle)
        {
            this.handle = handle;
            try
            {
                icon = Drawing.Icon.FromHandle(handle);
            }
            catch
            {
                DestroyIcon(handle);
                this.handle = IntPtr.Zero;
                throw;
            }
        }

        public Drawing.Icon Icon
        {
            get { return icon; }
        }

        public void Dispose()
        {
            if (icon != null)
            {
                icon.Dispose();
                icon = null;
            }
            if (handle != IntPtr.Zero)
            {
                DestroyIcon(handle);
                handle = IntPtr.Zero;
            }
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool DestroyIcon(IntPtr handle);
    }

    // The app icon with a mark in its bottom-right corner: an amber triangle while something needs attention, a red disc while
    // backups keep failing. The shape says it as well as the colour, as on the page. A dark ring around the mark keeps it apart
    // from the icon and readable on a light or a dark taskbar. From 24 pixels the shape carries a "!".
    internal static class TrayBadgeRenderer
    {
        internal static readonly Drawing.Color AttentionFill = Drawing.Color.FromArgb(255, 0xFF, 0xB0, 0x20);
        internal static readonly Drawing.Color FailingFill = Drawing.Color.FromArgb(255, 0xFF, 0x4D, 0x5E);
        internal static readonly Drawing.Color Halo = Drawing.Color.FromArgb(255, 0x20, 0x20, 0x20);
        internal static readonly Drawing.Color AttentionMark = Drawing.Color.FromArgb(255, 0x3A, 0x24, 0x00);
        internal static readonly Drawing.Color FailingMark = Drawing.Color.FromArgb(255, 0xFF, 0xFF, 0xFF);

        internal static int BadgeSize(int size)
        {
            return Math.Max(7, (int)Math.Round(size * 0.55, MidpointRounding.AwayFromZero));
        }

        // The marked icon as a bitmap (for the icon, and for tests to look at), or null for no mark.
        internal static Drawing.Bitmap Draw(Drawing.Icon baseIcon, BackupAlertLevel level, int size)
        {
            if (level == BackupAlertLevel.None || baseIcon == null)
            {
                return null;
            }
            int pixels = Math.Max(16, Math.Min(256, size));
            Drawing.Bitmap bitmap = new Drawing.Bitmap(pixels, pixels, DrawingImaging.PixelFormat.Format32bppArgb);
            try
            {
                using (Drawing.Graphics graphics = Drawing.Graphics.FromImage(bitmap))
                {
                    graphics.Clear(Drawing.Color.Transparent);
                    graphics.InterpolationMode = Drawing2D.InterpolationMode.HighQualityBicubic;
                    graphics.PixelOffsetMode = Drawing2D.PixelOffsetMode.HighQuality;
                    // The exe's icon arrives at 32 pixels; it is drawn at the tray's own size.
                    using (Drawing.Bitmap source = baseIcon.ToBitmap())
                    {
                        graphics.DrawImage(source, new Drawing.Rectangle(0, 0, pixels, pixels));
                    }
                    graphics.SmoothingMode = Drawing2D.SmoothingMode.AntiAlias;
                    int badge = BadgeSize(pixels);
                    float x = pixels - badge;
                    float y = pixels - badge;
                    bool failing = level == BackupAlertLevel.Failing;
                    using (Drawing.SolidBrush halo = new Drawing.SolidBrush(Halo))
                    using (Drawing.SolidBrush fill = new Drawing.SolidBrush(failing ? FailingFill : AttentionFill))
                    {
                        if (failing)
                        {
                            graphics.FillEllipse(halo, x, y, badge, badge);
                            graphics.FillEllipse(fill, x + 1, y + 1, badge - 2, badge - 2);
                        }
                        else
                        {
                            graphics.FillPolygon(halo, new[]
                            {
                                new Drawing.PointF(x + badge / 2f, y),
                                new Drawing.PointF(x + badge, y + badge),
                                new Drawing.PointF(x, y + badge)
                            });
                            graphics.FillPolygon(fill, new[]
                            {
                                new Drawing.PointF(x + badge / 2f, y + 2.2f),
                                new Drawing.PointF(x + badge - 1.6f, y + badge - 1),
                                new Drawing.PointF(x + 1.6f, y + badge - 1)
                            });
                        }
                    }
                    if (pixels >= 24)
                    {
                        graphics.SmoothingMode = Drawing2D.SmoothingMode.None;
                        graphics.PixelOffsetMode = Drawing2D.PixelOffsetMode.Half;
                        int left = (int)x;
                        int top = (int)y;
                        int bar = Math.Max(2, (int)Math.Round(badge / 7.0, MidpointRounding.AwayFromZero));
                        int barLeft = left + (badge - bar) / 2;
                        int barTop = top + (int)(badge * (failing ? 0.22 : 0.36));
                        int barBottom = top + (int)(badge * (failing ? 0.58 : 0.68));
                        int dotTop = top + (int)(badge * (failing ? 0.68 : 0.75));
                        using (Drawing.SolidBrush mark = new Drawing.SolidBrush(failing ? FailingMark : AttentionMark))
                        {
                            graphics.FillRectangle(mark, barLeft, barTop, bar, Math.Max(1, barBottom - barTop));
                            graphics.FillRectangle(mark, barLeft, dotTop, bar, bar);
                        }
                    }
                }
                return bitmap;
            }
            catch
            {
                bitmap.Dispose();
                throw;
            }
        }

        internal static TrayBadgeIcon Compose(Drawing.Icon baseIcon, BackupAlertLevel level, int size)
        {
            using (Drawing.Bitmap bitmap = Draw(baseIcon, level, size))
            {
                if (bitmap == null)
                {
                    return null;
                }
                return new TrayBadgeIcon(bitmap.GetHicon());
            }
        }
    }

    // How long since the last keyboard or mouse input in this session. GetLastInputInfo and GetTickCount count the same 32-bit
    // milliseconds, so the difference is right across their wrap.
    internal static class UserPresence
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct LastInputInfo
        {
            public uint Size;
            public uint Time;
        }

        [DllImport("user32.dll")]
        private static extern bool GetLastInputInfo(ref LastInputInfo info);

        [DllImport("kernel32.dll")]
        private static extern uint GetTickCount();

        internal static TimeSpan? IdleTime()
        {
            try
            {
                LastInputInfo info = new LastInputInfo();
                info.Size = (uint)Marshal.SizeOf(typeof(LastInputInfo));
                if (!GetLastInputInfo(ref info))
                {
                    return null;
                }
                uint idle = unchecked(GetTickCount() - info.Time);
                return TimeSpan.FromMilliseconds(idle);
            }
            catch (Exception)
            {
                return null;
            }
        }
    }
}
