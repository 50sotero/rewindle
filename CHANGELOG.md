# Changelog

All notable changes to Rewindle are recorded here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html) with pre-release
labels. Releases before 0.2.0 were published under the name ResticBackuper.

## [Unreleased]

### Added

- **Guides in the app.** A new Guides page (`Ctrl+5`) holds Rewindle's guides and
  readmes, the recovery guide among them, in the version you have installed.
  They open without an internet connection, link to each other, and can be
  searched by title and heading. A link to a website is copied for you to paste
  into your browser.
- **Backup alerts.** When backups are overdue, paused or have failed three
  times in a row, when no backup has been verified although two scheduled times
  have passed, or when a running backup has made no progress for hours or is
  still going two scheduled times later, Rewindle shows one Windows
  notification for each problem and marks its icon in the notification area,
  amber or red, until the problem is put right. Protection says why a scheduled
  backup didn't run (the PC was off, asleep or signed out, the backup drive was
  unplugged, or Windows couldn't start it, with its error code) and what to do
  next, and the schedule card says when Windows last started the backup. With
  backups in Google Drive, a missed backup says to start Google Drive for
  desktop and sign in rather than to plug in a drive. When a drive that a
  backup is waiting for comes back, Rewindle says so once, so you can choose
  **Back up now**. Settings > Backup plan > Backup alerts chooses **All**
  notifications, **Problems only** (no "Backup started" or "Backup verified")
  or **Off** (no "Backup didn't finish" either); the mark on the icon stays.
- **Backup drive space.** Protection and Settings show how much space your
  backups use (measured after each backup), how much is free on the backup
  drive (or in your Google storage) and about when it will be full at the rate
  your backups grow. The line turns amber within the Low space warning you
  choose in Settings (4, 8 or 12 weeks; 8 by default) and red when there is
  too little space for the next backup, each time with what to do, and never
  by deleting anything inside the backup folder. With the earlier personal
  edition the card shows the free space and says that the forecast isn't
  available with that backup program.
- **What each backup did.** Activity and a run's details count the files each
  backup found new, changed and unchanged ("312 new, 41 changed, 12,040
  unchanged"), and Protection and Restore say how far back your backups go
  ("412 backups, oldest 3 Mar 2025"). Runs recorded before this version, and
  anything Rewindle can't read, show nothing rather than a zero. With the
  earlier personal edition of the backup service, the backups are counted the
  first time Restore lists them.
- **Clean-up of old backups, off until you turn it on.** Settings has an Old
  backups card: choose how many days, weeks and months to keep, see exactly
  which backups would go and which stay, and confirm before anything is
  removed. Windows asks for your permission each time. Nothing is removed while
  the last backup didn't finish or needs a look, or while another change is
  unfinished. The exception is a backup that stopped for lack of space: you can
  remove old backups then, unless your folders changed since your last checked
  backup, that backup changed unusually many files, or a later backup was saved
  without being checked or failed for another reason. When a backup on a full
  drive didn't finish for another reason, the card asks you to choose **Back up
  now** anyway: if that run stops only for lack of space, **Check now** lets
  clean-up go ahead. It works for a backup location on a drive of this PC (not
  yet for Google Drive), and installing, updating or reinstalling Rewindle
  turns it off until you turn it on again. If a clean-up stops part-way, it
  says what was removed and what is left to do; one cut off by a shutdown is
  reported as unconfirmed, with **Finish freeing space**. Backups made with an
  earlier choice of folders are counted separately, so removing a folder
  doesn't free all of its space. The backup drive forecast takes away the space
  freed by clean-ups that recur (one with no other in the last 16 weeks is not
  taken away), and how far back your backups go is counted again after one. The
  earlier personal edition says clean-up isn't available.
- **Restore can find a file in all your backups.** On the first step, choose
  Find a file and type part of a name, such as Budget. Rewindle looks through
  your backups, newest first, and lists each version it finds with when it
  changed, its size and its folder, and says when a file is gone from the newer
  backups. Restore this picks that version, and the usual steps follow. The
  search only reads your backups, uses the Windows permission Restore already
  asked for, looks for about 20 seconds at a time (Look further back goes on),
  and is not offered while a backup is running or about to start (the Find a
  file tab says why). It is not available with the earlier personal edition of
  the backup service.
- **Backups without a password, if you choose them.** Setup has a new
  Password page, and an unattended install takes `-RepositoryAccess
  no_password`, to make backups that have no password. A password stays the
  recommended default: Setup makes a strong one, keeps it safely for your
  account and gives you a recovery key. Without one, anyone who can open the
  backup folder can restore every backed-up file, including saved sign-ins.
  That includes the folder in Google Drive or on a lost USB drive. There is no
  recovery key to keep, so the Recovery key page, the key checks and the key
  repair and rotation buttons don't appear for those backups, and the
  instructions that come with them use Restic's `--insecure-no-password`
  option. The choice is made once for a set of backups: backups you already
  have, with or without a password, keep the way they were made, and Rewindle
  never switches them. SECURITY.md has the details and a guide to switching an
  existing backup yourself with Restic.
- **Leave folders and files out.** On Protection, **Leave something out…**
  under a protected folder stops backing up one folder or file inside it, such
  as virtual machine disks or raw recordings. Everything left out is listed
  under its folder, where **Include again** brings it back. Earlier backups
  still hold it; if clean-up of old backups is on, it offers them for removal
  as they age. Windows asks for your permission for each change. The list is
  kept across an uninstall and reinstall, and Setup says what stays left out.
  Not available with the earlier personal edition. Setup skips what is left out
  when it sizes your folders and looks for online-only files, and the messages
  about an incomplete backup point to **Leave something out…** for a file that
  can never be read.
- **Restore shows its progress.** While a restore runs, Rewindle shows how much
  has been copied and then that the copies are being checked. If the window is
  closed or behind others, a notification says how the restore ended, and
  **Exit Rewindle** asks first while a restore is running.
- **Dates when browsing a backup.** Restore's file list shows when each item
  last changed, with folders first and names in the order File Explorer uses.
- **The recovery key is easier to find again.** For backups with a password,
  Settings > Backup plan shows where the recovery key was saved, says to keep a
  copy away from this PC and opens it in File Explorer. After a key change,
  Recovery readiness asks you to replace your copy and can show the new key.
- **See what changed.** When a backup is held for unusual changes, **See what
  changed** lists what was added, changed and removed since the backup before
  them, by folder, with the first few file names of each. It asks Windows once,
  only reads your backups, and you can confirm the changes whether or not you
  use it. If part of those backups cannot be read, it says so instead of
  showing counts that leave changes out. It is unavailable while a key change
  is unfinished and in the eight minutes before a scheduled backup, so that it
  cannot keep that backup from running.
- **Rewindle says when Documents, Desktop or Pictures has moved.** If Windows
  later keeps your Documents, Desktop, Pictures, Music or Videos folder
  somewhere that isn't backed up (another drive, OneDrive, the network or
  something you left out), while the old folder is still the one backed up,
  Protection says so instead of staying green.
