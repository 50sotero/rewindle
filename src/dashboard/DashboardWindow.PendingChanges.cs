using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;

namespace ResticBackuper.Dashboard
{
    // A folder change or a key change that stopped part-way leaves its journal in the protected state folder, and the backup
    // program starts no backup until it is dealt with. Only its presence is read here; the elevated tools check the rest.
    public sealed partial class DashboardWindow
    {
        private const string FolderChangeJournalName = "source-update.journal.json";
        private const string KeyChangeJournalName = "credential-rotation.journal.json";

        private PendingChangeKind pendingChange = PendingChangeKind.None;
        private bool folderRepairInProgress;
        // The window that resumes a key change is open: what it is doing must not read as unfinished behind it.
        private bool recoveryReadinessOpen;
        private Border pendingChangeCard;
        private TextBlock pendingChangeTitle;
        private TextBlock pendingChangeDetail;
        private Button repairFolderChangeButton;

        private void RefreshPendingChange()
        {
            PendingChangeKind found = !EngineProfile.Current.RepairsStoppedChanges
                ? PendingChangeKind.None
                : File.Exists(Path.Combine(options.StateDirectory, FolderChangeJournalName))
                    ? PendingChangeKind.Folders
                    : File.Exists(Path.Combine(options.StateDirectory, KeyChangeJournalName))
                        ? PendingChangeKind.Keys
                        : PendingChangeKind.None;
            if (found != pendingChange)
            {
                pendingChange = found;
                UpdateSourceButtons();
                UpdateRestoreReadiness();
            }
            UpdatePendingChangeCard();
        }

        // Nothing is shown while the change is still being made: the journal is there for as long as that takes.
        private PendingChangeKind ShownPendingChange()
        {
            if ((sourceOperationInProgress && !folderRepairInProgress) || recoveryReadinessOpen ||
                RepositoryRecoveryBlocksMutations())
            {
                return PendingChangeKind.None;
            }
            return pendingChange;
        }

        // A change that stopped part-way, which starts no backup until it is repaired: the tray says so and carries its mark.
        private bool BackupsPausedForRepair()
        {
            return ShownPendingChange() != PendingChangeKind.None ||
                (!repositoryRecoveryInProgress && repositoryRecoveryStatus != null && repositoryRecoveryStatus.Exists &&
                    !repositoryRecoveryStatus.IsMoveRunning);
        }

        private static string PendingChangeTitle(PendingChangeKind kind)
        {
            return kind == PendingChangeKind.Folders
                ? "Backups are paused: a folder change didn\u2019t finish"
                : "Backups are paused: a key change didn\u2019t finish";
        }

        private string PendingChangeDetail(PendingChangeKind kind)
        {
            // Both repairs look for the backups where the change left them, so a drive that got a new letter needs its old one.
            if (!string.IsNullOrEmpty(repositoryOldDriveLetter))
            {
                return "Your backup drive has a new letter. In Windows Disk Management, give it the letter " +
                    repositoryOldDriveLetter + " again, then " + (kind == PendingChangeKind.Folders
                        ? "choose Repair interrupted folder change."
                        : "open Recovery readiness and choose Resume key rotation.");
            }
            return kind == PendingChangeKind.Folders
                ? "Choose Repair interrupted folder change. Rewindle puts your folder list back as it was before that " +
                    "change. Your files and backups aren\u2019t touched."
                : "Open Recovery readiness and choose Resume key rotation. Your backups and current keys are kept.";
        }

        // Why another protected action waits, or an empty string.
        private string PendingChangeBlockedReason()
        {
            switch (pendingChange)
            {
                case PendingChangeKind.Folders:
                    return "Repair the interrupted folder change first.";
                case PendingChangeKind.Keys:
                    return "A key change didn\u2019t finish. Resume it in Recovery readiness first.";
                default:
                    return string.Empty;
            }
        }

