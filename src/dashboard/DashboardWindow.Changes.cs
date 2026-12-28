using System;
using System.Globalization;
using System.Text;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;

namespace ResticBackuper.Dashboard
{
    public partial class DashboardWindow
    {
        // "See what changed", offered beside the confirmation of unusual changes (Manage-Restore.ps1 show_changes). It only
        // reads. It runs in a restore approval session of its own, so Windows asks once, as for Restore. The manager holds the
        // run lock meanwhile, so it holds back what a confirmation holds back (anomalyReviewInProgress). Nothing it does, or
        // fails to do, changes whether the changes can be confirmed.
        // Far longer than a search's: the manager may hold the run lock for 330 seconds, after the time it takes to answer the
        // Windows permission prompt. A backup that finds the lock held is not delayed: it does not run.
        private static readonly TimeSpan ChangeComparisonBackupDueWindow = TimeSpan.FromMinutes(8);
        private Button seeChangesButton;
        private bool changeComparisonInProgress;
        private RestoreSessionHost changeComparisonSession;

        private void UpdateSeeChangesButton(TelemetrySnapshot snapshot, bool conflict)
        {
            if (seeChangesButton == null)
            {
                return;
            }
            bool offered = snapshot != null && snapshot.NeedsAnomalyReview &&
                !string.IsNullOrEmpty(snapshot.ReviewBeforeSnapshotId) && currentSourceConfiguration != null &&
                RestoreSessionCapability.SupportsChanges(EngineProfile.Current, currentSourceConfiguration.InstallRoot);
            bool busy = conflict || anomalyReviewInProgress || restoreFlowOpen || BackupRequestPending();
            // As for Restore, the restore tool refuses while a key change is unfinished.
            bool keysUnfinished = pendingChange == PendingChangeKind.Keys;
            // It holds the run lock while it compares, so it does not start when a backup is due before it could finish.
            bool backupDue = offered && !busy && !keysUnfinished && RestoreFlowBackupDueSoon(ChangeComparisonBackupDueWindow);
            string label = changeComparisonInProgress ? "Comparing backups..." : "See what changed";
            string help = changeComparisonInProgress
                ? "Answer the Windows permission prompt, then wait while the two backups are compared."
                : busy
                    ? "Wait for the current backup or settings change to finish first."
                    : keysUnfinished
                    ? PendingChangeBlockedReason()
                    : backupDue
                        ? "A scheduled backup is due soon. Try again after it finishes."
                        : "Lists what was added, changed and removed since the backup before these changes. It only reads your backups. Windows will ask for your permission.";
            seeChangesButton.Visibility = offered || changeComparisonInProgress ? Visibility.Visible : Visibility.Collapsed;
            seeChangesButton.Content = label;
            seeChangesButton.IsEnabled = offered && !busy && !keysUnfinished && !backupDue;
            seeChangesButton.ToolTip = help;
            seeChangesButton.Foreground = seeChangesButton.IsEnabled ? PrimaryText : MutedText;
            AutomationProperties.SetName(seeChangesButton, label);
            AutomationProperties.SetHelpText(seeChangesButton, help);
            AutomationProperties.SetItemStatus(seeChangesButton, help);
        }

