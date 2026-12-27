"""Initialize the pinned local Restic repository without exposing its password."""

from __future__ import annotations

import argparse
from datetime import datetime
import hashlib
import json
import ntpath
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))

from restic_common import (
    CREATE_NO_WINDOW,
    DEFAULT_CONFIG,
    NO_PASSWORD_FLAG,
    RunLock,
    atomic_write_json,
    canonical_windows_path,
    ensure_free_space,
    load_config,
    probe_repository_access,
    remove_stale_locks,
    repository_access,
    repository_storage_mode,
    restic_base,
    restic_child_environment,
    run_capture,
    snapshot_plan_identity,
    utc_now,
    validate_repository_storage_readiness,
    validate_repository_volume,
)
from secret_store import (
    create_secret,
    load_secret,
    replace_secret,
    replace_with_private_copy,
    secure_directory,
    verify_restricted_acl,
    write_recovery_key,
)


# Exit codes. 0 is success and 1 any other failure (the __main__ wrapper maps every exception to it). The others tell the
# installer why it must stop without touching the backups, so it can say so in plain words.
EXIT_NEEDS_PASSWORD = 4  # no password was chosen, but the backups in this location need one
EXIT_HAS_NO_PASSWORD = 5  # a password was chosen, but the backups in this location have none
# Either choice: the backups in this location could not be opened to tell how they open, or, when a password was chosen and
# none saved on this PC opens them, they could not be opened at all (Restic can't tell, or the folder of keys holds no key).
EXIT_ACCESS_UNREADABLE = 6
# A password was chosen and the backups need one, but this PC has no saved password that opens them (made on another PC, or
# the saved password is gone). The password is never made again: it would not open these backups.
EXIT_PASSWORD_UNAVAILABLE = 7
# About the recovery key Setup was given (--recovery-key-file). Nothing is stored or replaced after any of them.
EXIT_KEY_REJECTED = 8  # it is not a recovery key, or does not open these backups
EXIT_OTHER_KEY_HERE = 9  # this account already has the recovery key of another password, which is not overwritten
EXIT_OTHER_PASSWORD_HERE = 10  # this PC has a saved password that does not open these backups, which is not replaced
# The state folder an earlier installation kept holds an unfinished key change that could be neither finished nor put back,
# and that the new installation could not finish either.
EXIT_KEY_CHANGE_PENDING = 11
# --detect-access answers with these (and EXIT_ACCESS_UNREADABLE for "can't tell"); it writes nothing.
EXIT_DETECT_NO_PASSWORD = 20
EXIT_DETECT_PASSWORD = 21
EXIT_DETECT_NONE = 22
DETECT_EXIT_CODES = {
    "no_password": EXIT_DETECT_NO_PASSWORD,
    "password": EXIT_DETECT_PASSWORD,
    "missing": EXIT_DETECT_NONE,
}
# Restic's exit code for "wrong password or no key found" (also what a password backup answers to --insecure-no-password).
RESTIC_EXIT_WRONG_PASSWORD = 12
# One plain line each on stderr, with none of Restic's text.
MISMATCH_MESSAGE = "The backups in this location don't match the choice made in Setup."
UNREADABLE_MESSAGE = "Setup couldn't open the backups in this location."
UNAVAILABLE_MESSAGE = "This PC has nothing saved that opens the backups in this location."
KEY_CHANGE_PENDING_MESSAGE = "An unfinished change to the keys of earlier backups is waiting."
REFUSAL_MESSAGES = {
    EXIT_ACCESS_UNREADABLE: UNREADABLE_MESSAGE,
    EXIT_PASSWORD_UNAVAILABLE: UNAVAILABLE_MESSAGE,
    EXIT_KEY_REJECTED: "That recovery key doesn't open the backups in this location.",
    EXIT_OTHER_KEY_HERE: "This account already has the recovery key of other backups.",
    EXIT_OTHER_PASSWORD_HERE: "This PC already has the saved password of other backups.",
    EXIT_KEY_CHANGE_PENDING: KEY_CHANGE_PENDING_MESSAGE,
}
MAX_RECOVERY_KEY_BYTES = 64 * 1024
# Reading the backups' list; a large one in Google Drive downloads a file for each backup.
INSPECT_TIMEOUT_SECONDS = 900
# Setup's plan reads it too, to say whose backups they are, and gives up sooner: it only loses a warning.
PLAN_INSPECT_TIMEOUT_SECONDS = 45
NO_PASSWORD_NOTE = (
    "These backups have no password: anyone who can read the backup folder can restore them."
)
PASSWORD_NOTE = "The repository password is intentionally not stored in this bundle."


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    # None means "not given": --detect-access refuses an explicit --config, and everything else falls back to the default.
    parser.add_argument("--config", type=Path, default=None)
    parser.add_argument(
        "--commit-recovery-key",
        action="store_true",
        help="once the installation has succeeded: make a kept recovery key name this repository",
    )
    parser.add_argument(
        "--detect-access",
        action="store_true",
        help="tell whether the backups in --repository open without a password (exit 20), need one (21) or are not there (22)",
    )
    parser.add_argument(
        "--inspect-backups",
        action="store_true",
        help="write the backup plans found in --repository to --report (printed, and nothing written, without it), opening "
        "it with --recovery-key-file, the password in --secret-file, or without a password",
    )
    parser.add_argument(
        "--recovery-key-file",
        type=Path,
        help="the recovery key of backups made on another PC: its password opens them, and is saved for this account",
    )
    parser.add_argument("--repository", type=Path, help="with --detect-access or --inspect-backups: the backup location")
    parser.add_argument("--restic", type=Path, help="with --detect-access or --inspect-backups: the Restic program")
    parser.add_argument("--report", type=Path, help="with --inspect-backups: the new file to write the plans to")
    parser.add_argument("--secret-file", type=Path, help="with --inspect-backups: where this PC keeps the password")
    parser.add_argument("--profile-key", type=Path, help="with --inspect-backups: where this account keeps the recovery key")
    args = parser.parse_args(argv)
    inspect_only = (args.report, args.secret_file, args.profile_key)
    if args.detect_access or args.inspect_backups:
        mode = "--detect-access" if args.detect_access else "--inspect-backups"
        if args.config is not None or args.commit_recovery_key or (args.detect_access and args.inspect_backups):
            parser.error(f"{mode} cannot be combined with --config or --commit-recovery-key, or with the other")
        if args.repository is None or args.restic is None:
            parser.error(f"{mode} needs --repository and --restic")
        if args.detect_access and (args.recovery_key_file is not None or any(value is not None for value in inspect_only)):
            parser.error("--detect-access takes only --repository and --restic")
        if args.inspect_backups:
            if args.recovery_key_file is not None and (args.secret_file is None or args.profile_key is None):
                parser.error("--recovery-key-file needs --secret-file and --profile-key")
    else:
        if args.repository is not None or args.restic is not None or any(value is not None for value in inspect_only):
            parser.error("--repository and --restic are only for --detect-access and --inspect-backups")
        if args.commit_recovery_key and args.recovery_key_file is not None:
            parser.error("--commit-recovery-key takes no --recovery-key-file")
        if args.config is None:
            args.config = DEFAULT_CONFIG
    return args


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def recorded_repository_matches(recorded: object, configured: str) -> bool:
    """Whether recovery tools written for `recorded` are those of `configured`: the same path, or the same path on a drive
    that has since been given another letter (by Windows, or on a new PC). The installer accepts the second only for
    backups already there, or on the drive with the serial number the tools were made for."""
    if recorded == configured:
        return True
    if not isinstance(recorded, str):
        return False
    old_drive, old_path = ntpath.splitdrive(ntpath.normcase(ntpath.normpath(recorded)))
    new_drive, new_path = ntpath.splitdrive(ntpath.normcase(ntpath.normpath(configured)))
    return old_drive.endswith(":") and new_drive.endswith(":") and old_path == new_path


