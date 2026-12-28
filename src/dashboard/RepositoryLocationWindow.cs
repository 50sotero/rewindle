using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;

namespace ResticBackuper.Dashboard
{
    internal enum RepositoryLocationStage
    {
        Selecting,
        Reviewing,
        WaitingForApproval,
        Checking,
        Copying,
        Verifying,
        Activating,
        Complete,
        Failed
    }

    internal sealed class RepositoryLocationWindow : Window
    {
        // The steps of a relocation, in the order they happen. Failed is not one of them: a failure marks the step it
        // stopped on.
        private static readonly RepositoryLocationStage[] StageOrder =
        {
            RepositoryLocationStage.Selecting,
            RepositoryLocationStage.Reviewing,
            RepositoryLocationStage.WaitingForApproval,
            RepositoryLocationStage.Checking,
            RepositoryLocationStage.Copying,
            RepositoryLocationStage.Verifying,
            RepositoryLocationStage.Activating,
            RepositoryLocationStage.Complete
        };

        private readonly SourceConfiguration configuration;
        private readonly DashboardThemePalette palette;
        private readonly IDictionary<RepositoryLocationStage, TextBlock> stageItems =
            new Dictionary<RepositoryLocationStage, TextBlock>();
        private TextBlock stageBadge;
        private TextBlock headline;
        private TextBlock detail;
        private TextBlock currentPathValue;
        private TextBlock newPathValue;
        private TextBlock capacityValue;
        private TextBlock progressMetrics;
        private TextBlock closeNotice;
        private TextBlock safetyText;
        private ProgressBar progressBar;
        private Button chooseButton;
        private Button primaryButton;
        private Button closeButton;
        private string selectedRepository;
        private bool operationStarted;
        private int estimateGeneration;
        // The folder chosen is the current backup folder, on the same drive under a new letter: nothing is copied.
        private bool reconnecting;
        private RepositoryLocationStage? animatedStage;
        // The last step that was not a failure, which is the one a failure is drawn on.
        private RepositoryLocationStage lastProgressStage = RepositoryLocationStage.Selecting;

        internal bool RepositoryChanged { get; private set; }

        internal bool Reconnected { get; private set; }

        // The only folder the protected manager accepts for backups kept in Google Drive for desktop.
        private const string MyDriveRoot = @"G:\My Drive";

        private const string CopySafetyText =
            "Your backups are copied, checked, and only then used. " +
            "The current location is kept as it is. This does not start a backup.";

        private const string ReconnectSafetyText =
            "Nothing is copied. Rewindle checks that this is your backup folder, then uses it. " +
            "This does not start a backup.";

        internal RepositoryLocationWindow(
            SourceConfiguration configuration,
            DashboardThemePalette palette)
        {
            if (configuration == null)
            {
                throw new ArgumentNullException("configuration");
            }
            if (palette == null)
            {
                throw new ArgumentNullException("palette");
            }
            this.configuration = configuration;
            this.palette = palette;

            Title = "Change backup location";
            Width = 780;
            Height = 640;
            MinWidth = 680;
            // The review card scrolls and the step list fits in this height, so the window can be much shorter than it was.
            MinHeight = 460;
            WindowStartupLocation = WindowStartupLocation.CenterOwner;
            ResizeMode = ResizeMode.CanResize;
            // Owned and modal, like the schedule editor: the dashboard's own taskbar button brings both back to the front.
            ShowInTaskbar = false;
            DashboardVisualStyle.ApplyWindow(this, palette);
            Content = BuildContent();
            DashboardVisualStyle.FitToWorkArea(this);
            DashboardVisualStyle.ApplyDialogEntrance(this);
            Loaded += delegate
            {
                Dispatcher.BeginInvoke(
                    new Action(delegate
                    {
                        if (chooseButton != null && chooseButton.IsEnabled)
                        {
                            chooseButton.Focus();
                        }
                    }),
                    DispatcherPriority.Input);
            };
            Closing += delegate(object sender, System.ComponentModel.CancelEventArgs args)
            {
                if (operationStarted)
                {
                    // The copy cannot be stopped part-way, so the window stays, and now says why.
                    args.Cancel = true;
                    ShowCloseNotice();
                }
            };
            PreviewKeyDown += delegate(object sender, System.Windows.Input.KeyEventArgs args)
            {
                if (operationStarted && args.Key == System.Windows.Input.Key.Escape)
                {
                    args.Handled = true;
                    ShowCloseNotice();
                }
            };
            AutomationProperties.SetName(this, "Change backup location");
        }