        private async void OnSeeChangesClick(object sender, RoutedEventArgs args)
        {
            TelemetrySnapshot snapshot = lastSnapshot;
            SourceConfiguration configuration = currentSourceConfiguration;
            UpdateAnomalyReviewButton(snapshot);
            if (snapshot == null || configuration == null || seeChangesButton == null || !seeChangesButton.IsEnabled)
            {
                return;
            }

            string snapshotId = snapshot.ReviewSnapshotId;
            RestoreSessionHost session = new RestoreSessionHost(RestoreSessionHost.LaunchElevated);
            changeComparisonSession = session;
            changeComparisonInProgress = true;
            anomalyReviewInProgress = true;
            UpdateSourceButtons();
            UpdateRestoreReadiness();
            PublishWebPresentationState();
            RestoreManagerResult result;
            try
            {
                result = await Task.Run(delegate
                {
                    return RestoreManagerLauncher.ShowChanges(configuration, session, snapshotId, null);
                });
            }
            catch (Exception error)
            {
                result = RestoreManagerResult.Failure(RestoreManagerLauncher.Sanitize(error.Message), -1);
            }
            finally
            {
                session.Close();
                changeComparisonSession = null;
                changeComparisonInProgress = false;
                anomalyReviewInProgress = false;
            }

            RefreshDashboard();
            UpdateSourceButtons();
            UpdateRestoreReadiness();
            PublishWebPresentationState();
            // The answer may arrive while Rewindle is in the tray; it was asked for, so the window comes back with it.
            if (!IsVisible)
            {
                ShowDashboard();
            }
            if (result.UserCancelled)
            {
                MessageBox.Show(
                    this,
                    "You didn't allow the Windows permission prompt, so nothing was compared. You can still confirm these changes.",
                    "Not compared",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
            }
            else if (!result.Succeeded || result.Changes == null)
            {
                MessageBox.Show(
                    this,
                    "Rewindle couldn't compare the two backups.\n\n" + result.ErrorMessage + "\n\nYou can still confirm these changes.",
                    "Not compared",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
            else
            {
                Window summary = BuildChangeSummaryWindow(result.Changes, themeResolution.Palette);
                summary.Owner = this;
                summary.ShowDialog();
            }
        }

        private static Window BuildChangeSummaryWindow(ChangeSummary changes, DashboardThemePalette palette)
        {
            Window window = new Window
            {
                Title = "What changed",
                Width = 820,
                Height = 620,
                MinWidth = 520,
                MinHeight = 400,
                WindowStartupLocation = WindowStartupLocation.CenterOwner,
                ShowInTaskbar = false
            };
            DashboardVisualStyle.ApplyWindow(window, palette);

            DockPanel root = new DockPanel { Margin = new Thickness(22) };
            Button close = new Button
            {
                Content = "Close",
                IsCancel = true,
                IsDefault = true,
                MinWidth = 96,
                MinHeight = 36,
                HorizontalAlignment = HorizontalAlignment.Right,
                Margin = new Thickness(0, 14, 0, 0)
            };
            DashboardVisualStyle.StylePrimaryButton(close, palette);
            DashboardVisualStyle.ApplyFocusOutline(close, palette.Focus);
            close.Click += delegate { window.Close(); };
            DockPanel.SetDock(close, Dock.Bottom);
            root.Children.Add(close);

            // Outside the scrolling box, so what to do next is in view however long the list is.
            TextBlock next = new TextBlock
            {
                Text = "This only looked at your backups. If these changes are yours, choose Confirm these changes. If they aren't, " +
                    "restore your files from the backup made before them, on the Restore page.",
                Foreground = palette.TextSecondary,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 10, 0, 0)
            };
            DockPanel.SetDock(next, Dock.Bottom);
            root.Children.Add(next);

            TextBlock heading = new TextBlock
            {
                Text = DescribeChangeTotals(changes),
                FontSize = 15,
                FontWeight = FontWeights.SemiBold,
                Foreground = palette.TextPrimary,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 0, 0, 10)
            };
            DockPanel.SetDock(heading, Dock.Top);
            root.Children.Add(heading);

            // One read-only box: it scrolls, its paths can be copied, and a screen reader reads it through.
            TextBox details = new TextBox
            {
                Text = DescribeChanges(changes),
                IsReadOnly = true,
                IsReadOnlyCaretVisible = true,
                AcceptsReturn = true,
                TextWrapping = TextWrapping.Wrap,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Background = palette.SurfaceSoft,
                Foreground = palette.TextPrimary,
                BorderBrush = palette.Border,
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10)
            };
            AutomationProperties.SetName(details, "What changed, by folder, with examples");
            root.Children.Add(details);

            window.Content = root;
            DashboardVisualStyle.FitToWorkArea(window);
            DashboardVisualStyle.ApplyDialogEntrance(window);
            return window;
        }

        private static string DescribeChangeTotals(ChangeSummary changes)
        {
            string when = changes.FromUtc.HasValue
                ? "Since the backup of " + changes.FromUtc.Value.ToLocalTime().ToString("ddd, d MMM HH:mm", CultureInfo.CurrentCulture)
                : "Since the backup before these changes";
            return when + ": " + DescribeChangeCounts(changes.Total) + (changes.Complete ? "." : ", at least.");
        }

        private static string DescribeChangeCounts(ChangedFolder counts)
        {
            return counts.Removed.ToString("N0", CultureInfo.CurrentCulture) + " removed, " +
                counts.Changed.ToString("N0", CultureInfo.CurrentCulture) + " changed, " +
                counts.Added.ToString("N0", CultureInfo.CurrentCulture) + " added";
        }

        private static string DescribeChanges(ChangeSummary changes)
        {
            StringBuilder text = new StringBuilder();
            if (!changes.Complete)
            {
                text.AppendLine("Comparing took too long, so these counts cover only the part Rewindle had compared by then.");
                text.AppendLine();
            }
            if (changes.Folders.Count == 0)
            {
                // Cut short, restic may not have reached the changes yet, which is not the same as there being none.
                text.AppendLine(changes.Complete
                    ? "No files were added, changed or removed."
                    : "It had not reached any added, changed or removed files.");
            }
            else
            {
                text.AppendLine("BY FOLDER");
                foreach (ChangedFolder folder in changes.Folders)
                {
                    text.AppendLine(folder.Path);
                    text.AppendLine("      " + DescribeChangeCounts(folder));
                }
                if (changes.MoreFolders > 0)
                {
                    text.AppendLine("...and " + changes.MoreFolders.ToString("N0", CultureInfo.CurrentCulture) +
                        " more folders with fewer changes.");
                }
                AppendExampleFiles(text, "FILES REMOVED", changes.RemovedFiles, changes.Total.Removed);
                AppendExampleFiles(text, "FILES CHANGED", changes.ChangedFiles, changes.Total.Changed);
                AppendExampleFiles(text, "FILES ADDED", changes.AddedFiles, changes.Total.Added);
            }
            return text.ToString().TrimEnd();
        }

        private static void AppendExampleFiles(StringBuilder text, string heading, System.Collections.Generic.IList<string> files, long total)
        {
            if (files.Count == 0)
            {
                return;
            }
            text.AppendLine();
            text.AppendLine(total > files.Count
                ? heading + " (the first " + files.Count.ToString(CultureInfo.CurrentCulture) + " of " +
                    total.ToString("N0", CultureInfo.CurrentCulture) + ")"
                : heading);
            foreach (string file in files)
            {
                text.AppendLine(file);
            }
        }
    }
}
