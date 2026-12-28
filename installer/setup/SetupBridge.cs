using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace Rewindle.Setup
{
    // What the bridge needs from the window it serves. Everything except Post is called on the window's (UI) thread.
    internal interface IBridgeServices
    {
        // Runs the work on the UI thread, whichever thread calls. The only member that may be called from any thread.
        void Post(Action work);
        // Delivers a message to the page.
        void Send(string json);
        ThemeState Theme { get; }
        string Locale { get; }
        // The chosen folder, or an empty string when the person cancelled.
        string PickFolder(string title, string okButtonLabel, string legacyDescription);
        // The recovery key file the person chose, or an empty string when they cancelled.
        string PickRecoveryKeyFile();
        // The file name to save under, or an empty string when the person cancelled.
        string PickSaveFile(string initialFolder, string suggestedName);
        void CopyToClipboard(string text);
        void OpenAddress(string address);
        void RevealFile(string path);
        void StartProgram(string path, string arguments);
        // Steps the page's zoom ("in", "out" or "reset") and returns a sentence that says the new size.
        string Zoom(string direction);
        void RequestClose();
    }

    // The places Setup works with, as the bridge is told them. The tests give it folders of their own.
    internal sealed class BridgeEnvironment
    {
        public string ProductVersion;
        public string UserSid;
        public string ProgramFilesFolder;
        public string CommonDataFolder;
        public IPlanSource Plans;
        public IElevatedLauncher Launcher;
        // Completes when the release bundle (and so the installer script) is unpacked; faults with SetupFailure when it cannot be.
        public Func<Task> EnsureBundle;
        public string InstallScriptPath;
        public string BundledUninstallScriptPath;
        // The unpacked bundle, and the SHA-256 each of its files had when this program unpacked it. A script from there is run
        // elevated only through ElevatedBootstrap, which checks its copy against these.
        public string BundleFolder;
        public Func<string, string> BundleSha256;
        // The folders the installed backup leaves out (its excludes.txt), so that measuring agrees with its preflight.
        public Func<ExclusionRules> MeasureExclusions;
        public Func<string> CreateProgressFolder;
    }

    // How an install or uninstall ended, for the plain screen shown when the page is gone.
    internal sealed class EndedOperation
    {
        public string Kind;
        public string Outcome;
        public string Message;
    }

    // Everything the wizard page can ask the program to do, and nothing else. Each command checks its own payload before it
    // acts, takes no path, address or command line from the page that it has not validated (the page never names a file to
    // copy, a program to start or a script to run), and answers exactly once. Long work runs on other threads and reports back
    // through IBridgeServices.Post.
    internal sealed class SetupBridge
    {
        private const string InstalledProductFolder = "ResticBackuper";
        private const string DashboardExecutableName = "ResticBackuperDashboard.exe";
        private const int MaximumMeasuredPaths = 32;
        private const string PayloadManifest = "payload-manifest.json";
        private const int MaximumClipboardText = 64 * 1024;

        private readonly IBridgeServices ui;
        private readonly BridgeEnvironment environment;
        private readonly object gate = new object();
        private readonly Dictionary<string, CancellationTokenSource> measurements =
            new Dictionary<string, CancellationTokenSource>();
        private CancellationTokenSource planCancellation;
        private SetupOperation operation;
        private ProgressLine installResult;
        // Whether the running removal is the first half of a reinstall, and whether such a removal has happened with no install
        // since.
        private bool reinstallRemoval;
        private bool removedForReinstall;
        // What the installer's plans said a continued backup plan leaves out (resolved.left_out), for measuring folders.
        private readonly HashSet<string> leftOut = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private bool recoveryKeySettled;
        private EndedOperation ended;
        private string repositoryRoot;
        // The password of the recovery key the person gave (see RecoveryKey), or null. It is never sent to the page or logged.
        private string recoveryPassword;
        private volatile bool closing;

        public SetupBridge(IBridgeServices ui, BridgeEnvironment environment)
        {
            this.ui = ui;
            this.environment = environment;
        }

        // True while an elevated installer is working, or about to: closing the window then would leave it running unseen, and
        // removing the files it reads from while it does.
        public bool IsBusyPastCancel
        {
            get
            {
                SetupOperation current;
                lock (gate)
                {
                    current = operation;
                }
                return current != null && current.IsPastCancel;
            }
        }

        // Rewindle was removed to be set up again, and isn't yet: backups are off, so closing the window is asked about.
        public bool RemovedForReinstall
        {
            get
            {
                lock (gate)
                {
                    return removedForReinstall;
                }
            }
        }

        // The page is gone (its renderer failed). An install or uninstall still preparing is cancelled, since a reloaded page
        // could not follow it; returns whether one is still running anyway (Windows was already asked, or it is working).
        public bool StopForLostPage()
        {
            SetupOperation current;
            lock (gate)
            {
                current = operation;
            }
            if (current == null || !current.IsRunning)
            {
                return false;
            }
            return !current.Cancel();
        }

        // How the last install or uninstall ended, or null while none has.
        public EndedOperation Ended
        {
            get
            {
                lock (gate)
                {
                    return ended;
                }
            }
        }

        // Raised on the UI thread after an install or uninstall ends.
        public event Action OperationEnded;

        // The recovery key the last install made and what it said about it; null when there is none to speak of.
        public ProgressLine InstalledKey
        {
            get
            {
                ProgressLine reported;
                lock (gate)
                {
                    reported = installResult;
                }
                return reported == null || string.IsNullOrEmpty(reported.RecoveryKeyPath) ||
                    string.Equals(reported.RepositoryAccess, InstallerContract.AccessNone, StringComparison.Ordinal)
                    ? null
                    : reported;
            }
        }

        // True after an install that made a recovery key until the page says it has been seen to: the box that says it is saved
        // is ticked, or the person has gone on to the last page.
        public bool IsRecoveryKeyUnsaved
        {
            get
            {
                lock (gate)
                {
                    if (recoveryKeySettled)
                    {
                        return false;
                    }
                }
                return InstalledKey != null;
            }
        }

        // The window is closing: nothing more is answered, and whatever can still be stopped is stopped.
        public void Shutdown()
        {
            closing = true;
            CancellationTokenSource plan;
            List<CancellationTokenSource> measures;
            SetupOperation current;
            lock (gate)
            {
                plan = planCancellation;
                planCancellation = null;
                measures = new List<CancellationTokenSource>(measurements.Values);
                measurements.Clear();
                current = operation;
            }
            Cancel(plan);
            foreach (CancellationTokenSource measure in measures)
            {
                Cancel(measure);
            }
            if (current != null)
            {
                current.Cancel();
            }
        }

        public void ThemeChanged()
        {
            Emit("theme", ThemeFields());
        }

        // One message from the page. Runs on the UI thread.
        public void Receive(string json)
        {
            if (closing)
            {
                return;
            }
            BridgeRequest request;
            if (!BridgeProtocol.TryParseRequest(json, out request))
            {
                return;
            }
            if (request.Command == null)
            {
                Fail(request.Id, "unknown_command", "Setup doesn’t know that request.");
                return;
            }
            try
            {
                Dispatch(request);
            }
            catch (SetupFailure failure)
            {
                Fail(request.Id, failure.Code, failure.Message);
            }
            catch (Exception error)
            {
                SetupLog.Write("Command " + request.Command + " failed", error);
                Fail(request.Id, "failed", "Setup couldn’t do that. Try again.");
            }
        }

        private void Dispatch(BridgeRequest request)
        {
            switch (request.Command)
            {
                case "hello":
                    Hello(request);
                    break;
                case "getPlan":
                    GetPlan(request);
                    break;
                case "browseFolder":
                    BrowseFolder(request, "Choose a folder to protect", "Choose folder", "Choose a folder to protect.");
                    break;
                case "browseRepositoryFolder":
                    BrowseFolder(request, "Choose where to keep backups", "Use this folder", "Choose where to keep your backups.");
                    break;
                case "setRecoveryKey":
                    SetRecoveryKey(request);
                    break;
                case "measureFolders":
                    MeasureFolders(request);
                    break;
                case "cancelMeasure":
                    CancelMeasure(request);
                    break;
                case "install":
                    StartOperation(request, SetupOperation.Install);
                    break;
                case "uninstall":
                    StartOperation(request, SetupOperation.Uninstall);
                    break;
                case "cancelInstall":
                    CancelInstall(request);
                    break;
                case "openDashboard":
                    OpenDashboard(request);
                    break;
                case "saveRecoveryKeyCopy":
                    SaveRecoveryKeyCopy(request);
                    break;
                case "showRecoveryKey":
                    ShowRecoveryKey(request);
                    break;
                case "setRecoveryKeySettled":
                    SetRecoveryKeySettled(request);
                    break;
                case "copyText":
                    CopyText(request);
                    break;
                case "openUrl":
                    OpenUrl(request);
                    break;
                case "setZoom":
                    SetZoom(request);
                    break;
                case "close":
                    Respond(request.Id, Done());
                    ui.Post(delegate { ui.RequestClose(); });
                    break;
                default:
                    Fail(request.Id, "unknown_command", "Setup doesn’t know that request.");
                    break;
            }
        }

        // ---- answers and events -------------------------------------------------------------------------------------------

        private static Dictionary<string, object> Done()
        {
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["done"] = true;
            return result;
        }

        private void Respond(string id, object result)
        {
            Send(BridgeProtocol.Response(id, result));
        }

        private void Fail(string id, string code, string message)
        {
            Send(BridgeProtocol.Failure(id, code, message));
        }

        private void Emit(string name, object data)
        {
            Send(BridgeProtocol.Event(name, data));
        }

        // From any thread: the message is delivered on the UI thread, unless the window is already closing.
        private void Send(string json)
        {
            ui.Post(delegate
            {
                if (!closing)
                {
                    ui.Send(json);
                }
            });
        }

        private Dictionary<string, object> ThemeFields()
        {
            ThemeState theme = ui.Theme;
            Dictionary<string, object> fields = new Dictionary<string, object>();
            fields["dark"] = theme.Dark;
            fields["highContrast"] = theme.HighContrast;
            fields["reducedMotion"] = theme.ReducedMotion;
            return fields;
        }

        private static void Cancel(CancellationTokenSource source)
        {
            if (source == null)
            {
                return;
            }
            try
            {
                source.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }
        }

        // ---- commands ------------------------------------------------------------------------------------------------------

        private void Hello(BridgeRequest request)
        {
            Dictionary<string, object> info = ThemeFields();
            info["protocol"] = BridgeProtocol.Version;
            info["version"] = environment.ProductVersion;
            info["locale"] = ui.Locale;
            info["host"] = "desktop";
            Respond(request.Id, info);
        }

        // Plan mode, for the choices the page has now. A newer request replaces an older one that is still running (the
        // page checks as the person changes things, and only the latest answer matters).
        private void GetPlan(BridgeRequest request)
        {
            InstallerInputs inputs;
            string problem;
            if (!InstallerContract.TryReadInputs(Json.AsObject(Json.Get(request.Payload, "inputs")), false, out inputs, out problem))
            {
                throw new SetupFailure("invalid_inputs", problem);
            }
            AttachRecoveryKey(inputs);
            CancellationTokenSource mine = new CancellationTokenSource();
            CancellationTokenSource previous;
            lock (gate)
            {
                previous = planCancellation;
                planCancellation = mine;
            }
            Cancel(previous);

            string id = request.Id;
            Task.Factory.StartNew(
                delegate
                {
                    try
                    {
                        WaitForBundle(mine.Token);
                        if (inputs.RecoveryPassword != null)
                        {
                            inputs.RecoveryKeyFile =
                                RecoveryKey.Write(environment.CreateProgressFolder(), inputs.Repository, inputs.RecoveryPassword);
                        }
                        // Not for an install: the wizard's plans describe the location alone and never carry the password choice.
                        IDictionary<string, object> plan = environment.Plans.GetPlan(inputs, false, mine.Token);
                        // Before the page hears of the plan, so that a measurement it then asks for skips them.
                        RememberLeftOut(plan);
                        Respond(id, plan);
                    }
                    catch (OperationCanceledException)
                    {
                        Fail(id, "superseded", "A newer check replaced this one.");
                    }
                    catch (SetupFailure failure)
                    {
                        Fail(id, failure.Code, failure.Message);
                    }
                    catch (Exception error)
                    {
                        SetupLog.Write("Plan request failed", error);
                        Fail(id, "plan_failed", "Setup couldn’t check this PC. Try again.");
                    }
                    finally
                    {
                        RecoveryKey.Delete(inputs.RecoveryKeyFile);
                    }
                },
                CancellationToken.None,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default);
        }

        private void RememberLeftOut(IDictionary<string, object> plan)
        {
            IList<object> list = Json.AsList(Json.Get(Json.AsObject(Json.Get(plan, "resolved")), "left_out"));
            if (list == null)
            {
                return;
            }
            lock (gate)
            {
                foreach (object item in list)
                {
                    string path = item as string;
                    if (path != null)
                    {
                        leftOut.Add(path);
                    }
                }
            }
        }

        private void WaitForBundle(CancellationToken cancel)
        {
            try
            {
                environment.EnsureBundle().Wait(cancel);
            }
            catch (AggregateException error)
            {
                SetupLog.Write("The bundle could not be unpacked", error.InnerException ?? error);
                throw new SetupFailure(
                    "payload_unpack_failed",
                    "Setup couldn’t unpack its files. Check that this PC has free space, then try again.");
            }
        }

        private void BrowseFolder(BridgeRequest request, string title, string okLabel, string legacyDescription)
        {
            string id = request.Id;
            // After this message handler has returned, so a modal dialog is never run inside the web view's own callback.
            ui.Post(delegate
            {
                try
                {
                    string chosen = ui.PickFolder(title, okLabel, legacyDescription);
                    Dictionary<string, object> result = new Dictionary<string, object>();
                    if (string.IsNullOrEmpty(chosen))
                    {
                        result["path"] = null;
                    }
                    else
                    {
                        string full = Path.GetFullPath(chosen);
                        if (!Directory.Exists(full))
                        {
                            throw new SetupFailure("not_a_folder", "Choose a folder on this PC.");
                        }
                        result["path"] = full;
                    }
                    Respond(id, result);
                }
                catch (SetupFailure failure)
                {
                    Fail(id, failure.Code, failure.Message);
                }
                catch (Exception error)
                {
                    SetupLog.Write("The folder chooser failed", error);
                    Fail(id, "folder_picker_failed", "Windows couldn’t show the folder chooser.");
                }
            });
        }

        private void AttachRecoveryKey(InstallerInputs inputs)
        {
            if (!inputs.UseRecoveryKey)
            {
                return;
            }
            lock (gate)
            {
                inputs.RecoveryPassword = recoveryPassword;
            }
            if (inputs.RecoveryPassword == null || inputs.Repository == null)
            {
                throw new SetupFailure("recovery_key_missing", "Give Setup your recovery key again.");
            }
        }

        // The recovery key of backups made on another PC: "file" asks the person to choose one, "password" takes what they typed
        // or pasted, "none" forgets it. The answer says whether one is kept, and the chosen file's name; never the key.
        private void SetRecoveryKey(BridgeRequest request)
        {
            string from = Json.String(request.Payload, "from", 16);
            if (from == "none")
            {
                KeepRecoveryKey(request.Id, null, null);
                return;
            }
            if (from == "password")
            {
                string typed = RecoveryKey.FromText(Json.String(request.Payload, "password", RecoveryKey.MaximumLength));
                if (typed == null)
                {
                    throw new SetupFailure(
                        "recovery_key_invalid",
                        "That isn’t the password from a Rewindle recovery key. It is the long text after “Password:”, with no spaces.");
                }
                KeepRecoveryKey(request.Id, typed, null);
                return;
            }
            if (from != "file")
            {
                throw new SetupFailure("invalid_request", "Setup can’t take a recovery key that way.");
            }
            string id = request.Id;
            ui.Post(delegate
            {
                try
                {
                    string chosen = ui.PickRecoveryKeyFile();
                    if (string.IsNullOrEmpty(chosen))
                    {
                        Dictionary<string, object> result = new Dictionary<string, object>();
                        result["given"] = false;
                        result["name"] = null;
                        Respond(id, result);
                        return;
                    }
                    string password = RecoveryKey.FromFile(chosen);
                    if (password == null)
                    {
                        Fail(id, "recovery_key_invalid",
                            "That file isn’t a recovery key. Choose ResticBackuper-RecoveryKey.txt, or your copy of it.");
                        return;
                    }
                    KeepRecoveryKey(id, password, Path.GetFileName(chosen));
                }
                catch (Exception error)
                {
                    // The message of a failed read names the file at most, never what is in it.
                    SetupLog.Write("Reading a recovery key failed", error);
                    Fail(id, "recovery_key_unreadable",
                        "Setup can’t open that file. Copy it somewhere your account can open, then choose it again.");
                }
            });
        }

        private void KeepRecoveryKey(string id, string password, string name)
        {
            lock (gate)
            {
                recoveryPassword = password;
            }
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["given"] = password != null;
            result["name"] = name;
            Respond(id, result);
        }

        private void MeasureFolders(BridgeRequest request)
        {
            string token = Json.String(request.Payload, "request", 64);
            IList<object> list = Json.AsList(Json.Get(request.Payload, "paths"));
            if (!BridgeProtocol.IsValidId(token) || list == null || list.Count == 0 || list.Count > MaximumMeasuredPaths)
            {
                throw new SetupFailure("invalid_request", "There is nothing to measure.");
            }
            List<string> paths = new List<string>();
            foreach (object item in list)
            {
                string path = item as string;
                if (!InstallerContract.IsAcceptablePath(path))
                {
                    throw new SetupFailure("invalid_request", "One of the folders can’t be measured.");
                }
                paths.Add(path);
            }

            CancellationTokenSource source = new CancellationTokenSource();
            CancellationTokenSource replaced = null;
            HashSet<string> skipped;
            lock (gate)
            {
                measurements.TryGetValue(token, out replaced);
                measurements[token] = source;
                skipped = new HashSet<string>(leftOut, leftOut.Comparer);
            }
            Cancel(replaced);

            Task.Factory.StartNew(
                delegate
                {
                    try
                    {
                        ParallelOptions options = new ParallelOptions();
                        options.MaxDegreeOfParallelism = 2;
                        options.CancellationToken = source.Token;
                        ExclusionRules exclusions = ExclusionRules.None;
                        try
                        {
                            if (environment.MeasureExclusions != null)
                            {
                                exclusions = environment.MeasureExclusions();
                            }
                        }
                        catch (Exception error)
                        {
                            SetupLog.Write("The backup's exclusions could not be read; folders are measured whole", error);
                        }
                        Parallel.ForEach(paths, options, delegate(string path)
                        {
                            try
                            {
                                FolderMeasurer.Measure(path, exclusions, skipped, source.Token, delegate(FolderTotals totals, bool done, string error)
                                {
                                    Emit("measure", MeasureFields(token, path, totals, done, error));
                                });
                            }
                            catch (OperationCanceledException)
                            {
                                throw;
                            }
                            catch (Exception error)
                            {
                                SetupLog.Write("Measuring a folder failed", error);
                                Emit("measure", MeasureFields(token, path, new FolderTotals(), true, "This folder’s size can’t be shown."));
                            }
                        });
                    }
                    catch (OperationCanceledException)
                    {
                    }
                    catch (AggregateException)
                    {
                    }
                    finally
                    {
                        lock (gate)
                        {
                            CancellationTokenSource current;
                            if (measurements.TryGetValue(token, out current) && current == source)
                            {
                                measurements.Remove(token);
                            }
                        }
                    }
                },
                CancellationToken.None,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default);
            Dictionary<string, object> accepted = new Dictionary<string, object>();
            accepted["accepted"] = true;
            Respond(request.Id, accepted);
        }

        private static Dictionary<string, object> MeasureFields(string token, string path, FolderTotals totals, bool done, string error)
        {
            Dictionary<string, object> fields = new Dictionary<string, object>();
            fields["request"] = token;
            fields["path"] = path;
            fields["bytes"] = totals.Bytes;
            fields["files"] = totals.Files;
            fields["placeholderFiles"] = totals.PlaceholderFiles;
            fields["placeholderBytes"] = totals.PlaceholderBytes;
            fields["skippedFolders"] = totals.SkippedFolders;
            fields["done"] = done;
            fields["error"] = error;
            return fields;
        }

        private void CancelMeasure(BridgeRequest request)
        {
            string token = Json.String(request.Payload, "request", 64);
            CancellationTokenSource source = null;
            if (BridgeProtocol.IsValidId(token))
            {
                lock (gate)
                {
                    if (measurements.TryGetValue(token, out source))
                    {
                        measurements.Remove(token);
                    }
                }
            }
            Cancel(source);
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["cancelled"] = source != null;
            Respond(request.Id, result);
        }

        private void StartOperation(BridgeRequest request, string kind)
        {
            InstallerInputs inputs = null;
            if (kind == SetupOperation.Install)
            {
                string problem;
                if (!InstallerContract.TryReadInputs(Json.AsObject(Json.Get(request.Payload, "choices")), true, out inputs, out problem))
                {
                    throw new SetupFailure("invalid_choices", problem);
                }
                AttachRecoveryKey(inputs);
            }

            SetupOperation next;
            lock (gate)
            {
                if (operation != null && operation.IsRunning)
                {
                    throw new SetupFailure("busy", "Setup is already working on something.");
                }
                string script = kind == SetupOperation.Install ? environment.InstallScriptPath : UninstallScriptPath();
                next = new SetupOperation(
                    kind,
                    environment.Plans,
                    environment.Launcher,
                    environment.UserSid,
                    script,
                    BundleLaunchFor(script),
                    environment.CreateProgressFolder,
                    delegate(string name, Dictionary<string, object> data) { OnOperationEvent(name, data); },
                    delegate { WaitForBundle(CancellationToken.None); });
                operation = next;
                if (inputs != null)
                {
                    recoveryKeySettled = false;
                    repositoryRoot = Path.GetPathRoot(inputs.Repository);
                }
                else
                {
                    reinstallRemoval = Json.Bool(request.Payload, "reinstall") == true;
                }
            }

            Dictionary<string, object> started = new Dictionary<string, object>();
            started["started"] = true;
            Respond(request.Id, started);
            Task.Factory.StartNew(
                delegate { next.Run(inputs); },
                CancellationToken.None,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default);
        }

        // An update runs the uninstaller first, so this setup's own copy is the one to run: it has this release's fixes (an older
        // uninstaller refuses an installation that has moved its backups off Google Drive, for one) and is checked against what
        // this program unpacked before it runs elevated. The installed uninstaller, in the protected install folder where only
        // administrators can change it, runs only for an installation of a newer release than this setup, which may hold things
        // this release's uninstaller doesn't know, or one whose version can't be read. Even then it must speak the progress
        // contract this setup reads (0.2.0-alpha.1 has no -ProgressPath and would refuse the call) and take the care this
        // setup's own does with running work.
        private string UninstallScriptPath()
        {
            string installRoot = Path.Combine(environment.ProgramFilesFolder, InstalledProductFolder);
            string installed = Path.Combine(installRoot, InstallerContract.UninstallScript);
            if (!File.Exists(installed) || !SupportsProgressFeed(installed) || !WaitsForRunningWork(installed))
            {
                return environment.BundledUninstallScriptPath;
            }
            int? order = CompareReleaseVersions(ReadInstalledVersion(installRoot), environment.ProductVersion);
            return order.HasValue && order.Value <= 0 ? environment.BundledUninstallScriptPath : installed;
        }

        private static string ReadInstalledVersion(string installRoot)
        {
            try
            {
                FileInfo file = new FileInfo(Path.Combine(installRoot, "VERSION"));
                return file.Exists && file.Length <= 256 ? File.ReadAllText(file.FullName).Trim() : null;
            }
            catch (IOException)
            {
                return null;
            }
            catch (UnauthorizedAccessException)
            {
                return null;
            }
        }

        private static readonly Regex ReleaseVersion =
            new Regex(@"^([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})(?:-([0-9A-Za-z.-]+))?\z", RegexOptions.CultureInvariant);

        // How two release versions (major.minor.patch with an optional pre-release, as the VERSION file holds them) are ordered:
        // below zero, zero or above zero; null when either is not one.
        internal static int? CompareReleaseVersions(string left, string right)
        {
            Match first = ReleaseVersion.Match(left ?? string.Empty);
            Match second = ReleaseVersion.Match(right ?? string.Empty);
            if (!first.Success || !second.Success)
            {
                return null;
            }
            for (int part = 1; part <= 3; part++)
            {
                int order = int.Parse(first.Groups[part].Value).CompareTo(int.Parse(second.Groups[part].Value));
                if (order != 0)
                {
                    return order;
                }
            }
            // A release comes after its pre-releases; pre-releases compare identifier by identifier, numbers as numbers.
            if (!first.Groups[4].Success || !second.Groups[4].Success)
            {
                return second.Groups[4].Success.CompareTo(first.Groups[4].Success);
            }
            string[] mine = first.Groups[4].Value.Split('.');
            string[] theirs = second.Groups[4].Value.Split('.');
            for (int index = 0; index < Math.Min(mine.Length, theirs.Length); index++)
            {
                long myNumber;
                long theirNumber;
                bool myNumeric = long.TryParse(mine[index], NumberStyles.None, CultureInfo.InvariantCulture, out myNumber);
                bool theirNumeric = long.TryParse(theirs[index], NumberStyles.None, CultureInfo.InvariantCulture, out theirNumber);
                int order = myNumeric && theirNumeric ? myNumber.CompareTo(theirNumber)
                    : myNumeric ? -1
                    : theirNumeric ? 1
                    : string.CompareOrdinal(mine[index], theirs[index]);
                if (order != 0)
                {
                    return order;
                }
            }
            return mine.Length.CompareTo(theirs.Length);
        }

        // How to run a script elevated when it comes from this setup's own unpacked bundle; null for the uninstaller installed in
        // Program Files, which only administrators can change and which is run where it is. The installer's copy brings the
        // payload, which the installer itself verifies file by file against payload-manifest.json; that manifest and the script
        // are checked against what this program unpacked.
        private BundleLaunch BundleLaunchFor(string script)
        {
            if (string.IsNullOrEmpty(environment.BundleFolder) || environment.BundleSha256 == null)
            {
                return null;
            }
            string root = Path.GetFullPath(environment.BundleFolder).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
            string full = Path.GetFullPath(script);
            if (!full.StartsWith(root, StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }
            string relative = full.Substring(root.Length);
            BundleLaunch launch = new BundleLaunch();
            launch.SourceRoot = environment.BundleFolder;
            launch.ScriptRelativePath = relative;
            launch.ExpectedSha256 = environment.BundleSha256;
            if (string.Equals(relative, InstallerContract.InstallScript, StringComparison.OrdinalIgnoreCase))
            {
                launch.StagedItems = new string[] { relative, PayloadManifest, "payload" };
                launch.CheckedFiles = new string[] { relative, PayloadManifest };
            }
            else
            {
                launch.StagedItems = new string[] { relative };
                launch.CheckedFiles = new string[] { relative };
            }
            return launch;
        }

        // Whether an uninstaller script declares the -ProgressPath parameter and writes the progress schema this setup reads.
        // Reads at most 512 KB; a file that can't be read counts as not supporting it.
        internal static bool SupportsProgressFeed(string scriptPath)
        {
            string text = ScriptText(scriptPath);
            return Regex.IsMatch(text, @"\[string\]\s*\$ProgressPath\b", RegexOptions.IgnoreCase) &&
                text.IndexOf(InstallerContract.ProgressSchema, StringComparison.Ordinal) >= 0;
        }

        // Whether an uninstaller leaves everything in place while a restore or move is running (it then also removes the program
        // folder so that a removal cut short can be run again, and notes the folders for the next setup).
        internal static bool WaitsForRunningWork(string scriptPath)
        {
            return ScriptText(scriptPath).IndexOf("-Code 'operation_running'", StringComparison.Ordinal) >= 0;
        }

        private static string ScriptText(string scriptPath)
        {
            try
            {
                using (FileStream stream = new FileStream(scriptPath, FileMode.Open, FileAccess.Read, FileShare.Read))
                using (StreamReader reader = new StreamReader(stream, Encoding.UTF8, true))
                {
                    char[] buffer = new char[512 * 1024];
                    int read = reader.ReadBlock(buffer, 0, buffer.Length);
                    return new string(buffer, 0, read);
                }
            }
            catch (Exception)
            {
                return string.Empty;
            }
        }

        private void OnOperationEvent(string name, Dictionary<string, object> data)
        {
            if (name == "operationLine")
            {
                // A reinstall's removal that has taken the scheduled tasks has turned the backups off, however it ends.
                object line;
                IDictionary<string, object> fields = data.TryGetValue("line", out line) ? Json.AsObject(line) : null;
                if (fields != null && Json.String(fields, "phase", 64) == "tasks" && Json.String(fields, "state", 64) == "completed")
                {
                    lock (gate)
                    {
                        removedForReinstall |= operation != null && operation.Kind == SetupOperation.Uninstall && reinstallRemoval;
                    }
                }
            }
            if (name == "operationFinished")
            {
                lock (gate)
                {
                    object outcome;
                    if (operation != null && data.TryGetValue("outcome", out outcome) && "succeeded".Equals(outcome))
                    {
                        if (operation.Kind == SetupOperation.Install)
                        {
                            installResult = operation.Result;
                            removedForReinstall = false;
                        }
                        else if (reinstallRemoval)
                        {
                            removedForReinstall = true;
                        }
                    }
                    ended = new EndedOperation();
                    ended.Kind = Json.String(data, "operation", 32);
                    ended.Outcome = Json.String(data, "outcome", 32);
                    ended.Message = Json.String(data, "message", 4096);
                }
            }
            Emit(name, data);
            if (name == "operationFinished")
            {
                ui.Post(delegate
                {
                    Action notify = OperationEnded;
                    if (notify != null && !closing)
                    {
                        notify();
                    }
                });
            }
        }

        private void CancelInstall(BridgeRequest request)
        {
            SetupOperation current;
            lock (gate)
            {
                current = operation;
            }
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["cancelled"] = current != null && current.Cancel();
            Respond(request.Id, result);
        }

        private void OpenDashboard(BridgeRequest request)
        {
            string installRoot = Path.Combine(environment.ProgramFilesFolder, InstalledProductFolder);
            List<string> candidates = new List<string>();
            ProgressLine reported;
            lock (gate)
            {
                reported = installResult;
            }
            if (reported != null && !string.IsNullOrEmpty(reported.DashboardExecutable))
            {
                candidates.Add(reported.DashboardExecutable);
            }
            candidates.Add(Path.Combine(installRoot, DashboardExecutableName));

            string program = null;
            foreach (string candidate in candidates)
            {
                // Only the installed dashboard, in the installed folder: a path the installer reported is not trusted beyond that.
                if (IsInstalledDashboard(candidate, installRoot) && File.Exists(candidate))
                {
                    program = candidate;
                    break;
                }
            }
            if (program == null)
            {
                throw new SetupFailure(
                    "dashboard_missing",
                    "Setup couldn’t find Rewindle. If it was just installed, open it from the Start menu.");
            }
            string state = Path.Combine(environment.CommonDataFolder, InstalledProductFolder);
            string arguments = Directory.Exists(state) ? "--state-dir " + CommandLine.Quote(state) : string.Empty;
            ui.StartProgram(program, arguments);
            Respond(request.Id, Done());
        }

        public static bool IsInstalledDashboard(string path, string installRoot)
        {
            if (!InstallerContract.IsAcceptablePath(path))
            {
                return false;
            }
            string full = Path.GetFullPath(path);
            string root = Path.GetFullPath(installRoot).TrimEnd('\\') + "\\";
            return string.Equals(Path.GetFileName(full), DashboardExecutableName, StringComparison.OrdinalIgnoreCase) &&
                full.StartsWith(root, StringComparison.OrdinalIgnoreCase);
        }

        // The recovery key's path as the installer reported it, and the line it was reported in. The page never names the file.
        private ProgressLine RecoveryKeyReport()
        {
            ProgressLine reported;
            lock (gate)
            {
                reported = installResult;
            }
            // Backups without a password have no recovery key. A key file an earlier install left at the usual place is not theirs, so
            // whatever path the result line carries, it is not copied or shown (the installer reports none for these backups anyway).
            if (reported != null && string.Equals(reported.RepositoryAccess, InstallerContract.AccessNone, StringComparison.Ordinal))
            {
                throw new SetupFailure("no_recovery_key", "These backups have no password, so there is no recovery key to copy.");
            }
            if (reported == null || string.IsNullOrEmpty(reported.RecoveryKeyPath))
            {
                throw new SetupFailure("no_recovery_key", "Setup doesn’t have a recovery key to copy yet.");
            }
            if (!InstallerContract.IsAcceptablePath(reported.RecoveryKeyPath) ||
                !reported.RecoveryKeyPath.EndsWith(".txt", StringComparison.OrdinalIgnoreCase))
            {
                throw new SetupFailure("recovery_key_invalid", "Setup doesn’t recognise where the recovery key was saved.");
            }
            return reported;
        }

        private const string UnreadableKeyMessage =
            "Setup can’t open your recovery key, because only administrators can read it. Choose Show in folder, then copy the file " +
            "to a USB drive or another safe place, and choose Continue when Windows asks for permission.";

        private void SaveRecoveryKeyCopy(BridgeRequest request)
        {
            ProgressLine reported = RecoveryKeyReport();
            string id = request.Id;
            // Only an explicit "no" is taken as the answer; "unknown" is tried, and reading it says so if it cannot be done.
            if (reported.RecoveryKeyReadableByUser == false)
            {
                throw new SetupFailure("recovery_key_unreadable", UnreadableKeyMessage);
            }
            // Read before the person is asked where to save, so a key that cannot be read is told about at once.
            byte[] key = ReadRecoveryKey(reported.RecoveryKeyPath);
            ui.Post(delegate
            {
                try
                {
                    string destination = ui.PickSaveFile(SuggestedKeyFolder(), "Rewindle recovery key.txt");
                    Dictionary<string, object> result = new Dictionary<string, object>();
                    if (string.IsNullOrEmpty(destination))
                    {
                        result["saved"] = false;
                        Respond(id, result);
                        return;
                    }
                    WriteVerifiedCopy(destination, key);
                    result["saved"] = true;
                    result["path"] = destination;
                    Respond(id, result);
                }
                catch (SetupFailure failure)
                {
                    Fail(id, failure.Code, failure.Message);
                }
                catch (Exception error)
                {
                    SetupLog.Write("Saving the recovery key copy failed", error);
                    Fail(id, "recovery_key_save_failed", "The copy couldn’t be saved there. Choose another place and try again.");
                }
            });
        }

        private static byte[] ReadRecoveryKey(string path)
        {
            try
            {
                FileInfo info = new FileInfo(path);
                if (!info.Exists || (info.Attributes & FileAttributes.ReparsePoint) != 0 || info.Length > 64 * 1024)
                {
                    throw new SetupFailure("recovery_key_invalid", "Setup can’t find the recovery key where it was saved.");
                }
                using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    byte[] bytes = new byte[info.Length];
                    int total = 0;
                    while (total < bytes.Length)
                    {
                        int read = stream.Read(bytes, total, bytes.Length - total);
                        if (read <= 0)
                        {
                            break;
                        }
                        total += read;
                    }
                    if (total != bytes.Length)
                    {
                        throw new SetupFailure("recovery_key_invalid", "Setup couldn’t read the whole recovery key.");
                    }
                    return bytes;
                }
            }
            catch (UnauthorizedAccessException)
            {
                throw new SetupFailure("recovery_key_unreadable", UnreadableKeyMessage);
            }
        }

        // Writes the key and reads the copy back, so "saved" means the file on that drive holds the same bytes.
        private static void WriteVerifiedCopy(string destination, byte[] key)
        {
            if (!InstallerContract.IsAcceptablePath(destination))
            {
                throw new SetupFailure("recovery_key_save_failed", "Choose a place on a drive with a letter, like a USB drive.");
            }
            File.WriteAllBytes(destination, key);
            byte[] written = File.ReadAllBytes(destination);
            if (written.Length != key.Length)
            {
                throw new SetupFailure("recovery_key_save_failed", "The copy didn’t match the original. Choose another place and try again.");
            }
            for (int index = 0; index < key.Length; index++)
            {
                if (written[index] != key[index])
                {
                    throw new SetupFailure("recovery_key_save_failed", "The copy didn’t match the original. Choose another place and try again.");
                }
            }
        }

        // A removable drive that is not the one the backups are on: the best place for a copy that has to survive the PC.
        private string SuggestedKeyFolder()
        {
            string backups;
            lock (gate)
            {
                backups = repositoryRoot;
            }
            try
            {
                foreach (DriveInfo drive in DriveInfo.GetDrives())
                {
                    if (drive.DriveType == DriveType.Removable && drive.IsReady &&
                        !string.Equals(drive.RootDirectory.FullName, backups, StringComparison.OrdinalIgnoreCase))
                    {
                        return drive.RootDirectory.FullName;
                    }
                }
            }
            catch (IOException)
            {
            }
            catch (UnauthorizedAccessException)
            {
            }
            return null;
        }

        private void ShowRecoveryKey(BridgeRequest request)
        {
            ProgressLine reported = RecoveryKeyReport();
            ui.RevealFile(reported.RecoveryKeyPath);
            Respond(request.Id, Done());
        }

        private void SetRecoveryKeySettled(BridgeRequest request)
        {
            bool? settled = Json.Bool(request.Payload, "settled");
            lock (gate)
            {
                recoveryKeySettled = settled.HasValue && settled.Value;
            }
            Respond(request.Id, Done());
        }

        private void CopyText(BridgeRequest request)
        {
            string text = Json.String(request.Payload, "text", MaximumClipboardText);
            if (string.IsNullOrEmpty(text))
            {
                throw new SetupFailure("invalid_request", "There is nothing to copy.");
            }
            ui.CopyToClipboard(text);
            Respond(request.Id, Done());
        }

        private void OpenUrl(BridgeRequest request)
        {
            string address;
            if (!ProjectLinks.TryResolve(Json.String(request.Payload, "target", 32), out address))
            {
                throw new SetupFailure("invalid_request", "Setup can’t open that link.");
            }
            ui.OpenAddress(address);
            Respond(request.Id, Done());
        }

        private void SetZoom(BridgeRequest request)
        {
            string direction = Json.String(request.Payload, "zoom", 16);
            if (direction != "in" && direction != "out" && direction != "reset")
            {
                throw new SetupFailure("invalid_request", "The requested zoom is not valid.");
            }
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["message"] = ui.Zoom(direction);
            Respond(request.Id, result);
        }
    }
}