        private UIElement BuildContent()
        {
            Grid shell = new Grid();
            shell.Margin = new Thickness(24);
            shell.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            shell.RowDefinitions.Add(new RowDefinition { Height = new GridLength(18) });
            shell.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            shell.RowDefinitions.Add(new RowDefinition { Height = new GridLength(16) });
            shell.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            StackPanel heading = new StackPanel();
            stageBadge = new TextBlock();
            stageBadge.Text = "SELECTING";
            stageBadge.FontSize = 11;
            stageBadge.FontWeight = FontWeights.Bold;
            stageBadge.Foreground = palette.AccentInk;
            heading.Children.Add(stageBadge);
            headline = new TextBlock();
            headline.Text = "Choose where future backups are stored";
            headline.FontSize = 24;
            headline.FontWeight = FontWeights.SemiBold;
            headline.Foreground = palette.TextPrimary;
            headline.Margin = new Thickness(0, 5, 0, 0);
            heading.Children.Add(headline);
            detail = new TextBlock();
            detail.Text = "Select a folder, then review the copy before Windows asks for approval.";
            detail.FontSize = 13;
            detail.Foreground = palette.TextSecondary;
            detail.Margin = new Thickness(0, 5, 0, 0);
            detail.TextWrapping = TextWrapping.Wrap;
            AutomationProperties.SetLiveSetting(detail, AutomationLiveSetting.Polite);
            heading.Children.Add(detail);
            shell.Children.Add(heading);

            Grid body = new Grid();
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(190) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Grid.SetRow(body, 2);
            shell.Children.Add(body);

            Border stageCard = CreateCard();
            stageCard.Padding = new Thickness(16, 15, 16, 15);
            StackPanel stages = new StackPanel();
            AddStage(stages, RepositoryLocationStage.Selecting, "Selecting");
            AddStage(stages, RepositoryLocationStage.Reviewing, "Reviewing");
            AddStage(stages, RepositoryLocationStage.WaitingForApproval, "Waiting for approval");
            AddStage(stages, RepositoryLocationStage.Checking, "Checking");
            AddStage(stages, RepositoryLocationStage.Copying, "Copying");
            AddStage(stages, RepositoryLocationStage.Verifying, "Verifying");
            AddStage(stages, RepositoryLocationStage.Activating, "Activating");
            AddStage(stages, RepositoryLocationStage.Complete, "Complete");
            stageCard.Child = stages;
            body.Children.Add(stageCard);

            Border reviewCard = CreateCard();
            reviewCard.Padding = new Thickness(18, 16, 18, 16);
            Grid.SetColumn(reviewCard, 2);
            StackPanel review = new StackPanel();
            // The card scrolls instead of clipping when a long path, the capacity line and the progress block do not all
            // fit, which is what lets the window be short.
            ScrollViewer reviewScroll = new ScrollViewer();
            reviewScroll.VerticalScrollBarVisibility = ScrollBarVisibility.Auto;
            reviewScroll.HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled;
            reviewScroll.Content = review;
            review.Children.Add(BuildPathField("Current location", configuration.RepositoryPath, out currentPathValue));
            FrameworkElement newField = BuildPathField("New location", "No folder selected", out newPathValue);
            newField.Margin = new Thickness(0, 14, 0, 0);
            review.Children.Add(newField);

            capacityValue = new TextBlock();
            capacityValue.Text = "Storage estimate appears after you choose a folder.";
            capacityValue.FontSize = 12;
            capacityValue.Foreground = palette.TextSecondary;
            capacityValue.TextWrapping = TextWrapping.Wrap;
            capacityValue.Margin = new Thickness(0, 14, 0, 0);
            AutomationProperties.SetLiveSetting(capacityValue, AutomationLiveSetting.Polite);
            review.Children.Add(capacityValue);

            Border safety = new Border();
            safety.Background = palette.SafetyBackground;
            safety.BorderBrush = palette.SafetyBorder;
            safety.BorderThickness = new Thickness(1);
            safety.CornerRadius = new CornerRadius(8);
            safety.Padding = new Thickness(12, 10, 12, 10);
            safety.Margin = new Thickness(0, 16, 0, 0);
            safetyText = new TextBlock();
            safetyText.Text = CopySafetyText;
            safetyText.FontSize = 12;
            safetyText.Foreground = palette.SafetyText;
            safetyText.TextWrapping = TextWrapping.Wrap;
            safety.Child = safetyText;
            review.Children.Add(safety);

            progressBar = new ProgressBar();
            progressBar.Height = 8;
            progressBar.Minimum = 0;
            progressBar.Maximum = 100;
            progressBar.Value = 0;
            // The palette's accent on the palette's track, as in the readiness and restore windows; without them the
            // stock Windows green bar on a light grey track shows through for the longest operation in the app.
            progressBar.Foreground = palette.AccentPrimary;
            progressBar.Background = palette.ProgressTrack;
            progressBar.Visibility = Visibility.Collapsed;
            progressBar.Margin = new Thickness(0, 18, 0, 0);
            AutomationProperties.SetName(progressBar, "Backup location change progress");
            AutomationProperties.SetHelpText(
                progressBar,
                "Progress for the protected copy, verification, and activation steps.");
            review.Children.Add(progressBar);
            progressMetrics = new TextBlock();
            progressMetrics.FontSize = 11;
            progressMetrics.Foreground = palette.TextSecondary;
            progressMetrics.Margin = new Thickness(0, 7, 0, 0);
            progressMetrics.TextWrapping = TextWrapping.Wrap;
            progressMetrics.Visibility = Visibility.Collapsed;
            AutomationProperties.SetLiveSetting(progressMetrics, AutomationLiveSetting.Polite);
            review.Children.Add(progressMetrics);

            // Shown only if someone tries to close the window while the copy runs, which would otherwise look like a dead
            // close button. It lives here rather than in the headline's detail, which carries the live progress messages.
            closeNotice = new TextBlock();
            closeNotice.Text = "Copying cannot be cancelled safely. Keep this window open until it finishes.";
            closeNotice.FontSize = 12;
            closeNotice.Foreground = palette.Warning;
            closeNotice.TextWrapping = TextWrapping.Wrap;
            closeNotice.Margin = new Thickness(0, 10, 0, 0);
            closeNotice.Visibility = Visibility.Collapsed;
            AutomationProperties.SetLiveSetting(closeNotice, AutomationLiveSetting.Assertive);
            review.Children.Add(closeNotice);
            reviewCard.Child = reviewScroll;
            body.Children.Add(reviewCard);

            Grid actions = new Grid();
            actions.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            actions.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            actions.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            actions.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            chooseButton = CreateButton("Choose a folder", false);
            chooseButton.Click += delegate { SelectDestination(); };
            AutomationProperties.SetAutomationId(chooseButton, "ChooseRepositoryFolderButton");
            AutomationProperties.SetHelpText(
                chooseButton,
                "Choose the folder that will hold your backups.");
            actions.Children.Add(chooseButton);

            closeButton = CreateButton("Cancel", false);
            closeButton.MinWidth = 86;
            closeButton.IsCancel = true;
            closeButton.Click += delegate { DialogResult = false; };
            Grid.SetColumn(closeButton, 2);
            actions.Children.Add(closeButton);

            primaryButton = CreateButton("Choose a folder first", true);
            primaryButton.MinWidth = 152;
            primaryButton.Margin = new Thickness(10, 0, 0, 0);
            primaryButton.IsEnabled = false;
            primaryButton.IsDefault = true;
            primaryButton.Click += OnPrimaryClick;
            AutomationProperties.SetAutomationId(primaryButton, "ConfirmRepositoryRelocationButton");
            AutomationProperties.SetHelpText(
                primaryButton,
                "Copy, check, and use the reviewed backup location. Windows approval is required.");
            Grid.SetColumn(primaryButton, 3);
            actions.Children.Add(primaryButton);
            Grid.SetRow(actions, 4);
            shell.Children.Add(actions);

            SetStage(RepositoryLocationStage.Selecting, null);
            return shell;
        }