- **How to retire an old or leaked recovery key.** Changing keys leaves the
  earlier one working.
  [SECURITY.md](SECURITY.md#retiring-an-old-or-leaked-recovery-key) now gives
  the steps to remove it with Restic, and says what removing it can't undo.
- **Carry on with your backups on a new PC.** When the backups in the folder
  you choose have a password this PC doesn't have, Setup asks for their
  recovery key: choose the file, or type its password (the console installer
  takes `-RecoveryKeyFile`). Setup checks that it opens them, keeps the
  password for your account and takes over their backup plan, so every earlier
  day stays listed under Restore, and you can restore them before the first
  backup on the new PC has finished. The backup folder and its recovery tools
  brought from the old PC are secured for your account, also when the drive has
  another letter. A new README section, **If this PC is lost or replaced**,
  says what you need, and how to get your files back with Restic alone, also
  from Google Drive. Before a PC takes over backups that another PC may still
  write to, Setup warns that Rewindle there must no longer back up to that
  folder. Review names that PC and its last backup when your Windows account
  can open the folder. When it can't, as with a drive another PC set up, Review
  warns without a name and Setup's last page gives it. It doesn't stop Setup.
  On a PC that has a backup plan of its own, Setup looks at the backups unless
  they are in the folder and on the drive it kept them on, and stops and says
  what to move aside when none of them are this PC's.
- Setup warns when the Windows account always has administrator rights (User
  Account Control off, or the built-in Administrator), because the Rewindle
  window can't open for it, and the message at start-up now says why.
- Tests: one test (`tests/test_rclone_version_parity.py`) ties together the two
  places that read `rclone version`, the nightly Google Drive check and the
  installer that sets it up. It gives both the same outputs and fails if they
  read any of them differently, or if either one's oldest allowed rclone is not
  1.65.0, so the two can't drift apart unnoticed.

### Changed

- **An incomplete restore says why.** It names the reason (for example, the
  drive ran out of space), how many items could not be restored and the first
  of them, instead of an exit code.
- **Back up now** is off, with the reason, while automatic backups are paused
  or a change that stopped part-way is waiting to be finished, and pausing says
  so first.
- The footer says which day the status is from, and a window that stops
  updating says when it last heard from Rewindle.
- The dashboard targets .NET Framework 4.8, so it follows a move between
  monitors with different scaling and uses the newer accessibility support. It
  reads the backup task from Task Scheduler without starting a program every 30
  seconds.
- Checking your folders before a backup is faster, especially with many
  folders.
- The recovery key is headed with Rewindle's name and says what to do with it
  on a new PC.
- CI runs its checks as three jobs side by side instead of one long one, so a
  pull request hears back sooner and a failure in one job no longer hides what
  the others find. `windows-safety-tests` is still the check that has to pass.
- While its window is hidden or minimized, Rewindle asks the web view to give
  back memory (measured at about 22 MB of private memory in use instead of 78
  MB), and the window still comes back at once.
- **Setting up the Google Drive check needs one hash.** Only the hash of
  `rclone.exe` is required; the ones for the temporary configuration and
  password files are optional, and still checked when given. The steps now end
  with deleting those two files.

A pass over every page of the dashboard and Setup, so that nothing raises an
alarm without saying what to do, each fact is said once, and the words are
ones a home user reads without a glossary.

- **Activity** no longer treats every failed or incomplete run as something to
  act on. A run that a later successful backup put right is marked
  **Resolved**, in a neutral color, and its details say that nothing needs
  doing. The page warns, with a link to the details, only when no backup has
  succeeded since a run that failed. The figures at the top are successful
  backups, the usual backup time and the new data in the last backup; the
  filter chips are Successful, Problems (or Resolved) and Cancelled, with date
  presets; the two charts sit side by side, and a run that worked keeps its log
  folded.
- **Protection** names what is wrong (an unplugged backup drive, a missing
  folder, an empty plan, a schedule that can't be read) with one next step, and
  colors the page only when there is something to do. A failed run is
  described in a plain sentence from its failure code, with a "See what
  happened" button. The last verified backup reads "yesterday at 2:03 AM", the
  off-site copy waits calmly for its next check, and the folder list says
  "Stop backing up".
- **Restore** says once per step what to do, shows the newest backup first
  with a "Newest" mark, explains why files go to a separate folder (and where
  inside it they land), and turns refusals from the backup service into plain
  sentences. `npm run dev:demo` can walk the whole flow on invented data.
- **Settings** has three sections (Backup plan, Appearance with a Text size
  card, Help and about with the problem report and keyboard shortcuts). The
  sidebar no longer repeats recent runs, the header drops the always-on
  "connected" light, and the theme button steps through System, Light and Dark.
  The text size is kept between launches.
- **Times** everywhere come from one formatter in the viewer's own clock,
  including the next run and the schedule ("Daily at 2:00 AM").
- **Words**: the dashboard, its tray texts, the folder picker, the recovery
  readiness window and the uninstaller no longer say repository, snapshot,
  engine, canary, Restic or "protected task" to the user; they say backup,
  backup location, backup service and restore test file. Retry buttons say
  "Try again". The unusual-change review asks the person to "Confirm these
  changes".
- **Folder picker** warns before adding a OneDrive folder or one whose files
  are stored only in the cloud, with a bounded check that never refuses a
  folder on a guess.
- **Setup** renames its steps Protected folders and Automatic backups, explains
  how to format a FAT32 or exFAT drive as NTFS, walks through "Always keep on
  this device" for files that are only online, marks the recovery key "Saved
  and checked", ignores Enter on the Review page so a stray key press never
  installs, and uses a slightly larger type scale, shared with the dashboard.
- **Restore** waits less at every step. The backup service's check of its own
  files walks each folder once instead of once per file in it (with the full
  Python library the earlier personal edition ships, that check alone took
  about 7 seconds, and now takes under 1). Opening a folder in a backup starts
  Restic once instead of three times. Listing backups and opening folders read
  through the cache the backup keeps, so only what is new is fetched from the
  backup location, and they no longer write and remove a lock file there (the
  run lock already keeps backups out meanwhile); a restore keeps its lock, and
  the recovery drill still reads only the backup location. While it works, the
  dialog says what each stage means instead of showing the service's log line.

### Removed

- The retired local-mirror sync script and its upload verifier, which no
  release ever included.
- Unused code for rewriting the recovery files on the backup drive, which
  nothing ran.

### Fixed

- **Opening Rewindle no longer freezes the screen.** On some PCs, opening
  Rewindle from the notification area could freeze the whole screen, mouse
  pointer included, for several seconds while its page woke up on the graphics
  card. The dashboard page is now drawn without the graphics card, which it
  doesn't need.
- **An update or a reinstall no longer makes the next backup read every file
  again.** Every update is installed as a reinstall, and after each one the
  next backup read all your folders again to add almost nothing (about two
  hours on a PC with 114 GiB of files). Until it finished, the nightly Google
  Drive check wouldn't run, and Recovery readiness asked for a new backup and
  a new restore drill. A reinstall or update that keeps your folders, this PC
  and your backup location now carries on from your last checked backup, so
  none of that happens. When something else changed, such as the list of files
  Rewindle leaves out, or after you move your backups to another place, the
  first backup afterwards still reads only the files that changed since your
  last checked backup, as long as it backs up the same folders on the same
  drives.
- **The nightly Google Drive check can unlock its Google Drive connection.**
  The check keeps its Google Drive connection locked, and a small password
  helper unlocks it each time the check starts. A mistake in the check asked
  Windows to start a program that does not exist instead of that helper, so
  every check stopped within seconds, before it looked at the copy in Google
  Drive, and the dashboard went on showing the off-site copy as not set up.
  The check now starts the password helper correctly.
- **The nightly Google Drive check no longer opens a window.** Task Scheduler
  started Windows PowerShell for the check itself, and a program started that
  way shows a console window for a moment, even when told to hide it. With
  Windows Terminal as the default terminal a whole terminal window opened, at
  03:00 or whenever Windows made up for a missed night, over a full-screen game
  too. The check now starts through the task launcher the backup uses, which
  runs it without any window and with Windows' own settings only, and ends
  every program it started when the task is stopped. Setting the check up also
  records which rclone it uses and refuses one older than 1.65.0, which can't
  read Google Drive's file checksums. A check set up with an earlier version
  stops opening it once Rewindle is updated, which schedules the check again.
- **The nightly Google Drive check can pass.** The check proves the copy in
  Google Drive can be restored by restoring a small test file from it, and the
  backup program also rebuilt each folder above that file with its original
  owner and permissions. C:\ProgramData belongs to Windows and lets every user
  add files to it, so the check's own safety test rejected its work folder. A
  check that got that far failed at its very end, the folders it left behind
  made every later check fail at its start, and the dashboard went on showing
  the off-site copy as not set up. The check now restores only the test file's
  own folder, as each backup does when it tests a restore, and stops if
  anything else comes back. If you set the check up with an earlier version,
  sign in as the person who set it up, open
  `C:\ProgramData\ResticBackuperCloudVerification\runs` in File Explorer,
  delete the folders inside it and approve the administrator prompt. Keep the
  `runs` folder itself, and if Windows offers to give you access to a folder,
  cancel instead.
- **The Off-site copy card says when the nightly Google Drive check failed.** A
  check that failed left no trace the dashboard could show, so until a first
  check had passed the card said "Not set up (optional)", and after one it said
  nothing was wrong for two days. The card now says the check failed, which
  step it stopped at, why, and what to do next. A failure from before Rewindle
  was set up again, or before the backup moved or its settings changed, isn't
  shown, and a problem report now includes the check's record of why it
  stopped. "Google Drive copy verified" also no longer lasts for ever when no
  newer backup comes: once no check has worked for two days, the card says the
  copy hasn't been checked lately, with what to do about it. A check that is
  set up and has no result yet no longer shows as not set up either: after
  setting it up, or after `-ReplaceAssets`, the card says it is waiting for the
  first check, and that the copy has not been checked if no check has worked
  two days later.
- **The automatic backup no longer moves by an hour when the clocks change.**
  Setup wrote the backup time in UTC, which Windows keeps at one UTC moment all
  year, so a backup set for 02:00 ran at 01:00 all winter. The dashboard took
  it as due at 02:00 and called a backup that had run on time **Overdue**.
  Setup and Edit schedule now write a local clock time (the Google Drive check
  too), and saving the schedule repairs one an earlier version wrote. Until it
  is saved, the dashboard works out the times that schedule really runs at,
  shows them, and says how to keep it at the same time all year.
- **The nightly Google Drive check no longer reads your whole backup.** The
  check used to read every file of the backup on this PC, about an hour for
  60 GB, before it compared anything with Google Drive, so a file that was
  missing or incomplete there showed up only at the very end. It now compares
  the list of files in Google Drive (names and sizes) with the backup on this
  PC first. Restic names almost every file after a checksum of its contents, so
  the check then compares Google Drive's checksum with the name and reads only
  the few files that aren't named that way. While Google Drive is still
  uploading what the last backup added, the check lets backups run and looks
  again every ten minutes, and reports a failure only when the upload stops
  getting anywhere.
- With the backups overdue or paused, a pending change review now says why the
  **Confirm these changes** button is there.
- **The nightly Google Drive check says why it stopped, and copes with a late
  start.** A check that stopped left no trace of why. Each check that stops now
  leaves a short record of when it stopped, what it was doing, why in plain
  words and what to do. When the PC was off or asleep at 03:00, Windows starts
  the check at the next sign-in, together with the backup it missed. The check
  then waits for Google Drive for desktop, the internet connection and that
  backup, instead of failing or making the backup give up until the next night.
  A backup set for within the next three hours goes first too, instead of
  finding the check at work and being skipped for the night, unless a backup
  has only just run. Time the PC sleeps through doesn't count against these
  waits. Each step that runs Restic, rclone or Python has a time limit sized
  for your backups, and one that hangs is stopped together with everything it
  started. Before anything slow, the check now refuses an rclone older than
  1.65.0, which can't report the checksums it compares. It keeps only its five
  newest work folders (and the one with the latest proof), and it deletes its
  working copy of the encrypted rclone settings after each run. Its proof no
  longer claims that its Google sign-in can only read.
- **Confirm these changes works.** After a backup that found far more changes
  than usual, confirming them always failed with "ACL inheritance is not
  protected". The review asked for one exact form of permissions on the
  backup's record of that run, but the backup writes that record with the
  permissions of its folder, where only Administrators and Windows can make
  changes. The review now accepts either, as long as nobody else can change the
  record or its folder. It also works with the backup drive or Google Drive
  away, and on PCs where Windows makes you the owner of the files a backup
  writes.
- **Changing the backup location works.** Every move stopped at its first check
  and put everything back, because Windows PowerShell handed the backup service
  the command that unlocks the backup cut in pieces at the space in "Program
  Files". The move now starts the backup service with correctly quoted words
  and only the few Windows settings it needs, so nothing left in your own
  environment can change where it reads its password from, and it runs
  Windows' permissions tool only if Microsoft itself signed it. Once a move is
  complete, Rewindle's record of the backup location names the new folder too,
  so later backups can still compare their changes with earlier ones and the
  Google Drive check can be set up there. While a move runs, the dashboard now
  says "Moving your backup location" instead of "Backups paused: moving the
  backup location didn't finish", and it offers **Repair interrupted move**
  only once the move has really stopped, also after the dashboard was closed
  and opened again during the move.
- **Setup remembers where your backups are when you install Rewindle again, and
  a failed install no longer blocks the next one.** Only the Setup window that
  had just removed Rewindle knew where its backups were. After removing
  Rewindle from Installed apps, or closing Setup between the two halves of a
  reinstall, Setup proposed a new folder, started a second, empty backup there
  that needed room for a full copy, and rewrote the recovery key to name it.
  The installer now reads where the backups are from the records Rewindle keeps
  after an uninstall (`kept_repository` in the plan), Setup and the console
  installer suggest that folder, and Backup location says what choosing another
  place means, with a button to go back to the earlier backups. When the folder
  that held them is now empty, Backup location and Review say so instead of
  quietly starting new backups there, and setting Rewindle up again stops
  before removing anything. When you choose another folder that holds backups,
  such as the copy a move left behind, they say where the latest ones were kept
  and no longer promise every earlier day. And when an install failed at its
  last checks, the dashboard it had just started kept the program folder in
  use: the rollback deleted the list of installed files but not the folder,
  still said it had undone its changes, and from then on Setup could neither
  install nor remove Rewindle. The rollback now stops the dashboard and the
  backup program first, removes that list last and checks that the folder is
  gone; if something is still in use, it says so and asks you to restart the PC
  and choose Reinstall or repair in Setup.
- **The weekly deep check really happens, a folder named Coverage is backed up,
  and a failed backup names the right cause.** About once a week a backup also
  reads back a sample of the saved data, but only a backup that ran on a Sunday
  did it, so a PC that was off on Sundays, or a schedule without Sunday, never
  had it. It now runs on the first backup on or after the seventh day since the
  last check that passed, whatever the weekday; it counts only once it passes,
  and the recovery readiness check says how long ago that was. The default
  exclusion list left out every folder named coverage, venv or .cache, in any
  letter case, so a Coverage folder of insurance papers was never backed up. It
  now leaves out only what developer tools write inside such folders, and it no
  longer suggests editing the installed list, which made restores and repairs
  refuse to run; it changes only with an update. A full backup drive, a
  different drive at the backup drive's letter and a protected folder's drive
  that doesn't answer now each get their own explanation and next step. Before,
  the first two said to reconnect the backup drive and the third blamed the
  backup drive.
- **Protection is neither too calm nor too loud.** A backup missed while the
  PC was off, asleep or signed out no longer turns the page red the moment
  you sign in: Windows starts such a backup by itself, so Protection says
  **Catching up** in a neutral color and asks for nothing. If the backup has
  not started 45 minutes after you sign in or wake the PC, it is **Backup
  overdue** again, with **Back up now**. An off-site copy whose nightly
  check has not worked for two days (or that has shown a check as running for
  that long) no longer says there is nothing to do: the card warns, says to
  leave the PC on and signed in overnight, and what to do if that does not
  help. A backup cut short by a sign-out or shutdown is shown as interrupted;
  before, it could show as still running for up to a day, with **Back up
  now**, folder changes and restores turned off. Setting the PC's clock back
  no longer pauses the status checks, the notices or the wait after **Back up
  now** for as long as the clock went back. And when a sign-out or shutdown is
  cancelled, Rewindle is still running in the notification area; before, it
  had already quit.
- **Dashboard buttons and lists behave.** "See what happened" under a failed
  backup stayed greyed out until a run was picked in Activity; it now opens
  that run's details at once. A double-click on Back up now, Stop backing up,
  Add folder, Restore now and the other buttons that ask for something sent the
  request twice, so a second confirmation opened or a red "wait" message stayed
  on screen. Each of them now stays off until its first press has been
  answered, and Rewindle never starts a second folder change while one is
  waiting for Windows approval. Double-clicking **Close** or **Browse** in
  Restore, or pressing Escape twice, no longer leaves it showing an error, or
  hidden while still open. When the backup status can't be read, Protection no
  longer adds "No verified backup yet" under it. "Last 7 days" and the other
  ranges in Activity move on at midnight instead of turning into fixed dates.
  Restore lists the newest 50 backups, with **Show older backups** for the
  rest, so a long backup history no longer slows the window down; the search
  still looks through all of them. Review restore and Restore now check the
  restore folder without freezing the window while a sleeping drive wakes up,
  and the restore still starts only if that check passes. An open **Add
  folder** window now says what is blocking the change, instead of announcing a
  Windows prompt that never appears.
- **Restoring a file or folder with square brackets in its name works.**
  Choosing something like `Photos [2020]` or `Notes[1].txt` restored nothing,
  or a different item with a similar name (`Photos 2`, `Notes1.txt`), and the
  restore still said it was complete and verified, because the backup service
  reads `[` in a name as the start of a pattern. Rewindle now hands over every
  chosen name exactly as it is written. After the restore it also looks for
  each item you chose in the folder you restored to; if one is not there, the
  restore ends as incomplete and says what to try next, instead of reporting
  success. However many restores you run, **Check recovery readiness** still
  finds your last restore drill.
- **A folder that holds WSL links can be backed up.** The backup service can't
  store the links, pipes and devices that WSL (Windows Subsystem for Linux)
  keeps on a Windows drive, so a protected folder with any of them, such as a
  project checked out from inside WSL, made every backup end as incomplete.
  With no complete backup, Restore and clean-up of old backups refused to run.
  Each backup now finds these items while it checks your folders and leaves
  exactly those out, so it completes and is verified; Windows links and
  junctions are backed up as before, and nothing needs to be added to the
  exclusion list. An item is left in when it can't be named exactly (for
  example, another item next to it has the same name in other letter case), or
  when there are more than 1,000 of them; for those, the backup behaves as it
  did before. If WSL puts a real file or folder where one of them was while
  the backup runs, that backup ends as incomplete rather than miss it quietly.
- **The nightly Google Drive check survives an update that changes its
  password helper.** The check keeps its own copy of the small helper that
  hands rclone its configuration password. After an update, registering the
  check again stopped whenever the new version's helper was different, even
  in line endings only, and the only way on was to set the check up from
  scratch. Registering it again now swaps in the new helper while no backup or
  check is running, keeps the earlier copy in the check's evidence folder, and
  changes nothing when the copy is a helper no version of Rewindle shipped or
  comes from a newer version. The helper also hands over a password with
  letters outside English, such as an accented letter or the euro sign, the
  way rclone reads it; before, rclone received the wrong bytes and could not
  open its configuration.
- **Browsing a backup's folders works.** In Restore, Browse files and the "Go
  straight to" buttons answered "That folder could not be opened" for every
  folder, so single files and folders couldn't be picked by browsing. A folder
  no longer lists itself, and going straight to a folder that the chosen backup
  doesn't have says that it isn't in that backup. **Browse files** also stays
  available after choosing a shortcut to a folder the backup doesn't hold, and
  that message no longer offers a **Try again** that could not work.
- **Restore copes with names in any language.** A folder holding a name with an
  accent, a curly apostrophe, an emoji or non-Latin letters couldn't be opened,
  and a search that matched such a name failed. When a backed-up folder's own
  path had one (a user folder such as José), the dashboard couldn't even list
  the backups. With such a letter in the backup folder's path, an update or a
  reinstall refused the folder, saying the recovery tools folder held files
  from something else, after Reinstall or repair had already removed the app.
- **Much larger folders open in Restore, and the filter searches all of them.**
  A folder with about 20,000 files directly in it couldn't be opened. About
  twice as many now fit, and past that Rewindle says to tick the folder itself
  or to use Find a file. In a folder with more than 1,000 items the filter
  looked only at the first 1,000, so it said "No matching files" for files that
  were in the backup. The filter now matches names only: text from the folder's
  own path matched every item, so a file past the first 1,000 could stay
  hidden.
- **A restore that runs into trouble says why and keeps its result.** A restore
  onto a drive that fills up, or with thousands of file errors, no longer fails
  because Restic wrote too much, and a source drive that can't be read no
  longer stops a restore to another drive. A temporary file left behind by a
  power cut no longer blocks every later restore, clean-up or move of the
  backup location. A folder left by an unfinished restore is named as such, and
  the advice after choosing a system folder no longer suggests Documents.
  Restored copies of folders such as C:\Users can be moved and deleted by the
  person who restored them, and `restore.py` run by hand shows Restic's output
  and its password question.
- **A backup cut off part-way no longer stops every later one.** After a power
  cut, a forced shutdown or an unplugged drive, Restic's leftover lock made
  later backups, checks, clean-ups or restores fail until someone repaired it.
  The next backup, clean-up, restore or Setup reinstall now removes a lock that
  Restic judges stale, and never while Restic is running. **Repair stale
  locks** also works when there is a lock: Recovery readiness could not read
  Restic's list of locks, so the button stayed dimmed.
- **A locked or unreachable backup is no longer blamed on the saved password.**
  Rewindle says the backups are locked, or that it couldn't open them, and
  keeps the password wording for a password that really doesn't open them. A
  restore that can't start says which of these it was, instead of "Restore
  report is not bound...". With the backup drive unplugged, or Google Drive not
  running, Restore says that it could not open your backup location, instead of
  showing a technical error such as "Cannot find drive". A restore that meets a
  running backup or an unfinished change says so in plain words.
- **The PC stays awake while Rewindle works.** A backup, Google Drive check,
  restore, location move or clean-up is no longer paused by the idle sleep
  timer. While the Google Drive check is only waiting (for uploads, Google
  Drive, the network or a backup), it keeps the PC awake on mains power only,
  so a PC on battery sleeps as usual, and the check carries on waiting when it
  wakes. You can still put the PC to sleep yourself, and some PCs on battery
  still sleep a few minutes after their usual timeout.
- **A backup that can't start now says so.** A renamed or missing backup
  folder, another drive at its letter, a program file removed by antivirus, or
  a change to your folders or backup location that was cut short used to leave
  nothing in Activity or the logs. Each is now recorded as a failed backup,
  with what to do, and a backup cut short, for example by a shutdown or power
  cut, appears as **Interrupted**. Once you have made the repair it asked for,
  or chosen **This is the new drive**, Protection asks you to back up instead
  of repeating the request.
- **A folder change that was cut off no longer stops Setup later.** If you
  removed Rewindle with such a change unfinished, the part-written files beside
  the recovery tools made Setup refuse your backup folder as holding something
  else. Setup now removes them.
- **A stopped backup says what is really wrong.** A drive unplugged or filled
  during a backup is reported as that, not as a failed backup step or check,
  and online-only files, a protected whole drive and a full PC drive holding
  Google Drive's cache each have their own message, instead of a missing folder
  or a full backup drive. Run details show Restic's own reason.
- **The first backup shows its progress and time left** instead of staying at
  4% while it calculates, and the first steps of a backup no longer say that
  Rewindle doesn't recognise the current step. The dashboard that starts when
  you sign in now runs at normal priority (after the next update or reinstall).
- **Unusual changes can no longer slip past.** Each backup is now compared with
  your last checked backup, so files changed or encrypted before an unfinished
  or cancelled run are still counted and held for review. The warning stays
  until you confirm it instead of disappearing after the next backup, Activity
  and run details mark the backup that changed far more than usual, and the
  warning says when the last backup before the change finished.
- **A failed check of your saved data is no longer forgotten.** Rewindle reads
  the same part again until it passes, and Recovery readiness shows the check
  as failed until then, instead of the next run checking a different part and
  reporting Verified.
- **A replaced or reformatted drive no longer stops backups for good.**
  Rewindle now says that the drive changed, and **This is the new drive** on
  Protection lets backups carry on, after you confirm and Windows asks for your
  permission.
- **Folders that could never be backed up are refused when you choose them.** A
  whole drive, a folder Rewindle always leaves out (such as one inside
  node_modules) and, with open-file backup on, a folder on a USB stick, memory
  card or non-NTFS drive are refused with the reason, instead of failing later
  or being backed up empty. Removing your only folder is no longer offered;
  Rewindle says to add the new folder first. A folder that Rewindle always
  leaves out, such as a `node_modules` inside a protected folder, is no longer
  called already included.
- **OneDrive folders are explained.** Rewindle and Setup say that OneDrive
  folders can't be backed up yet, instead of suggesting you download their
  files. Setup no longer selects a folder OneDrive keeps and then refuses it as
  a link, and one you add is explained, with a button to leave it out. Setup's
  Protected folders page says at the top which folders won't be backed up,
  marks them, and no longer says your main folders are already chosen.
- **A folder change that can't be confirmed is no longer reported as "nothing
  changed".** Rewindle reads its settings again and says what it can see, and a
  removal no longer keeps saying it is waiting for the Windows prompt after you
  answered it.
- **A folder change, move or key change that stops part-way can be finished.**
  Backups stayed paused with nothing that said why or put it right. Protection
  now says which change didn't finish: **Repair interrupted folder change**
  puts the folder list back as it was, and **Resume key rotation**, now always
  available while a key change is waiting, finishes that one. Until then
  folders can't be added, removed, left out or included again, and Change
  location waits. A key change that fails before anything on the PC changed no
  longer pauses backups. Setup and the uninstaller ask you to finish a stopped
  change first. If Rewindle was already removed, the install finishes an
  unfinished key change, or puts back the password from before it when you
  chose other backups, or a new folder while the old backups can't be reached;
  a change it can't finish it sets aside, or it stops, and says what to check.
  While a key change is unfinished, **Restore** and **Edit schedule** are off
  and say why, instead of failing after the Windows prompt. The
  notification-area icon shows the amber mark at once and says that backups are
  paused, and Protection no longer says that the local backup needs no
  attention while the next backup can't run. A resumed key change gives up the
  new key only when that key doesn't open your backups, not over a time limit
  or a drive that stops answering.
- **Rewindle keeps working after a reinstall or update.** Installing over the
  kept records took away permissions Rewindle needs, so Restore, Edit schedule,
  folder changes, Cancel backup, Change location and clean-up were refused
  afterwards, the next key change could stop every backup, confirming unusual
  changes was refused, and the recovery check turned red, asked you to confirm
  changes you had already confirmed or couldn't read your restore drill
  history. Installing again also repairs a PC already in that state.
- **A reinstall keeps your folders, your schedule and the open-file setting.**
  Setup started again from the suggested folders and 02:00, so a folder you had
  added could silently stop being backed up, and a paused or weekdays-only
  schedule came back daily and turned on. It now fills in what you had, also
  the time from earlier alphas, shows a folder that is no longer on the PC and
  names, before installing, any you leave out. The days, a pause and the
  catch-up, wake and battery choices are kept too, and Setup says them before
  it installs. While automatic backups stay paused, no first backup is started.
  If an earlier version has already been removed, only the time of the schedule
  is known. Setup can't take a folder with a semicolon in its name; add it
  again in Rewindle afterwards.
- **Reinstall or repair checks before it removes anything.** Rewindle is
  removed only if Setup can install again on your backup location. Until it
  has, Setup says that backups are off, also after a cancel or a failure, and
  asks before closing. Once the scheduled backups are removed, Setup asks
  before closing even if the removal then failed, and a question left open
  can't close the window after the installer has started.
- **Trying again keeps your earlier backups.** Reinstalling before the first
  backup, or trying again after an install that failed, goes on with the
  backups already in the folder instead of starting a second history that hides
  their earlier days.
- **Uninstall leaves running work alone and can be run again.** It removes
  nothing while a restore, move, clean-up or key change is running. If a file
  is still in use, it keeps what it needs to try again, from Installed apps
  too, instead of leaving a folder that neither Setup nor Uninstall would
  touch, and an install cut off while copying files can be uninstalled. Setup
  uses its own uninstaller unless the installed version is newer. An uninstall
  started from Installed apps that stops now says what to do next, and whether
  scheduled backups are off.
- **Backups on a nearly full drive can be connected again.** Setup now warns
  about the low space instead of saying the drive isn't available, and doesn't
  start a first backup there; backups run once there is more room. It says your
  earlier backups are on a drive only when it finds them, and no longer says
  your folders probably won't fit when you carry on with existing backups.
- **Setup says why something failed.** A failed backup location step keeps its
  reason, and over existing backups it is no longer reported as a recovery key
  failure. Why an installation failed is in Setup's log, which also keeps the
  log of the run before. When Setup can't prepare its protected copy, it says
  why and that nothing was changed.
- **Setup keeps the recovery key in view.** Closing it while a new key is still
  only on this PC asks first, and the last page keeps its warning after a copy
  saved to this PC or to the backup drive. A restarted graphics or helper
  process no longer stops Setup, and if its page is lost after installing, the
  window says Rewindle is installed and where your recovery key is.
- **Setup works in more situations.** It works when your temporary folder has
  been moved, or when you choose Run as administrator, and stops with an
  explanation when it runs as another account than the one signed in to
  Windows. A standard account is told at the start that it can't set Rewindle
  up, why another account's password won't help, and to sign in again once it
  has been made an administrator. The elevated window of the console installer
  or uninstaller now waits for Enter, so you can read it. A backup location
  inside a protected folder is pointed out where you choose it, and cancelling
  while Setup checks your choices is no longer described as a refused Windows
  prompt.
- **A backup folder on an ordinary drive lettered G: works.** Setup and Change
  location accepted it, and then every backup and restore refused it as if it
  were Google Drive. Only a folder inside `G:\My Drive` is treated as Google
  Drive now.
- **A backup drive that gets a new letter no longer needs Disk Management.**
  Choose Change location and pick your backup folder on it: Rewindle checks
  that it is the same drive and uses it there, copying nothing, and writes the
  new folder into your recovery key. Setup accepts that folder too, and the
  "drive isn't connected" messages say what to do. If the change stops
  part-way, connect the drive and choose Repair. One case still needs Disk
  Management: a folder change or key change that was left unfinished can only
  be finished under the old letter, so Rewindle names that letter and asks you
  to give it back to the drive first. A new letter is offered only for the
  drive that really holds your backups, checked by its serial number. With that
  drive unplugged, Rewindle says so before Windows asks for your permission,
  and for a copy of the backup folder on another drive it says that Setup can
  carry on with it. If the drive is lost while a change of letter is
  unfinished, the message says how to remove Rewindle and set it up again. A
  lock left when the drive was pulled out no longer stops the change or its
  repair.
- **Moving your backups holds up better.** A move that stops part-way no longer
  gets stuck when the new drive is unplugged or dies, a file is locked during
  the clean-up, the PC restarts or a temporary file is left behind: your
  backups in the old location are kept, and Rewindle says where part of a copy
  may be left. Moving to Google Drive from the app works (Rewindle proposes a
  new folder inside the one you choose), and a later move back to Google Drive
  is no longer refused because of recovery tools left from before. A drive that
  isn't NTFS, a folder that isn't empty, too little space or recovery tools
  already next to it are refused before Windows asks for your permission. A
  large move reads each side in full once instead of several times over, its
  progress bar keeps moving, and it is no longer undone because Rewindle was
  reading its progress as it was written. A locked backup, an unreadable backup
  record or a record of another backup is refused before the whole backup is
  read, and while Rewindle only checks or reads your backups it says
  **Checking** instead of counting 0 B of 0 B. The lock left by a move cut off
  while the copy was being checked no longer stops **Repair interrupted move**.
- **A folder change says when the backup drive is away.** With the drive
  unplugged, a folder change is refused before Windows asks for your permission
  and says to connect the drive, instead of failing with "Directory does not
  exist".
- **Recovery readiness stays right after keys, folders or the location
  change.** After a key rotation, changing a folder or moving your backups
  turned the check red. A move now writes the new folder into your recovery
  key, and for a key that still names an old folder the window offers **Update
  recovery key**. With the backup drive unplugged, the check now says to
  connect it instead of "Recovery-health field is missing", and changes you
  have confirmed are no longer reported as waiting for you. It also says when
  the backup drive has a new letter, and fails a backup folder on a different
  drive from the one Rewindle was set up with.
- **Recovery readiness says what to do next.** It gives a next step for a
  missing or wrong recovery key and for damaged recovery information, and when
  your saved password doesn't open your backups either, it says to keep a wrong
  key where it is and check the backup folder. When your saved password and
  recovery key both open your backups but differ, it shows that and offers
  **Repair active credential**; before, **Rotate keys** failed and pointed at a
  greyed out button.
- **A recovery key you copied back works again.** When Setup carries on with
  your backups, it gives that key its protected permissions again, so restore
  and the recovery check accept it.
- **A failed repair says why.** **Repair active credential** failed without a
  message, and the other key repairs didn't give a reason. Each now says what
  stopped it, such as a running backup, another Windows account or a backup
  drive that isn't connected.
- **Setup can finish when the kept password can't be read.** A saved password
  made for another Windows account, or damaged, is written again from your
  recovery key when the key opens those backups, and new backups in another
  folder get a new one.
- **The manual restore instructions work as written.** For backups on a drive
  in this PC or a USB drive, the commands failed with "Access is denied" unless
  PowerShell ran as administrator. The instructions now say so, and the
  commands that only read add `--no-lock`.
- **The Google Drive check keeps up with updates and moves.** An update or a
  reinstall schedules the check again, or says that it couldn't, and the
  Off-site copy card says when the check isn't scheduled. A newer backup that
  didn't finish no longer fails it: it restores its test file from the latest
  verified backup, and the card doesn't say your backup settings changed. After
  you move your backups off Google Drive, the card stops showing that copy, the
  nightly check ends without reporting a failure, and uninstalling, updating or
  reinstalling is no longer refused because of its task. Setting the check up
  tries the password and sign-in, so a mistake shows then rather than at the
  next nightly check, and `-ReplaceAssets` sets it up again. A remote with
  another name than expected is named, with `-RemoteName`, instead of being
  reported as an internet problem. Setting the check up again now stops before
  anything is renamed while the check is running or when its task belongs to
  another account, and names the folder that keeps the earlier files as soon as
  they are moved.
- **Edit schedule and Cancel backup work on a normal install.** Windows leaves
  out of the backup task each setting that holds its default, and both required
  them, so after you approved the Windows prompt nothing changed and a running
  backup couldn't be stopped. A missing setting is now read as its default.
- **Back up now, Cancel backup and schedule changes say what happened.** When
  **Back up now** starts nothing, the message says what Windows recorded (busy
  with another job, the program couldn't start, the drive isn't connected, or a
  code) instead of always suggesting AC power. **Cancel backup** no longer says
  the backup had finished when the schedule couldn't be read, and a failed
  schedule change says whether the schedule was left unchanged, put back, or
  needs checking. A backup that Windows started but that has not reported yet
  is shown as **still starting**, not as not started.
- Moving the backup time earlier and restarting Rewindle no longer reports an
  overdue backup for a time that never existed, opening Rewindle while it is in
  the notification area brings up its window at once, and hidden animations no
  longer run during every backup.
- **Save problem report makes a file again.** It ended in a self-check error
  once a backup or dry run had run, after the Google Drive check had run, or
  with a Windows account or computer name such as User, Ken, Pat, Ted or Val.
  It stays available while an unfinished backup-location move is recorded and
  nothing is running, and no longer keeps names that follow an apostrophe or a
  semicolon in a path, such as the files in a folder called "Kids' school" or
  "Tax; divorce".
- **Backup logs no longer fill up with progress lines.** About ten were written
  a second, so logs grew for good and Run details and problem reports lost the
  early errors of a long backup. One a minute is now kept. Logs written before
  stay as they are.
- **Zoom, contrast themes and screen readers.** At 175-200% on a small screen,
  the folder chooser, run details, Restore and clean-up dialogs no longer cut
  off their bottom buttons; in a very short window the whole dialog scrolls. In
  Windows contrast themes the selected backup in Restore is readable again, and
  the clean-up list shows which of To remove and Staying is selected. With a
  screen reader, Setup no longer reads folder sizes and file counts over and
  over while it measures.
- **Names that end in a dot or a space are no longer lost without a word.** The
  backup service can't read a file or folder with such a name. It left it out
  without saying so, or, where an item of the same name without the dot or space
  was beside it, saved that one's contents instead. Protection and the run's
  details now say which names are not in the backup, so that you can rename
  them. Everything else is backed up, checked and counted as verified as before.
- **Google Drive's cache is no longer backed up.** Protecting your home folder
  or AppData also backed up the cache that Google Drive for desktop keeps on
  this PC, which with backups in Google Drive holds copies of the backup's own
  files. Rewindle now leaves it out.
- **An unusual file name can no longer stop the status from being saved.** A
  name that is not valid Unicode, on a file the source check reported, left
  every backup looking interrupted.
- **Damaged saved data now comes with advice.** When a check finds damage, a
  run's details and Recovery readiness say to start new backups through Setup's
  **Reinstall or repair**, in a new, empty folder on a drive in your PC or a
  USB drive (not in Google Drive, and not next to the old backup folder), and
  to keep the old folder for your earlier backups. Rewindle can't repair the
  damage, and **Change location** would copy it.
- **Starting new backups after a dead drive has steps that work.** When your
  backup location stops a reinstall, Setup now says how to start new backups on
  another drive, and the README has the steps. When old recovery tools are in
  the way, the message now names their folder and says what to do, also for
  Google Drive backups.
- **Smaller Setup fixes.** A folder that isn't on this PC can't be ticked and
  says how to add it again; backups whose recovery key is still needed no
  longer promise that Setup carries on with them; the last page says never to
  delete anything inside the backup folder when making room; questions open in
  the middle of the window; and the recovery key and time boxes have an edge in
  contrast themes.
- The architecture page told you to move the recovery key, which stops restores
  in Rewindle. Copy it and leave the original in place, as the README says. The
  README now says that Google Drive can be chosen in Setup and with **Change
  location**, and names the **Restore files…** button correctly.
- **The window no longer shifts out of place.** Moving to a button low on a
  long page could push the whole Rewindle window up, with no way to scroll it
  back.
- **A restore that stops near its end no longer says nothing was changed.**
  Files may already be in the folder you chose, and the message now says so.

### Security

- **Steps that run with administrator rights load PowerShell modules only from
  Windows.** Windows PowerShell looks in your Documents folder first, where any
  program you run could put a module that answers to the name of a built-in
  command and so runs with those rights. Setup's elevated step, the nightly
  Google Drive check, its password helper and its task installer now limit
  PowerShell to Windows' own modules before they run any command, and the
  backup service's other elevated steps now do it first too.
- **Nothing that runs as administrator is built in your own temporary folder
  any more.** The installer, the uninstaller and moving the backup location
  compiled small Windows helpers in your temporary folder and then loaded them
  as administrator, so another program running as you could have swapped them
  in between. They are now made in memory. The installer also downloads
  Microsoft's WebView2 installer into a folder only administrators can change
  and keeps it locked from its signature check until it has finished, and the
  rest of the install keeps its temporary files in such a folder too.
- **Protected tasks no longer take backup settings from your account's
  environment variables.** The scheduled backup, restores, the repair helpers,
  the nightly Google Drive check and Setup run with administrator rights, but
  Windows gives them the user's own environment variables, which any program
  the user runs can change without asking. A Restic or rclone setting planted
  there (a password command, a password or repository file, a pack size, a
  replacement for the Google Drive connection) could run a program with
  administrator rights, check the wrong account or make every backup fail.
  Every Python, Restic and rclone process they start now gets a short fixed
  list of variables taken from Windows itself, the Google Drive check keeps its
  read-only access and My Drive root in the connection itself, and Restic keeps
  its temporary files in Rewindle's protected data folder instead of the user's
  temp folder.
- **A restore or a move of the backup location can no longer be steered into
  Windows or program folders.** The restore checked the folder you chose and
  then wrote into it with administrator rights, but a program running as you
  could swap that folder for a link in between, so the restored files landed
  in Windows or Program Files instead. The chosen folder now stays open for the
  whole restore, so it cannot be moved, and the files go into a hidden folder
  inside it that only Windows and administrators can change, then move into
  your folder with its usual permissions. A folder inside Windows, Program
  Files or ProgramData is refused outright, with a suggestion of where to
  restore instead. Moving the backup location had the same gap: the folders
  it copies into, next to the new location, now stay open the same way until
  they get their final names, and only the backup's own files are copied, so
  nothing else in the old folder (a Google Drive folder, for example) comes
  along with administrator rights.
- **Setup and the installer are stricter about what they trust.** A Windows
  tool, or Microsoft's WebView2 installer, must now be signed by Microsoft
  itself: the signer is exactly Microsoft Corporation, through Microsoft's own
  root certificates. Before, any valid signature with "Microsoft" anywhere in
  the signer's name passed. Setup looks for the DLLs it loads by name only in
  Windows' System32 folder, so a file left next to it in Downloads is never
  loaded in their place. And the installer no longer uses a
  `C:\ProgramData\ResticBackuper` folder that Administrators don't own, since
  any account can create one there: it says so and asks for the folder to be
  moved away, and it creates that folder already owned by Administrators.
- **A program running without administrator rights can no longer stop your
  backups.** Every backup and every protected change first takes a lock file
  in the backup service's folder. That file could be read by your account, and
  reading was enough to hold the lock, so any program you ran could keep every
  backup from starting. Now only Administrators and Windows can open it. An
  older lock file is repaired the next time a backup or a protected change
  starts, even while a program holds it open, and Setup protects it again
  after it sets the folder's permissions.
  The dashboard now prepares every request for administrator approval, and
  checks every answer it gets back, with one shared set of checks. Two older
  copies had fallen behind the rest: one quoted line breaks loosely, and one
  accepted a restore answer with weaker permissions than the others allow.
  The GitHub workflows now run only actions pinned to an exact commit, and the
  release workflow publishes a signed record of how each download was built,
  which `gh attestation verify` checks. Releases are still not code-signed.
- **A backup no longer goes through a link.** If a protected folder, or a
  folder above it, has been replaced by a junction or symbolic link, the run
  stops, names the link and backs up nothing, and each protected folder is held
  open until Restic has read it. Before, a link above a folder was followed
  with administrator rights, and a folder that had become a link was saved as
  an empty entry. Under Protected folders you can add the real folder and
  remove the linked one.
- **The tasks that run with administrator rights start a native program.** The
  backup and Google Drive check tasks started a .NET launcher, into which a
  program running as you could load its own code. Building from source now also
  needs the Visual C++ compiler. SECURITY.md says what still applies to the
  actions you approve at a Windows prompt.
- **Restic 0.20.0, and safer restores.** Restic 0.19.1 could be made to write
  outside the folder you chose. Rewindle also refuses, before writing anything,
  a restore where a link and another item have the same name apart from capital
  letters, or where a name holds a colon. Names that differ only in periods or
  spaces at the end count as the same name, as Windows reads them. Where the
  record of one folder is damaged, the names are checked folder by folder, so
  that the rest of that backup can still be restored. If the record of one
  backup is damaged, Rewindle still lists, searches and restores the others,
  and says how many it left out; Setup on a new PC still takes over the backup
  plan from them; and moving the backup folder is then refused before anything
  is copied.
- **Only Administrators can change Rewindle's protected records.** A program
  running as you could write the record of reviewed changes and silence the
  warning about unusual changes. Key rotation records and a repaired password
  file could be changed the same way.
- **A program running as you can no longer redirect Setup's permission
  changes.** During an install your account could write to Rewindle's folders
  before Setup reset their permissions as administrator, so a planted link
  could aim that at other folders. Your account can now only read them, Setup
  refuses a link it finds in or above one, and it holds each folder in place
  while it works, so a folder above it can't be swapped for a link.
- **Releases and protected results are checked more strictly.** The release
  workflow builds and attests a release only from a tag named `v` followed by
  the contents of `VERSION`, on a commit whose CI run passed. The repository,
  restore and clean-up managers check the permissions on their protected
  results as strictly as the other managers do.
- **Setup checks its planning script before running it.** Started with Run as
  administrator, it could run a script that another program had swapped in the
  temporary folder. The script is now held open and checked against Setup's own
  copy while it runs.
- **The Google Drive check's setup creates its working folder locked.** For a
  moment the folder had the permissions of ProgramData, so a program already
  running as you could plant a link in it and have the elevated setup change
  the permissions and owner of files elsewhere. The folder is now protected
  from the moment it exists, and one that holds a link is refused.

## [0.2.0-alpha.2] - 2026-10-08

### Added

- A machine-readable backend for setup programs, specified in
  `docs/setup-contract.md`:
  - `Install-ResticBackuper.ps1 -PlanOnly -PlanOutput <file>` validates the
    choices with the same functions a real install uses, changes nothing, needs
    no elevation and writes one JSON document: errors and warnings with stable
    codes and plain-language messages, the resolved configuration, defaults,
    and a description of the PC (drives with an eligibility verdict and a
    recommended backup drive, Windows and .NET versions, WebView2, Google Drive,
    an existing installation, the standard folders).
  - `-Unattended -ExpectedUserSid <sid> -ProgressPath <file>` on the installer
    and the uninstaller append one JSON line per phase and always end with a
    result line, including on failure. The installer reports whether the user
    can read the recovery key, and its new verification phase checks the
    finished installation.
- Tests: a hermetic suite for plan mode, the progress feed and the decision
  functions (`tests/Test-InstallPlan.ps1`), static checks that tie the scripts to
  the contract (`tests/test_setup_contract.py`), and an end-to-end CI test that
  really installs and uninstalls on the hosted runner
  (`tests/Test-InstallerContract.ps1`).
- **Rewindle Setup wizard.** The setup program is now a graphical wizard
  (`installer/setup`: a WPF and WebView2 host; the pages are
  `src/dashboard/web/src/setup`) in place of the console prompts: Welcome, What
  to protect (folder cards with live sizes), Backup location (drive cards with
  free space and plain warnings), Schedule, Review, Install, Recovery key and
  Done, with a maintenance page when Rewindle is already installed. It runs as
  the person who started it, asks the installer to describe the PC and check
  the choices without elevation, asks Windows for permission once to run the
  install, and shows the installer's progress. It offers to install a missing
  WebView2 Runtime after checking Microsoft's signature on the download.
- `npm run dev:setup` serves the wizard in a browser with invented sample
  computers (`?scenario=fresh`, `no-second-drive`, `drivefs`,
  `existing-install`, `legacy-installed`, `unsupported-os`, `plan-errors`,
  `install-failure`, `uac-declined`, `key-unreadable`, `goes-online-only`), and
  `npm run build:setup-demo` makes a static copy. The sample is not part of the
  setup program; the build checks the bundle for it.
- `tests\Test-SetupHost.ps1` checks the setup program's logic without starting
  it or the installer, `tests\Test-SetupWindow.ps1` opens the real window against
  fakes and takes a screenshot of every page, and CI runs the first.

### Changed

- `-Schedule` is checked in the script body instead of by a parameter attribute,
  so a plan can report a bad time; a real install still checks it first. A
  network repository path is now refused before any probe reaches the network.
- `build\Build-Release.ps1` builds the setup program with
  `installer\setup\build.ps1`. The ZIP still carries `Install.cmd` for console
  installs. The WebView2 SDK pin and the deterministic ZIP helper moved to
  `build\RewindleWebView2.ps1` and `build\RewindleZip.ps1`, shared by the
  dashboard and setup builds.
- A reinstall over the state an uninstall kept continues the same backup plan,
  which the engine requires. When it uses another backup location, the kept
  recovery key is rewritten to name it once the reinstall has succeeded
  (`initialize_repository.py --commit-recovery-key`); a reinstall that fails
  leaves the key as it was.
- The uninstaller removes a leftover Installed apps entry whose program folder
  is already gone, and keeps, with a warning, a Start menu shortcut or Installed
  apps entry it can't prove is Rewindle's. Setup explains that a new install
  won't run over such an entry.
- README and release notes show the setup wizard (`docs/images/setup/`).

### Security

- Setup runs as the person who started it. Only the installer and the
  uninstaller run elevated, and a script from Setup's own bundle runs from a
  copy staged in an administrator-only folder and checked against the SHA-256
  hashes Setup took when it unpacked the bundle.
- The elevated installer's progress file is owned by Administrators and only
  they and SYSTEM can change it; Setup trusts no other file, and a success
  report from an installer that exits with an error is a failure.
- Setup holds Microsoft's WebView2 bootstrapper and its own WebView2 libraries
  open from the moment it checks them until they are used, runs and loads them
  by their resolved paths, keeps its temporary folder out of the DLL search
  order, and serves its own pages from memory instead of from disk.

## [0.2.0-alpha.1] - 2026-10-03

The first Rewindle release from this repository: the engine and the Rewindle
dashboard are built, installed and tested together. Windows x64 only.

### Added

- The Rewindle dashboard (WPF host, WebView2, React interface) ships with the
  engine. The release build packages it, the installer puts it in the
  protected install root, and it starts in the notification area at logon.
- Engine profiles. Every engine identity (install and state roots, tasks,
  launcher, request domains, result schemas, mutex and event names, cloud and
  dashboard folders) lives in one `EngineProfile`. The default profile is this
  repository's engine (`ResticBackuper` names); a legacy profile keeps
  installations of the earlier personal edition (`ResticPersonalBackup`)
  working. The dashboard chooses the installed engine automatically (Rewindle
  first), `--engine rewindle|legacy` overrides, and with neither installed it
  shows an **Engine not installed** screen listing where it looked, with a
  details line to copy into a bug report. See `docs/engine-contract.md`.
- **Settings > About Rewindle**: app version, engine and engine version, MIT
  License, "Powered by Restic", the project address, and **Open licenses
  folder**. The engine and its version also appear in diagnostics.
- `--version` and `--help` command-line options.
- A guided restore asks Windows for approval once: `Manage-Restore.ps1
  -Operation session` serves the snapshot list, any number of folder listings
  and one restore over a private, verified named pipe, then ends (also after 10
  idle or 60 total minutes, when Restore closes or the plan changes). Choosing
  a backup no longer reads its root, folders already read are not read again,
  and engines without `engine-capabilities.json` (and the legacy edition) keep
  one approval per step. See `docs/engine-contract.md`, section 9.
- A sample-data mode for the dashboard interface (`npm run dev`,
  `npm run dev:demo`, `npm run build:demo`) for development and screenshots.
  It is not part of the build that ships in the app.
- A backup can be cancelled during the wrapper's preflight phases (checking
  repository storage, preflighting sources, authenticating the repository).