def install_recovery_tools(config: dict, config_path: Path) -> dict:
    project = Path(__file__).resolve().parent
    destination = Path(config["recovery_tools_directory"])
    expected_names = {
        "restic.exe",
        "restore.py",
        "secret_store.py",
        "backup-config.json",
        "RECOVERY.md",
        "restic-release.json",
        "recovery-manifest.json",
    }
    if destination.exists():
        entries = {item.name for item in destination.iterdir()}
        if entries:
            manifest_path = destination / "recovery-manifest.json"
            if not manifest_path.is_file():
                raise RuntimeError(
                    f"refusing to overwrite unowned recovery-tools directory: {destination}"
                )
            old_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            if not recorded_repository_matches(old_manifest.get("repository"), config["repository"]):
                raise RuntimeError("existing recovery-tools manifest names another repository")
            unexpected = sorted(entries - expected_names)
            if unexpected:
                raise RuntimeError(
                    "recovery-tools directory has unexpected entries: "
                    + ", ".join(unexpected)
                )
    else:
        destination.mkdir(parents=True)
    secure_directory(destination)
    sources = {
        "restic.exe": Path(config["restic_executable"]),
        "restore.py": project / "restore.py",
        "secret_store.py": project / "secret_store.py",
        "backup-config.json": config_path.resolve(strict=True),
        "RECOVERY.md": project / "RECOVERY.md",
        "restic-release.json": project / "restic-release.json",
    }
    manifest_files = []
    for name, source in sources.items():
        if not source.is_file():
            raise FileNotFoundError(f"recovery-tool source is missing: {source}")
        target = destination / name
        shutil.copy2(source, target)
        manifest_files.append(
            {"name": name, "bytes": target.stat().st_size, "sha256": sha256_file(target)}
        )
    access = repository_access(config)
    manifest = {
        "schema_version": 1,
        "created_utc": utc_now(),
        "repository": config["repository"],
        "repository_storage_mode": repository_storage_mode(config),
        "repository_access": access,
        "files": manifest_files,
        "note": NO_PASSWORD_NOTE if access == "no_password" else PASSWORD_NOTE,
    }
    if manifest["repository_storage_mode"] == "google_drivefs_stream":
        manifest["drivefs_my_drive_root"] = config["drivefs_my_drive_root"]
        manifest["drivefs_cache_directory"] = config["drivefs_cache_directory"]
    atomic_write_json(destination / "recovery-manifest.json", manifest)
    return manifest


