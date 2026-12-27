# ResticBackuper recovery

This directory is a recovery aid for the configured Restic repository. It
contains Restic, the guarded restore wrapper, the generated configuration, and
checksums. Backups are made either with a password or without one. To tell
which kind yours are, open `backup-config.json` in this folder with Notepad and
look for the line `"repository_access"`. If it says `"no_password"`, these
backups have no password and there is no recovery key: use the section
"Backups without a password" near the end of this file. If the line is missing
or says `"password"`, these backups have a password: the rest of this file is
written for them.

For backups with a password, this directory intentionally does **not** contain
the repository password. Keep a separate copy of `ResticBackuper-RecoveryKey.txt`
in a password manager, on removable media, or printed in a secure place.
CurrentUser DPAPI alone will not survive loss of the Windows profile.

## A new or replaced PC

Rewindle Setup can carry on with these backups on another PC: choose the backup
folder itself as the backup location (on a drive usually `Rewindle\Backups`,
beside this `RecoveryTools` folder, not this one) and give Setup the recovery
key. The steps, and how to restore without installing anything, are at
<https://github.com/50sotero/rewindle#if-this-pc-is-lost-or-replaced>.

To use the commands below on another PC, open PowerShell as administrator (see
below): Windows lets only the old account and administrators into these folders.
If this folder is not at hand (for backups kept in Google Drive it was on the old PC),
download Restic for Windows from
<https://github.com/restic/restic/releases>.

## Run PowerShell as administrator

For backups on a drive in this PC or on a USB drive, open PowerShell with **Run
as administrator** (right-click Windows PowerShell in the Start menu), then go
to this folder with `cd`. Rewindle leaves your own account able to read the
backup folder but not to write in it, and Restic writes a small lock file there,
so without administrator rights it stops with "Access is denied".

The commands below that only read add `--no-lock`, which stops Restic writing
that file, so `snapshots`, `find` and Restic's own `restore` also work without
administrator rights as long as your account can read the backup folder.
`restore.py`, and any command that changes a key, need administrator rights.

## Same-machine restore

`restore.py` reads `backup-config.json` and opens the backups the right way by
itself, with a password or without one. If the installed runtime and DPAPI
credential are still available (backups without a password have no DPAPI
credential: they need only the installed runtime):

```powershell
& 'C:\Program Files\ResticBackuper\Python\python.exe' -I .\restore.py --list
& 'C:\Program Files\ResticBackuper\Python\python.exe' -I .\restore.py `
  --snapshot latest `
  --source 'C:\Users\you\Documents' `
  --target 'X:\Restored-Documents'