### Changed

- Dashboard UX overhaul:
  - **Protection status consistency.** Local backup, Off-site copy and Restore
    test each have their own card with their own evidence and time, and
    Settings shows the same cards. The status line says when the last backup
    was verified and flags a missing folder or backup drive. A status file that
    is briefly unreadable is not shown as a failed backup, and the page dims
    instead of looking live when it loses the desktop app.
  - **Off-site copy is optional and neutral.** The card is called "Off-site
    copy" and names a provider only when the evidence does. Without an
    off-site copy, one quiet line says **Off-site copy · Not set up
    (optional)**.
  - **Keyboard-accessible Activity.** Arrow keys, `Home`, `End`, `PageUp` and
    `PageDown` move between runs, `Enter` opens run details, `Space` selects,
    `/` focuses the search and `Esc` clears it; the trend charts are keyboard
    navigable too. Filtered views say how many runs they show, and failed or
    cancelled runs are marked on the charts instead of plotted.
  - **Guided restore improvements.** Clearer steps, selections kept when you
    return to the same snapshot, a clickable folder path, paging for long
    folders, destination checks (network paths, reparse points, overwrite
    conflicts) with a free-space warning, inline **Try again** for unreadable
    folders and after a declined approval, and **Open restored folder** bound
    to the folder the restore manager reported.
  - **Accessibility and contrast.** Screen-reader announcements for backup
    progress and results, named page regions, focus that returns where it
    belongs, status that never relies on color alone, contrast fixes in both
    themes, and `Ctrl+=` / `Ctrl+-` / `Ctrl+0` zoom from 80% to 200% with a
    layout that reflows. Windows High Contrast and reduced motion are respected.
  - **WebView2 crash recovery.** A crashed page or browser process is reloaded
    automatically (up to three times in five minutes) before the app offers
    **Reload**; a page that stops responding gets **Keep waiting** or **Reload**
    after 15 seconds; a missing runtime offers Microsoft's download.
  - **Diagnostics redaction.** Exports replace whole paths (with either slash
    direction), Windows user and computer names, account IDs, email addresses,
    long tokens and cloud-proof hashes. A final check refuses the export if
    anything remains, the crash log is left out if it cannot be made safe, and
    the manifest lists every skipped document with its reason.
  - The sidebar shows the Rewindle mark and name; protected folders are shown
    by their own names.