        private FrameworkElement BuildPathField(
            string label,
            string value,
            out TextBlock valueBlock)
        {
            StackPanel field = new StackPanel();
            TextBlock caption = new TextBlock();
            caption.Text = label;
            caption.FontSize = 11;
            caption.FontWeight = FontWeights.SemiBold;
            caption.Foreground = palette.TextSecondary;
            field.Children.Add(caption);
            valueBlock = new TextBlock();
            valueBlock.Text = value;
            valueBlock.FontSize = 13;
            valueBlock.Foreground = palette.TextPrimary;
            valueBlock.TextWrapping = TextWrapping.Wrap;
            valueBlock.Margin = new Thickness(0, 3, 0, 0);
            AutomationProperties.SetName(valueBlock, label + " path");
            AutomationProperties.SetHelpText(
                valueBlock,
                "The full path is shown here so it can be reviewed before approval.");
            field.Children.Add(valueBlock);
            return field;
        }

        private void AddStage(Panel parent, RepositoryLocationStage stage, string label)
        {
            TextBlock item = new TextBlock();
            item.Tag = label;
            item.Text = "○  " + label;
            item.FontSize = 12;
            item.Foreground = palette.TextTertiary;
            item.Margin = new Thickness(0, stageItems.Count == 0 ? 0 : 7, 0, 0);
            stageItems[stage] = item;
            AutomationProperties.SetName(item, "Backup location change step " + StageLabel(stage));
            parent.Children.Add(item);
        }

        // The page's card radius (.surface), as the schedule and readiness dialogs draw theirs.
        private Border CreateCard()
        {
            return new Border
            {
                Background = palette.Surface,
                BorderBrush = palette.Border,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(14)
            };
        }

        // `primary` is the one button that does the work of the step (ink on the canvas, like the page's own); the others are quiet.
        private Button CreateButton(string label, bool primary)
        {
            Button button = new Button();
            button.Content = label;
            button.MinHeight = 38;
            button.Padding = new Thickness(14, 7, 14, 7);
            button.FontWeight = FontWeights.SemiBold;
            button.Cursor = System.Windows.Input.Cursors.Hand;
            ToolTipService.SetShowOnDisabled(button, true);
            if (primary)
            {
                DashboardVisualStyle.StylePrimaryButton(button, palette);
            }
            else
            {
                DashboardVisualStyle.StyleSecondaryButton(button, palette);
            }
            DashboardVisualStyle.ApplyFocusOutline(button, palette.Focus);
            AutomationProperties.SetName(button, label);
            return button;
        }

        // The accessible name follows the visible label, so a button that changes its words keeps a name that can be said.
        private static void SetButtonLabel(Button button, string label)
        {
            button.Content = label;
            AutomationProperties.SetName(button, label);
        }

        private void SelectDestination()
        {
            if (operationStarted)
            {
                return;
            }
            SetStage(
                RepositoryLocationStage.Selecting,
                "Select the folder that should hold your backups.");
            string picked;
            try
            {
                // The Windows folder picker the rest of the app uses, owned by this window. The old tree dialog was small, had no
                // address bar to paste a path into, and opened with no owner, so it could slip behind this window. What it
                // returns is only a suggestion: ReviewDestination canonicalizes it and refuses anything unsafe, and the protected
                // manager checks it again.
                picked = DashboardWindow.PickFolder(
                    new WindowInteropHelper(this).Handle,
                    "Choose the new backup location",
                    "Use this folder",
                    "Choose the folder for your backups");
            }
            catch (Exception error)
            {
                // A picker that could not open leaves an earlier choice as it was.
                SetStage(
                    string.IsNullOrWhiteSpace(selectedRepository)
                        ? RepositoryLocationStage.Selecting
                        : RepositoryLocationStage.Reviewing,
                    "The folder picker could not open. " + error.Message);
                detail.Foreground = palette.Danger;
                return;
            }
            if (string.IsNullOrWhiteSpace(picked))
            {
                if (string.IsNullOrWhiteSpace(selectedRepository))
                {
                    detail.Text = "No folder selected. Your backup location is unchanged.";
                }
                else
                {
                    SetStage(RepositoryLocationStage.Reviewing, "Review the selected location before approval.");
                }
                return;
            }
            ReviewDestination(picked);
        }