def recovery_password(path: Path) -> str:
    text = path.read_text(encoding="utf-8-sig")
    matches = re.findall(r"^Password:\s*(\S+)\s*$", text, flags=re.MULTILINE)
    if len(matches) != 1 or len(matches[0]) < 40:
        raise ValueError(f"existing recovery key has an invalid format: {path}")
    return matches[0]


def recovery_repository(path: Path) -> str | None:
    """The repository a recovery key names, or None when it doesn't name exactly one."""
    text = path.read_text(encoding="utf-8-sig")
    matches = re.findall(r"^Repository:\s*(.+?)\s*$", text, flags=re.MULTILINE)
    return matches[0] if len(matches) == 1 else None


def same_repository(left: str | Path, right: str | Path) -> bool:
    """The comparison the recovery check makes (recovery_health.parse_recovery_key)."""
    try:
        return ntpath.normcase(canonical_windows_path(left)) == ntpath.normcase(
            canonical_windows_path(right)
        )
    except (OSError, ValueError):
        return False


def supplied_password(path: Path) -> str | None:
    """The password in a recovery key (one a person gave Setup, or this account's own), or None when the file is not one."""
    try:
        if path.stat().st_size > MAX_RECOVERY_KEY_BYTES:
            return None
        password = recovery_password(path)
    except (OSError, ValueError):
        return None
    return password if password.isascii() else None


def holds_another_password(recovery_file: Path, password: str) -> bool:
    """Whether a recovery key is there that does not hold this password; one that can't be read counts."""
    if not recovery_file.exists():
        return False
    found = supplied_password(recovery_file)
    return found is None or not secrets.compare_digest(found, password)


def run_with_password(
    restic_executable: str | Path,
    repository: str | Path,
    password: str | None,
    arguments: list[str],
    cache: Path | None = None,
    timeout: int = INSPECT_TIMEOUT_SECONDS,
) -> tuple[int | None, str]:
    """Runs a reading Restic command on the backups with a password given in its environment (None: backups without one),
    taking no lock. Returns Restic's exit code (None when it did not finish) and its output; nothing of it is logged."""
    command = [str(restic_executable), "--repo", str(repository)]
    if password is None:
        command.append(NO_PASSWORD_FLAG)
    command.append("--no-lock")
    command.extend(["--no-cache"] if cache is None else ["--cache-dir", str(cache)])
    command.extend(arguments)
    try:
        result = subprocess.run(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            env=restic_child_environment(command, password=password),
            shell=False,
            creationflags=CREATE_NO_WINDOW,
        )
    except (subprocess.TimeoutExpired, OSError):
        return None, ""
    return result.returncode, result.stdout