- A direct Google Drive (DriveFS) proof is bound to the repository of the
  installed backup plan instead of a fixed path, for both engine profiles.
- `VERSION` is the only version source. The dashboard, task launcher and setup
  program take their version resources from it, `web/package.json` follows it,
  and the release build refuses binaries whose version disagrees.
- The dashboard executable is `ResticBackuperDashboard.exe`, the name the
  release build, installer and uninstaller expect.
- The installer suggests only standard Windows folders as default sources. The
  Installed apps entry names the publisher and links to the project.
- CI builds the dashboard and runs its regression checks.

### Removed

- The macOS desktop host, the landing site and the macOS release workflow.
  They are not part of this Windows-only repository.
- The sidebar's single-item workspace switcher and the top-bar breadcrumb.

### Fixed

- A successful anomaly review was reported as failed because the dashboard
  expected a different acknowledgement scope; each profile now accepts its
  engine's scope and uses wording that matches it.
- Preflight backup states showed as "Unknown" and could not be cancelled.
- Restore results larger than 2 million characters (up to the engine's 8 MiB
  limit) failed to parse.
- Recovery-drill progress showed only its first update.
- Run details had no explanation for `repository_storage_unavailable`.
- The folder picker now also refuses the engine's protected recovery-tools
  folders.

### Security

