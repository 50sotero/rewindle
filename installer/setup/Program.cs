using System;
using System.IO;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Threading;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Rewindle.Setup
{
    internal static class Program
    {
        private const string InstanceName = @"Local\RewindleSetup.Instance";
        private const string ShowName = @"Local\RewindleSetup.Show";
        private const string IconResource = "REWINDLE_ICON";

        private static SetupWindow window;

        // Main does one thing before anything else: it keeps Windows from loading a DLL that sits next to this program in place of
        // its own (DllSearch). The rest is in Start, compiled only after that, so nothing it uses is loaded before it.
        [STAThread]
        private static int Main(string[] args)
        {
            bool dllSearchRestricted = DllSearch.RestrictToSystem32();
            return Start(args, dllSearchRestricted);
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        private static int Start(string[] args, bool dllSearchRestricted)
        {
            foreach (string argument in args)
            {
                if (string.Equals(argument, "--version", StringComparison.OrdinalIgnoreCase))
                {
                    MessageBox.Show("Rewindle Setup " + ProductVersion(), "Rewindle Setup", MessageBoxButton.OK, MessageBoxImage.Information);
                    return 0;
                }
                if (string.Equals(argument, "--help", StringComparison.OrdinalIgnoreCase) || argument == "-?" || argument == "/?")
                {
                    MessageBox.Show(
                        "Rewindle Setup installs, repairs or removes Rewindle with a few guided steps.\n\n" +
                            "It takes no options. To install from a console instead, unpack the release ZIP and run Install.cmd.\n\n" +
                            "--version\n    Show the version of Rewindle this setup installs.",
                        "Rewindle Setup",
                        MessageBoxButton.OK,
                        MessageBoxImage.Information);
                    return 0;
                }
            }

            // Setup installs for the account it runs as. Started as another one (Run as administrator with someone else's
            // password), it would protect and back up that account's folders instead of the signed-in person's.
            string otherAccount = DifferentFromSignedInUser();
            if (otherAccount != null)
            {
                MessageBox.Show(otherAccount, "Rewindle Setup", MessageBoxButton.OK, MessageBoxImage.Information);
                return 1;
            }

            // One Setup at a time for each person: a second start brings the first one forward.
            bool createdNew;
            Mutex instance = new Mutex(true, InstanceName, out createdNew);
            if (!createdNew)
            {
                try
                {
                    using (EventWaitHandle existing = EventWaitHandle.OpenExisting(ShowName))
                    {
                        existing.Set();
                    }
                }
                catch (WaitHandleCannotBeOpenedException)
                {
                }
                instance.Dispose();
                return 0;
            }

            SetupWorkspace workspace = null;
            try
            {
                string temp = Path.GetTempPath();
                SetupLog.Initialize(Path.Combine(temp, "Rewindle-Setup.log"));
                SetupLog.Write("Rewindle Setup " + ProductVersion() + " starting.");
                if (!dllSearchRestricted)
                {
                    SetupLog.Write("Windows did not accept the restricted DLL search order; DLLs may still be looked for next to this program.");
                }
                SetupWorkspace.SweepStale(temp);
                SetupWorkspace.SweepStale(SetupWorkspace.ProgressParent());
                workspace = SetupWorkspace.Create();
                SetupLog.Write("Working in " + workspace.Root);

                // The WebView2 libraries are unpacked and made findable before any code that mentions a WebView2 type runs.
                workspace.ExtractLibraries();
                WebViewLibraries.Install(workspace.ResolvedLibraryFolder);
                workspace.ReadWeb();
                // The release bundle is large; it unpacks in the background while the first page opens.
                workspace.EnsureBundleExtracted();

                return RunWindow(workspace);
            }
            catch (Exception error)
            {
                SetupLog.Write("Setup could not start", error);
                ShowError("Rewindle Setup could not start.", error.Message);
                return 1;
            }
            finally
            {
                if (workspace != null)
                {
                    workspace.Dispose();
                }
                try
                {
                    instance.ReleaseMutex();
                }
                catch (ApplicationException)
                {
                }
                instance.Dispose();
            }
        }

        // Not inlined into Main: this is the first code that needs the WebView2 assemblies, and they are found only after the
        // resolver above is in place.
        [MethodImpl(MethodImplOptions.NoInlining)]
        private static int RunWindow(SetupWorkspace workspace)
        {
            Application application = new Application();
            application.ShutdownMode = ShutdownMode.OnMainWindowClose;
            application.DispatcherUnhandledException += OnDispatcherUnhandledException;
            AppDomain.CurrentDomain.UnhandledException += OnUnhandledException;

            BridgeEnvironment environment = new BridgeEnvironment();
            environment.ProductVersion = ProductVersion();
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            {
                environment.UserSid = identity.User.Value;
            }
            environment.ProgramFilesFolder = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            environment.CommonDataFolder = Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData);
            PlanRunner plans = new PlanRunner(workspace.InstallScriptPath, workspace.PlansFolder, TimeSpan.FromSeconds(90), TimeSpan.FromMinutes(30));
            plans.ExpectedSha256 = delegate { return workspace.BundleSha256(InstallerContract.InstallScript); };
            environment.Plans = plans;
            environment.Launcher = new ShellElevatedLauncher();
            environment.EnsureBundle = workspace.EnsureBundleExtracted;
            environment.InstallScriptPath = workspace.InstallScriptPath;
            environment.BundledUninstallScriptPath = workspace.BundledUninstallScriptPath;
            environment.BundleFolder = workspace.BundleFolder;
            environment.BundleSha256 = workspace.BundleSha256;
            environment.MeasureExclusions = workspace.ReadExclusions;
            environment.CreateProgressFolder = workspace.CreateProgressFolder;

            window = new SetupWindow(workspace, environment, LoadIcon());
            using (EventWaitHandle show = new EventWaitHandle(false, EventResetMode.AutoReset, ShowName))
            {
                RegisteredWaitHandle registration = ThreadPool.RegisterWaitForSingleObject(
                    show,
                    delegate(object state, bool timedOut)
                    {
                        SetupWindow current = window;
                        if (current != null)
                        {
                            current.Dispatcher.BeginInvoke(new Action(delegate { Bring(current); }));
                        }
                    },
                    null,
                    Timeout.Infinite,
                    false);
                try
                {
                    application.Run(window);
                }
                finally
                {
                    registration.Unregister(null);
                    window = null;
                }
            }
            return 0;
        }

        // What to tell the person when Setup runs as an account other than the one signed in to Windows, or null when it is the
        // same one or Windows won't say.
        private static string DifferentFromSignedInUser()
        {
            try
            {
                string user = SessionText(WtsUserName);
                if (string.IsNullOrEmpty(user))
                {
                    return null;
                }
                string domain = SessionText(WtsDomainName);
                NTAccount signedIn = string.IsNullOrEmpty(domain) ? new NTAccount(user) : new NTAccount(domain, user);
                using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
                {
                    if (identity.User.Equals(signedIn.Translate(typeof(SecurityIdentifier))))
                    {
                        return null;
                    }
                    return "Setup is running as " + identity.Name + ", but " + signedIn.Value + " is signed in to Windows. " +
                        "Rewindle would back up the wrong account’s files.\n\nOpen Setup again the usual way, without “Run as administrator” or “Run as different user”.";
                }
            }
            catch (Exception)
            {
                // An account Windows can't look up is not a reason to stop.
                return null;
            }
        }

        private const int WtsUserName = 5;
        private const int WtsDomainName = 7;

        // Text about this program's own Windows session.
        private static string SessionText(int infoClass)
        {
            IntPtr buffer;
            int bytes;
            if (!WTSQuerySessionInformation(IntPtr.Zero, -1, infoClass, out buffer, out bytes))
            {
                return null;
            }
            try
            {
                return Marshal.PtrToStringUni(buffer);
            }
            finally
            {
                WTSFreeMemory(buffer);
            }
        }

        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, EntryPoint = "WTSQuerySessionInformationW")]
        private static extern bool WTSQuerySessionInformation(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);

        [DllImport("wtsapi32.dll")]
        private static extern void WTSFreeMemory(IntPtr memory);

        private static void Bring(SetupWindow target)
        {
            if (target.WindowState == WindowState.Minimized)
            {
                target.WindowState = WindowState.Normal;
            }
            target.Activate();
        }

        // The application icon, which is also embedded in the program's resources for Explorer: decoded for the window and for
        // the plain native screens. A missing or unreadable icon only means the default one.
        private static ImageSource LoadIcon()
        {
            try
            {
                using (Stream resource = Assembly.GetExecutingAssembly().GetManifestResourceStream(IconResource))
                {
                    if (resource == null)
                    {
                        return null;
                    }
                    BitmapDecoder decoder = BitmapDecoder.Create(resource, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
                    BitmapFrame best = null;
                    foreach (BitmapFrame frame in decoder.Frames)
                    {
                        if (best == null || frame.PixelWidth > best.PixelWidth)
                        {
                            best = frame;
                        }
                    }
                    if (best != null)
                    {
                        best.Freeze();
                    }
                    return best;
                }
            }
            catch (Exception)
            {
                return null;
            }
        }

        public static string ProductVersion()
        {
            object[] attributes = Assembly.GetExecutingAssembly()
                .GetCustomAttributes(typeof(AssemblyInformationalVersionAttribute), false);
            if (attributes.Length > 0)
            {
                return ((AssemblyInformationalVersionAttribute)attributes[0]).InformationalVersion;
            }
            return Assembly.GetExecutingAssembly().GetName().Version.ToString();
        }

        private static void ShowError(string headline, string detail)
        {
            try
            {
                MessageBox.Show(
                    headline + "\n\n" + detail + "\n\nNothing was installed. A log of what happened is at " + SetupLog.FilePath + ".",
                    "Rewindle Setup",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
            }
            catch (Exception)
            {
            }
        }

        private static void OnDispatcherUnhandledException(object sender, DispatcherUnhandledExceptionEventArgs args)
        {
            SetupLog.Write("Unhandled error on the UI thread", args.Exception);
            args.Handled = true;
            ShowError("Rewindle Setup ran into a problem and has to close.", args.Exception.Message);
            Application.Current.Shutdown(1);
        }

        private static void OnUnhandledException(object sender, UnhandledExceptionEventArgs args)
        {
            SetupLog.Write("Unhandled error", args.ExceptionObject as Exception);
        }
    }
}