        private UIElement BuildPendingChangeCard()
        {
            Border card = CreateCard();
            card.Padding = new Thickness(18, 14, 18, 14);
            card.Margin = new Thickness(0, 0, 0, 12);
            card.BorderBrush = Rose;
            card.Visibility = Visibility.Collapsed;
            AutomationProperties.SetAutomationId(card, "ProtectionPendingChangeCard");
            StackPanel content = new StackPanel();

            pendingChangeTitle = new TextBlock();
            pendingChangeTitle.FontSize = 16;
            pendingChangeTitle.FontWeight = FontWeights.SemiBold;
            pendingChangeTitle.Foreground = PrimaryText;
            pendingChangeTitle.TextWrapping = TextWrapping.Wrap;
            content.Children.Add(pendingChangeTitle);

            pendingChangeDetail = new TextBlock();
            pendingChangeDetail.FontSize = 12;
            pendingChangeDetail.Foreground = MutedText;
            pendingChangeDetail.Margin = new Thickness(0, 4, 0, 0);
            pendingChangeDetail.TextWrapping = TextWrapping.Wrap;
            AutomationProperties.SetLiveSetting(pendingChangeDetail, AutomationLiveSetting.Assertive);
            content.Children.Add(pendingChangeDetail);

            repairFolderChangeButton = CreateButton("Repair interrupted folder change");
            repairFolderChangeButton.MinHeight = 38;
            repairFolderChangeButton.Margin = new Thickness(0, 10, 0, 0);
            repairFolderChangeButton.HorizontalAlignment = HorizontalAlignment.Left;
            repairFolderChangeButton.Click += OnRepairFolderChangeClick;
            AutomationProperties.SetAutomationId(repairFolderChangeButton, "ProtectionRepairFolderChangeButton");
            content.Children.Add(repairFolderChangeButton);

            card.Child = content;
            pendingChangeCard = card;
            return card;
        }

        private void UpdatePendingChangeCard()
        {
            if (pendingChangeCard == null)
            {
                return;
            }
            PendingChangeKind shown = ShownPendingChange();
            pendingChangeCard.Visibility = shown == PendingChangeKind.None ? Visibility.Collapsed : Visibility.Visible;
            if (shown != PendingChangeKind.None)
            {
                pendingChangeTitle.Text = PendingChangeTitle(shown);
                pendingChangeDetail.Text = PendingChangeDetail(shown);
            }
            bool busy = sourceOperationInProgress || BackupBlocksSourceChanges();
            bool managerAvailable = currentSourceConfiguration != null && File.Exists(currentSourceConfiguration.ManagerPath);
            repairFolderChangeButton.Visibility =
                shown == PendingChangeKind.Folders ? Visibility.Visible : Visibility.Collapsed;
            repairFolderChangeButton.IsEnabled =
                shown == PendingChangeKind.Folders && !busy && !previewEnabled && managerAvailable;
            repairFolderChangeButton.ToolTip = folderRepairInProgress
                ? "Repairing the interrupted folder change\u2026"
                : previewEnabled
                    ? "Stop the animation preview first."
                    : !managerAvailable
                        ? "Folder management is unavailable because the protected manager is missing."
                        : busy
                            ? "Wait for the current backup or protected operation to finish."
                            : "Windows will ask for your permission.";
        }

        // A failed run's record asks for what it was waiting for. Once that has been done, only backing up is left to do.
        private void SettleFailureDetail(TelemetrySnapshot snapshot)
        {
            if (snapshot == null || !snapshot.IsFailure)
            {
                return;
            }
            if ((snapshot.FailureCode == "unfinished_change" || snapshot.FailureCode == "unfinished_folder_change") &&
                !UnfinishedChangeRecorded())
            {
                snapshot.StatusDetail = "The last backup couldn\u2019t start because an earlier change hadn\u2019t finished. " +
                    "It is no longer waiting. Choose Back up now.";
            }
            else if (snapshot.FailureCode == "source_volume_mismatch" && EveryFolderIsOnItsDrive())
            {
                snapshot.StatusDetail = "The last backup stopped because a protected folder was on another drive than " +
                    "Rewindle expected. That has been put right. Choose Back up now.";
            }
        }

        // Every unfinished protected change keeps a *.journal.json in the state folder. A folder that can't be read counts.
        private bool UnfinishedChangeRecorded()
        {
            try
            {
                return Directory.EnumerateFiles(options.StateDirectory, "*.journal.json").Any();
            }
            catch (IOException)
            {
                return true;
            }
            catch (UnauthorizedAccessException)
            {
                return true;
            }
        }

        // From what the folder list last probed off the window's thread; a folder not probed yet or not there is not settled.
        private bool EveryFolderIsOnItsDrive()
        {
            return currentSourceConfiguration != null && currentSourceConfiguration.Sources.All(delegate(BackupSourceView source)
            {
                bool exists;
                string serial;
                return webSourceExistence.TryGetValue(source.SourcePath, out exists) && exists &&
                    webSourceDriveSerial.TryGetValue(source.SourcePath, out serial) &&
                    string.Equals(serial, source.ExpectedVolumeSerial, StringComparison.OrdinalIgnoreCase);
            });
        }