- `Manage-Sources.ps1` answers through the dashboard's nonce-bound,
  digest-checked protected result channel (`SourceManagerResults`), and
  installed runs require it.
- The dashboard again requires the immutable-evidence, asset-manifest and
  binary-stream bindings of a direct cloud proof, reads the proof from the
  verifier's `evidence` folder, and redacts cloud-proof hashes and paths from
  diagnostics.

## [0.1.0-alpha.8]

### Added

- Adds an in-app, same-user-UAC recovery drill that restores a bounded sample
  from the latest current-plan snapshot with the independent recovery key and
  keeps the protected result available for review.

### Changed

- Requires Restic verification plus independent canary, size, and exact-
  inventory checks before atomically recording protected restore evidence.
  Failed or partial output is retained but cannot clear Recovery Readiness.
- Binds qualifying history to the current plan, configuration generation,
  repository identity, exact snapshot, plan binding, and representative-drill
  credential source; malformed, stale, legacy, partial, or writable evidence
  fails closed.

### Security

- Hardens the bounded dashboard probe and restore-manager result channels, and
  extends regression and release-artifact coverage for the guided workflow.

## [0.1.0-alpha.7]

### Fixed

- Fixes direct-cloud latest-snapshot verification under Windows PowerShell 5.1
  by explicitly normalizing Restic's top-level JSON array instead of allowing
  `ConvertFrom-Json` to preserve it as one pipeline object.