```

`--source` must exactly match a source listed by the configuration. It restores
that source without recreating absolute-path ancestors and their ACLs. Repeat
the command for other configured sources. The target must be absent or empty,
must not overlap a source or repository, and must not be inside Windows,
Program Files or ProgramData. While the restore runs, the files go into a
hidden folder inside the target and move into the target when it finishes.
Restic's own progress and errors appear in the window, and so does its question
for the password when `restore.py` has none to give it.

To restore only some items, add `--include` for each one. With `--source`,
give its path inside that source, starting with `/`:
`--include '/Taxes [2024]/return.pdf'` restores
`C:\Users\you\Documents\Taxes [2024]\return.pdf`. Without `--source`, give its
whole path in the backup, starting with the drive letter:
`/C/Users/you/Documents/Taxes [2024]/return.pdf`. `restore.py` takes each name
exactly as written (a `[` needs no escaping here, unlike with Restic below),
refuses `*`, `?` and Windows-style paths, and reports the restore as incomplete
if an item you named is not in the target afterwards.

If a restore is interrupted (for example by a power cut), that hidden folder,
named `.rewindle-restore-` followed by 16 letters and digits, can stay behind
in the target, and only administrators can open it. To delete it, open a
Command Prompt as an administrator and run (with your folder's names):

```bat
rmdir /s /q "X:\Restored-Documents\.rewindle-restore-0123456789abcdef"
```

`rmdir /s` removes links inside the folder without following them. Then
restore again into a new or empty folder. The dashboard says that a folder
holds such a leftover when you choose it.

A restored file that has more than one name (a hard link) keeps the hidden
folder's administrator-only permissions, because its other name might be
outside the restore. An administrator can give it the target's usual
permissions with `icacls "<file>" /reset`.

## A backup drive that is full

Backups stop while the drive that holds the repository has less free space
than `minimum_free_gib` in the configuration. Make room by removing other
files from that drive, or move the repository to a bigger drive with Change
location in the dashboard. Never delete, move or edit anything inside the
repository folder to make room: every file in it can be part of every
backup. The next scheduled backup runs once there is room.

## If Rewindle reports damaged data

When backups keep failing because a check of the backup location or of the saved
data finds a problem, the drive or the folder that holds the backups has
probably lost or changed some of them. Rewindle cannot repair that, and its
Change location would copy the damage. Start new backups: run Rewindle Setup,
choose Reinstall or repair, and under Backup location choose a new, empty folder
on a drive in this PC or a USB drive, another drive if you can. Don't pick one in
Google Drive, or next to the old backup folder (in the same parent folder): Setup
refuses a folder where the old backups' recovery tools are in the way. Keep the
old folder: what is not damaged in it can still be restored with the commands in
this file.

## Recovery-key restore

For backups with a password. When only this bundle, the repository, and the
offline recovery key remain:

```powershell
.\restic.exe --repo 'X:\Path\To\Repository' snapshots --no-lock
.\restic.exe --repo 'X:\Path\To\Repository' restore --no-lock `
  'latest:/C/Users/you/Documents' `
  --target 'X:\Restored-Documents' --overwrite never --verify
```

The source selector uses forward slashes and begins with the drive letter, as
shown above. Restic prompts for the password. Copy only the value on the `Password:` line
from the offline recovery-key file. Do not place it in command-line arguments,
scripts, logs, or screenshots.

To restore only part of that folder, add `--include` for each item with its
path inside the folder: `--include '/Taxes [[]2024]/return.pdf'` restores
`Taxes [2024]\return.pdf`. Restic reads `[` as the start of a pattern, so write
every `[` in a name as `[[]`. An include that matches nothing restores nothing
and still ends without an error, so check the target afterwards.

If Restic stops with `failed to load snapshot`, the record of one backup is
damaged. Restic then also stops at `snapshots`, at a `find` through every backup
and at `latest`, but the other backups are still there. `list snapshots` prints
the ID of every backup, and `snapshots`, `find --snapshot` and `restore` work
with the ID of any other one, for example
`restore '<ID>:/C/Users/you/Documents'`. The message names the damaged one.
`restore.py --list` leaves it out by itself when it does not have to ask for the
password: with this PC's saved password, or with `--recovery-key-file` followed
by the path of your recovery-key file.

If the damage is in the record of a folder, Restic's `restore` names that folder
and still restores the rest. `restore.py` does too; to check the rest it may
need `--recovery-key-file` as above, so as not to ask for the password at every
folder.

## Finding a file

If you know a file's name but not which backup or folder holds it, Restic can
look through every backup without changing anything:

```powershell
.\restic.exe --repo 'X:\Path\To\Repository' find --no-lock --long --ignore-case '*budget*'
```

Restic asks for the password, as above (for backups without a password, see
"Backups without a password" below). For each backup that holds a matching
file or folder it prints a line with the backup's short ID and time, then one
line for each match. With `--long`, as here, each of those lines ends with the
item's size in bytes, the date and time it last changed, and its path inside the
backup; without `--long` Restic prints only the paths. Add `--snapshot` with an
ID from the `snapshots` list to look in one backup only. The pattern is matched
against every part of a path, so a short one also lists everything inside
folders whose names match; type more of the name to narrow it down. In a
pattern `[` starts a set of characters, so for a name with `[` in it put `?` in
its place: `'*Taxes ?2024]*'` finds `Taxes [2024]`. Then restore the path
Restic printed as shown above, writing each `[` as `[[]` in `--include`.

Restores never need to modify or delete the repository. Prefer a new empty
target on a different path, inspect the restored files, and only then decide
how to put individual files back into service.

## Backups without a password

These backups were made without a password, so there is no recovery key and no
saved password: anyone who can open the repository folder can restore every
file in it, including saved sign-ins. Restic cannot write unencrypted backups.
"No password" means Restic's empty password, and Restic has to be told so on
every command.

Every Restic command needs `--insecure-no-password` and no password option.
Restic refuses that option next to any password, so first clear the three
settings that can hold one in the PowerShell window you are going to use (they
are usually empty, but a person who also uses Restic for other backups may have
set them):

```powershell
$env:RESTIC_PASSWORD = $null
$env:RESTIC_PASSWORD_FILE = $null
$env:RESTIC_PASSWORD_COMMAND = $null
```

Then run the commands from the sections above with the option added right after
`--repo`. Restic asks for nothing:

```powershell
.\restic.exe --insecure-no-password --repo 'X:\Path\To\Repository' snapshots --no-lock
.\restic.exe --insecure-no-password --repo 'X:\Path\To\Repository' restore --no-lock `
  'latest:/C/Users/you/Documents' `
  --target 'X:\Restored-Documents' --overwrite never --verify
.\restic.exe --insecure-no-password --repo 'X:\Path\To\Repository' find --no-lock --long --ignore-case '*budget*'
```

What is said above about `--include`, about `[` in names, and about reading the
`find` output applies unchanged. `restore.py` does all of this by itself: it
reads `backup-config.json`, adds the option to every Restic command and never
asks for a password or a key, so the same-machine restore commands work for
these backups as written.

If you leave the option out, Restic asks for a password, or stops saying that an
empty password is not allowed by default: only the option is missing. If Restic
says "wrong password or no key found" even with the option, these backups now
have a password, usually because one was added outside Rewindle. Run the
commands under "Recovery-key restore" without the option, and give Restic the
password that was added when it asks.

## If clean-up of old backups was on

When someone turned on clean-up of old backups, it removed only backups on a
list they confirmed. Those backups can't be restored, and `find` no longer
finds what only they held; `snapshots` lists the ones that are left, which
include the last backup of each recent day, week and month that was kept. A
clean-up that was interrupted (for example by a power cut) may have removed
only part of its list, or not yet freed the space; that does not affect
restoring what is left.

## If Restic says the repository is locked

A backup, check or clean-up that was cut off (a power cut, a forced shutdown,
an unplugged drive) can leave its lock behind. Restic then stops with
"repository is already locked", and `restore.py` with "These backups are
locked". Rewindle removes such a lock itself before its next backup. While you
are recovering files without Rewindle, use `restic.exe` as above: the
`snapshots`, `find` and `restore` commands there already add `--no-lock`. All
three only read, and the option lets them run without touching the lock (for
backups without a password, together with `--insecure-no-password`). Do not
run `forget`, `prune` or `unlock` while you are recovering files.