def refused_key(exit_code: int | None, repository: Path) -> int:
    """The refusal for backups a supplied recovery key did not open."""
    if exit_code == RESTIC_EXIT_WRONG_PASSWORD and keys_folder_has_files(repository):
        return EXIT_KEY_REJECTED
    return EXIT_ACCESS_UNREADABLE


def keep_password_from_recovery_key(config: dict, key_file: Path) -> int:
    """Saves the password of a supplied recovery key for this account, once it has opened the backups. Returns 0, or the
    exit code of a refusal, after which nothing has been stored."""
    password = supplied_password(key_file)
    if password is None:
        return EXIT_KEY_REJECTED
    if holds_another_password(Path(config["recovery_key_file"]), password):
        return EXIT_OTHER_KEY_HERE
    repository = Path(config["repository"])
    exit_code, _ = run_with_password(config["restic_executable"], repository, password, ["cat", "config"])
    if exit_code != 0:
        return refused_key(exit_code, repository)
    secret_file = Path(config["secret_file"])
    if secret_file.is_file():
        # Only one that can't be decrypted is still here (see main); it is kept under another name.
        set_saved_password_aside(secret_file)
    replace_secret(secret_file, password)
    return 0


def backup_plans(snapshots: object) -> list[dict]:
    """The backup plans named by a snapshot listing, the one backed up to last first."""
    if not isinstance(snapshots, list):
        raise ValueError("Restic returned an invalid snapshot listing")
    plans: dict[str, dict] = {}
    for snapshot in snapshots:
        if not isinstance(snapshot, dict):
            continue
        identity = snapshot_plan_identity(snapshot.get("tags"))
        if identity is None:
            continue
        try:
            moment = datetime.fromisoformat(snapshot.get("time")).timestamp()
        except (TypeError, ValueError, OverflowError, OSError):
            moment = 0.0
        plan_id, generation = identity
        plan = plans.setdefault(plan_id, {"plan_id": plan_id, "highest_generation": generation, "latest": moment})
        plan["highest_generation"] = max(plan["highest_generation"], generation)
        if moment >= plan["latest"]:
            # Which PC made the newest backup, and when: Setup warns before it takes over another PC's plan.
            host = snapshot.get("hostname")
            plan["latest"] = moment
            plan["latest_host"] = host if isinstance(host, str) and host.isprintable() else None
            plan["latest_time"] = snapshot.get("time") if isinstance(snapshot.get("time"), str) else None
    newest = sorted(plans.values(), key=lambda plan: plan["latest"], reverse=True)
    return [{key: value for key, value in plan.items() if key != "latest"} for plan in newest]


def readable_backups(
    restic_executable: str | Path, repository: str | Path, password: str | None, cache: Path
) -> list[dict] | None:
    """The backups Restic can still read after it failed to list them all, or None when none can be read.

    Restic 0.20.0 fails the whole of `snapshots` over one record it cannot load. restore.py, installed beside this file,
    leaves such records out; a plan is taken from the rest, as Restore lists and restores them.
    """
    from restore import ResticReadError, read_readable_snapshots

    def capture(_command, arguments, _environment, _interactive_password, operation):
        exit_code, output = run_with_password(restic_executable, repository, password, arguments, cache)
        if exit_code != 0:
            raise ResticReadError(operation, -1 if exit_code is None else exit_code)
        return output

    command = [str(restic_executable), "--repo", str(repository)]
    try:
        snapshots, unreadable = read_readable_snapshots(
            command, {}, False, capture, ResticReadError("snapshot query", 1)
        )
    except (OSError, RuntimeError, ValueError):
        return None
    if unreadable:
        print(f"Warning: {len(unreadable)} backup(s) whose records cannot be read were left out.", file=sys.stderr)
    return snapshots or None