- Validates every direct-cloud snapshot object, full lowercase identity, and
  RFC3339 timestamp before restore. Malformed JSON shapes, missing or
  non-string fields, duplicate identities, invalid offsets, and timestamps with
  unsupported precision fail closed.
- Orders Restic RFC3339Nano timestamps without losing the eighth or ninth
  fractional digit, normalizes numeric offsets to UTC, and requires the
  protected last-success snapshot to be among the newest direct-cloud
  snapshots before publishing verification evidence.

## [0.1.0-alpha.6]

### Added

- Adds an explicit `google_drivefs_stream` storage mode whose sole live Restic
  repository is a strict descendant of Google Drive for desktop's **My Drive**
  streaming mount. Recovery tools, credentials, protected state, and the
  recovery key stay on NTFS outside DriveFS.
- Publishes immutable schema-2 cloud evidence only after repository identity,
  case-sensitive paths, byte counts, MD5/SHA-256 hashes, unique provider IDs,
  the latest complete snapshot, and a direct-cloud canary restore agree. The
  dashboard rejects stale, legacy, or differently bound evidence.

### Changed

- Makes repository relocation into DriveFS transactional: copy into a
  nonce-bound sibling stage, verify an exact path/size/SHA-256 inventory,
  repository identity, snapshot history, and `restic check`, then publish with
  a same-parent rename while retaining the old repository.