        private async void ReviewDestination(string value)
        {
            string canonical;
            try
            {
                canonical = RepositoryManagerLauncher.CanonicalizeRepository(value);
                string current = RepositoryManagerLauncher.CanonicalizeRepository(configuration.RepositoryPath);
                if (string.Equals(canonical, current, StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidOperationException("This is already your backup location.");
                }
                // In Google Drive the backups need a folder that does not exist yet, which the folder picker can't
                // give: a new one inside the chosen folder is proposed, and shown before anything happens.
                if (IsInMyDrive(canonical))
                {
                    canonical = ProposeDriveFolder(canonical);
                }
                if (Contains(current, canonical) || Contains(canonical, current))
                {
                    throw new InvalidOperationException(
                        "The new and current backup locations can't be inside each other. Choose a separate folder.");
                }
            }
            catch (Exception error)
            {
                RejectDestination(error.Message);
                return;
            }

            selectedRepository = canonical;
            SetButtonLabel(chooseButton, "Choose another folder");
            newPathValue.Text = selectedRepository;
            newPathValue.ToolTip = selectedRepository;
            // Figures left over from an earlier attempt do not describe this folder.
            progressMetrics.Visibility = Visibility.Collapsed;
            SetButtonLabel(primaryButton, "Checking storage…");
            primaryButton.IsEnabled = false;
            // The folder button stays available while the size is measured, which can take a while on a large repository.
            // Choosing again starts a new check, and the generation below makes this one's late answer count for nothing.
            reconnecting = false;
            safetyText.Text = CopySafetyText;
            SetStage(
                RepositoryLocationStage.Reviewing,
                "Review the new location. Nothing changes until you approve it.");
            int generation = ++estimateGeneration;
            capacityValue.Text = "Checking the folder and the space it needs…";
            capacityValue.Foreground = palette.TextSecondary;
            ShowEstimateProgress();
            string destination = canonical;
            StorageEstimate estimate = await Task.Run(delegate
            {
                return StorageEstimate.Measure(configuration, destination);
            });
            if (generation != estimateGeneration || operationStarted)
            {
                return;
            }
            HideEstimateProgress();
            if (estimate.Refusal != null)
            {
                RejectDestination(estimate.Refusal);
                return;
            }
            reconnecting = estimate.Reconnect;
            if (reconnecting)
            {
                safetyText.Text = ReconnectSafetyText;
                SetStage(
                    RepositoryLocationStage.Reviewing,
                    "This is your backup folder, on the same drive under a new letter.");
            }
            capacityValue.Text = estimate.DisplayText;
            capacityValue.Foreground = estimate.InsufficientSpace
                ? palette.Danger
                : palette.TextSecondary;
            SetButtonLabel(
                primaryButton,
                estimate.InsufficientSpace
                    ? "More space required"
                    : reconnecting ? "Use this folder" : "Copy and use this location");
            primaryButton.IsEnabled = !estimate.InsufficientSpace;
        }

        // A folder that cannot be used leaves nothing selected. The window stays on its first step with the reason in red,
        // instead of reading FAILED over the details of an earlier pick that no longer applies.
        private void RejectDestination(string reason)
        {
            // A size check still running for the earlier pick must not come back and enable the copy for it.
            estimateGeneration++;
            selectedRepository = null;
            reconnecting = false;
            safetyText.Text = CopySafetyText;
            newPathValue.Text = "No folder selected";
            newPathValue.ToolTip = null;
            capacityValue.Text = "Storage estimate appears after you choose a folder.";
            capacityValue.Foreground = palette.TextSecondary;
            progressMetrics.Visibility = Visibility.Collapsed;
            HideEstimateProgress();
            SetButtonLabel(chooseButton, "Choose a folder");
            SetButtonLabel(primaryButton, "Choose a folder first");
            primaryButton.IsEnabled = false;
            SetStage(
                RepositoryLocationStage.Selecting,
                string.IsNullOrWhiteSpace(reason)
                    ? "That folder cannot be used as the new backup location."
                    : reason);
            // SetStage colors the message for a stage that is going well; this one is a refusal.
            detail.Foreground = palette.Danger;
        }

        // The size of the repository is measured off the UI thread, so the window shows that it is working.
        private void ShowEstimateProgress()
        {
            if (operationStarted)
            {
                return;
            }
            AutomationProperties.SetName(progressBar, "Measuring your backups");
            progressBar.Visibility = Visibility.Visible;
            DashboardVisualStyle.SetBusy(progressBar, true);
        }

        private void HideEstimateProgress()
        {
            if (operationStarted)
            {
                return;
            }
            DashboardVisualStyle.SetBusy(progressBar, false);
            progressBar.Visibility = Visibility.Collapsed;
        }

        private void ShowCloseNotice()
        {
            // The review card scrolls, so the reason is brought into view; below the fold it would look like a dead close button.
            if (closeNotice.Visibility == Visibility.Visible)
            {
                closeNotice.BringIntoView();
                DashboardVisualStyle.Emphasize(closeNotice);
                return;
            }
            closeNotice.Visibility = Visibility.Visible;
            closeNotice.BringIntoView();
            DashboardVisualStyle.Reveal(
                closeNotice,
                TimeSpan.FromMilliseconds(160),
                TimeSpan.Zero,
                -3.0);
        }

        private async void OnPrimaryClick(object sender, RoutedEventArgs args)
        {
            if (operationStarted || string.IsNullOrWhiteSpace(selectedRepository))
            {
                return;
            }
            operationStarted = true;
            chooseButton.IsEnabled = false;
            primaryButton.IsEnabled = false;
            closeButton.IsEnabled = false;
            AutomationProperties.SetName(progressBar, "Backup location change progress");
            progressBar.Visibility = Visibility.Visible;
            DashboardVisualStyle.SetBusy(progressBar, true);
            DashboardVisualStyle.Reveal(
                progressBar,
                DashboardVisualStyle.DefaultDuration,
                TimeSpan.Zero,
                0.0);
            progressMetrics.Visibility = Visibility.Visible;
            progressMetrics.Text = "Waiting for Windows approval. No backup will start.";
            SetStage(
                RepositoryLocationStage.WaitingForApproval,
                reconnecting
                    ? "Approve the change in the Windows prompt."
                    : "Approve the protected copy of your backups in the Windows prompt.");

            RepositoryManagerResult result;
            try
            {
                result = await Task.Run(delegate
                {
                    return RepositoryManagerLauncher.Run(
                        configuration,
                        selectedRepository,
                        delegate
                        {
                            Dispatcher.BeginInvoke(
                                new Action(delegate
                                {
                                    SetStage(
                                        RepositoryLocationStage.Checking,
                                        reconnecting
                                            ? "Approval received. Checking your backup folder."
                                            : "Approval received. Checking your backups.");
                                    progressMetrics.Text = reconnecting ? "Checking your backup folder…" : "Checking your backups…";
                                }),
                                DispatcherPriority.Background);
                        },
                        delegate(RepositoryProgress progress)
                        {
                            Dispatcher.BeginInvoke(
                                new Action(delegate { ApplyProgress(progress); }),
                                DispatcherPriority.Background);
                        });
                });
            }
            catch (Exception error)
            {
                result = RepositoryManagerResult.Failure(error.Message, -1);
            }

            operationStarted = false;
            closeNotice.Visibility = Visibility.Collapsed;
            closeButton.IsEnabled = true;
            if (result.UserCancelled)
            {
                progressBar.Visibility = Visibility.Collapsed;
                DashboardVisualStyle.SetBusy(progressBar, false);
                progressMetrics.Visibility = Visibility.Collapsed;
                chooseButton.IsEnabled = true;
                primaryButton.IsEnabled = true;
                SetStage(
                    RepositoryLocationStage.Reviewing,
                    "Windows approval was cancelled. Your backup location was not changed.");
                return;
            }

            SourceConfiguration independentlyRead = null;
            try { independentlyRead = SourceConfiguration.Load(); }
            catch { }
            bool independentlyVerified = result.Succeeded &&
                independentlyRead != null &&
                result.OldRepositoryRetained &&
                !string.IsNullOrWhiteSpace(result.OldRepository) &&
                // A move keeps the old folder; a new drive letter leaves no folder at the old one.
                (result.Reconnected || Directory.Exists(result.OldRepository)) &&
                string.Equals(result.PlanId, configuration.PlanId, StringComparison.Ordinal) &&
                string.Equals(independentlyRead.PlanId, configuration.PlanId, StringComparison.Ordinal) &&
                result.PreviousConfigGeneration == configuration.ConfigGeneration &&
                configuration.ConfigGeneration < long.MaxValue &&
                result.ConfigGeneration == configuration.ConfigGeneration + 1 &&
                independentlyRead.ConfigGeneration == result.ConfigGeneration &&
                string.Equals(
                    RepositoryManagerLauncher.CanonicalizeRepository(independentlyRead.RepositoryPath),
                    RepositoryManagerLauncher.CanonicalizeRepository(selectedRepository),
                    StringComparison.OrdinalIgnoreCase);
            if (independentlyVerified)
            {
                RepositoryChanged = true;
                Reconnected = result.Reconnected;
                DashboardVisualStyle.SetBusy(progressBar, false);
                DashboardVisualStyle.AnimateProgressValue(progressBar, 100);
                progressMetrics.Text = result.Reconnected
                    ? "Your backups are where they were, under the drive's new letter."
                    : "Your backups are checked and in use. The old location was kept.";
                SetStage(
                    RepositoryLocationStage.Complete,
                    result.Reconnected
                        ? "Rewindle now uses your backup folder under its new drive letter."
                        : "The new location is in use. The old copy remains untouched for recovery.");
                SetButtonLabel(primaryButton, "Done");
                primaryButton.IsEnabled = true;
                primaryButton.Click -= OnPrimaryClick;
                primaryButton.Click += delegate { DialogResult = true; };
                closeButton.Visibility = Visibility.Collapsed;
                return;
            }

            string failure = !result.Succeeded
                ? result.ErrorMessage
                : "Rewindle could not confirm the new location on its own.";
            DashboardVisualStyle.SetBusy(progressBar, false);
            DashboardVisualStyle.AnimateProgressValue(progressBar, 0);
            progressMetrics.Text = "The new location was not put into use.";
            SetStage(
                RepositoryLocationStage.Failed,
                string.IsNullOrWhiteSpace(failure)
                    ? "The backup location change failed."
                    : failure);
            chooseButton.IsEnabled = true;
            SetButtonLabel(primaryButton, "Try again");
            primaryButton.IsEnabled = true;
        }

        private void ApplyProgress(RepositoryProgress progress)
        {
            if (progress == null || !operationStarted)
            {
                return;
            }
            RepositoryLocationStage stage = RepositoryLocationStage.Copying;
            string message = string.IsNullOrWhiteSpace(progress.Message) ? null : progress.Message;
            string headlineText = null;
            if (string.Equals(progress.Stage, "preflight", StringComparison.OrdinalIgnoreCase))
            {
                stage = RepositoryLocationStage.Checking;
            }
            else if (string.Equals(progress.Stage, "verifying", StringComparison.OrdinalIgnoreCase))
            {
                stage = RepositoryLocationStage.Verifying;
            }
            else if (string.Equals(progress.Stage, "activating", StringComparison.OrdinalIgnoreCase))
            {
                stage = RepositoryLocationStage.Activating;
            }
            else if (string.Equals(progress.Stage, "complete", StringComparison.OrdinalIgnoreCase))
            {
                // The protected manager saying it finished is not the dashboard accepting the result. Success is shown only
                // after the independent check in OnPrimaryClick, so until then this reads as verifying. The step list stays
                // on the last step the manager reported, because moving it back would show activation as undone.
                stage = Array.IndexOf(StageOrder, lastProgressStage) > Array.IndexOf(StageOrder, RepositoryLocationStage.Verifying)
                    ? lastProgressStage
                    : RepositoryLocationStage.Verifying;
                headlineText = "Verifying the new location";
                message = (reconnecting ? "The change" : "The protected copy") +
                    " finished. Rewindle is now confirming the result independently.";
            }
            else if (string.Equals(progress.Stage, "failed", StringComparison.OrdinalIgnoreCase))
            {
                stage = RepositoryLocationStage.Failed;
            }
            SetStage(stage, message, headlineText);

            if (progress.Percent.HasValue && progress.Percent.Value >= 0 && progress.Percent.Value <= 100)
            {
                DashboardVisualStyle.SetBusy(progressBar, false);
                DashboardVisualStyle.AnimateProgressValue(progressBar, progress.Percent.Value);
            }
            else
            {
                DashboardVisualStyle.SetBusy(progressBar, true);
            }

            List<string> metrics = new List<string>();
            // Nothing is counted while the manager only checks or reads; "0 of 0" says nothing.
            if (progress.BytesCopied.HasValue && progress.BytesTotal != 0)
            {
                string bytes = FormatBytes(progress.BytesCopied.Value);
                if (progress.BytesTotal.HasValue)
                {
                    bytes += " of " + FormatBytes(progress.BytesTotal.Value);
                }
                metrics.Add(bytes);
            }
            if (progress.FilesCopied.HasValue && progress.FilesTotal != 0)
            {
                string files = progress.FilesCopied.Value.ToString("N0", CultureInfo.CurrentCulture) + " files";
                if (progress.FilesTotal.HasValue)
                {
                    files += " of " + progress.FilesTotal.Value.ToString("N0", CultureInfo.CurrentCulture);
                }
                metrics.Add(files);
            }
            if (progress.ThroughputBytesPerSecond.HasValue)
            {
                metrics.Add(FormatBytes((long)progress.ThroughputBytesPerSecond.Value) + "/s");
            }
            if (progress.EstimatedSecondsRemaining.HasValue)
            {
                metrics.Add(FormatDuration(progress.EstimatedSecondsRemaining.Value) + " remaining");
            }
            progressMetrics.Text = metrics.Count == 0
                ? (string.IsNullOrWhiteSpace(progress.Message) ? "Working on your backups…" : progress.Message)
                : string.Join("  •  ", metrics.ToArray());
            AutomationProperties.SetName(progressMetrics, "Backup location change progress: " + progressMetrics.Text);
        }

        private void SetStage(RepositoryLocationStage stage, string message)
        {
            SetStage(stage, message, null);
        }

        // Steps already passed show a check, the current one a dot, and the ones ahead a ring. A failure is drawn as a cross
        // on the step it stopped at (there is no step of its own for it), and the badge and message take the failure's color.
        private void SetStage(RepositoryLocationStage stage, string message, string headlineText)
        {
            bool failed = stage == RepositoryLocationStage.Failed;
            bool complete = stage == RepositoryLocationStage.Complete;
            if (!failed)
            {
                lastProgressStage = stage;
            }
            RepositoryLocationStage currentStage = failed ? lastProgressStage : stage;
            int current = Array.IndexOf(StageOrder, currentStage);
            foreach (KeyValuePair<RepositoryLocationStage, TextBlock> item in stageItems)
            {
                int index = Array.IndexOf(StageOrder, item.Key);
                string glyph;
                string status;
                Brush brush;
                FontWeight weight = FontWeights.Normal;
                if (index < current || (index == current && complete))
                {
                    glyph = "✓";
                    status = "Done";
                    brush = palette.Success;
                    if (index == current)
                    {
                        weight = FontWeights.SemiBold;
                    }
                }
                else if (index == current)
                {
                    glyph = failed ? "✕" : "●";
                    status = failed ? "Failed" : "In progress";
                    brush = failed ? (Brush)palette.Danger : palette.AccentInk;
                    weight = FontWeights.SemiBold;
                }
                else
                {
                    glyph = "○";
                    status = "Pending";
                    brush = palette.TextTertiary;
                }
                item.Value.Text = glyph + "  " + (string)item.Value.Tag;
                item.Value.Foreground = brush;
                item.Value.FontWeight = weight;
                AutomationProperties.SetItemStatus(item.Value, status);
            }
            stageBadge.Foreground = failed
                ? (Brush)palette.Danger
                : complete ? palette.Success : palette.AccentInk;
            stageBadge.Text = StageLabel(stage).ToUpperInvariant();
            headline.Text = !string.IsNullOrWhiteSpace(headlineText)
                ? headlineText
                : reconnecting && stage == RepositoryLocationStage.Checking ? "Checking your backup folder" : StageHeadline(stage);
            // A new drive letter copies nothing, so it has no Copying step.
            stageItems[RepositoryLocationStage.Copying].Visibility = reconnecting ? Visibility.Collapsed : Visibility.Visible;
            detail.Foreground = failed
                ? (Brush)palette.Danger
                : complete ? palette.Success : palette.TextSecondary;
            AutomationProperties.SetLiveSetting(stageBadge, AutomationLiveSetting.Polite);
            if (!string.IsNullOrWhiteSpace(message))
            {
                detail.Text = message;
            }
            AutomationProperties.SetName(stageBadge, "Backup location change step " + StageLabel(stage));
            if (!animatedStage.HasValue || animatedStage.Value != stage)
            {
                TextBlock activeItem;
                if (stageItems.TryGetValue(currentStage, out activeItem))
                {
                    DashboardVisualStyle.Emphasize(activeItem);
                }
                DashboardVisualStyle.Emphasize(stageBadge);
                animatedStage = stage;
            }
        }

        private static string StageLabel(RepositoryLocationStage stage)
        {
            switch (stage)
            {
                case RepositoryLocationStage.WaitingForApproval: return "Waiting for approval";
                default: return stage.ToString();
            }
        }

        private static string StageHeadline(RepositoryLocationStage stage)
        {
            switch (stage)
            {
                case RepositoryLocationStage.Reviewing: return "Review the new location";
                case RepositoryLocationStage.WaitingForApproval: return "Waiting for Windows approval";
                case RepositoryLocationStage.Checking: return "Checking your backups";
                case RepositoryLocationStage.Copying: return "Copying your backups";
                case RepositoryLocationStage.Verifying: return "Verifying the copy";
                case RepositoryLocationStage.Activating: return "Switching to the new location";
                case RepositoryLocationStage.Complete: return "Backup location changed";
                // Said without claiming what did or did not change: when the protected configuration cannot confirm the new
                // location, the detail line is what carries the specifics.
                case RepositoryLocationStage.Failed: return "The location change did not finish";
                default: return "Choose where future backups are stored";
            }
        }

        private static string FormatBytes(long value)
        {
            string[] units = { "B", "KiB", "MiB", "GiB", "TiB" };
            double amount = Math.Max(0, value);
            int unit = 0;
            while (amount >= 1024 && unit < units.Length - 1)
            {
                amount /= 1024;
                unit++;
            }
            return amount.ToString(unit == 0 ? "N0" : "N1", CultureInfo.CurrentCulture) + " " + units[unit];
        }

        private static string FormatDuration(double seconds)
        {
            if (seconds < 60)
            {
                return Math.Max(0, Math.Round(seconds)).ToString("N0", CultureInfo.CurrentCulture) + "s";
            }
            TimeSpan duration = TimeSpan.FromSeconds(Math.Max(0, seconds));
            return duration.TotalHours >= 1
                ? ((int)duration.TotalHours).ToString(CultureInfo.CurrentCulture) + "h " + duration.Minutes + "m"
                : duration.Minutes.ToString(CultureInfo.CurrentCulture) + "m " + duration.Seconds + "s";
        }

        private static bool IsInMyDrive(string path)
        {
            return Contains(MyDriveRoot, path);
        }

        // Whether `path` is `folder` or inside it.
        private static bool Contains(string folder, string path)
        {
            string prefix = folder.TrimEnd('\\') + "\\";
            return (path.TrimEnd('\\') + "\\").StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
        }

        private static bool Overlaps(string left, string right)
        {
            return Contains(left, right) || Contains(right, left);
        }

        // "Rewindle", "Rewindle 2", ... inside the chosen folder: the first name not taken.
        private static string ProposeDriveFolder(string chosen)
        {
            for (int number = 1; number <= 100; number++)
            {
                string candidate = Path.Combine(
                    chosen,
                    number == 1 ? "Rewindle" : "Rewindle " + number.ToString(CultureInfo.InvariantCulture));
                if (!Directory.Exists(candidate) && !File.Exists(candidate))
                {
                    return candidate;
                }
            }
            throw new InvalidOperationException("Choose another folder in Google Drive.");
        }

        private sealed class StorageEstimate
        {
            private const long DriveFileLimitBytes = 4L * 1024 * 1024 * 1024;
            private const long DriveCacheMinimumBytes = 10L * 1024 * 1024 * 1024;

            internal string Refusal { get; private set; }
            internal bool Reconnect { get; private set; }
            internal string DisplayText { get; private set; }
            internal bool InsufficientSpace { get; private set; }

            // The read-only checks of the protected manager, made before Windows asks for approval. The manager makes
            // them again and has the last word, so anything that can't be read here is left to it.
            internal static StorageEstimate Measure(SourceConfiguration configuration, string destination)
            {
                string current = configuration.RepositoryPath;
                string pending = Path.Combine(configuration.StateDirectory, "source-update.journal.json");
                if (File.Exists(pending) ||
                    File.Exists(Path.Combine(configuration.StateDirectory, "credential-rotation.journal.json")))
                {
                    string oldLetter = configuration.ReletteredBackupDrive();
                    if (oldLetter.Length > 0)
                    {
                        return Refused("A change did not finish, and your backup drive now has a new letter. In Windows " +
                            "Disk Management, give it the letter " + oldLetter +
                            " again, finish the change, then change the backup location.");
                    }
                }
                if (File.Exists(pending))
                {
                    return Refused("A change to the folders you back up did not finish. " +
                        (EngineProfile.Current.RepairsStoppedChanges
                            ? "Choose Repair interrupted folder change first, "
                            : "Add or remove a folder first, ") +
                        "then change the backup location.");
                }
                if (IsSameFolderUnderAnotherLetter(configuration, destination))
                {
                    return new StorageEstimate
                    {
                        Reconnect = true,
                        DisplayText = "Same folder, new drive letter. Nothing is copied."
                    };
                }
                if (IsRewindle() && IsBackupDriveAway(configuration))
                {
                    return Refused(DriveAwayRefusal(configuration, destination));
                }
                try
                {
                    string refusal = FindRefusal(configuration, destination);
                    if (refusal != null)
                    {
                        return Refused(refusal);
                    }
                }
                catch (Exception)
                {
                    // Can't tell from here; the manager checks it after approval.
                }

                bool toDrive = IsInMyDrive(destination);
                string currentRecovery = IsInMyDrive(current)
                    ? Path.Combine(
                        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
                        "ResticBackuperRecoveryTools")
                    : Path.Combine(Path.GetDirectoryName(current) ?? current, "RecoveryTools");
                long largest;
                long ignored;
                long? backups = TryMeasureDirectory(current, out largest);
                long? recoveryTools = TryMeasureDirectory(currentRecovery, out ignored);
                if (toDrive && largest >= DriveFileLimitBytes)
                {
                    return Refused("Google Drive can't hold a file of 4 GiB or more, and your backups have one.");
                }
                long? available = TryGetFreeSpace(destination);
                long reserve = Math.Max(0, configuration.MinimumFreeBytes);
                long? required = backups.HasValue
                    ? backups.Value + (recoveryTools ?? 0) + reserve
                    : (long?)null;
                bool insufficient = required.HasValue && available.HasValue && available.Value < required.Value;
                return new StorageEstimate
                {
                    InsufficientSpace = insufficient,
                    DisplayText = "Backup size: " + (backups.HasValue ? FormatBytes(backups.Value) : "Unavailable") +
                        "  •  Free at destination: " + (available.HasValue ? FormatBytes(available.Value) : "Unavailable") +
                        (insufficient
                            ? "  •  It needs " + FormatBytes(required.Value) + " free, with the space Rewindle keeps spare."
                            : string.Empty)
                };
            }

            private static StorageEstimate Refused(string reason)
            {
                return new StorageEstimate { Refusal = reason };
            }

            // The current backup folder, on the same drive (known by its serial number) under another letter: Windows gave the
            // backup drive a new letter. The manager asks the same before it takes the folder without copying.
            private static bool IsSameFolderUnderAnotherLetter(SourceConfiguration configuration, string destination)
            {
                string current = configuration.RepositoryPath;
                return IsRewindle() &&
                    current.Length > 2 && destination.Length > 2 &&
                    !string.Equals(current.Substring(0, 2), destination.Substring(0, 2), StringComparison.OrdinalIgnoreCase) &&
                    string.Equals(current.Substring(2), destination.Substring(2), StringComparison.OrdinalIgnoreCase) &&
                    !IsInMyDrive(current) && !IsInMyDrive(destination) &&
                    IsBackupDriveAway(configuration) && IsOnBackupDrive(configuration, destination) &&
                    File.Exists(Path.Combine(destination, "config"));
            }

            private static bool IsRewindle()
            {
                return string.Equals(EngineProfile.Current.Id, EngineProfile.RewindleId, StringComparison.Ordinal);
            }

            private static bool IsOnBackupDrive(SourceConfiguration configuration, string path)
            {
                return string.Equals(SourceConfiguration.ReadVolumeSerial(path), configuration.RepositoryVolumeSerial,
                    StringComparison.OrdinalIgnoreCase);
            }

            // The drive the backups are on is not at its letter. Every move reads them, so only a new letter can be followed.
            private static bool IsBackupDriveAway(SourceConfiguration configuration)
            {
                return string.Equals(configuration.RepositoryStorageMode, "local_ntfs", StringComparison.Ordinal) &&
                    configuration.RepositoryVolumeSerial.Length > 0 &&
                    !IsOnBackupDrive(configuration, configuration.RepositoryPath);
            }

            private static string DriveAwayRefusal(SourceConfiguration configuration, string destination)
            {
                string drive = "The drive that holds your backups (" + configuration.RepositoryPath.Substring(0, 2) +
                    ") isn\u2019t connected";
                const string Remove = "remove Rewindle from Windows Settings (Apps, Installed apps), then run Setup";
                if (!IsOnBackupDrive(configuration, destination) && File.Exists(Path.Combine(destination, "config")))
                {
                    return drive + ", and this folder is on another drive. If it is a copy of your backup folder, Change location " +
                        "can\u2019t switch to it: " + Remove + ", which can carry on with the backups in this folder. " +
                        "Otherwise, connect the drive and try again.";
                }
                return drive + ". Connect it and try again. If Windows gave it a new letter, choose your backup folder on it. " +
                    "If the drive is lost or broken, " + Remove + " to start new backups on another drive.";
            }

            private static string FindRefusal(SourceConfiguration configuration, string destination)
            {
                string current = configuration.RepositoryPath;
                string parent = Path.GetDirectoryName(destination);
                if (string.Equals(parent, Path.GetDirectoryName(current), StringComparison.OrdinalIgnoreCase))
                {
                    return "Choose a folder inside a different folder: the new location can't sit beside the current one.";
                }
                foreach (BackupSourceView source in configuration.Sources)
                {
                    if (Overlaps(destination, source.SourcePath))
                    {
                        return "That folder is part of what you back up (" + source.SourcePath + "). Choose one outside it.";
                    }
                }
                if (Overlaps(destination, configuration.InstallRoot) || Overlaps(destination, configuration.StateDirectory))
                {
                    return "Rewindle uses that folder itself. Choose another one.";
                }
                return IsInMyDrive(destination)
                    ? FindDriveRefusal(configuration, parent)
                    : FindDiskRefusal(configuration, destination, parent);
            }

            private static string FindDriveRefusal(SourceConfiguration configuration, string parent)
            {
                if (string.Equals(configuration.RepositoryStorageMode, "google_drivefs_stream", StringComparison.Ordinal))
                {
                    return "Rewindle can't move backups from one Google Drive folder to another. Move them to a folder " +
                        "on this PC first, then back to Google Drive.";
                }
                Process[] drive = Process.GetProcessesByName("GoogleDriveFS");
                foreach (Process process in drive)
                {
                    process.Dispose();
                }
                if (drive.Length == 0 || !Directory.Exists(parent))
                {
                    return "Google Drive isn't ready. Start Google Drive for desktop, then choose the folder again.";
                }
                string cache = Path.GetPathRoot(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData));
                long? free = TryGetFreeSpace(cache);
                if (free.HasValue && free.Value < DriveCacheMinimumBytes)
                {
                    return "Google Drive needs at least 10 GiB free on " + cache.TrimEnd('\\') +
                        " for its cache. Free some space, then choose the folder again.";
                }
                return null;
            }

            private static string FindDiskRefusal(SourceConfiguration configuration, string destination, string parent)
            {
                string root = Path.GetPathRoot(destination);
                DriveInfo drive = new DriveInfo(root);
                if (!drive.IsReady || (drive.DriveType != DriveType.Fixed && drive.DriveType != DriveType.Removable))
                {
                    return "Choose a folder on a drive connected to this PC, not a network or disc drive.";
                }
                if (!string.Equals(drive.DriveFormat, "NTFS", StringComparison.OrdinalIgnoreCase))
                {
                    return root.TrimEnd('\\') + " is formatted as " + drive.DriveFormat +
                        ". Backups need a drive formatted as NTFS.";
                }
                for (DirectoryInfo folder = new DirectoryInfo(destination); folder != null; folder = folder.Parent)
                {
                    if (folder.Exists && (folder.Attributes & FileAttributes.ReparsePoint) != 0)
                    {
                        return "That folder is reached through a link (" + folder.FullName + "). Choose the folder itself.";
                    }
                }
                if (File.Exists(destination) || HasEntries(destination))
                {
                    return "That folder already holds files. Choose an empty folder, or make a new one.";
                }
                string recovery = Path.Combine(parent, "RecoveryTools");
                if (Overlaps(recovery, destination))
                {
                    return "Choose a folder with another name: Rewindle keeps its recovery tools in " + recovery + ".";
                }
                foreach (BackupSourceView source in configuration.Sources)
                {
                    if (Overlaps(recovery, source.SourcePath))
                    {
                        return "Rewindle keeps its recovery tools in " + recovery + ", which you back up. Choose another folder.";
                    }
                }
                if (File.Exists(recovery) || HasEntries(recovery))
                {
                    return recovery + " already holds files. Rewindle keeps its recovery tools there, beside the backup " +
                        "folder, so choose a folder inside a different folder.";
                }
                return null;
            }

            private static bool HasEntries(string directory)
            {
                if (!Directory.Exists(directory))
                {
                    return false;
                }
                using (IEnumerator<string> entries = Directory.EnumerateFileSystemEntries(directory).GetEnumerator())
                {
                    return entries.MoveNext();
                }
            }

            private static long? TryMeasureDirectory(string root, out long largest)
            {
                largest = 0;
                try
                {
                    long total = 0;
                    Stack<string> pending = new Stack<string>();
                    pending.Push(root);
                    while (pending.Count > 0)
                    {
                        string directory = pending.Pop();
                        foreach (string file in Directory.GetFiles(directory))
                        {
                            FileInfo item = new FileInfo(file);
                            if ((item.Attributes & FileAttributes.ReparsePoint) == 0)
                            {
                                checked { total += item.Length; }
                                largest = Math.Max(largest, item.Length);
                            }
                        }
                        foreach (string child in Directory.GetDirectories(directory))
                        {
                            DirectoryInfo item = new DirectoryInfo(child);
                            if ((item.Attributes & FileAttributes.ReparsePoint) == 0)
                            {
                                pending.Push(child);
                            }
                        }
                    }
                    return total;
                }
                catch
                {
                    return null;
                }
            }

            private static long? TryGetFreeSpace(string path)
            {
                try
                {
                    string root = Path.GetPathRoot(path);
                    if (string.IsNullOrWhiteSpace(root))
                    {
                        return null;
                    }
                    DriveInfo drive = new DriveInfo(root);
                    return drive.IsReady ? (long?)drive.AvailableFreeSpace : null;
                }
                catch
                {
                    return null;
                }
            }
        }
    }
}