def inspect_backups(args: argparse.Namespace) -> int:
    """--inspect-backups: reads the plans of the backups at --repository into --report, or prints them. The backups are only
    read."""
    password: str | None = None
    if args.recovery_key_file is not None:
        password = supplied_password(args.recovery_key_file)
        if password is None:
            return refuse(EXIT_KEY_REJECTED)
        if holds_another_password(args.profile_key, password):
            return refuse(EXIT_OTHER_KEY_HERE)
    elif args.secret_file is not None:
        # No recovery key: the password this PC saved for them. One that can't be decrypted is written again by the
        # install from this account's recovery key, so that key is what is tried then.
        try:
            if args.profile_key is not None and saved_password_unreadable(args.secret_file):
                password = recovery_password(args.profile_key)
            else:
                password = load_secret(args.secret_file)
        except (OSError, ValueError, KeyError):
            return refuse(EXIT_ACCESS_UNREADABLE)
    # The report's folder is the installer's own protected one, so Restic may cache what it reads there. Setup's plan gives
    # none: it writes nothing and waits less.
    planning = args.report is None
    cache = None if planning else args.report.parent / "inspect-cache"
    exit_code, output = run_with_password(
        args.restic, args.repository, password, ["--json", "snapshots"], cache,
        PLAN_INSPECT_TIMEOUT_SECONDS if planning else INSPECT_TIMEOUT_SECONDS,
    )
    snapshots: object = None
    if exit_code == 0:
        snapshots = json.loads(output)
    elif exit_code == 1 and not planning:
        snapshots = readable_backups(args.restic, args.repository, password, cache)
    if exit_code != 0 and snapshots is None:
        return refuse(EXIT_ACCESS_UNREADABLE if args.recovery_key_file is None else refused_key(exit_code, args.repository))
    if (
        args.recovery_key_file is not None
        and not planning
        and args.secret_file.is_file()
        and not saved_password_unreadable(args.secret_file)
    ):
        # The install keeps a saved password, so it has to be one that opens these backups.
        saved = load_secret(args.secret_file)
        if not secrets.compare_digest(saved, password):
            saved_exit, _ = run_with_password(args.restic, args.repository, saved, ["cat", "config"])
            if saved_exit != 0:
                return refuse(EXIT_OTHER_PASSWORD_HERE)
    report = {"schema_version": 1, "plans": backup_plans(snapshots)}
    if planning:
        print(json.dumps(report))
    else:
        atomic_write_json(args.report, report)
    return 0


def protect_kept_recovery_key(recovery_file: Path, password: str) -> None:
    """Gives a kept recovery key the private permissions again when it lost them: one the person copied back has those of
    the folder it lands in, or keeps another account's, and every restore and the recovery check refuse it. The same bytes
    go into a new file with those permissions, so the key says what it said."""
    try:
        verify_restricted_acl(recovery_file)
        return
    except RuntimeError:
        pass
    data = recovery_file.read_bytes()
    # Only the key just checked goes into the new file, never whatever might have been put at this path since.
    if password.encode("ascii") not in data:
        raise RuntimeError("the recovery key changed while it was being protected")
    os.chmod(recovery_file, stat.S_IWRITE)  # a read-only file can't be replaced
    replace_with_private_copy(recovery_file, data)


def reconcile_recovery_key(
    recovery_file: Path, repository: Path, password: str, *, rewrite: bool = False
) -> str:
    """Writes the recovery key, or checks the one already there.

    Returns "created", "current", or, for a key that holds this password (checked here) but names another repository, as one
    an uninstall kept does after a reinstall chose another location: "stale", or with `rewrite` "rewritten" (it then names
    this repository; the password, which opens both, is unchanged). The recovery check and a restore from the key go by that
    line. The installer asks for the rewrite only once the installation has succeeded (--commit-recovery-key), so a reinstall
    that fails and is rolled back leaves the key naming the backups it was made for.
    """
    if not recovery_file.exists():
        if rewrite:
            raise RuntimeError("the recovery key is missing")
        write_recovery_key(recovery_file, repository, password)
        return "created"
    if not secrets.compare_digest(recovery_password(recovery_file), password):
        raise RuntimeError(
            "existing recovery key does not match the DPAPI repository password"
        )
    protect_kept_recovery_key(recovery_file, password)
    named = recovery_repository(recovery_file)
    if named is not None and same_repository(named, repository):
        return "current"
    if not rewrite:
        return "stale"
    write_recovery_key(recovery_file, repository, password, replace=True)
    return "rewritten"


def publish_interrupted_key_change(state: Path, recovery_file: Path, password: str) -> None:
    """Puts the new recovery key in place when a key change stopped after the saved password had already switched to it.

    For a change settle_pending_key_change couldn't finish: Setup sets it aside, and without this the recovery key kept
    would not open with the saved password, and the install would stop. The change's record names the old and the new key
    file by their hashes, and the new one has to hold the saved password; anything else is left for
    reconcile_recovery_key to refuse.
    """
    try:
        journal = json.loads((state / "credential-rotation.journal.json").read_text(encoding="utf-8-sig"))
        pending = Path(str(journal["pending_recovery_file"]))
        previous = Path(str(journal["previous_recovery_file"]))
        folder = recovery_file.parent.resolve()
        if (
            pending.parent.resolve() != folder
            or previous.parent.resolve() != folder
            or previous.exists()
            or sha256_file(recovery_file) != journal["old_recovery_sha256"]
            or sha256_file(pending) != journal["new_recovery_sha256"]
            or not secrets.compare_digest(recovery_password(pending), password)
        ):
            return
    except (OSError, ValueError, KeyError, TypeError, RuntimeError):
        return
    os.replace(recovery_file, previous)
    os.replace(pending, recovery_file)