- Replaces the alpha.5 local-mirror design with an optional verification-only
  task. It compares the live repository against an exact read-only Google Drive
  API inventory and performs an independent canary restore through the direct
  cloud backend; it never copies, deletes, prunes, or rewrites repository
  objects.
- Clarifies destructive-change review in DriveFS mode: acknowledgement controls
  later maintenance decisions but cannot pause uploads from the sole live
  streamed repository.
- Extends release and regression coverage for DriveFS validation, transactional
  repository moves, cloud inventory and verifier behavior, verification-task
  installation, dashboard evidence handling, and a disposable real Restic
  backup-and-restore test from the packaged artifact.

### Fixed

- Keeps primary and cloud-verifier task-definition evidence distinct, permits
  Task Scheduler's valid omission of the default-enabled XML field, tolerates
  inherit-only `OWNER RIGHTS` entries omitted by the .NET managed ACL view, and
  uses real same-directory backup paths for Windows PowerShell 5.1/.NET atomic
  replacement of cloud evidence and dashboard state.

### Security

- Protects the cloud verifier with the shared run-lock handshake, an elevated
  interactive task, a four-file size/hash manifest, strict ProgramData ACL and
  reparse-point checks, CurrentUser DPAPI, and binary-safe native-output
  capture.

## [0.1.0-alpha.5]