        // The hero says it too, and the web page takes its title from the hero.
        private void ApplyPendingChangePrimaryStatus(TelemetrySnapshot snapshot)
        {
            PendingChangeKind shown = ShownPendingChange();
            if (shown == PendingChangeKind.None || (snapshot != null && snapshot.IsActive))
            {
                return;
            }
            heroTitle.Text = PendingChangeTitle(shown);
            heroDetail.Text = PendingChangeDetail(shown);
            etaTitle.Text = "Backups";
            etaValue.Text = "Paused";
            etaHint.Text = "No backup can start until this is finished.";
            SetBadge("BACKUPS PAUSED", Rose, BrushFrom("#3B1D2A"));
            statusBadge.Visibility = Visibility.Visible;
            StopStatusPulse();
        }

        private Dictionary<string, object> BuildWebPendingChangeState()
        {
            PendingChangeKind shown = ShownPendingChange();
            if (shown == PendingChangeKind.None)
            {
                return null;
            }
            Dictionary<string, object> change = new Dictionary<string, object>();
            change["kind"] = shown == PendingChangeKind.Folders ? "folders" : "keys";
            change["title"] = PendingChangeTitle(shown);
            change["detail"] = PendingChangeDetail(shown);
            change["busy"] = folderRepairInProgress;
            return change;
        }

        private async void OnRepairFolderChangeClick(object sender, RoutedEventArgs args)
        {
            RefreshPendingChange();
            if (pendingChange != PendingChangeKind.Folders || previewEnabled || sourceOperationInProgress ||
                BackupBlocksSourceChanges())
            {
                return;
            }
            MessageBoxResult confirmation = MessageBox.Show(
                this,
                "Put your folder list back as it was before the change that stopped part-way?\n\n" +
                    "Windows will ask for your permission. Your files and backups aren\u2019t touched.",
                "Repair interrupted folder change",
                MessageBoxButton.YesNo,
                MessageBoxImage.Question,
                MessageBoxResult.No);
            if (confirmation != MessageBoxResult.Yes || sourceOperationInProgress || previewEnabled ||
                BackupBlocksSourceChanges())
            {
                return;
            }

            SourceConfiguration configuration = currentSourceConfiguration;
            sourceOperationInProgress = true;
            folderRepairInProgress = true;
            SetSourceNotice("Waiting for you to answer the Windows permission prompt...", BlueText, 600);
            UpdateSourceButtons();
            SourceManagerResult result;
            try
            {
                result = await Task.Run(delegate
                {
                    return SourceManagerLauncher.Run(configuration, "Recover", null);
                });
            }
            catch (Exception error)
            {
                result = SourceManagerResult.Failure(error.Message, -1);
            }
            finally
            {
                sourceOperationInProgress = false;
                folderRepairInProgress = false;
            }

            RefreshSources(false);
            RefreshDashboard();
            UpdateSourceButtons();
            if (result.UserCancelled)
            {
                SetSourceNotice("You didn\u2019t allow the change in the Windows permission prompt. Nothing was changed.", Amber, 12);
            }
            else if (!result.Succeeded && result.OutcomeUnknown &&
                !File.Exists(Path.Combine(options.StateDirectory, FolderChangeJournalName)))
            {
                // The tool's answer couldn't be used, but the record of the unfinished change is gone: only a repair that went
                // through removes it.
                SetSourceNotice(
                    "Backups can run again. Rewindle couldn\u2019t read what the repair put back, so check the folder list.",
                    Amber,
                    30);
            }
            else if (!result.Succeeded)
            {
                SetSourceNotice("The interrupted folder change couldn\u2019t be repaired.", Amber, 12);
                MessageBox.Show(
                    this,
                    "The interrupted folder change couldn\u2019t be repaired. Backups stay paused.\n\n" + result.ErrorMessage,
                    "Repair unsuccessful",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
            }
            else
            {
                string undone = string.Empty;
                if (result.NotAdded.Count > 0)
                {
                    undone += " Not added: " + string.Join(", ", result.NotAdded.ToArray()) + ".";
                }
                if (result.NotRemoved.Count > 0)
                {
                    undone += " Not removed: " + string.Join(", ", result.NotRemoved.ToArray()) + ".";
                }
                if (result.NotLeftOut.Count > 0)
                {
                    undone += " Not left out: " + string.Join(", ", result.NotLeftOut.ToArray()) + ".";
                }
                if (result.NotIncluded.Count > 0)
                {
                    undone += " Not included again: " + string.Join(", ", result.NotIncluded.ToArray()) + ".";
                }
                SetSourceNotice(
                    "Your folder list is as it was, and backups can run again." + undone +
                        (undone.Length > 0 ? " Make that change again if you still want it." : string.Empty),
                    BlueText,
                    30);
            }
        }
    }
}