def commit_recovery_key(recovery_file: Path, repository: Path, secret_file: Path) -> int:
    password = load_secret(secret_file)
    state = reconcile_recovery_key(recovery_file, repository, password, rewrite=True)
    del password
    print(json.dumps({"recovery_key_file": str(recovery_file), "recovery_key": state}))
    return 0


def detect_access(restic_executable: Path, repository: Path) -> int:
    """--detect-access: how the backups at `repository` open, as an exit code. Reads only Restic's answer, writes nothing."""
    answer = probe_repository_access(restic_executable, repository)
    code = DETECT_EXIT_CODES.get(answer, EXIT_ACCESS_UNREADABLE)
    if code == EXIT_ACCESS_UNREADABLE:
        print(UNREADABLE_MESSAGE, file=sys.stderr)
    return code


def refuse(code: int) -> int:
    """Stop with one of the exit codes that mean "these backups are not what was chosen"; the message is one plain line."""
    print(REFUSAL_MESSAGES.get(code, MISMATCH_MESSAGE), file=sys.stderr)
    return code


def keys_folder_has_files(repository: Path) -> bool:
    """Whether the backups' folder of keys holds at least one key file. A missing, empty or unreadable folder does not.

    Restic answers "wrong password or no key found" (exit 12) for backups that hold no key at all, the same as for backups
    with a password that was not given, so the answer alone does not tell a password from a folder that was damaged or has
    not finished downloading from Google Drive.
    """
    try:
        return any(entry.is_file() for entry in (repository / "keys").iterdir())
    except OSError:
        return False


def refuse_unopened_password_backups(repository: Path) -> int:
    """A password was chosen and the backups were not opened with the saved password (or there is none): 7 when they hold
    keys, so a password exists that this PC does not have, and 6 when they hold none and so can't be opened at all."""
    return refuse(EXIT_PASSWORD_UNAVAILABLE if keys_folder_has_files(repository) else EXIT_ACCESS_UNREADABLE)


def saved_password_unreadable(secret_file: Path) -> bool:
    """The file is there but no password comes out of it: made for another Windows account (or before its sign-in
    password was reset), or damaged."""
    secret_file.read_bytes()  # a file that can't be opened at all is another failure, and is reported as it is
    try:
        load_secret(secret_file)
    except Exception:
        return True
    return False


def set_saved_password_aside(secret_file: Path) -> None:
    stamp = utc_now().replace("-", "").replace(":", "").split(".")[0].replace("+0000", "")
    secret_file.rename(secret_file.with_name(f"{secret_file.name}.unreadable-{stamp}-{secrets.token_hex(2)}"))


def opens_with(config: dict, password: str) -> bool:
    exit_code, _ = run_with_password(config["restic_executable"], config["repository"], password, ["cat", "config"])
    return exit_code == 0


