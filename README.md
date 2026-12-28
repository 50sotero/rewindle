<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/lockup-light.svg">
    <img src="brand/lockup-dark.svg" alt="Rewindle" width="320">
  </picture>
</p>

<p align="center"><strong>Backup you can verify.</strong></p>

<p align="center">
  A free, open-source backup app for Windows, powered by <a href="https://restic.net/">Restic</a>.<br>
  Backups protected by a password by default, a restore test after every run, and a dashboard that shows the evidence.
</p>

<p align="center">
  <a href="https://github.com/50sotero/rewindle/releases">Download</a> ·
  <a href="#install">Install</a> ·
  <a href="#restore-files">Restore</a> ·
  <a href="#build-from-source">Build</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

---

Rewindle backs up the folders you choose to a [Restic](https://restic.net/)
repository every day, protected by a password by default. A run only counts as
successful after Restic has checked the repository and Rewindle has restored a
small test file from the new snapshot and checked its SHA-256 hash. The
Rewindle dashboard shows that evidence, your run history, and guided restores,
and asks Windows for approval before anything changes.

> [!WARNING]
> **v0.2.0-alpha.2 is an early public test release.** Rewindle is a pet project,
> provided as is under the [MIT License](LICENSE), with no warranty. The
> executables are not code-signed, so SmartScreen or antivirus software may warn
> about them. It has been tested on only a small number of Windows machines.
> Before you rely on it, restore some of your own files and open them, and keep
> another backup that does not depend on Rewindle.

> [!IMPORTANT]
> **This page describes the current source code, which is newer than the
> published download.** 0.2.0-alpha.2 (8 October 2026) lacks the changes listed
> under [Unreleased in CHANGELOG.md](CHANGELOG.md#unreleased). They include
> security fixes, among them ways a program running as you could get
> administrator rights and a Restic restore flaw in the version it ships; fixes
> for things that did not work, such as moving the backup location; and features
> described here, such as Find a file, clean-up of old backups, backup alerts
> and backups without a password. To have them before the next release,
> [build from source](#build-from-source); such a build still calls itself
> 0.2.0-alpha.2.

## Contents

- [Features](#features)
- [How it works](#how-it-works)
- [Install](#install)
- [Your first backup](#your-first-backup)
- [Restore files](#restore-files)
- [If this PC is lost or replaced](#if-this-pc-is-lost-or-replaced)
- [If the backup drive dies, or you want to start over](#if-the-backup-drive-dies-or-you-want-to-start-over)
- [Upgrading](#upgrading)
- [Uninstall](#uninstall)
- [Build from source](#build-from-source)
- [Tests](#tests)
- [Project layout](#project-layout)
- [Security model](#security-model)
- [Privacy](#privacy)
- [Contributing](#contributing)
- [License and credits](#license-and-credits)

## Features

Rewindle runs on Windows 10 and 11 (x64). The dashboard has five pages.

### Protection

- One status line says when the last backup was verified and calls out a
  protected folder or backup drive that cannot be found.
- A backup missed while the PC was off, asleep or signed out shows as
  **Catching up** while Windows starts it, and becomes **Backup overdue** only
  if it has not started 45 minutes after you sign in or wake the PC.
- While a backup, Google Drive check, restore, move or clean-up runs, Rewindle
  asks Windows not to sleep on its own. You can still put the PC to sleep. While
  the Google Drive check only waits (for Google Drive or its uploads, the network
  or a backup), it asks that only on mains power.
- A lock that a cut-off backup left in the backup location (a power cut, an
  unplugged drive) is removed by the next run.
- **Backup alerts.** When backups are overdue, paused or have failed three
  times in a row, when a first backup never gets made, or when a running backup
  stops making progress, Rewindle shows a Windows notification, once for each
  problem, and marks its icon in the notification area: amber while something
  needs attention, red while backups keep failing. Selecting the notification (the
  latest one from Rewindle) opens Protection, which says why the scheduled
  backup didn't run (from the run history and what Task Scheduler recorded for
  the task's last run: the PC was off, asleep or signed out, the backup drive
  was unplugged, or Windows couldn't start it, with its code) and what to do
  next. The schedule card says when Windows last started the backup.
  Notifications come from the Rewindle running in the notification area, so
  they wait until it is running.
- Separate **Local backup**, **Off-site copy** and **Restore test** cards, each
  with its own evidence and time. With no off-site copy set up, the card is
  replaced by one quiet line: **Off-site copy · Not set up (optional)**. An
  off-site copy that waits for its nightly check is calm until no check has
  worked for two days; then the card warns and says what to do.
- The **Backup location** card shows how much space your backups use and how
  much is free on the backup drive (or in your Google storage), and says when
  it will be full at the rate your backups grow ("Full in about 13 months at
  this rate"). It turns amber within the Low space warning you choose in
  Settings, and red when there is too little room for the next backup, each
  time with what to do, and never by deleting anything inside the backup
  folder. With the earlier personal edition it shows the free space and says
  that the forecast isn't available with that backup program.
- Under that, the card says how far back your backups go ("412 backups,
  oldest 3 Mar 2025"), as counted by the last verified backup or the last time
  Restore listed them; the Restore page says it too. After **Old backups**
  removes some, it is left out until the next backup or Restore counts them
  again.
- **Back up now**, live progress (throughput, elapsed time, estimate), and
  **Cancel backup**, which asks Restic to stop cooperatively. Existing
  snapshots are never touched. Pausing automatic backups in **Edit schedule**
  turns **Back up now** off too, until they are turned back on.
- Protected folders: **Add folder** checks a folder before it is saved (a whole
  drive, or a folder Rewindle always leaves out, is refused); removing one stops
  future backups of it and keeps its old snapshots. If a folder's drive is
  replaced or reformatted, **This is the new drive** lets backups use it again.
  If Windows later moves your Documents, Desktop, Pictures, Music or Videos
  folder somewhere that isn't backed up (another drive, or OneDrive) while the
  old one still is, Protection says so.
- **Leave something out…** under a protected folder stops backing up one folder
  or file inside it, such as virtual machine disks or raw recordings. What is
  left out is listed under its folder, where **Include again** brings it back.
  Older snapshots still hold it. If you turn on **Old backups**, it offers
  them for removal as they age.
- An unusually large set of deletions or changes is held for **Review
  changes**, and stays held until you confirm it, however many backups run
  meanwhile. **See what changed** first lists, by folder, what was added,
  changed and removed since the backup before (it asks Windows once and only
  reads). Reviewing never deletes or rewrites a snapshot.

### Activity

- Every run Rewindle has observed (the newest 400), with search, date and
  result filters, and run details: an event timeline, the snapshot, and
  suggested next steps for a failure.
- What each backup did: how many files were new, changed and unchanged
  ("312 new, 41 changed, 12,040 unchanged"), under the run's totals and in its
  details. Runs recorded before Rewindle kept these counts show none.
- Duration and size trends of verified runs. Failed or cancelled runs are
  marked on the chart, never plotted as values.
- Works from the keyboard: arrow keys, `Home`, `End`, `PageUp` and `PageDown`
  move between runs, `Enter` opens details, `/` focuses the search and `Esc`
  clears it.
- **Save problem report** (in Settings) writes a redacted ZIP you can attach to a bug report.

### Restore

- **Restore files…** walks through four steps: choose a backup, choose files,
  choose an empty destination, then review and **Restore now**. Restic verifies
  what it restores and never overwrites a file, and Rewindle then checks that
  every item you chose is in the destination.
- **Find a file** on the first step looks for a name in all your backups,
  newest first, and lists each version it finds with its date, size and
  folder; **Restore this** picks one and the usual steps follow.
- **Check recovery readiness** inspects the repository, the active credential,
  the recovery key, the recovery-tools folder, locks, free space and when a
  sample of the backup data was last read back, without a prompt. From there
  you can **Run restore drill** (restore a sample with the recovery key into a
  new folder and check it), repair a credential or stale locks, **Rotate
  keys**, finish an interrupted key change, and update a recovery key that still
  names the folder your backups were moved from. After a key change, replace the
  copy of the recovery key you keep away from this PC (**Show recovery key**
  opens the new one). A key change leaves the earlier key working; to retire one
  that was seen or lost, see
  [Retiring an old or leaked recovery key](SECURITY.md#retiring-an-old-or-leaked-recovery-key).
  Settings also shows where the key was saved. If a folder change or key change
  stopped part-way, backups pause and Protection says what to do. Backups made
  without a password have no credential or recovery key,
  so for them there is no key row and no credential repair or key rotation,
  and the drill restores its sample with no key (see
  [Backups without a password](#backups-without-a-password)).

### Settings

- Appearance (theme System, Light or Dark; Windows High Contrast is respected),
  animations (Follow Windows, Always on or Reduced) and text size (Smaller, Normal size, Larger; kept for the next launch).
- **Change location** moves the repository: it copies to an empty folder,
  verifies the copy and then switches, keeping the old repository. A move never
  changes whether the backups have a password. If Windows gives the backup
  drive another letter, choose your backup folder on it: Rewindle checks that
  it is the same drive and uses it there, copying nothing. A folder or key
  change left unfinished can only be finished under the old letter, so give the
  drive that letter back in Windows Disk Management first. The same
  card has the **Low space warning**: warn when the backup drive will be full
  within 4, 8 (the default) or 12 weeks.
  **Edit schedule** sets daily or selected-day backups and their run conditions.
- **Backup alerts** (under Backup plan) chooses which Windows notifications
  you get: all of them (also when each backup starts and is verified), problems
  only, or none. The mark on the icon in the notification area stays either
  way.
- **Old backups** is off until you turn it on. It then keeps the last backup of
  each of the last days, weeks and months you choose (14, 8 and 24 are
  suggested), shows exactly which backups would go and which stay, and
  removes them only after you confirm the list and Windows asks for your
  permission. It stays available when the backup drive is too full for the
  next backup, unless your folders changed since your last checked backup or that
  backup changed unusually many files. Backups made with an earlier choice of
  folders are counted on their own, so removing a folder doesn't free all of its
  space. It works with a local backup location; the earlier personal edition and
  Google Drive locations keep every backup. Reinstalling or updating Rewindle
  turns it off until you turn it on again.
- Under **Help and about**: **Save problem report** (a redacted support bundle) and
  **About Rewindle**: version, backup service, MIT License, **Open licenses folder** and the keyboard shortcuts.

### Guides

This guide, the [recovery guide](src/RECOVERY.md) and the project's other guides
and readmes, in the version you have installed. They open without an internet
connection, and you can search their titles and headings. Rewindle doesn't open
websites, so choosing a link to one copies it. Keep the recovery guide that is
next to your backups too: this copy is gone if the PC is.

Rewindle lives in the notification area. Closing the window never stops a
running backup, and a sign-out or shutdown that is cancelled leaves Rewindle
running there. `Ctrl+1` to `Ctrl+5` switch pages, `F5` refreshes, and
`Ctrl+=` / `Ctrl+-` / `Ctrl+0` change the text size between 80% and 200% (Settings has buttons for it, and Rewindle remembers the size). Status is never shown
by color alone, and a screen reader is told when a backup starts, finishes,
fails or is cancelled.

Rewindle never removes a backup on its own. Until you turn on **Old backups**,
the repository keeps every snapshot and grows with each backup. With it on,
a snapshot is forgotten and pruned only after a verified backup, when no
change review is open and no change is unfinished, and only when it is on the
list you confirmed; see
[docs/engine-contract.md](docs/engine-contract.md#10-clean-up-of-old-backups).

## How it works

Rewindle has two parts that run separately:

- **The engine** is installed in `C:\Program Files\ResticBackuper`. It contains
  PowerShell managers, Python scripts with an embedded Python 3.14 runtime,
  Restic 0.20.0, and a small native task launcher. A scheduled task runs it
  every day and it writes its status to `C:\ProgramData\ResticBackuper`.
- **The dashboard** (`ResticBackuperDashboard.exe`) is a WPF window that hosts a
  React interface in Microsoft Edge WebView2. It runs as you, reads the
  engine's status files, and asks the engine's protected helpers to make any
  change.

A backup run is only marked successful when all of these hold:

1. Restic finished a complete snapshot of exactly the configured folders.
2. `restic check` found the repository structure intact.
3. The restore-test file (a small "canary" file the installer adds to the
   backup) was restored from the new snapshot and its SHA-256 matched.
4. About once a week, one rotating part of the repository data was also read
   back and checked. This happens on the first backup (scheduled or **Back up
   now**) on or after the seventh day since the last passed check, whatever
   the weekday, so a PC that is off on one day of the week still gets it. A
   failed or interrupted check is tried again by the next backup.

The restore test proves the repository can be found, decrypted and restored
from. It does not prove every file is healthy, so test real restores too.

The executables, tasks and folders keep their `ResticBackuper` names so that
installations of earlier alphas keep working.

### Why Windows asks for approval

Volume Shadow Copy (VSS), which lets Restic read files that are open, needs
administrator rights, so the backup task runs with your account's highest
privileges. Anything that task runs or reads as configuration must therefore be
out of reach of ordinary programs running as you; otherwise malware could
change what runs elevated or redirect your backups. The installer makes
`C:\Program Files\ResticBackuper` and `C:\ProgramData\ResticBackuper` writable
only by Administrators and SYSTEM, and every change goes through a User Account
Control (UAC) prompt.

| What | Runs as | Why |
| --- | --- | --- |
| Backup task `ResticBackuper` (launcher, embedded Python, Restic) | Your account, highest privileges, at the scheduled time while you are signed in | VSS needs administrator rights; your account unlocks the DPAPI-protected repository password (backups with a password) |
| Dashboard | Your account, standard rights. It refuses to start as administrator | It only reads status and requests changes |
| **Back up now** | `schtasks.exe /Run` after a UAC prompt | Starts the installed task. The dashboard never starts Restic itself |
| Folder, schedule, location, cancel and restore managers (`Manage-*.ps1`), and the repair helpers | Elevated, after a UAC prompt for each request, for your account only | They change protected configuration, the task or the repository, or read backups to restore them |
| Recovery readiness check | Your account, no prompt, read-only | Inspection only |
| Installer and uninstaller | Elevated, with the same account that started them | Program Files, ProgramData, Task Scheduler and the Installed apps entry |
| Optional Google Drive verifier task | Your account, highest privileges, daily at 03:00 | Shares the protected run lock and reads protected credentials |

**Restore approvals.** A guided restore asks for Windows approval once per
restore session, not at every step. An elevated session broker
(`Manage-Restore.ps1 -Operation session`) serves the snapshot list, folder
listings and at most one restore over a named pipe that only your account can
open; each side checks the other's process, and the session ends after its
restore, when Restore closes, when the plan changes, or after 10 idle or 60
total minutes. Choosing a backup reads nothing until you click **Browse
files**, and folders already listed are not read again. **Find a file** runs
in the same session: a read-only `restic find` under the run lock, about 20
seconds at a time, refused while a backup runs or is about to start. **See what
changed** uses such a session of its own for a read-only `restic diff`, and is
not offered when a backup is due within eight minutes. With the legacy engine,
each step still asks separately and there is no Find a file or comparison.
The protocol is in [`docs/engine-contract.md`](docs/engine-contract.md),
section 9.

### Where things live

| Purpose | Location |
| --- | --- |
| Engine, dashboard and backup configuration (protected) | `C:\Program Files\ResticBackuper` |
| DPAPI password envelope (backups with a password), restore-test file, status, logs and run records (protected) | `C:\ProgramData\ResticBackuper` |
| Repository | The folder you choose |
| Recovery tools (Restic, restore script, `RECOVERY.md`; never the password) | `RecoveryTools` beside a local repository, or `C:\ProgramData\ResticBackuperRecoveryTools` for Google Drive mode |
| Recovery key (plain text; backups with a password only) | `%USERPROFILE%\ResticBackuper-RecoveryKey.txt` |
| Dashboard settings (including `alerts.json` for backup alerts), run history and crash log | `%LOCALAPPDATA%\ResticBackuperDashboard` |
| Google Drive verifier assets and evidence (optional) | `C:\ProgramData\ResticBackuperCloudVerification` |

See [docs/architecture.md](docs/architecture.md) for the full data flow and
trust boundaries.

## Install

### Requirements

- 64-bit Windows 10 or Windows 11 with Windows PowerShell 5.1 and .NET
  Framework 4.8 (the installer checks .NET before changing anything).
- A Windows account that is an administrator, with User Account Control on.
  The built-in Administrator account, and any account while User Account
  Control is off, always has administrator rights, and the Rewindle window
  refuses to open with them: backups would run, but you couldn't see them.
  Setup warns about this.
  Approve the UAC prompt with that same account: the repository password, when
  the backups have one, is protected for your account (DPAPI), so the
  installer refuses an approval from a different administrator account. A
  standard account is told so before anything is asked for; Setup also stops if
  it was started as another account than the one signed in.
- Microsoft Edge WebView2 Runtime. If it is missing, the installer downloads
  Microsoft's bootstrapper, checks its Microsoft signature and installs it. The
  setup wizard draws its pages with the same runtime, so before they open it
  shows a small screen that offers to do this first.
- A repository folder on a local NTFS drive, new or empty, with at least
  10 GiB free. A separate physical drive is strongly recommended; the installer
  warns if you pick the Windows drive.
- Source folders on local fixed or removable drives with drive letters. Network
  and UNC paths are not supported. With VSS on (the default) every source must
  be on a fixed NTFS drive.
- You must be signed in for scheduled backups to run.

No separate Restic or Python installation is needed: the release contains
pinned, checksum-verified builds of both.

### Download and verify

From the [Releases page](https://github.com/50sotero/rewindle/releases),
download either the setup program or the ZIP, plus its `.sha256` file:

- `Rewindle-v0.2.0-alpha.2-windows-x64-setup.exe`: the setup wizard, a window
  that asks a few questions and runs the installer from the same ZIP for you
  (see below). It unpacks to a temporary folder and cleans up when it closes.
- `Rewindle-v0.2.0-alpha.2-windows-x64.zip`: extract it, review the scripts if
  you like, then double-click `Install.cmd`.

Compare the checksum before you run anything:

```powershell
(Get-FileHash .\Rewindle-v0.2.0-alpha.2-windows-x64-setup.exe -Algorithm SHA256).Hash.ToLower()
Get-Content .\Rewindle-v0.2.0-alpha.2-windows-x64-setup.exe.sha256
```

The two values must match. A checksum shows the file is the one published; it
does not prove who published it. For that, check the signed build record
GitHub keeps for every file the release workflow builds, with the
[GitHub CLI](https://cli.github.com/). Put the release's version, as it
appears in the file name, in place of both `<VERSION>`s:

```powershell
gh attestation verify .\Rewindle-v<VERSION>-windows-x64-setup.exe --repo 50sotero/rewindle `
  --signer-workflow 50sotero/rewindle/.github/workflows/installers.yml --source-ref refs/tags/v<VERSION>
```

It succeeds only for a file that this project's own release workflow on GitHub
built from that release's tag, and it shows which commit that was. Releases
made before these records were added (0.2.0-alpha.2 and earlier) have none,
so for them the checksum is the only check. The files are still
not code-signed, so Windows may still warn.
Do not turn off SmartScreen or antivirus protection globally to run the
installer.

### The setup wizard

Rewindle Setup is a window with nine pages: **Welcome**, **Protected folders**,
**Backup location**, **Password**, **Automatic backups**, **Review**,
**Install**, **Recovery key** and **Done**. The **Recovery key** page is shown
only for backups with a password, so for backups without one there are eight.
The suggestions on each page suit most people, so you can
just choose **Next**. Back and Next are in the same place on every page, `Enter`
means Next (except on Review, where Install takes a deliberate click) and `Esc`
means Back, and it follows Windows' light or dark theme and
High Contrast.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/setup/welcome-dark.png">
    <img src="docs/images/setup/welcome-light.png" width="720" alt="Rewindle Setup's Welcome page, with the steps listed on the left">
  </picture>
</p>

- **Protected folders** lists your Windows folders with their sizes, measured
  while you look. Add any other folder; a folder that is missing, a whole drive,
  inside another chosen folder, kept by OneDrive, full of online-only files, or
  one Rewindle always leaves out is explained in plain words. Rewindle can't back
  up OneDrive folders yet, so the Windows folders OneDrive keeps are not
  selected.
- **Backup location** shows each drive with its free space and says which one
  is the Windows drive, which is on the same disk as Windows, and which can't
  hold backups and why. It checks that your folders fit, and offers Google
  Drive for desktop when it is running. A nearly full drive that already holds
  your backups can still be chosen, so Setup can connect to them again.
- **Password** asks whether your backups should have a password. A password is
  the recommended choice: Setup makes a strong one and keeps it safely on this
  PC, so you never type it. If you choose **No password**, the page says what
  that means (see [Backups without a password](#backups-without-a-password))
  and that the choice can't be changed later for these backups. A location that
  already holds backups keeps the way they were made, and the page says so
  instead of asking.
- **Automatic backups** sets the daily time. Under *Advanced* you can turn off backing up
  open files.
- **Review** shows every choice with an Edit link and whether to run the first
  backup right away. Nothing on your PC has changed up to here: the pages only
  ask the installer to describe the PC and check your choices (without
  administrator rights).
- **Install** asks Windows for permission once, then shows the installer's
  progress. You can cancel until Windows asks. If something fails, it says what
  was and wasn't changed and lets you copy the details.
- **Recovery key** (only for backups with a password) explains the key and lets
  you save a copy, for example to a USB drive. Finish waits until you confirm
  you've saved it, and closing Setup before then asks first. Backups without a
  password have no recovery key, so Setup goes from Install straight to Done.

<table>
  <tr>
    <td><img src="docs/images/setup/folders.png" alt="Protected folders: folder cards with their sizes"></td>
    <td><img src="docs/images/setup/location.png" alt="Backup location: drive cards with free space, a recommended backup drive and warnings"></td>
  </tr>
  <tr>
    <td><img src="docs/images/setup/review.png" alt="Review: the chosen folders, backup location and schedule, each with an Edit link"></td>
    <td><img src="docs/images/setup/installing.png" alt="Install: progress through each step of the installation"></td>
  </tr>
</table>

The screenshots show invented sample data. They are rendered from the real
window with `tests\Test-SetupWindow.ps1 -Culture en-US`.

If Rewindle is already installed, Setup opens a maintenance page instead (open
it, reinstall or repair, or uninstall). This alpha does not upgrade in place, so
reinstalling removes the app first, asking Windows for permission, and then goes
through the steps again; your backups and recovery key (if they have a password) are kept. Before it removes
anything, Setup checks that it could set Rewindle up again, and afterwards it says that backups are off
until you finish. It fills in the folders, backup time and open-file setting you had, keeps the days, a pause
and the wake and battery choices you made in Edit schedule (Review says them), and names on Review
any folder you backed up before and haven't chosen now. Setup suggests
the backup location your earlier backups are in, also when Rewindle was removed
from Installed apps before, and says before you choose another place that a
new backup would start there from scratch. The wizard is built from
[installer/setup](installer/setup/README.md).

### What the installer does

The wizard runs the installer unattended with your choices. Started from
`Install.cmd`, the installer instead opens a console window, asks for UAC
approval, and then:

1. Checks every file in the package against its SHA-256 manifest.
2. Asks for the **repository folder**. It suggests the folder an earlier
   installation kept its backups in, and otherwise a folder on the non-system
   NTFS drive with the most free space.
3. Asks for the **folders to back up**, separated by semicolons. It suggests
   the standard folders that exist on your PC (Desktop, Documents, Pictures,
   Videos, Music, Favorites, Downloads and Saved Games). Folders may not
   contain one another or overlap the repository.
4. For a new backup location, asks whether the backups should have a password.
   Press Enter to keep the password (recommended), or type `yes` for no
   password, after the installer has said what that means. A location that
   already holds backups is not asked about: they keep the way they were made.
5. Shows a summary and asks you to confirm. Nothing is created before you
   answer `y`.
6. Installs WebView2 if needed, copies the engine and dashboard into
   `C:\Program Files\ResticBackuper`, initializes the repository (with a random
   password stored for your account (DPAPI), unless you chose no password),
   writes the plain-text recovery key to your profile folder (also only with a
   password), and creates the recovery-tools folder.
7. Restricts the protected folders so only Administrators and SYSTEM can
   change them.
8. Registers the daily backup task (02:00 by default; it starts as soon as
   possible after a missed time and may wake the PC), a logon task that starts
   the dashboard in the notification area, a Start menu shortcut (named
   `ResticBackuper`), and a **Rewindle** entry in Installed apps.

It does not start a backup. If anything fails, it removes what it created and
keeps the repository, recovery key, recovery tools and ProgramData state.

A default exclusion list skips reproducible folders such as `node_modules`,
Python virtual environments, test coverage reports and build-tool caches. Its
rules name what those tools write, not bare folder names, so a personal folder
that shares a name with one (a `Coverage` folder of insurance papers, say) is
still backed up. It also skips Google Drive for desktop's cache on this PC.
The list comes with Rewindle and changes only with an update.
Change the schedule later in **Settings > Edit schedule**. On **Protection**,
add or remove folders, or leave out parts of them.

<details>
<summary><strong>Unattended install and options</strong></summary>

From an extracted ZIP folder:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-ResticBackuper.ps1 `
  -Repository 'D:\Backups\Rewindle' `
  -SourceList 'C:\Users\you\Documents;C:\Users\you\Pictures' `
  -Schedule '02:00' `
  -Unattended
```

| Option | Meaning |
| --- | --- |
| `-Repository <folder>` | Repository folder. Required with `-Unattended`. |
| `-SourceList <a;b;c>` | Folders to back up, separated by semicolons. Required with `-Unattended`. |
| `-Schedule HH:mm` | Daily start time, 24-hour clock (default `02:00`). |
| `-MinimumFreeGiB <n>` | Free space the repository drive must keep (default 10). |
| `-DisableVss` | Turn off VSS capture of open files. Allows local removable or non-NTFS sources. |
| `-SkipDashboard` | Install the engine only. |
| `-StartBackup` | Start the first backup when installation finishes. |
| `-Unattended` | No prompts. |
| `-RepositoryStorageMode google_drivefs_stream` | Keep the repository in Google Drive for desktop (see below), with `-DriveFsMyDriveRoot 'G:\My Drive'` and `-DriveFsCacheDirectory "$env:LOCALAPPDATA\Google\DriveFS"`. |
| `-RepositoryAccess password` or `-RepositoryAccess no_password` | Whether the backups have a password, written in lower case. Left out, a new backup location gets a password (the recommended way), and a location that already holds backups keeps the way they were made, which Setup checks. Backups are never switched: a choice that doesn't match the backups already in the folder stops the install before anything changes. See [Backups without a password](#backups-without-a-password). |
| `-PlanOnly -PlanOutput <file.json>` | Check your choices without changing anything, and write the findings, defaults and a description of this PC (drives, Windows version, WebView2) to a new JSON file in your temporary folder. Needs no elevation. |
| `-ProgressPath <file.jsonl>` | With `-Unattended -ExpectedUserSid <sid>`: append one JSON line per installation step to a new file in your temporary folder, ending with a result line. Uninstall takes the same option. |

`-PlanOnly` and `-ProgressPath` are the machine-readable interface a setup
program uses to drive these scripts; their exact output, the error and warning
codes and the installation phases are specified in
[docs/setup-contract.md](docs/setup-contract.md). The console behaviour above
is unchanged.

</details>

### Backups without a password

A password is the recommended choice, and the default: Setup makes a strong one,
keeps it safely for your account and gives you a recovery key. Setup's
**Password** page, and `-RepositoryAccess no_password` in an unattended
install, let you make new backups without one instead.

Anyone who can open the backup folder can restore every backed-up file,
including saved sign-ins. That includes the folder in Google Drive or on a lost
USB drive.

There is no recovery key to keep and nothing to remember. The choice is made once
for a set of backups: Rewindle keeps the way existing backups were made and never
switches them, so to choose differently you
[start new backups in another place](#if-the-backup-drive-dies-or-you-want-to-start-over).
For these backups the dashboard's footer says "Your backups have no password",
and [`RECOVERY.md`](src/RECOVERY.md) tells you to add Restic's
`--insecure-no-password` option to each command. If you already have backups
and want to change them yourself with Restic, read
[Switching an existing backup](SECURITY.md#switching-an-existing-backup) first.
[SECURITY.md](SECURITY.md#backups-without-a-password) says what this means for
who can read your backups.

### Optional: an off-site copy

Rewindle never chooses a cloud destination for you, and it never reports a
local repository as an off-site copy. Without one, Protection shows **Off-site
copy · Not set up (optional)**.

The one off-site arrangement Rewindle can verify is a repository kept directly
in Google Drive for desktop's **My Drive** streaming folder, which has to appear
as `G:\My Drive`. When Google Drive for desktop is running, Setup's **Backup
location** page offers **Google Drive**. To move backups you already have, choose
**Change location** in **Settings** and pick a folder inside My Drive: Rewindle
proposes a new folder there and copies your backups into it. An unattended
install takes `-RepositoryStorageMode google_drivefs_stream` with a repository
strictly below `G:\My Drive`. Google Drive for desktop must be running, its
cache must be on NTFS with at least 10 GiB free, and every repository file must
stay smaller than 4 GiB. Credentials, state, recovery tools and the recovery key
stay on your local disk.

An optional daily verification task can then compare every repository file
with a read-only Google Drive API listing and restore the test file directly
from the cloud. Its proof is bound to the repository of the installed backup
plan, and the **Off-site copy** card shows it. Setup (a reviewed rclone build,
a read-only Google token, and the task) is described in
[docs/google-drive-direct-verification.md](docs/google-drive-direct-verification.md).

This is not an offline copy: a mistake in, or loss of, the Google account can
still affect it. For a local repository, any off-site copy is up to you; use a
separate system you have tested.

## Your first backup

1. Open Rewindle from the notification area, or from the Start menu shortcut
   named `ResticBackuper`.
2. On **Protection**, choose **Back up now** and approve the Windows prompt.
   From an elevated PowerShell window, `Start-ScheduledTask -TaskName ResticBackuper`
   requests the same task.
3. Wait for the run to finish. The first backup reads everything and can take a
   long time; later runs only store what changed. Protection reports the backup
   as verified only after the checks above pass.
4. If your backups have a password, copy
   `%USERPROFILE%\ResticBackuper-RecoveryKey.txt` somewhere off this PC:
   a password manager, an encrypted USB drive, or a printed copy in a safe
   place. Anyone with this key and the repository can read your backup. If you
   lose both your Windows profile and this key, the backup cannot be decrypted.
   Copy it rather than move it: the Restore page, the readiness check and the
   restore drill expect the original at that path and refuse to run without it.
   (Backups without a password have no recovery key, so there is nothing to
   copy.)
5. Restore a few real files to a new folder and open them (see below). Repeat
   this from time to time and after changing your setup.

### If a check finds damaged saved data

A backup run fails when the check of the backup location, or of a sample of the
saved data, finds a problem; a failed sample is read again by each later run
until it passes, and recovery readiness reports it. If it keeps failing, the
saved data is probably damaged (a failing drive, for one). Rewindle cannot
repair it, and **Change location** would copy the damage with it. Start new
backups instead:

1. Run Rewindle Setup again and choose **Reinstall or repair**.
2. Under **Backup location**, choose a new, empty folder on a drive in this PC or
   a USB drive: another drive under **Drives on this PC** if you have one, or
   else **Choose a different folder…**. Don't pick one in Google Drive, or next
   to the old backup folder (in the same parent folder). The old backups'
   recovery tools are in the way there: Setup refuses a folder next to the old
   one, and after Google Drive backups any other Google Drive folder.
3. Finish Setup and run the first backup, which copies all your folders again.

Keep the old backup folder. The dashboard no longer lists its backups, but what
is not damaged can still be restored from it with
[`RECOVERY.md`](src/RECOVERY.md) and, if it has a password, the same recovery
key.

### Names that end in a dot or a space

Restic can't read a file or folder whose name ends in a dot or a space (some
Linux tools, zip programs and network shares make them). Rewindle backs up
everything else and warns on **Protection** that these are not in your backup,
naming the first of them; the run's details list them too. If there is also an
item with the same name without the dot or space, the backup holds a copy of
that one under both names.

The backup is still checked and counts as verified, so backups stay on
schedule, unusual changes are still looked for and **Old backups** still makes
room. That includes removing, in time, an older backup made before a file got
such a name. The warning stays until a backup finds no such name, and Windows
shows no notification for it.

Rename them, or leave out the folder they are in with **Leave something out…**.
File Explorer often can't rename such a name; in Windows PowerShell this does,
with `\\?\` in front of the full path:

```powershell
Rename-Item -LiteralPath '\\?\C:\Users\you\Documents\report.' -NewName 'report (2)'
```

## Restore files

**In the dashboard.** Go to **Restore > Restore files…**:

1. **Choose a backup.** Search and filter snapshots by date. The newest 50 are
   listed first; **Show older backups** lists 50 more each time. Or choose
   **Find a file**, type part of its name and choose **Restore this** next to
   the version you want: that backup and that one item are chosen for you, and
   the flow goes on at step 3. **Look further back** searches older backups
   when the first pass did not reach them.
2. **Choose the files.** Browse the snapshot and select files or folders (up to
   64 items; select a parent folder to cover more), or the whole snapshot. A
   folder with more than 1,000 items lists the first 1,000; **Filter this
   folder** searches all of them.
3. **Choose a destination.** It must be a new or empty local folder that does
   not overlap a protected folder, the repository or Rewindle's own folders.
   Network paths, junctions, symbolic links and OneDrive-synced folders are
   refused.
4. **Review and restore.** Check the snapshot, the selection and the
   destination together, then choose **Restore now** and approve the prompt
   (see [Restore approvals](#why-windows-asks-for-approval)).

A backup that holds a link and another item with the same name apart from
capital letters (possible in a folder Windows treats as case sensitive, such as
one made by WSL), or apart from periods or spaces at the end, is not restored as
a whole, because the two would collide and write outside the folder you chose;
Rewindle says which item, and you can choose files or folders without it. If
part of a backup is damaged, the rest is still restored and the result says what
was left out.

Your original files are never touched. While a restore runs, the page shows how
much has been copied and then that the copies are being checked. The result
screen links to the restored folder and, for an incomplete restore, says why and
names the first items left out; check the files before putting them back into
use. A restore that has started cannot be cancelled from the dashboard. It
carries on if you close the window, and the tray says how it ended; **Exit
Rewindle** asks first, because you would not be told.

**Without the dashboard.** The recovery-tools folder contains Restic, the
restore script and [`RECOVERY.md`](src/RECOVERY.md), which explains a restore on
the same PC and one with only the repository and the recovery key, and says how
to tell whether your backups have a password. For example, with only the
repository and the recovery key of backups with a password:

```powershell
.\restic.exe --repo 'X:\Path\To\Repository' snapshots --no-lock
.\restic.exe --repo 'X:\Path\To\Repository' restore --no-lock `
  'latest:/C/Users/you/Documents' `
  --target 'X:\Restored-Documents' --overwrite never --verify
```

For backups on a drive in the PC or a USB drive, run these in PowerShell opened
with **Run as administrator**: Rewindle leaves your own account able to read the
backup folder but not to write in it, and Restic writes a lock file there unless
`--no-lock` is given. `restore.py` needs administrator rights there too.

Restic asks for the password: paste the value from the `Password:` line of the
recovery key file. For backups without a password there is no key: clear any
`RESTIC_PASSWORD`, `RESTIC_PASSWORD_FILE` and `RESTIC_PASSWORD_COMMAND` in that
window, add `--insecure-no-password` after `--repo` in each command, and Restic
asks for nothing. `RECOVERY.md` has the commands.

## If this PC is lost or replaced

You need two things:

- **The backups:** the drive with the backup folder on it, or, for backups kept
  in Google Drive, your Google account.
- **The recovery key**, for backups with a password: your copy of
  `ResticBackuper-RecoveryKey.txt`, or the password written on its `Password:`
  line. Without it, nothing and nobody can open those backups. Backups made
  without a password need no key.

### Carry on with your backups on the new PC

This is for a PC that takes over from the old one. Don't point two PCs that are
both in use at one backup folder. Setup warns when it finds that another PC may
still back up there. It names that PC and its last backup before it installs
where your Windows account can open the folder, and on its last page where it
can't, as with a drive that another PC set up.

1. Connect the backup drive. For Google Drive, install Google Drive for desktop,
   sign in, let it stream files to `G:`, and wait until the backup folder shows
   up in `G:\My Drive`.
2. [Download](#download-and-verify) Rewindle Setup and run it, signed in as the
   person who will use the PC.
3. Choose the folders to protect. Under **Backup location**, choose **Choose a
   different folder…** and pick the backup folder itself (for a drive,
   usually `Rewindle\Backups`, not `RecoveryTools` beside it). The drive may
   have another letter than before.
4. Give Setup the recovery key when it asks for it: choose the file, or paste
   its password. Then finish Setup.

Rewindle goes on with the same backups: every earlier day is listed on the
Restore page, and the next backup adds to them. Setup writes this PC's own copy
of the recovery key (same password). To get your files back, use
[Restore](#restore-files) and pick a backup from before the old PC was lost.

The console installer does the same with `-RecoveryKeyFile <full path>`.

If Setup says that this PC still keeps the settings of other backups, Rewindle
was set up here before with other ones: remove Rewindle from Installed apps,
move `C:\ProgramData\ResticBackuper` somewhere else, and run Setup again. If it
says the recovery tools folder holds something else, you moved the backups:
rename the `RecoveryTools` folder beside them and Setup writes a new one.

### Only get files back, without installing Rewindle

1. **Connect to the backups.** Plug in the backup drive. For backups kept in
   Google Drive, install Google Drive for desktop, sign in, let it stream files
   to `G:`, and wait until the backup folder shows up in `G:\My Drive`.
2. **Get Restic**, the program that reads the backups. A backup drive has it, as
   `restic.exe` in the `RecoveryTools` folder beside the backup folder. For
   Google Drive backups, the recovery tools were on the lost PC: download
   `restic_<version>_windows_amd64.zip` from
   [Restic's releases](https://github.com/restic/restic/releases) and extract it
   (Rewindle uses version 0.20.0).
3. Open PowerShell in the folder that holds it. For a backup drive from another
   PC, open it **as administrator**: Windows lets only the old account and
   administrators into these folders.
4. List the backups, then restore into a new folder. Here the backups are on
   `E:`, and `you` is your user name on the *old* PC, as the list shows it. For
   Google Drive, give the folder there instead, such as
   `--repo 'G:\My Drive\Rewindle\Backups'`.

```powershell
.\restic.exe --repo 'E:\Rewindle\Backups' snapshots
.\restic.exe --repo 'E:\Rewindle\Backups' restore `
  'latest:/C/Users/you/Documents' `
  --target 'C:\Restored-Documents' --overwrite never --verify
```

Restic asks for the password: paste the value from the `Password:` line of the
recovery key. A downloaded Restic is named like
`restic_0.20.0_windows_amd64.exe`; type that name instead of `restic.exe`. For
backups without a password, add `--insecure-no-password` after `restic.exe` in
both commands. [`RECOVERY.md`](src/RECOVERY.md) says how to find one file and
restore only that.

## If the backup drive dies, or you want to start over

**Change location** copies your backups, so it needs the old ones to be readable,
and **Reinstall or repair** checks the place they are in before it goes on. To
start new, empty backups somewhere else instead:

1. Uninstall Rewindle from **Settings > Apps > Installed apps**, or with Rewindle
   Setup's **Uninstall**.
2. Run Setup again. Under **Backup location**, choose another drive. To stay on
   the same one, use **Choose a different folder…** and pick an empty folder
   that is not next to the old one. With the old backups in
   `D:\Rewindle\Backups`, `D:\Rewindle2\Backups` works and
   `D:\Rewindle\Backups2` does not: the old `RecoveryTools` folder would sit
   beside it, and Setup does not replace the tools of other backups.
3. Finish Setup and let the first backup run.

If the old backups are in Google Drive, another folder in My Drive is not enough.
Their recovery tools are in `C:\ProgramData\ResticBackuperRecoveryTools`
whichever folder you pick, so choose a drive in this PC. To stay in Google Drive,
rename that folder before step 2 (Windows asks for administrator approval).

The new backups start from the files as they are now. Earlier days stay in the
old backups, which this does not touch: for backups with a password, keep your
copy of the recovery key, which opens them if that drive can be read again.

## Upgrading

### From an earlier alpha

Earlier alphas (0.1.x, published as ResticBackuper) use the same names as this
release, and this alpha does not upgrade in place: the installer refuses to run
while an earlier version is installed. Uninstall it from Installed apps (your
repository, credential, recovery key and recovery tools are kept), then run the
new installer and keep the repository folder it suggests, which is the one the
earlier version used. The installer reuses the
repository when the credential kept in `C:\ProgramData\ResticBackuper` still
opens it (or, for backups made without a password, when they open without one).

A reinstall goes on with the backup plan the kept state records. A PC without
that state, such as a [new one](#if-this-pc-is-lost-or-replaced), takes the plan
of the newest backup in the folder, once it can open it. Snapshots of any other
plan stay in the repository. The Restore page lists the current plan's
snapshots, plus snapshots made before plans existed that exactly match it
(marked **Legacy / unbound**); use the recovery tools to restore anything else.

### From the earlier personal edition

Before Rewindle, this engine existed as a personal edition installed under
`ResticPersonalBackup` names (`C:\Program Files\ResticPersonalBackup`, task
`ResticPersonalBackup`). The dashboard still supports it through its **legacy
engine profile**:

- The dashboard picks its engine when it starts: the Rewindle engine if it is
  installed, otherwise the personal edition. `--engine rewindle` or
  `--engine legacy` chooses explicitly. If neither is installed, it shows
  **Backup service not installed** and where it looked.
- The two engines use different names, so the Rewindle installer neither
  detects nor changes a personal-edition installation.
- There is no migration. Install Rewindle with a new, empty repository, not the
  personal edition's, and keep the old repository and its recovery key until you
  no longer need its history.
- With the legacy profile, the engine version is not shown, a held change set
  is approved for off-site promotion as that edition defines it, and restore
  approvals are asked per step.

The full list of differences is in [docs/engine-contract.md](docs/engine-contract.md).

## Uninstall

Open **Settings > Apps > Installed apps**, find **Rewindle** and choose
**Uninstall**, then confirm in the console window. (Running Rewindle Setup again
and choosing **Uninstall** removes the same things without a console.)
Uninstalling stops a running
backup, so let it finish first. It removes nothing while a restore, a move of
your backups, a clean-up or a key change is running. If a folder change, a move
or a key change was left unfinished, it says how to finish it first; the console
window can also remove Rewindle anyway, and the next install then sets the
unfinished change aside. It removes:

- `C:\Program Files\ResticBackuper`,
- the backup, dashboard and (if present) Google Drive verification tasks (a
  later install schedules the Google Drive check again from the kept verifier
  assets),
- the Start menu shortcut and the Installed apps entry.

It deliberately keeps your repository, `C:\ProgramData\ResticBackuper` (the
password envelope, if the backups have a password, status and logs), the
recovery tools, the recovery key (also only with a password),
any Google Drive verifier assets, and the dashboard's settings and history in
`%LOCALAPPDATA%\ResticBackuperDashboard`. Delete those yourself only when you
no longer need the backups. Deleting the repository deletes your backups.

## Build from source

You need 64-bit Windows with the .NET Framework 4.8 compiler, the Visual C++ x64
compiler and a Windows SDK (Visual Studio or Visual Studio Build Tools with
"Desktop development with C++"), PowerShell 7 (`pwsh`), Node.js 22.12 or newer
(20.19+ also works) with npm, and internet access for the first build. Then, from the repository root:

```powershell
pwsh .\build\Build-Release.ps1
```

This downloads the Python and Restic archives and rejects any that do not match
the SHA-256 values in [`dependencies.json`](dependencies.json), fetches the
pinned WebView2 SDK and the locked npm dependencies, builds the task launcher
and the dashboard, and writes the release to `artifacts\`:
`Rewindle-v<VERSION>-windows-x64.zip`, the `-setup.exe`, and a `.sha256` file
for each.

To build only the dashboard:

```powershell
pwsh .\src\dashboard\build.ps1
```

Its output goes to `src\dashboard\dist\`. To work on the interface without an
installed engine, run it with invented sample data in a browser; see
[src/dashboard/README.md](src/dashboard/README.md).

The ZIP layout is normalized, but the compilers can produce
different executable bytes from the same source, so a rebuild is not
guaranteed to match a published checksum byte for byte. `VERSION` is the single
source of the version number.

## Tests

Run these from PowerShell in the repository root:

```powershell
# Python unit tests and source checks (test_key_rotation runs only after a release build,
# because it uses the real restic.exe)
py -3.14 -m unittest discover -s tests

# Dashboard regression checks (needs a built dashboard)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File src\dashboard\tests\restore-flow-regressions.ps1 -SkipInstalledChecks

# One of the PowerShell suites in tests\*.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Test-ManageSources.ps1

# The setup wizard's host logic (compiles installer\setup without its window)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Test-SetupHost.ps1

# Two real backups and an independent restore from the built release ZIP
pwsh .\tests\Test-ReleaseArtifact.ps1
```

The suites build disposable fixtures in your temporary folder and do not change
an installed copy. CI runs most of them on every pull request; see
[CONTRIBUTING.md](CONTRIBUTING.md).

## Project layout

| Path | Contents |
| --- | --- |
| `src/` | The engine: `backup.py`, `restore.py`, shared Python modules, the `Manage-*.ps1` managers, recovery helpers, the Google Drive verifier, `RECOVERY.md`, default `excludes.txt` and example configurations |
| `src/task_launcher/` | `ResticBackuperTaskLauncher.exe`, the native supervisor the backup task and the Google Drive check task start |
| `src/dashboard/` | The Rewindle dashboard: WPF host (C#) and React interface (`web/`); see its [README](src/dashboard/README.md) |
| `installer/` | `Install.cmd`, `Install-ResticBackuper.ps1` and `Uninstall-ResticBackuper.ps1` |
| `installer/setup/` | Rewindle Setup, the graphical wizard: WPF and WebView2 host (C#); its pages are `src/dashboard/web/src/setup/`; see its [README](installer/setup/README.md) |
| `build/` | `Build-Release.ps1` and the `VERSION` helper |
| `tests/` | Python and PowerShell test suites and fixtures |
| `docs/` | Architecture, the dashboard and engine contract, the installer's machine-readable [setup contract](docs/setup-contract.md), Google Drive verification, release notes |
| `brand/` | Logo, icons and brand tokens |
| `licenses/` | Third-party license texts (Python's is added by the build) |
| `dependencies.json` | Pinned download URLs and SHA-256 values for Python and Restic |
| `VERSION` | The release version |

## Security model

- The dashboard runs without administrator rights, never reads the repository
  password, and never runs Restic. Every change is made by a protected helper
  started by fixed path after a UAC prompt.
- Each manager request names your Windows account and carries a one-time nonce
  inside a SHA-256 request digest. The dashboard accepts a result only from the
  protected results folder and only when every binding matches the request.
  Repair helpers are bound to the current plan, its generation, the
  configuration hash and your account.
- In a backup with a password (the default), the repository password is random,
  stored with Windows DPAPI for your account, and handed to Restic through a
  password command, never on a command line or in a log. The recovery key is a
  separate copy for disaster recovery.
- A backup made without a password has none of that: anyone who can open the
  backup folder can restore it. See
  [Backups without a password](#backups-without-a-password) and
  [SECURITY.md](SECURITY.md#backups-without-a-password).
- The installer checks every file against a SHA-256 manifest, and the folder,
  location and restore managers re-check the installed runtime against its
  manifest before acting.
- Paths are checked strictly: no network or UNC paths, no junctions or other
  reparse points, short-name (8.3) aliases expanded before comparison, no
  overlap between sources, repository and protected folders, and restore
  targets that must be new or empty and are never overwritten.
- Every backup checks the protected folders again. If one of them, or a folder
  above it, has since become a junction or symbolic link, nothing is backed up
  and the run says which. The folders cannot be renamed or deleted while they
  are being read.
- Nothing is deleted from the repository automatically.

Report vulnerabilities privately; see [SECURITY.md](SECURITY.md). The
dashboard's exact interface with the engine is in
[docs/engine-contract.md](docs/engine-contract.md).

## Privacy

Rewindle has no telemetry, analytics, remote crash reporting or update check.
In this code base, "telemetry" means the local status files the engine writes
for the dashboard.

- The dashboard's web view loads only its own bundled files from a local
  virtual host. The app answers every other web request with an error and
  refuses new windows, downloads and external links. The project address in
  **About** is plain text, not a link.
- The dashboard opens a web page only when you choose the WebView2 download
  button that appears if the runtime is missing (Microsoft's download page, in
  your browser).
- The installer downloads Microsoft's WebView2 bootstrapper only if WebView2 is
  missing.
- The engine contains no network code of its own. With a local repository,
  Restic only reads and writes local files. In the optional Google Drive mode,
  Google Drive for desktop uploads the repository, and the optional verifier
  reads it back through the Google Drive API with rclone and your read-only
  token.
- Logs, run history and crash logs stay on your PC. A diagnostics ZIP is only
  created when you export one, and you decide whether to share it.
- Building from source downloads the pinned Python, Restic and WebView2 SDK
  packages and the npm dependencies.

Microsoft Edge WebView2 and Google Drive for desktop are separate products with
their own privacy terms.

## Contributing

Bug reports, Windows compatibility reports, documentation fixes and focused
pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) and
the [Code of Conduct](CODE_OF_CONDUCT.md) first, and report security problems
privately as described in [SECURITY.md](SECURITY.md). When you open a bug
report, the ZIP from **Settings > Save problem report** helps a lot;
review it before attaching it.

## License and credits

Rewindle is released under the [MIT License](LICENSE). Copyright (c) 2026
Victor Sotero.

Rewindle is an independent project, not affiliated with or endorsed by the
projects below. Release packages include:

- [Restic](https://restic.net/) 0.20.0, BSD 2-Clause License.
- Python 3.14 embeddable distribution, Python Software Foundation License.
- [Beautiful UI](https://github.com/slev12397/beautiful-ui) components, MIT
  License (provenance in
  [`src/dashboard/web/vendor/UPSTREAM.md`](src/dashboard/web/vendor/UPSTREAM.md)).
- Motion and Liveline (MIT), React, Lucide, and the Inter and JetBrains Mono
  fonts from Fontsource (SIL Open Font License 1.1).
- The Microsoft Edge WebView2 SDK libraries. The WebView2 Runtime itself is
  installed from Microsoft, not bundled.

Details are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), and the build
copies every bundled component's license into the `licenses` folder beside the
app (**Settings > About Rewindle > Open licenses folder**).