### Added

- Adds an optional, post-install Google Drive for desktop mirror task that keeps
  the live Restic repository on local storage, stages only missing immutable
  files outside the provider root, promotes complete files without overwrite or
  deletion, and publishes a committed generation only after exact SHA-256/MD5
  inventory checks, Restic authentication/check/restore, and DriveFS upload
  confirmation.
- Uses the protected backup run lock through a read-only byte-range handshake,
  so the limited-user mirror task coordinates with backup and configuration
  operations without weakening the protected ACL or running user-writable code
  elevated.
- Adds bounded off-site telemetry to the dashboard, distinguishing failure,
  in-progress, locally verified, provider-confirmed, and restore-verified states.
- Ships fail-closed DriveFS metadata verification, repository-ID-scoped public
  destinations, a 48-hour task ceiling with one 24-hour provider deadline, and
  disposable transaction/provider regression tests.

### Fixed

- Fixes strict cloud-placeholder preflight on large Windows source trees by
  using extended-length paths, pruning only directories definitely covered by
  the active Restic exclusion file, and tolerating only descendants that
  disappear during enumeration. Included access errors and cloud-only content
  continue to fail closed.

## [0.1.0-alpha.4]

### Added

- Adds a dedicated **Restore** page and UAC-protected Restore Center for
  browsing immutable snapshot IDs and restoring selected content to a new or
  empty non-overlapping destination with verification and bound reports.
- Safely surfaces pre-plan snapshots as **Legacy / unbound** only when their
  computer, scheduled tags, and complete source set exactly match the current
  protected configuration. Browsing or restoring one requires its full
  immutable ID and restore adds a separate explicit warning; metadata is never
  rewritten or retagged.
- Adds **Recovery Readiness** checks for repository identity, the active DPAPI
  credential, the independent recovery key, portable recovery tools, capacity,
  Restic locks, and an alternate-location restore drill.
- Adds guided credential repair, Restic-confirmed stale-lock cleanup, and
  journaled key rotation that proves the new key while retaining the prior key
  and recovery document for rollback.
- Adds a protected repository-location workflow that copies to an empty local
  destination, verifies repository identity and snapshot history, atomically
  activates the new path, and deliberately retains the old repository.
- Makes repository relocation crash-safe across copy and every publication
  boundary with a durable recovery journal, destination ownership proof, exact
  rollback, and a dashboard recovery surface.
- Introduces stable plan IDs, monotonic configuration generations, exact
  source-volume identities, and strict cloud-placeholder preflight so stale
  requests, drive-letter reuse, and online-only data fail closed.
- Adds schedule-aware freshness monitoring that detects overdue protection even
  when process telemetry is stale or absent.
- Adds structured failure records, a bounded run-details dialog with suggested
  recovery actions, and redacted diagnostic ZIP export.
- Detects anomalously large deletion/change sets and holds their promotion for
  explicit, plan-bound review without deleting or modifying snapshots.

### Changed

- Refreshes portable recovery tools transactionally after protected plan
  changes while preserving their recovery-local executable and credential
  paths.
- Extends protected-operation interlocks so backups, source changes, schedule
  changes, restores, repository moves, and credential operations do not consume
  partially published state.
- Expands the automated suite with plan/source preflight, cancellation races,
  freshness, restore, repository-relocation interruption recovery, recovery
  health and repair, anomaly review, run-details, diagnostic redaction, and
  credential-rotation integration coverage.

### Fixed

- Runs the DPAPI password helper with isolated, no-site, no-bytecode Python
  flags so repository reads cannot create unmanifested runtime cache files.

## [0.1.0-alpha.3]

### Added

- Adds a confirmation-protected **Back up now** action that validates and
  requests the existing hardened scheduled task through Windows approval,
  without launching Restic or Python from the dashboard.
- Adds an **Edit schedule** workflow for daily or selected-day triggers and the
  supported missed-run, wake, and battery settings. A separate elevated manager
  binds the request to the installed task, verifies the result, and rolls back
  failed changes without starting a backup.
- Adds cooperative **Cancel backup** control for an exact active run. A
  per-run protected event requests one targeted Ctrl-Break; task termination and
  generic PID killing are not used, and child-exit races preserve normal success
  or failure semantics.
- Adds live System, Midnight, and Daylight dashboard themes with a persistent
  per-user selector and automatic Windows High Contrast handling.
- Provides an immediate, explicitly low-confidence ETA from comparable recent
  runs when no matching folder-set history exists, while preferring matching
  history as soon as it is available.
- Adds a responsive 1080-DIP layout that stacks backup scope and run-history
  views at narrower widths while keeping source management prominent.

### Changed

- Replaces the transient add-folder message with durable approval, applying,
  verification, success, cancellation, and failure states; motion follows the
  Windows animation and High Contrast preferences.
- Introduces a semantic color system across cards, charts, dialogs, tables,
  source controls, status badges, selections, and keyboard focus indicators.
- Refreshes dashboard hierarchy, spacing, headings, and contrast without
  adding telemetry or backup-health claims the protected state cannot prove.
- Replaces the web-style card grid with a compact native Windows utility:
  status and recent activity on the left, protected folders on the right,
  inline metrics, flat surfaces, and a compact activity-header sparkline.
- Targets a 1280 × 720 default window, shows more source paths above the fold,
  and stacks status, sources, then activity below 1080 DIPs while retaining a
  single page scrollbar.

## [0.1.0-alpha.2]

### Added

- Adds a persistent, high-contrast **Add folder** action and an explicit
  per-folder **Remove from future backups** action.

### Changed

- Moves the protected-folder inventory into the above-the-fold backup overview
  so the configured sources are visible without scrolling past telemetry.
- Clarifies that removing a source changes future backups only and preserves
  every existing snapshot; the required canary source remains protected.
- Makes four-file source-list changes crash-safe with a flushed protected undo
  journal. Backup and dry-run wrappers fail closed until an interrupted change
  is reconciled to its exact previous state.
- Aligns installation and later folder changes on the same local-drive policy:
  fixed or removable drive-letter sources, tightened to fixed NTFS while VSS is
  enabled; UNC and network sources remain unsupported.
- Improves dashboard keyboard navigation, focus visibility, accessible control
  names, action sizing, contrast, and status cues that do not rely on color
  alone.
- Compresses the backup-health presentation and gives source management
  priority over detailed metrics and run history, including on shorter windows.
- Documents an example nightly workflow: protection for software projects, a
  local Google Drive mirror, and personal folders, while excluding reproducible
  dependencies and build output.

## [0.1.0-alpha.1]

### Added

- Initial public alpha.
- Encrypted, incremental Restic snapshots on Windows.
- Optional VSS capture of open files.
- Highest-level Task Scheduler automation through a kill-on-close launcher.
- Read-only animated dashboard with run history and ETA estimates.
- Dashboard folder inventory with UAC-protected add/remove management; source
  removal does not delete historical snapshots.
- Exact source-set validation, repository structural checks, and canary restore
  verification before a run is marked successful.
- Guided ZIP installer with pinned, checksum-verified Restic and Python
  runtimes.
- Conservative uninstaller that preserves repositories, state, credentials,
  recovery keys, and recovery tools.

[Unreleased]: https://github.com/50sotero/rewindle/compare/v0.2.0-alpha.2...HEAD
[0.2.0-alpha.2]: https://github.com/50sotero/rewindle/compare/v0.2.0-alpha.1...v0.2.0-alpha.2
[0.2.0-alpha.1]: https://github.com/50sotero/rewindle/releases/tag/v0.2.0-alpha.1