def settle_pending_key_change(config: dict, config_path: Path) -> int | None:
    """Finish, or put back, an unfinished key change an earlier installation left in the kept state, against the backups
    it was for. Left alone it pauses every backup, and after another location or plan was chosen nothing could finish it.

    When the location now chosen holds other backups, the change is not finished: that would replace the saved password
    with one that these may not open with. The password and recovery key from before the change are put back instead, as
    they are when a new location is chosen while the backups the change was for can't be reached.
    """
    journal_path = Path(config["state_directory"]) / "credential-rotation.journal.json"
    if not journal_path.is_file():
        return None
    import key_rotation

    resumable = False
    try:
        journal = key_rotation._read_json(journal_path)
        # The same plan and location: if this fails, the install carries on with these backups and sets the change aside.
        resumable = journal.get("plan_id") == config["plan_id"] and journal.get("repository") == config["repository"]
        changed = dict(
            config,
            repository=str(journal["repository"]),
            plan_id=journal["plan_id"],
            config_generation=journal["config_generation"],
        )
        chosen = Path(config["repository"])
        elsewhere = not same_repository(changed["repository"], chosen)
        if elsewhere and (chosen / "config").is_file():
            if key_rotation.put_back_rotation(
                changed, config_path, journal_path, journal, opens=lambda password: opens_with(config, password)
            ):
                return None
            # Backups that the saved password doesn't open are refused by the checks that follow, with nothing changed.
            if not opens_with(config, load_secret(Path(config["secret_file"]))):
                return None
            return refuse(EXIT_KEY_CHANGE_PENDING)
        # New backups, and the old ones can't be reached (their drive is gone, say), so the change can't be finished. Putting
        # the earlier password and key back needs no look at them, and the new backups take any password.
        if elsewhere and not (Path(changed["repository"]) / "config").is_file() and key_rotation.put_back_rotation(
            changed, config_path, journal_path, journal, opens=lambda password: True
        ):
            return None
        key_rotation._finish_rotation(
            changed,
            config_path,
            journal_path,
            journal,
            runner=subprocess.run,
            acl_verifier=verify_restricted_acl,
        )
    except Exception:
        if not resumable:
            return refuse(EXIT_KEY_CHANGE_PENDING)
        print("The unfinished key change could not be finished; Setup sets it aside.", file=sys.stderr)
    return None


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.detect_access:
        return detect_access(args.restic, args.repository)
    if args.inspect_backups:
        return inspect_backups(args)
    config = load_config(args.config, require_repository=False)
    repository = Path(config["repository"])
    state = Path(config["state_directory"])
    secret_file = Path(config["secret_file"])
    recovery_file = Path(config["recovery_key_file"])
    storage_mode = repository_storage_mode(config)
    access = repository_access(config)
    with_password = access == "password"

    if args.commit_recovery_key:
        if not with_password:
            # No key was ever made for these backups: an older install's key file (if any) is left exactly as it is.
            print(json.dumps({"recovery_key_file": None, "recovery_key": "none"}))
            return 0
        with RunLock(state / "run.lock"):
            return commit_recovery_key(recovery_file, repository, secret_file)

    secure_directory(state)
    with RunLock(state / "run.lock"):
        validate_repository_volume(config)
        # Backups already here are connected even when the drive is nearly full (a backup still refuses to run until there
        # is room); starting new ones needs the room.
        if not (repository / "config").is_file():
            ensure_free_space(config)

        repository.mkdir(parents=True, exist_ok=True)
        config_file = repository / "config"
        existing_entries = list(repository.iterdir())
        if existing_entries and not config_file.is_file():
            raise RuntimeError(
                f"refusing to initialize nonempty non-Restic directory: {repository}"
            )
        unreadable = with_password and secret_file.is_file() and saved_password_unreadable(secret_file)
        if unreadable:
            # The recovery key can give the same password again. Without one that opens them, backups already here are
            # treated as having no saved password (below); a new location gets a new one.
            kept = supplied_password(recovery_file)
            if not config_file.is_file() or (kept is not None and opens_with(config, kept)):
                set_saved_password_aside(secret_file)
                if kept is not None:
                    replace_secret(secret_file, kept)
                unreadable = False
        from_recovery_key = False
        if with_password and config_file.is_file() and (unreadable or not secret_file.is_file()):
            # No saved password, and a new one would not open these backups, so none is made. Only Restic can say which kind
            # of backups these are: without a password (5), with one this PC doesn't have (7), or not to be opened at all (6).
            # The recovery key of the backups is the one other way to their password.
            answer = probe_repository_access(config["restic_executable"], repository)
            if answer == "no_password":
                return refuse(EXIT_HAS_NO_PASSWORD)
            if answer != "password":
                return refuse(EXIT_ACCESS_UNREADABLE)
            if args.recovery_key_file is None:
                return refuse_unopened_password_backups(repository)
            refused = keep_password_from_recovery_key(config, args.recovery_key_file)
            if refused:
                return refuse(refused)
            from_recovery_key = True

        if with_password:
            refusal = settle_pending_key_change(config, args.config)
            if refusal is not None:
                return refusal

        password: str | None = None
        secret_created = from_recovery_key
        if with_password and not secret_file.is_file():
            password = create_secret(secret_file)
            secret_created = True

        if config_file.is_file():
            # A reinstall or repair must not stop at a lock that a cut-off backup or clean-up left behind.
            remove_stale_locks(repository, restic_base(config) + ["unlock"], run_capture)
            cat_result = run_capture(restic_base(config) + ["cat", "config"])
            if cat_result.returncode != 0:
                if not with_password:
                    # Exit 12: the backups ask for a password. Anything else: they could not be opened to tell.
                    return refuse(
                        EXIT_NEEDS_PASSWORD
                        if cat_result.returncode == RESTIC_EXIT_WRONG_PASSWORD
                        else EXIT_ACCESS_UNREADABLE
                    )
                if probe_repository_access(config["restic_executable"], repository) == "no_password":
                    return refuse(EXIT_HAS_NO_PASSWORD)
                if cat_result.returncode == RESTIC_EXIT_WRONG_PASSWORD:
                    # The saved password does not open them, and neither does an empty one: a password this PC doesn't have.
                    return refuse_unopened_password_backups(repository)
                raise RuntimeError(
                    f"repository authentication failed with exit {cat_result.returncode}: "
                    f"{cat_result.stderr.strip() or cat_result.stdout.strip()}"
                )
            repository_config = json.loads(cat_result.stdout)
            if storage_mode == "local_ntfs":
                secure_directory(repository)
        else:
            if storage_mode == "local_ntfs":
                secure_directory(repository)
            result = run_capture(
                restic_base(config) + ["init", "--repository-version", "2"]
            )
            if result.returncode != 0:
                # Restic's init text (it always warns about "knowledge of your password") is never shown for backups without one.
                detail = f": {result.stderr.strip() or result.stdout.strip()}" if with_password else ""
                raise RuntimeError(f"restic init failed with exit {result.returncode}{detail}")
            cat_result = run_capture(restic_base(config) + ["cat", "config"])
            if cat_result.returncode != 0:
                detail = f": {cat_result.stderr.strip()}" if with_password else ""
                raise RuntimeError(f"repository authentication failed after init{detail}")
            repository_config = json.loads(cat_result.stdout)
        if storage_mode == "google_drivefs_stream":
            validate_repository_storage_readiness(
                config,
                volume_validated=True,
            )

        # Backups without a password have no DPAPI secret and no recovery key: neither is read, written or reported, and a
        # file an older install left at either path is not looked at.
        recovery_state: str | None = None
        if with_password:
            if password is None:
                password = load_secret(secret_file)
            publish_interrupted_key_change(state, recovery_file, password)
            recovery_state = reconcile_recovery_key(recovery_file, repository, password)
            del password
        recovery_created = recovery_state == "created"

        recovery_tools = install_recovery_tools(config, args.config)

        state_record = {
            "schema_version": 1,
            "initialized_utc": utc_now(),
            "repository": str(repository),
            "repository_id": repository_config.get("id"),
            "repository_version": repository_config.get("version"),
            "repository_volume_serial": config["repository_volume_serial"],
            "repository_storage_mode": storage_mode,
            "repository_access": access,
            "secret_created": secret_created,
            "recovery_key_created": recovery_created,
            "recovery_key_names_other_repository": recovery_state == "stale",
            "recovery_tools_directory": config["recovery_tools_directory"],
            "recovery_tools_manifest": recovery_tools,
        }
        if storage_mode == "google_drivefs_stream":
            state_record["drivefs_my_drive_root"] = config["drivefs_my_drive_root"]
            state_record["drivefs_cache_directory"] = config[
                "drivefs_cache_directory"
            ]
        atomic_write_json(state / "repository.json", state_record)

    print(
        json.dumps(
            {
                "repository": str(repository),
                "repository_id": repository_config.get("id"),
                "repository_version": repository_config.get("version"),
                "repository_storage_mode": storage_mode,
                "repository_access": access,
                "secret_file": str(secret_file) if with_password else None,
                "recovery_key_file": str(recovery_file) if with_password else None,
                "secret_created": secret_created,
                "recovery_key_created": recovery_created,
                "recovery_key_names_other_repository": recovery_state == "stale",
                "recovery_tools_directory": config["recovery_tools_directory"],
            },
            indent=2,
        )
    )
    return 0


if __name__ == "__main__":
    # The installer reads this stream as UTF-8: the reason a run failed reaches Setup's technical detail from it.
    sys.stderr.reconfigure(encoding="utf-8", errors="backslashreplace")
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"INITIALIZATION FAILED: {error}", file=sys.stderr)
        raise SystemExit(1)
