"""Shared safety and process helpers for the Rewindle backup engine."""

from __future__ import annotations

from contextlib import AbstractContextManager
import csv
from dataclasses import dataclass
from datetime import datetime, timezone
import errno
import fnmatch
import hashlib
import json
import math
import msvcrt
import ntpath
import os
from pathlib import Path
import queue
import re
import secrets
import shutil
import stat
import subprocess
import sys
import threading
import time
from typing import Any, Callable
import uuid

from secret_store import verify_admin_only_record


PROJECT_DIRECTORY = Path(__file__).resolve().parent
DEFAULT_CONFIG = PROJECT_DIRECTORY / "backup-config.json"
PROTECTED_CONFIG = Path(r"C:\Program Files\ResticBackuper\backup-config.json")
PROTECTED_STATE_DIRECTORY = Path(r"C:\ProgramData\ResticBackuper")
SOURCE_UPDATE_JOURNAL_NAME = "source-update.journal.json"
CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
CREATE_NEW_PROCESS_GROUP = getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0x00000200)
ATOMIC_WRITE_ATTEMPTS = 20
ATOMIC_WRITE_MAX_DELAY_SECONDS = 0.5
PROCESS_STOP_TIMEOUT_SECONDS = 10
PROCESS_POLL_INTERVAL_SECONDS = 0.1
# Restic's --json progress line ("message_type": "status") comes about ten times a second. A run log keeps one a minute of
# them: the live figures are in status.json, run logs are never deleted, and what reads a log looks at its newest part, which
# the events it is after have to be in.
PROGRESS_LOG_INTERVAL_SECONDS = 60.0
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000
JOB_OBJECT_EXTENDED_LIMIT_INFORMATION = 9
CANCEL_EVENT_PREFIX = r"Local\ResticBackuper.Cancel."
CANCEL_CHANNEL_ID_PATTERN = re.compile(r"^[0-9a-f]{64}$")
CANCEL_EVENT_NAME_ENV = "RESTICBACKUPER_CANCEL_EVENT_NAME"
CANCEL_CHANNEL_ID_ENV = "RESTICBACKUPER_CANCEL_CHANNEL_ID"
CANCEL_CHANNEL_FINGERPRINT_ENV = "RESTICBACKUPER_CANCEL_CHANNEL_FINGERPRINT"
CANCEL_LAUNCHER_PID_ENV = "RESTICBACKUPER_LAUNCHER_PID"
CANCEL_LAUNCHER_START_FILETIME_ENV = "RESTICBACKUPER_LAUNCHER_START_FILETIME"
CANCEL_ENVIRONMENT_NAMES = (
    CANCEL_EVENT_NAME_ENV,
    CANCEL_CHANNEL_ID_ENV,
    CANCEL_CHANNEL_FINGERPRINT_ENV,
    CANCEL_LAUNCHER_PID_ENV,
    CANCEL_LAUNCHER_START_FILETIME_ENV,
)
SYNCHRONIZE = 0x00100000
WAIT_OBJECT_0 = 0x00000000
WAIT_TIMEOUT = 0x00000102
CTRL_BREAK_EVENT = 1
SW_HIDE = 0
PLAN_TAG_PREFIX = "restic-backuper-plan:"
GENERATION_TAG_PREFIX = "restic-backuper-generation:"
CLOUD_PLACEHOLDER_POLICIES = frozenset({"strict", "allow"})
REPOSITORY_STORAGE_MODES = frozenset({"local_ntfs", "google_drivefs_stream"})
DEFAULT_REPOSITORY_STORAGE_MODE = "local_ntfs"
# How Restic opens a configuration's backups (backup-config.json "repository_access", chosen in Setup and never changed
# afterwards). "password": the random password kept with DPAPI in secret_file, given to Restic through --password-command,
# with a recovery key; a configuration written before the choice existed has no such key and means this. "no_password":
# Restic's empty password, so anyone who can read the backup folder can restore it: --insecure-no-password on every Restic
# command, and no password source at all (Restic refuses the flag next to one, after it has already run a password command).
REPOSITORY_ACCESS_VALUES = ("password", "no_password")
DEFAULT_REPOSITORY_ACCESS = "password"
NO_PASSWORD_FLAG = "--insecure-no-password"
# What gives Restic a password on its command line. None of these may stand next to NO_PASSWORD_FLAG.
PASSWORD_SOURCE_OPTIONS = ("--password-command", "--password-file", "--new-password-file")
# How long the read-only check of an existing backup's access may take (it reads the config and key files only; on Google
# Drive they may have to be downloaded first).
ACCESS_PROBE_TIMEOUT_SECONDS = 180
GOOGLE_DRIVEFS_FILESYSTEMS = frozenset({"FAT32"})
EXPECTED_DRIVEFS_MY_DRIVE_ROOT = r"G:\My Drive"
EXPECTED_DRIVEFS_PROCESS = "GoogleDriveFS.exe"
MAX_DRIVEFS_OBJECT_BYTES = 4 * 1024**3
MINIMUM_DRIVEFS_CACHE_FREE_BYTES = 10 * 1024**3
DRIVE_FIXED = 3
DRIVE_REMOVABLE = 2
FILE_SUPPORTS_REMOTE_STORAGE = 0x00000100
FILE_ATTRIBUTE_DIRECTORY = 0x00000010
FILE_ATTRIBUTE_REPARSE_POINT = 0x00000400
# Set in the reparse tag of everything that stands for another place (IsReparseTagNameSurrogate): junctions, volume
# mount points and symbolic links. Cloud-file placeholders (OneDrive) and the other tags do not carry it.
REPARSE_TAG_NAME_SURROGATE = 0x20000000
FILE_SUPPORTS_REPARSE_POINTS = 0x00000080
# How long to wait for another program to let go of a protected folder it has open in a way that would let it be
# renamed during the backup.
SOURCE_HOLD_RETRY_DELAYS = (0.5, 1.0, 2.0)
FILE_ATTRIBUTE_OFFLINE = 0x00001000
FILE_ATTRIBUTE_RECALL_ON_OPEN = 0x00040000
FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS = 0x00400000
CLOUD_ONLY_ATTRIBUTE_MASK = (
    FILE_ATTRIBUTE_OFFLINE
    | FILE_ATTRIBUTE_RECALL_ON_OPEN
    | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS
)
SOURCE_PREFLIGHT_SAMPLE_LIMIT = 20
# The reparse tags of the special files WSL keeps on an NTFS drive: its symbolic
# links, FIFOs and character and block devices. Go reports each as an irregular
# file, and the pinned Restic cannot store one: it fails the file, and the run
# ends as incomplete. Junctions and Windows symbolic links (which Restic stores),
# WSL's AF_UNIX sockets (which Go reports as sockets, and Restic skips without an
# error) and every other tag are not among them.
IO_REPARSE_TAG_LX_SYMLINK = 0xA000001D
IO_REPARSE_TAG_LX_FIFO = 0x80000024
IO_REPARSE_TAG_LX_CHR = 0x80000025
IO_REPARSE_TAG_LX_BLK = 0x80000026
UNARCHIVABLE_REPARSE_TAGS = {
    IO_REPARSE_TAG_LX_SYMLINK: "lx_symlink",
    IO_REPARSE_TAG_LX_FIFO: "lx_fifo",
    IO_REPARSE_TAG_LX_CHR: "lx_chr",
    IO_REPARSE_TAG_LX_BLK: "lx_blk",
}
# With more of them than this across all sources, a run leaves none out: Restic
# checks every file it backs up against every exclusion pattern.
UNARCHIVABLE_LINK_LIMIT = 1000
# The folders and files a person left out of their protected folders: backup-config.json "excluded_paths", written only by
# Manage-Sources.ps1, which holds them to the same limits. Each is a full path strictly inside one protected folder.
MAX_EXCLUDED_PATHS = 200
MAX_EXCLUDED_PATH_CHARACTERS = 4096
MAX_EXCLUDED_TOTAL_CHARACTERS = 32768
MAX_CONFIG_GENERATION = 2**63 - 1
CHILD_TEMP_DIRECTORY_NAME = "temp"
CHILD_PATHEXT = ".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC"
CHILD_PROCESSOR_ARCHITECTURES = frozenset({"AMD64", "x86", "ARM64"})
# Restic's exit code when it can't lock the repository: another Restic holds a lock that is in the way, or one that was cut
# off left its lock behind.
RESTIC_EXIT_LOCKED = 11
# The file name of a Restic lock in the repository's locks folder.
RESTIC_LOCK_NAME = re.compile(r"^[0-9a-f]{64}$")
# What Restic prints when the password command fails: it exits 1, not 12 (0.19.1 and the pinned 0.20.0 alike).
RESTIC_PASSWORD_UNREADABLE = "Resolving password failed"


@dataclass(frozen=True)
class WindowsVolumeMetadata:
    root: str
    serial: str
    filesystem: str
    label: str
    drive_type: int
    flags: int
    maximum_component_length: int


class EngineFailure(RuntimeError):
    """A failure whose support code is decided where it happens.

    The message stays the engine's own words for logs; ``failure_code`` is the
    stable code a backup run records (see ``backup.classify_failure``), so the
    code never depends on how the message is worded. ``details`` holds figures
    a reader needs to say what to do (status.json "failure_details").
    """

    failure_code = "wrapper_failed"

    def __init__(self, message: str, details: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.details = details


class RepositoryVolumeMismatch(EngineFailure):
    """A different drive answers at the backup location's drive letter."""

    failure_code = "volume_identity_mismatch"


class RepositoryLowSpace(EngineFailure):
    """The backup location's drive is too full."""

    failure_code = "repository_low_space"


class DriveCacheLowSpace(EngineFailure):
    """The PC drive where Google Drive for desktop keeps its cache is too full.

    Its own code: the backup location has room, so nothing there needs freeing
    or moving.
    """

    failure_code = "drive_cache_low_space"


class RepositoryMissing(EngineFailure):
    """The backup location's drive answers, but the folder that holds the backups is gone (renamed, moved or emptied)."""

    failure_code = "repository_missing"


class RepositoryUnreachable(EngineFailure):
    """The backup location's drive stopped answering while a backup was running."""

    failure_code = "repository_storage_unavailable"


class StateDriveFull(EngineFailure):
    """The drive Rewindle keeps its working files on filled up while a backup was running."""

    failure_code = "state_low_space"


class ProtectedFileMissing(FileNotFoundError):
    """A file the backup needs from its own installation is gone (antivirus software sometimes removes one)."""

    failure_code = "program_file_missing"


class SourcePreflightFailed(EngineFailure):
    """A protected folder is missing or unreadable (see source_preflight_error)."""

    failure_code = "source_preflight_failed"


class SourceFolderLinked(SourcePreflightFailed):
    """A protected folder, or a folder above it, is now a junction or a symbolic link."""

    failure_code = "source_folder_is_link"


class SourceVolumeMismatch(SourcePreflightFailed):
    """The drive a protected folder is on is not the one it was on: it was replaced or
    reformatted, or another drive now has its letter."""

    failure_code = "source_volume_mismatch"


class SourceWholeDrive(SourcePreflightFailed):
    """A whole drive is protected, and Windows' own folders on it cannot be opened."""

    failure_code = "source_whole_drive"


class SourceOnlineOnly(SourcePreflightFailed):
    """A protected folder holds files that are only in the cloud."""

    failure_code = "source_online_only"


class SourceNamesUnreadable(EngineFailure):
    """Protected files or folders have names ending in a dot or a space, which Restic cannot read: the backup lacks them."""

    failure_code = "source_name_unreadable"


class RepositoryAccessMismatch(EngineFailure):
    """Backups set up without a password now ask for one (changed outside Rewindle, or replaced by other backups)."""

    failure_code = "repository_access_mismatch"


class SavedPasswordFailed(EngineFailure):
    """The saved password did not open the backups: Restic refused it, or the password command could not read it."""

    failure_code = "repository_authentication_failed"


class RepositoryLocked(EngineFailure):
    """Restic could not lock the backups: another task holds them, or one that was cut off left its lock behind."""

    failure_code = "repository_locked"


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _is_retryable_atomic_write_error(error: OSError) -> bool:
    """Return whether a Windows file-sharing race may clear on retry."""
    return (
        isinstance(error, PermissionError)
        or getattr(error, "winerror", None) in {5, 32, 33, 1224}
        or error.errno in {errno.EACCES, errno.EBUSY, errno.EPERM}
    )


def atomic_write_json(path: Path, value: Any) -> None:
    # A Windows name can hold an unpaired surrogate, which UTF-8 cannot; written as \udc80 it is still valid JSON.
    atomic_write_text(
        path, json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + "\n", errors="backslashreplace"
    )


def atomic_write_text(path: Path, text: str, *, errors: str = "strict") -> None:
    """Replace a file with UTF-8 text (no BOM, LF line endings) in one step."""
    path.parent.mkdir(parents=True, exist_ok=True)
    for attempt in range(ATOMIC_WRITE_ATTEMPTS):
        temporary = path.with_name(f".{path.name}.{secrets.token_hex(8)}.tmp")
        try:
            with temporary.open("w", encoding="utf-8", errors=errors, newline="\n") as handle:
                handle.write(text)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temporary, path)
            return
        except OSError as error:
            if (
                attempt + 1 >= ATOMIC_WRITE_ATTEMPTS
                or not _is_retryable_atomic_write_error(error)
            ):
                raise
            delay = min(
                0.05 * (2**attempt),
                ATOMIC_WRITE_MAX_DELAY_SECONDS,
            )
            time.sleep(delay)
        finally:
            try:
                temporary.unlink(missing_ok=True)
            except OSError:
                # A stale telemetry temp is preferable to masking the original
                # write result. Every attempt uses a collision-resistant name.
                pass


def _is_within(candidate: Path, parent: Path) -> bool:
    child_text = _normalized_windows_path(candidate)
    parent_text = _normalized_windows_path(parent)
    try:
        return ntpath.commonpath([child_text, parent_text]) == parent_text
    except ValueError:
        return False


def canonical_windows_path(path: str | Path) -> str:
    """Expand existing DOS aliases without following junctions or requiring a leaf."""
    import ctypes

    absolute = ntpath.normpath(ntpath.abspath(str(path)))
    if os.name != "nt":
        return absolute
    get_long_path = ctypes.WinDLL("kernel32", use_last_error=True).GetLongPathNameW
    get_long_path.argtypes = [ctypes.c_wchar_p, ctypes.c_wchar_p, ctypes.c_uint32]
    get_long_path.restype = ctypes.c_uint32
    candidate = absolute
    suffix: list[str] = []
    while True:
        buffer = ctypes.create_unicode_buffer(32768)
        length = get_long_path(candidate, buffer, len(buffer))
        if 0 < length < len(buffer):
            return ntpath.normpath(ntpath.join(buffer.value, *reversed(suffix)))
        if length >= len(buffer):
            raise ValueError("Windows path exceeds the supported length")
        error = ctypes.get_last_error()
        # Missing/offline paths retain lexical names for preflight to diagnose.
        # Access failures must not silently bypass an alias comparison.
        if error not in (2, 3, 15, 21, 53, 67, 123, 161):
            raise ctypes.WinError(error)
        parent, leaf = ntpath.split(candidate)
        if not leaf or parent == candidate:
            return absolute
        suffix.append(leaf)
        candidate = parent


def _normalized_windows_path(path: str | Path) -> str:
    return ntpath.normcase(canonical_windows_path(path))


def _paths_overlap(left: str | Path, right: str | Path) -> bool:
    return _is_within(Path(left), Path(right)) or _is_within(Path(right), Path(left))


def validate_backup_topology(
    sources: list[str | Path],
    protected_paths: dict[str, str | Path],
) -> None:
    """Reject duplicate, nested, or mutually overlapping backup path roles.

    ``protected_paths`` is intentionally caller supplied so repository, recovery,
    install/state, restore, off-site, diagnostic, and maintenance destinations can
    all use the same conservative validator without hard-coded product paths.
    """
    canonical_sources = [canonical_windows_path(item) for item in sources]
    for index, source in enumerate(canonical_sources):
        for other_index in range(index):
            other = canonical_sources[other_index]
            if _paths_overlap(source, other):
                raise ValueError(
                    f"source roots overlap: {other} and {source}"
                )

    canonical_protected: list[tuple[str, str]] = []
    for raw_label, raw_path in protected_paths.items():
        label = str(raw_label).strip()
        if not label:
            raise ValueError("topology path labels must not be empty")
        if raw_path is None or not str(raw_path).strip():
            raise ValueError(f"topology path is empty: {label}")
        canonical_protected.append((label, canonical_windows_path(raw_path)))

    for source in canonical_sources:
        for label, protected in canonical_protected:
            if _paths_overlap(source, protected):
                raise ValueError(
                    f"source and {label} overlap: {source} and {protected}"
                )

    for index, (label, protected) in enumerate(canonical_protected):
        for other_label, other in canonical_protected[:index]:
            if _paths_overlap(protected, other):
                raise ValueError(
                    f"{other_label} and {label} overlap: {other} and {protected}"
                )


def _exclude_can_touch_protected_tree(pattern: str, protected: str) -> bool:
    normalized = pattern.replace("\\", "/").lower()
    if normalized.startswith("!"):
        raise ValueError(f"negated exclude patterns are not allowed: {pattern}")
    components = [part for part in normalized.split("/") if part]
    if components == ["**"]:
        return True
    return any(
        component != "**" and fnmatch.fnmatchcase(protected, component)
        for component in components
    ) or (components and components[-1] == "**")


def repository_storage_mode(config: dict[str, Any]) -> str:
    """Return the explicit repository backend mode with legacy compatibility."""
    mode = config.get(
        "repository_storage_mode",
        DEFAULT_REPOSITORY_STORAGE_MODE,
    )
    if not isinstance(mode, str) or mode not in REPOSITORY_STORAGE_MODES:
        raise ValueError(
            "repository_storage_mode must be one of: "
            + ", ".join(sorted(REPOSITORY_STORAGE_MODES))
        )
    # Only the My Drive folder of Google Drive for desktop needs the Google Drive mode. Any other folder on a drive
    # lettered G: is an ordinary one: an external disk often gets that letter, and Setup and Change location accept it.
    # The letter is compared first: _is_within looks both paths up on disk, and a locked or unformatted drive at G:
    # must not stop backups that are kept on another drive.
    repository = str(config.get("repository", ""))
    if (
        mode != "google_drivefs_stream"
        and ntpath.splitdrive(ntpath.abspath(repository))[0].casefold() == "g:"
        and _is_within(repository, EXPECTED_DRIVEFS_MY_DRIVE_ROOT)
    ):
        raise ValueError(
            r"a repository in G:\My Drive requires explicit google_drivefs_stream mode"
        )
    return str(mode)


def repository_access(config: dict[str, Any]) -> str:
    """How Restic opens these backups: "password" (also when the key is absent) or "no_password".

    Any other value is refused, never read as a default: these backups would then be opened the wrong way. The message
    names only the key, because Rewindle's log filters hide whole messages that contain the word password.
    """
    value = config.get("repository_access", DEFAULT_REPOSITORY_ACCESS)
    if not isinstance(value, str) or value not in REPOSITORY_ACCESS_VALUES:
        raise ValueError("unsupported repository_access")
    return value


def restic_lowercase(text: str) -> str:
    """Lower case one character at a time, as Go's strings.ToLower does for Restic's --iexclude-file."""
    if text.isascii():
        return text.lower()
    return "".join(character.lower()[0] for character in text)


def split_excluded_path(path: str, sources: list[str]) -> tuple[str, list[str]] | None:
    """The protected folder a path is strictly inside, and the names below it; None for any other path."""
    lowered = restic_lowercase(path)
    for source in sources:
        base = source.rstrip("\\")
        if lowered.startswith(restic_lowercase(base) + "\\") and len(path) > len(base) + 1:
            return source, path[len(base) + 1 :].split("\\")
    return None


def _is_or_is_below(child: str, parent: str) -> bool:
    """_is_within for two paths that are already canonical and normcased."""
    return child == parent or child.startswith(parent.rstrip("\\") + "\\")


def configured_exclusions(value: Any, sources: list[str], canary_file: str) -> list[str]:
    """backup-config.json "excluded_paths", checked again by the engine; absent or null is none.

    Each is a full local path, written with backslashes, strictly inside one protected folder, not the restore test file or
    anything holding it or beside it, and not inside another one of them. No name in it ends in a space or a dot: Restic
    looks each item up by its full Windows path, which drops them, so such a line could leave out another item.
    """
    if value is None:
        return []
    if not isinstance(value, list) or len(value) > MAX_EXCLUDED_PATHS:
        raise ValueError(f"excluded_paths must be a list of at most {MAX_EXCLUDED_PATHS} paths")
    canary = Path(canary_file)
    canary_key = _normalized_windows_path(canary)
    canary_folder_key = _normalized_windows_path(canary.parent)
    result: list[str] = []
    keys: list[str] = []
    total = 0
    for item in value:
        if (
            not isinstance(item, str)
            or len(item) > MAX_EXCLUDED_PATH_CHARACTERS
            or not re.fullmatch(r'[A-Za-z]:(?:\\[^\\/:*?"<>|]+)+', item)
            or any(ord(character) < 0x20 or 0xD800 <= ord(character) <= 0xDFFF for character in item)
            or any(name.endswith((" ", ".")) for name in item.split("\\")[1:])
        ):
            raise ValueError(f"excluded_paths holds an unusable path: {item!r}")
        total += len(item)
        if total > MAX_EXCLUDED_TOTAL_CHARACTERS:
            raise ValueError("excluded_paths is too long in total")
        path = canonical_windows_path(item)
        if split_excluded_path(path, sources) is None:
            raise ValueError(f"excluded_paths entry is not inside a protected folder: {path}")
        # Canonical already, so compared as text: asking Windows about every pair took minutes for a long list.
        key = ntpath.normcase(path)
        if _is_or_is_below(canary_key, key) or _is_or_is_below(key, canary_folder_key):
            raise ValueError(f"excluded_paths would leave out the restore test file: {path}")
        if any(_is_or_is_below(key, other) or _is_or_is_below(other, key) for other in keys):
            raise ValueError(f"excluded_paths entries repeat or contain one another: {path}")
        result.append(path)
        keys.append(key)
    return result


def load_config(path: Path = DEFAULT_CONFIG, *, require_repository: bool = True) -> dict[str, Any]:
    path = path.resolve(strict=True)
    config = json.loads(path.read_text(encoding="utf-8"))
    required = {
        "repository",
        "repository_volume_serial",
        "restic_executable",
        "recovery_tools_directory",
        "python_executable",
        "state_directory",
        "secret_file",
        "recovery_key_file",
        "exclude_file",
        "canary_file",
        "hostname",
        "scheduled_tag",
        "sources",
        "plan_id",
        "config_generation",
        "source_identities",
        "cloud_placeholder_policy",
    }
    missing = sorted(required - config.keys())
    if missing:
        raise ValueError(f"configuration is missing keys: {', '.join(missing)}")
    if config.get("schema_version") != 1:
        raise ValueError("unsupported backup configuration schema")

    raw_repository_serial = config.get("repository_volume_serial")
    if not isinstance(raw_repository_serial, str) or not re.fullmatch(
        r"[0-9A-Fa-f]{8}", raw_repository_serial
    ):
        raise ValueError(
            "repository_volume_serial must be eight hexadecimal characters"
        )
    config["repository_volume_serial"] = raw_repository_serial.upper()

    storage_mode = repository_storage_mode(config)
    config["repository_storage_mode"] = storage_mode
    config["repository_access"] = repository_access(config)
    raw_drivefs_root = config.get("drivefs_my_drive_root")
    legacy_drivefs_root = config.get("repository_drivefs_root")
    if raw_drivefs_root is None and legacy_drivefs_root is not None:
        raw_drivefs_root = legacy_drivefs_root
    elif (
        raw_drivefs_root is not None
        and legacy_drivefs_root is not None
        and isinstance(raw_drivefs_root, str)
        and isinstance(legacy_drivefs_root, str)
        and _normalized_windows_path(raw_drivefs_root)
        != _normalized_windows_path(legacy_drivefs_root)
    ):
        raise ValueError(
            "drivefs_my_drive_root conflicts with legacy repository_drivefs_root"
        )
    raw_drivefs_cache = config.get("drivefs_cache_directory")
    if (
        storage_mode == "google_drivefs_stream"
        and raw_drivefs_cache is None
        and legacy_drivefs_root is not None
    ):
        local_app_data = os.environ.get("LOCALAPPDATA")
        if local_app_data:
            raw_drivefs_cache = str(Path(local_app_data) / "Google" / "DriveFS")
    if storage_mode == "google_drivefs_stream":
        if (
            not isinstance(raw_drivefs_root, str)
            or not raw_drivefs_root.strip()
            or not ntpath.isabs(raw_drivefs_root)
            or not ntpath.splitdrive(raw_drivefs_root)[0]
        ):
            raise ValueError(
                "drivefs_my_drive_root must be an absolute drive path "
                "for google_drivefs_stream"
            )
        if (
            not isinstance(raw_drivefs_cache, str)
            or not raw_drivefs_cache.strip()
            or not ntpath.isabs(raw_drivefs_cache)
            or not ntpath.splitdrive(raw_drivefs_cache)[0]
        ):
            raise ValueError(
                "drivefs_cache_directory must be an absolute drive path "
                "for google_drivefs_stream"
            )
    elif (
        raw_drivefs_root is not None
        or legacy_drivefs_root is not None
        or raw_drivefs_cache is not None
    ):
        raise ValueError(
            "DriveFS path bindings are only valid with google_drivefs_stream"
        )

    raw_plan_id = config.get("plan_id")
    if not isinstance(raw_plan_id, str):
        raise ValueError("plan_id must be a canonical UUID string")
    try:
        parsed_plan_id = uuid.UUID(raw_plan_id)
    except (ValueError, AttributeError) as error:
        raise ValueError("plan_id must be a canonical UUID string") from error
    canonical_plan_id = str(parsed_plan_id)
    if raw_plan_id != canonical_plan_id:
        raise ValueError("plan_id must be a lowercase canonical UUID string")
    config["plan_id"] = canonical_plan_id

    generation = config.get("config_generation")
    if (
        type(generation) is not int
        or generation <= 0
        or generation > MAX_CONFIG_GENERATION
    ):
        raise ValueError(
            f"config_generation must be an integer from 1 through {MAX_CONFIG_GENERATION}"
        )

    cloud_policy = config.get("cloud_placeholder_policy")
    if cloud_policy not in CLOUD_PLACEHOLDER_POLICIES:
        raise ValueError(
            "cloud_placeholder_policy must be one of: "
            + ", ".join(sorted(CLOUD_PLACEHOLDER_POLICIES))
        )

    anomaly_policy = config.get("change_anomaly")
    if anomaly_policy is not None:
        if not isinstance(anomaly_policy, dict):
            raise ValueError("change_anomaly must be an object when provided")
        allowed_anomaly_keys = {
            "enabled",
            "file_change_ratio",
            "deletion_ratio",
            "data_added_ratio",
            "minimum_changed_files",
        }
        unknown_anomaly_keys = sorted(set(anomaly_policy) - allowed_anomaly_keys)
        if unknown_anomaly_keys:
            raise ValueError(
                "change_anomaly contains unknown keys: "
                + ", ".join(unknown_anomaly_keys)
            )
        if "enabled" in anomaly_policy and type(anomaly_policy["enabled"]) is not bool:
            raise ValueError("change_anomaly.enabled must be true or false")
        for key in ("file_change_ratio", "deletion_ratio", "data_added_ratio"):
            if key not in anomaly_policy:
                continue
            value = anomaly_policy[key]
            if (
                isinstance(value, bool)
                or not isinstance(value, (int, float))
                or not math.isfinite(value)
                or value < 0
                or value > 10
            ):
                raise ValueError(
                    f"change_anomaly.{key} must be a finite number from 0 through 10"
                )
        if "minimum_changed_files" in anomaly_policy:
            minimum = anomaly_policy["minimum_changed_files"]
            if type(minimum) is not int or minimum < 1 or minimum > 1_000_000_000:
                raise ValueError(
                    "change_anomaly.minimum_changed_files must be an integer from 1 through 1000000000"
                )

    for key in (
        "repository",
        "restic_executable",
        "recovery_tools_directory",
        "python_executable",
        "state_directory",
        "secret_file",
        "recovery_key_file",
        "exclude_file",
        "canary_file",
    ):
        config[key] = str(Path(config[key]).resolve(strict=False))
    if storage_mode == "google_drivefs_stream":
        config["drivefs_my_drive_root"] = str(
            Path(raw_drivefs_root).resolve(strict=False)
        )
        config["drivefs_cache_directory"] = str(
            Path(raw_drivefs_cache).resolve(strict=False)
        )
        config.pop("repository_drivefs_root", None)

    restic = Path(config["restic_executable"])
    python = Path(config["python_executable"])
    excludes = Path(config["exclude_file"])
    canary = Path(config["canary_file"])
    if not restic.is_file():
        raise ProtectedFileMissing(f"Restic executable is missing: {restic}")
    if not python.is_file():
        raise ProtectedFileMissing(f"Python executable is missing: {python}")
    if not excludes.is_file():
        raise ProtectedFileMissing(f"exclude file is missing: {excludes}")
    if not canary.is_file():
        raise ProtectedFileMissing(f"restore canary is missing: {canary}")

    patterns = [
        line.strip()
        for line in excludes.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    if not patterns:
        raise ValueError("exclude file has no active patterns")
    for pattern in patterns:
        protected_matches = [
            protected
            for protected in (".git", ".codex-worktrees")
            if _exclude_can_touch_protected_tree(pattern, protected)
        ]
        if protected_matches:
            raise ValueError(
                "exclude pattern could omit protected repository state "
                f"({', '.join(protected_matches)}): {pattern}"
            )

    if not isinstance(config["sources"], list):
        raise ValueError("sources must be a nonempty array")
    sources = [Path(canonical_windows_path(item)) for item in config["sources"]]
    if not sources:
        raise ValueError("sources must be a nonempty array")
    normalized_sources = [_normalized_windows_path(item) for item in sources]
    if len(normalized_sources) != len(set(normalized_sources)):
        raise ValueError("duplicate source path in configuration")
    config["sources"] = [str(item) for item in sources]
    if "excluded_paths" in config:
        config["excluded_paths"] = configured_exclusions(
            config["excluded_paths"], config["sources"], config["canary_file"]
        )

    raw_identities = config["source_identities"]
    if not isinstance(raw_identities, dict):
        raise ValueError("source_identities must be an object keyed by source path")
    identities_by_normalized_path: dict[str, dict[str, str]] = {}
    for raw_source, raw_identity in raw_identities.items():
        if not isinstance(raw_source, str) or not raw_source.strip():
            raise ValueError("source_identities contains an invalid source path")
        normalized_source = _normalized_windows_path(raw_source)
        if normalized_source in identities_by_normalized_path:
            raise ValueError("source_identities contains duplicate canonical paths")
        if not isinstance(raw_identity, dict):
            raise ValueError(
                f"source identity must be an object: {canonical_windows_path(raw_source)}"
            )
        expected_serial = raw_identity.get("expected_volume_serial")
        if not isinstance(expected_serial, str) or not re.fullmatch(
            r"[0-9A-Fa-f]{8}", expected_serial
        ):
            raise ValueError(
                "source expected_volume_serial must be eight hexadecimal characters: "
                + canonical_windows_path(raw_source)
            )
        identities_by_normalized_path[normalized_source] = {
            "expected_volume_serial": expected_serial.upper()
        }
    if set(identities_by_normalized_path) != set(normalized_sources):
        missing_identities = sorted(
            canonical_windows_path(source)
            for source, normalized in zip(sources, normalized_sources)
            if normalized not in identities_by_normalized_path
        )
        extra_identities = sorted(
            canonical_windows_path(source)
            for source in raw_identities
            if _normalized_windows_path(source) not in set(normalized_sources)
        )
        details = []
        if missing_identities:
            details.append("missing: " + ", ".join(missing_identities))
        if extra_identities:
            details.append("unknown: " + ", ".join(extra_identities))
        raise ValueError("source_identities does not exactly match sources (" + "; ".join(details) + ")")
    config["source_identities"] = {
        str(source): identities_by_normalized_path[normalized]
        for source, normalized in zip(sources, normalized_sources)
    }

    repository = Path(config["repository"])
    if storage_mode == "google_drivefs_stream":
        drivefs_root = Path(config["drivefs_my_drive_root"])
        if (
            not _is_within(repository, drivefs_root)
            or _normalized_windows_path(repository)
            == _normalized_windows_path(drivefs_root)
        ):
            raise ValueError(
                "repository must be strictly beneath drivefs_my_drive_root"
            )
        for protected_key in (
            "state_directory",
            "secret_file",
            "recovery_key_file",
            "recovery_tools_directory",
            "restic_executable",
            "python_executable",
            "exclude_file",
        ):
            if _is_within(Path(config[protected_key]), drivefs_root):
                raise ValueError(
                    f"{protected_key} must remain outside Google DriveFS"
                )
        cache_directory = Path(config["drivefs_cache_directory"])
        if _is_within(cache_directory, drivefs_root):
            raise ValueError(
                "drivefs_cache_directory must remain outside Google DriveFS"
            )

    topology_paths: dict[str, str | Path] = {
        "repository": repository,
        "recovery_tools_directory": config["recovery_tools_directory"],
        "state_directory": config["state_directory"],
    }
    optional_topology = config.get("topology_paths", {})
    if not isinstance(optional_topology, dict):
        raise ValueError("topology_paths must be an object when provided")
    for label, value in optional_topology.items():
        if label in topology_paths:
            raise ValueError(f"topology_paths repeats reserved role: {label}")
        topology_paths[str(label)] = value
    topology_sources = list(config["sources"])
    state_directory = Path(config["state_directory"])
    canary_source = canary.parent
    if _is_within(canary_source, state_directory):
        exact_canary_sources = [
            source
            for source in topology_sources
            if _normalized_windows_path(source)
            == _normalized_windows_path(canary_source)
        ]
        if len(exact_canary_sources) != 1:
            raise ValueError(
                "the exact protected canary directory must occur once in sources"
            )
        topology_sources = [
            source
            for source in topology_sources
            if _normalized_windows_path(source)
            != _normalized_windows_path(canary_source)
        ]
    validate_backup_topology(topology_sources, topology_paths)
    if require_repository and not (repository / "config").is_file():
        raise FileNotFoundError(f"initialized Restic repository is missing: {repository}")
    return config


def backup_plan_tags(config: dict[str, Any]) -> tuple[str, str]:
    """Return the exact stable plan and generation tags for a snapshot."""
    generation = config["config_generation"]
    if (
        type(generation) is not int
        or generation <= 0
        or generation > MAX_CONFIG_GENERATION
    ):
        raise ValueError("config_generation is outside the supported range")
    return (
        PLAN_TAG_PREFIX + str(config["plan_id"]).lower(),
        GENERATION_TAG_PREFIX + str(generation),
    )


def snapshot_plan_identity(tags: Any) -> tuple[str, int] | None:
    """Parse one canonical plan tag and one canonical positive generation tag."""
    if not isinstance(tags, list) or any(not isinstance(tag, str) for tag in tags):
        return None
    plan_tags = [tag for tag in tags if tag.startswith(PLAN_TAG_PREFIX)]
    generation_tags = [
        tag for tag in tags if tag.startswith(GENERATION_TAG_PREFIX)
    ]
    if len(plan_tags) != 1 or len(generation_tags) != 1:
        return None
    raw_plan_id = plan_tags[0][len(PLAN_TAG_PREFIX) :]
    raw_generation = generation_tags[0][len(GENERATION_TAG_PREFIX) :]
    try:
        canonical_plan_id = str(uuid.UUID(raw_plan_id))
    except ValueError:
        return None
    if canonical_plan_id != raw_plan_id:
        return None
    if not re.fullmatch(r"[1-9][0-9]*", raw_generation):
        return None
    generation = int(raw_generation)
    if generation > MAX_CONFIG_GENERATION:
        return None
    return canonical_plan_id, generation


def windows_volume_metadata(path: Path) -> WindowsVolumeMetadata:
    """Read the Windows volume identity and capabilities for a repository path."""
    import ctypes
    from ctypes import wintypes

    root = ntpath.splitdrive(ntpath.abspath(str(path)))[0] + "\\"
    if root == "\\":
        raise ValueError(f"path has no Windows volume: {path}")
    label = ctypes.create_unicode_buffer(261)
    filesystem = ctypes.create_unicode_buffer(261)
    serial = wintypes.DWORD()
    maximum_component = wintypes.DWORD()
    flags = wintypes.DWORD()
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.GetVolumeInformationW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.LPWSTR,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPWSTR,
        wintypes.DWORD,
    ]
    kernel32.GetVolumeInformationW.restype = wintypes.BOOL
    if not kernel32.GetVolumeInformationW(
        root,
        label,
        len(label),
        ctypes.byref(serial),
        ctypes.byref(maximum_component),
        ctypes.byref(flags),
        filesystem,
        len(filesystem),
    ):
        raise ctypes.WinError(ctypes.get_last_error())
    kernel32.GetDriveTypeW.argtypes = [wintypes.LPCWSTR]
    kernel32.GetDriveTypeW.restype = wintypes.UINT
    return WindowsVolumeMetadata(
        root=root,
        serial=f"{serial.value:08X}",
        filesystem=filesystem.value.upper(),
        label=label.value,
        drive_type=int(kernel32.GetDriveTypeW(root)),
        flags=int(flags.value),
        maximum_component_length=int(maximum_component.value),
    )


def volume_serial(path: Path) -> str:
    return windows_volume_metadata(path).serial


def _cloud_attribute_classification(attributes: int | None) -> str:
    if type(attributes) is not int or attributes < 0:
        return "unknown"
    if attributes & CLOUD_ONLY_ATTRIBUTE_MASK:
        return "cloud_only"
    return "local"


def _without_extended_prefix(path: str | Path) -> str:
    """The path as text without a Win32 extended-length prefix; nothing else changes."""
    text = str(path)
    if text.startswith("\\\\?\\UNC\\"):
        return "\\\\" + text[8:]
    if text.startswith("\\\\?\\"):
        return text[4:]
    return text


def _display_windows_path(path: str | Path) -> str:
    """Return a canonical path without a Win32 extended-length prefix."""
    return canonical_windows_path(_without_extended_prefix(path))


def _extended_windows_path(path: str | Path) -> Path:
    """Return a Win32 I/O path that remains valid beyond MAX_PATH."""
    canonical = _display_windows_path(path)
    if os.name != "nt":
        return Path(canonical)
    if canonical.startswith("\\\\"):
        return Path("\\\\?\\UNC\\" + canonical[2:])
    return Path("\\\\?\\" + canonical)


def _literal_directory_exclusion_rules(
    exclude_file: Path | None,
) -> tuple[
    tuple[tuple[str, ...], ...],
    tuple[tuple[str, ...], ...],
    tuple[tuple[tuple[str, ...], tuple[str, ...]], ...],
]:
    """Compile only exclusion forms that can safely prune whole directories.

    Restic's full glob language is deliberately not reimplemented here. A rule
    is used for preflight pruning only when every path component is literal,
    except for one whole-component ``**`` wildcard. More complex patterns stay
    fail-closed and their trees are scanned normally.
    """
    if exclude_file is None:
        return (), (), ()
    patterns = [
        line.strip().replace("\\", "/").rstrip("/")
        for line in Path(exclude_file).read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    suffixes: set[tuple[str, ...]] = set()
    exact: set[tuple[str, ...]] = set()
    anchored: set[tuple[tuple[str, ...], tuple[str, ...]]] = set()
    for pattern in patterns:
        if pattern.startswith("!"):
            continue
        parts = tuple(
            component.casefold()
            for component in pattern.split("/")
            if component
        )
        if not parts or any(
            any(character in component for character in "*?[")
            and component != "**"
            for component in parts
        ):
            continue
        wildcard_indexes = [
            index for index, component in enumerate(parts) if component == "**"
        ]
        if len(wildcard_indexes) > 1:
            continue
        if wildcard_indexes:
            wildcard = wildcard_indexes[0]
            prefix = parts[:wildcard]
            suffix = parts[wildcard + 1 :]
            if not suffix:
                continue
            if prefix:
                anchored.add((prefix, suffix))
            else:
                suffixes.add(suffix)
            continue
        if re.match(r"^[a-z]:$", parts[0]) or pattern.startswith("//"):
            exact.add(parts)
    return (
        tuple(sorted(suffixes)),
        tuple(sorted(exact)),
        tuple(sorted(anchored)),
    )


def _directory_is_definitely_excluded(
    path: str | Path,
    rules: tuple[
        tuple[tuple[str, ...], ...],
        tuple[tuple[str, ...], ...],
        tuple[tuple[tuple[str, ...], tuple[str, ...]], ...],
    ],
) -> bool:
    # Lexical on purpose: the walk's paths come from os.scandir under a root that is
    # already canonical, so their names are already the long ones, and asking Windows
    # to expand each folder again cost about a millisecond per folder.
    normalized = (
        ntpath.normpath(_without_extended_prefix(path)).replace("\\", "/").rstrip("/")
    )
    parts = tuple(
        component.casefold()
        for component in normalized.split("/")
        if component
    )
    suffixes, exact, anchored = rules
    if parts in exact:
        return True
    if any(
        len(parts) >= len(suffix) and parts[-len(suffix) :] == suffix
        for suffix in suffixes
    ):
        return True
    return any(
        len(parts) >= len(prefix) + len(suffix)
        and parts[: len(prefix)] == prefix
        and parts[-len(suffix) :] == suffix
        for prefix, suffix in anchored
    )


def _path_disappeared_during_scan(error: OSError) -> bool:
    return (
        isinstance(error, FileNotFoundError)
        or getattr(error, "winerror", None) in {2, 3}
        or error.errno == errno.ENOENT
    )


def _unarchivable_reparse_tag(stat_result: Any, attributes: int | None) -> str | None:
    """The name of a WSL special file's reparse tag, or None for anything else."""
    if type(attributes) is not int or not attributes & FILE_ATTRIBUTE_REPARSE_POINT:
        return None
    tag = getattr(stat_result, "st_reparse_tag", 0)
    if type(tag) is not int:
        return None
    return UNARCHIVABLE_REPARSE_TAGS.get(tag)


def _restic_case_keys(name: str) -> frozenset[str]:
    """The spellings under which an --iexclude-file line for this name also matches another name.

    Restic lower-cases both the pattern and the path with Go's strings.ToLower, one
    character at a time (U+0130 becomes a plain "i"); casefold() is added on top.
    Windows also drops dots and spaces at the end of a name before Restic matches
    it, so "link " is the same as "link" to Restic.
    """
    if name.isascii():
        # Every folder entry comes through here: the common case stays cheap.
        lowered = name.lower()
        return frozenset((lowered, lowered.rstrip(" .")))
    keys: set[str] = set()
    for spelling in (name, name.rstrip(" .")):
        keys.add("".join(character.lower()[0] for character in spelling))
        keys.add(spelling.casefold())
    return frozenset(keys)


def _unarchivable_name_problem(name: str, case_twin: bool) -> str | None:
    """Why a name cannot be named exactly in a generated exclusion line, if it cannot."""
    if any(ord(character) < 0x20 for character in name):
        # Restic reads the file one line at a time, so a line break or other
        # control character would cut the line apart or be trimmed from it.
        return "control_character"
    if any(0xD800 <= ord(character) <= 0xDFFF for character in name):
        # Not valid Unicode: it cannot be written as UTF-8, and Restic sees the
        # name with U+FFFD in its place.
        return "invalid_unicode"
    if name.endswith((" ", ".")):
        # Restic looks each item up by its full Windows path, which drops dots
        # and spaces at the end of a name: it never sees this name (and does not
        # fail on it), or it reads the same name without them in its place.
        return "trailing_dot_or_space"
    if case_twin:
        # The line is matched ignoring case, so it would also leave out the twin
        # (or, for a folder, everything in it).
        return "case_twin"
    return None


def unarchivable_links_replaced(paths: list[str]) -> list[str]:
    """The left-out paths that no longer name only WSL special files.

    A run's exclusion lines come from the source walk, and Restic reaches each
    path later. A line matches its path ignoring case, and everything below it,
    so if WSL has meanwhile put a regular file or folder there (or next to it,
    under a name Restic takes for the same one), that run left it out. Each
    path's folder is listed again, once per folder, and a path is returned when
    an entry Restic would match with it (see _restic_case_keys) no longer
    carries one of the four tags, or when the folder or the entry cannot be
    read. A path that is gone is not returned: nothing was left out in its place.
    """
    names_by_folder: dict[str, list[tuple[str, str]]] = {}
    for path in paths:
        folder, name = ntpath.split(path)
        names_by_folder.setdefault(folder, []).append((path, name))
    replaced: set[str] = set()
    for folder, items in names_by_folder.items():
        paths_by_key: dict[str, list[str]] = {}
        for path, name in items:
            for key in _restic_case_keys(name):
                paths_by_key.setdefault(key, []).append(path)
        try:
            with os.scandir(_extended_windows_path(folder)) as entries:
                for entry in entries:
                    matched = {
                        path
                        for key in _restic_case_keys(entry.name)
                        for path in paths_by_key.get(key, ())
                    }
                    if not matched:
                        continue
                    try:
                        entry_stat = entry.stat(follow_symlinks=False)
                    except OSError as error:
                        if not _path_disappeared_during_scan(error):
                            replaced.update(matched)
                        continue
                    attributes = getattr(entry_stat, "st_file_attributes", None)
                    if _unarchivable_reparse_tag(entry_stat, attributes) is None:
                        replaced.update(matched)
        except OSError as error:
            if not _path_disappeared_during_scan(error):
                replaced.update(path for path, _name in items)
    return [path for path in paths if path in replaced]


def resolve_excluded_paths(
    config: dict[str, Any],
) -> tuple[dict[str, list[str]], list[dict[str, str]]]:
    """What a run leaves out: by protected folder, the paths below it; and the excluded paths kept in, with why.

    Restic matches the line for an excluded path ignoring letter case, so one with a case twin beside it (or beside a
    folder above it, below the protected folder) would also leave out the twin. Such an entry is backed up, as "case_twin".
    """
    applied: dict[str, list[str]] = {}
    kept_in: list[dict[str, str]] = []
    listings: dict[str, dict[str, int]] = {}

    def has_case_twin(folder: str, names: list[str]) -> bool:
        for name in names:
            counts = listings.get(folder)
            if counts is None:
                counts = {}
                try:
                    with os.scandir(_extended_windows_path(folder)) as entries:
                        for entry in entries:
                            for key in _restic_case_keys(entry.name):
                                counts[key] = counts.get(key, 0) + 1
                except OSError:
                    # A folder that is not there, or cannot be listed, shows no twin; Restic reads nothing in it either.
                    counts = {}
                listings[folder] = counts
            if any(counts.get(key, 0) > 1 for key in _restic_case_keys(name)):
                return True
            folder = ntpath.join(folder, name)
        return False

    for path in config.get("excluded_paths") or []:
        split = split_excluded_path(path, config["sources"])
        if split is None:
            raise ValueError(f"excluded_paths entry is not inside a protected folder: {path}")
        source, names = split
        if has_case_twin(source, names):
            kept_in.append({"path": path, "reason": "case_twin"})
        else:
            applied.setdefault(source, []).append("\\".join(names))
    return applied, kept_in


def scan_cloud_placeholders(
    source: Path,
    *,
    sample_limit: int = SOURCE_PREFLIGHT_SAMPLE_LIMIT,
    exclude_file: Path | None = None,
    unarchivable_limit: int = UNARCHIVABLE_LINK_LIMIT,
    left_out: list[str] | None = None,
) -> dict[str, Any]:
    """Classify a source tree from Windows attributes without opening file data.

    The same walk finds the WSL special files Restic cannot store (see
    UNARCHIVABLE_REPARSE_TAGS) from the reparse tag the folder listing already
    carries. They are returned under "unarchivable_links", relative to the
    source, for preflight_sources to hand over; they never change the status.
    """
    source_display = Path(_display_windows_path(source))
    source_io = _extended_windows_path(source_display)
    exclusion_rules = _literal_directory_exclusion_rules(exclude_file)
    # The folders and files the person left out (paths below the source): the walk does not look at them, as Restic will not,
    # so nothing in them can fail the run.
    skipped = {restic_lowercase(relative) for relative in left_out or ()}
    unarchivable: dict[str, Any] = {
        # Every entry with one of the tags, and those of them that can be left
        # out: at most unarchivable_limit + 1 are kept, since a run with more
        # leaves none out anyway.
        "found": 0,
        "candidate_count": 0,
        "candidates": [],
        "not_left_out_reasons": {},
        "not_left_out_samples": [],
    }
    result: dict[str, Any] = {
        "status": "clear",
        "entries_scanned": 0,
        "cloud_only_count": 0,
        "inaccessible_count": 0,
        "unknown_count": 0,
        "reparse_points_skipped": 0,
        "excluded_directories_skipped": 0,
        "vanished_entries_skipped": 0,
        "samples": [],
        # Files and folders whose names end in a dot or a space: not in the backup.
        "unreadable_name_count": 0,
        "unreadable_names": [],
    }

    def record_sample(path: str | Path, classification: str, **details: Any) -> None:
        if len(result["samples"]) >= sample_limit:
            return
        sample: dict[str, Any] = {
            "path": _display_windows_path(path),
            "classification": classification,
        }
        sample.update(details)
        result["samples"].append(sample)

    def classify(path: str | Path, stat_result: os.stat_result) -> tuple[str, int | None]:
        attributes = getattr(stat_result, "st_file_attributes", None)
        classification = _cloud_attribute_classification(attributes)
        result["entries_scanned"] += 1
        if classification == "cloud_only":
            result["cloud_only_count"] += 1
            record_sample(
                path,
                classification,
                attributes_hex=f"0x{attributes:08X}",
            )
        elif classification == "unknown":
            result["unknown_count"] += 1
            record_sample(path, classification)
        return classification, attributes

    try:
        root_stat = os.stat(source_io, follow_symlinks=False)
        classify(source_display, root_stat)
    except OSError as error:
        result["inaccessible_count"] += 1
        record_sample(
            source_display,
            "inaccessible",
            winerror=getattr(error, "winerror", None),
            errno=getattr(error, "errno", None),
        )
        result["status"] = "inaccessible"
        result["unarchivable_links"] = unarchivable
        return result

    def record_unarchivable(relative: str, tag: str, reason: str | None) -> None:
        unarchivable["found"] += 1
        if reason is None:
            unarchivable["candidate_count"] += 1
            if len(unarchivable["candidates"]) <= unarchivable_limit:
                unarchivable["candidates"].append(
                    {"relative_path": relative, "tag": tag}
                )
            return
        reasons = unarchivable["not_left_out_reasons"]
        reasons[reason] = reasons.get(reason, 0) + 1
        if len(unarchivable["not_left_out_samples"]) < sample_limit:
            unarchivable["not_left_out_samples"].append(
                {"relative_path": relative, "tag": tag, "reason": reason}
            )

    # Each folder still to list: its I/O path, its path relative to the source,
    # and why nothing below it can be named exactly (a parent's name problem).
    pending: list[tuple[Path, str, str | None]] = [(source_io, "", None)]
    while pending:
        directory, relative_directory, inherited_problem = pending.pop()
        # Every name in this folder, by the spellings Restic would confuse, the
        # WSL special files in it, and the folders to walk next.
        name_keys: dict[str, int] = {}
        special_files: list[tuple[str, str]] = []
        subdirectories: list[tuple[Path, str]] = []
        try:
            with os.scandir(directory) as entries:
                for entry in entries:
                    for key in _restic_case_keys(entry.name):
                        name_keys[key] = name_keys.get(key, 0) + 1
                    if skipped and restic_lowercase(
                        ntpath.join(relative_directory, entry.name)
                    ) in skipped:
                        continue
                    try:
                        if (
                            entry.is_dir(follow_symlinks=False)
                            and _directory_is_definitely_excluded(
                                entry.path, exclusion_rules
                            )
                        ):
                            result["excluded_directories_skipped"] += 1
                            continue
                    except OSError as error:
                        if _path_disappeared_during_scan(error):
                            result["vanished_entries_skipped"] += 1
                        else:
                            result["inaccessible_count"] += 1
                            record_sample(
                                entry.path,
                                "inaccessible",
                                winerror=getattr(error, "winerror", None),
                                errno=getattr(error, "errno", None),
                            )
                        continue
                    try:
                        entry_stat = entry.stat(follow_symlinks=False)
                    except OSError as error:
                        if _path_disappeared_during_scan(error):
                            result["vanished_entries_skipped"] += 1
                        else:
                            result["inaccessible_count"] += 1
                            record_sample(
                                entry.path,
                                "inaccessible",
                                winerror=getattr(error, "winerror", None),
                                errno=getattr(error, "errno", None),
                            )
                        continue
                    # Restic asks Windows for each item by its full path, which drops dots and spaces at the end of a
                    # name. So it never reads this one, and says nothing, or reads the item without them in its place.
                    # (A WSL special file stays with the check below.)
                    if entry.name.endswith((" ", ".")) and _unarchivable_reparse_tag(
                        entry_stat, getattr(entry_stat, "st_file_attributes", None)
                    ) is None:
                        result["unreadable_name_count"] += 1
                        if len(result["unreadable_names"]) < sample_limit:
                            # As text only: canonicalizing it would drop the very characters that matter.
                            result["unreadable_names"].append(_without_extended_prefix(entry.path))
                        continue
                    _classification, attributes = classify(entry.path, entry_stat)
                    special_tag = _unarchivable_reparse_tag(entry_stat, attributes)
                    if special_tag is not None:
                        special_files.append((entry.name, special_tag))
                    if (
                        type(attributes) is int
                        and attributes & FILE_ATTRIBUTE_DIRECTORY
                    ):
                        if attributes & FILE_ATTRIBUTE_REPARSE_POINT:
                            result["reparse_points_skipped"] += 1
                        else:
                            subdirectories.append((Path(entry.path), entry.name))
        except OSError as error:
            if directory != source_io and _path_disappeared_during_scan(error):
                result["vanished_entries_skipped"] += 1
            else:
                result["inaccessible_count"] += 1
                record_sample(
                    directory,
                    "inaccessible",
                    winerror=getattr(error, "winerror", None),
                    errno=getattr(error, "errno", None),
                )

        # Only now is every name in the folder known, so a twin listed after a
        # special file is seen too. A folder's problem applies to all below it.
        prefix = relative_directory + "\\" if relative_directory else ""
        for name, special_tag in special_files:
            twin = any(name_keys.get(key, 0) > 1 for key in _restic_case_keys(name))
            record_unarchivable(
                prefix + name,
                special_tag,
                inherited_problem or _unarchivable_name_problem(name, twin),
            )
        for path, name in subdirectories:
            twin = any(name_keys.get(key, 0) > 1 for key in _restic_case_keys(name))
            pending.append(
                (
                    path,
                    prefix + name,
                    inherited_problem or _unarchivable_name_problem(name, twin),
                )
            )

    result["unarchivable_links"] = unarchivable
    if result["inaccessible_count"]:
        result["status"] = "inaccessible"
    elif result["unknown_count"]:
        result["status"] = "unknown"
    elif result["cloud_only_count"]:
        result["status"] = "cloud_only"
    return result


def _is_link(metadata: Any) -> bool:
    """Whether a folder's own metadata (lstat) says it stands for another place."""
    return stat.S_ISLNK(metadata.st_mode) or bool(
        getattr(metadata, "st_file_attributes", 0) & FILE_ATTRIBUTE_REPARSE_POINT
        and getattr(metadata, "st_reparse_tag", 0) & REPARSE_TAG_NAME_SURROGATE
    )


def first_link_in_path(path: str) -> str | None:
    """The topmost folder from the drive root down to ``path`` that is a junction or a symbolic link, or None.

    ``path`` is a canonical drive-letter path. Nothing is followed to get there: each folder is looked at only once
    every folder above it is known to be an ordinary one. Raises OSError as os.lstat does.
    """
    drive, tail = ntpath.splitdrive(path)
    prefix = "\\\\?\\" if re.fullmatch(r"[A-Za-z]:", drive) else ""
    current = drive + "\\"
    for part in (part for part in tail.split("\\") if part):
        current = ntpath.join(current, part)
        if _is_link(os.lstat(prefix + current)):
            return current
    return None


def _source_folder_api():
    import ctypes
    from ctypes import wintypes
    from types import SimpleNamespace

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    create = kernel32.CreateFileW
    create.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        ctypes.c_void_p,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    ]
    create.restype = wintypes.HANDLE
    close = kernel32.CloseHandle
    close.argtypes = [wintypes.HANDLE]
    final_path = kernel32.GetFinalPathNameByHandleW
    final_path.argtypes = [wintypes.HANDLE, wintypes.LPWSTR, wintypes.DWORD, wintypes.DWORD]
    final_path.restype = wintypes.DWORD
    volume = kernel32.GetVolumeInformationByHandleW
    volume.argtypes = [
        wintypes.HANDLE,
        wintypes.LPWSTR,
        wintypes.DWORD,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPWSTR,
        wintypes.DWORD,
    ]
    volume.restype = wintypes.BOOL
    return SimpleNamespace(create=create, close=close, final_path=final_path, volume=volume)


class HeldSources(AbstractContextManager["HeldSources"]):
    """The protected folders, held open without delete sharing until Restic has read them.

    Windows then refuses to rename or delete a held folder or any folder above it, and a folder that holds something
    cannot be turned into a junction, so nothing on the way to a held folder can be swapped for a link between the
    check and the end of the backup. Programs can still read, write, add, rename and delete everything inside.
    """

    def __init__(self) -> None:
        self._handles: list[tuple[int, Any]] = []

    def __exit__(self, exc_type: Any, exc: Any, traceback: Any) -> None:
        self.close()

    def close(self) -> None:
        while self._handles:
            handle, api = self._handles.pop()
            api.close(handle)

    def _open(self, api: Any, path: str) -> int:
        import ctypes

        delays = iter(SOURCE_HOLD_RETRY_DELAYS)
        while True:
            handle = api.create(
                "\\\\?\\" + path,
                0x0001 | 0x0080,  # FILE_LIST_DIRECTORY (share modes are only enforced with it), FILE_READ_ATTRIBUTES
                0x0001 | 0x0002,  # FILE_SHARE_READ | FILE_SHARE_WRITE, never FILE_SHARE_DELETE
                None,
                3,  # OPEN_EXISTING
                0x02000000,  # FILE_FLAG_BACKUP_SEMANTICS
                None,
            )
            if handle != ctypes.c_void_p(-1).value:
                return handle
            error = ctypes.get_last_error()
            delay = next(delays, None) if error == 32 else None  # ERROR_SHARING_VIOLATION
            if delay is None:
                raise ctypes.WinError(error)
            time.sleep(delay)

    def _final_path(self, api: Any, handle: int) -> str:
        import ctypes

        buffer = ctypes.create_unicode_buffer(32768)
        # VOLUME_NAME_NT (\Device\...): the two paths are only compared with each other, and a volume whose driver does
        # not use Windows' mount manager (some RAM and virtual disks) has no drive-letter form to ask for.
        length = api.final_path(handle, buffer, len(buffer), 0x2)
        if not 0 < length < len(buffer):
            raise ctypes.WinError(ctypes.get_last_error())
        return ntpath.normcase(ntpath.normpath(buffer.value))

    def hold(self, path: str) -> None:
        """Hold the folder at the canonical drive-letter path ``path``; anything else (never a protected folder
        Rewindle accepts) is left alone.

        Raises SourceFolderLinked when what opens there is not the folder the path names (something on the way became
        a link after it was checked), and OSError when the folder cannot be held.
        """
        import ctypes
        from ctypes import wintypes

        drive, tail = ntpath.splitdrive(path)
        if os.name != "nt" or not re.fullmatch(r"[A-Za-z]:", drive):
            return
        api = _source_folder_api()
        handle = self._open(api, path)
        self._handles.append((handle, api))
        # The configured drive, not what was opened on it, which a link may have taken elsewhere.
        root = self._open(api, drive + "\\")
        try:
            flags = wintypes.DWORD()
            if not api.volume(root, None, 0, None, None, ctypes.byref(flags), None, 0):
                raise ctypes.WinError(ctypes.get_last_error())
            # A file system without reparse points (FAT32, exFAT) cannot hold a junction or a symbolic link.
            if not flags.value & FILE_SUPPORTS_REPARSE_POINTS:
                return
            # The drive letter's own final path, so that a letter that stands for a folder compares correctly.
            expected = ntpath.join(self._final_path(api, root), tail.lstrip("\\"))
        finally:
            api.close(root)
        if self._final_path(api, handle) != ntpath.normcase(ntpath.normpath(expected)):
            raise SourceFolderLinked(f"source is reached through a link (junction or symbolic link): {path}")


def preflight_sources(
    config: dict[str, Any],
    *,
    volume_serial_reader: Callable[[Path], str] | None = None,
    placeholder_scanner: Callable[[Path], dict[str, Any]] | None = None,
    held: HeldSources | None = None,
) -> dict[str, Any]:
    """Return complete per-source readiness records without invoking Restic.

    A source that is itself a junction or a symbolic link, or lies below one, fails with its "link_path": Restic
    would follow a link above the folder and store a link at the folder as an empty entry. With ``held``, each source
    is also held open (see HeldSources) so that stays true until the caller closes it.

    "unarchivable_links" lists, for each scanned source, the WSL special files
    the backup leaves out of this run and those it cannot (see
    scan_cloud_placeholders). They never change readiness or fail the preflight.
    """
    read_serial = volume_serial_reader or volume_serial
    policy = str(config.get("cloud_placeholder_policy", "strict"))
    left_out, kept_in = resolve_excluded_paths(config)
    records: list[dict[str, Any]] = []
    failures: list[str] = []
    found_links: list[tuple[str, dict[str, Any]]] = []

    for configured_source in config["sources"]:
        canonical = canonical_windows_path(configured_source)
        identity = config["source_identities"].get(configured_source)
        if identity is None:
            identity = next(
                (
                    value
                    for key, value in config["source_identities"].items()
                    if _normalized_windows_path(key) == _normalized_windows_path(canonical)
                ),
                None,
            )
        expected = (
            str(identity.get("expected_volume_serial", "")).upper()
            if isinstance(identity, dict)
            else ""
        )
        record: dict[str, Any] = {
            "configured_path": str(configured_source),
            "canonical_path": canonical,
            "readiness": "pending",
            "expected_volume_serial": expected or None,
            "observed_volume_serial": None,
            "volume_identity": "not_checked",
            "cloud_placeholder_policy": policy,
            "cloud_scan": None,
            "overall_status": "pending",
        }
        source_path = Path(canonical)
        link = None
        source_stat = None
        try:
            link = first_link_in_path(canonical)
            if link is None:
                source_stat = os.stat(source_path, follow_symlinks=False)
        except FileNotFoundError:
            record["readiness"] = "missing"
            record["overall_status"] = "missing"
            failures.append(f"source is missing: {canonical}")
            records.append(record)
            continue
        except OSError as error:
            record["readiness"] = "inaccessible"
            record["overall_status"] = "inaccessible"
            record["access_error"] = {
                "winerror": getattr(error, "winerror", None),
                "errno": getattr(error, "errno", None),
            }
            failures.append(f"source is inaccessible: {canonical}")
            records.append(record)
            continue
        if held is not None and source_stat is not None and stat.S_ISDIR(source_stat.st_mode):
            try:
                held.hold(canonical)
            except SourceFolderLinked:
                link = canonical
            except OSError as error:
                record["readiness"] = "inaccessible"
                record["overall_status"] = "inaccessible"
                record["access_error"] = {
                    "winerror": getattr(error, "winerror", None),
                    "errno": getattr(error, "errno", None),
                }
                failures.append(
                    f"source is in use by another program and could not be held open: {canonical}"
                    if getattr(error, "winerror", None) == 32
                    else f"source could not be held open: {canonical}"
                )
                records.append(record)
                continue
        if link is not None:
            record["readiness"] = "linked"
            record["overall_status"] = "link"
            record["link_path"] = link
            failures.append(
                f"source folder is now a link (junction or symbolic link): {canonical}"
                if ntpath.normcase(link) == ntpath.normcase(canonical)
                else f"source is below a link (junction or symbolic link): {canonical} (the link is {link})"
            )
            records.append(record)
            continue
        if not stat.S_ISDIR(source_stat.st_mode):
            record["readiness"] = "missing"
            record["overall_status"] = "not_a_directory"
            failures.append(f"source is not a directory: {canonical}")
            records.append(record)
            continue

        record["readiness"] = "ready"
        try:
            observed = read_serial(source_path).upper()
        except OSError as error:
            record["readiness"] = "inaccessible"
            record["volume_identity"] = "unavailable"
            record["overall_status"] = "inaccessible"
            record["volume_error"] = {
                "winerror": getattr(error, "winerror", None),
                "errno": getattr(error, "errno", None),
            }
            failures.append(f"source volume identity is unavailable: {canonical}")
            records.append(record)
            continue
        record["observed_volume_serial"] = observed
        if not expected or observed != expected:
            record["volume_identity"] = "mismatch"
            record["overall_status"] = "volume_mismatch"
            failures.append(
                f"source volume mismatch: {canonical} expected {expected or '<missing>'}, "
                f"observed {observed}"
            )
            records.append(record)
            continue
        record["volume_identity"] = "match"

        try:
            if placeholder_scanner is None:
                configured_excludes = config.get("exclude_file")
                cloud_scan = scan_cloud_placeholders(
                    source_path,
                    exclude_file=(
                        Path(str(configured_excludes))
                        if configured_excludes
                        else None
                    ),
                    left_out=left_out.get(str(configured_source)),
                )
            else:
                cloud_scan = placeholder_scanner(source_path)
        except Exception as error:
            cloud_scan = {
                "status": "unknown",
                "entries_scanned": 0,
                "cloud_only_count": 0,
                "inaccessible_count": 0,
                "unknown_count": 1,
                "reparse_points_skipped": 0,
                "samples": [
                    {
                        "path": canonical,
                        "classification": "unknown",
                        "error_type": type(error).__name__,
                    }
                ],
            }
        # Handed over separately, never kept in the scan record that status.json shows.
        links = (
            cloud_scan.pop("unarchivable_links", None)
            if isinstance(cloud_scan, dict)
            else None
        )
        if isinstance(links, dict) and links.get("found"):
            found_links.append((str(configured_source), links))
        record["cloud_scan"] = cloud_scan
        cloud_status = cloud_scan.get("status")
        if cloud_status in {"inaccessible", "unknown"}:
            record["readiness"] = "inaccessible"
            record["overall_status"] = "cloud_classification_" + str(cloud_status)
            failures.append(
                f"source cloud-placeholder classification is {cloud_status}: {canonical}"
            )
        elif cloud_status == "cloud_only" and policy == "strict":
            record["overall_status"] = "cloud_only"
            failures.append(f"source contains cloud-only placeholders: {canonical}")
        elif cloud_status in {"clear", "cloud_only"}:
            record["overall_status"] = "ready"
        else:
            record["readiness"] = "inaccessible"
            record["overall_status"] = "cloud_classification_unknown"
            failures.append(
                f"source cloud-placeholder classification is unknown: {canonical}"
            )
        records.append(record)

    result = {
        "schema_version": 1,
        "policy": policy,
        "status": "ready" if not failures else "failed",
        "sources": records,
        "failures": failures,
        "unarchivable_links": _unarchivable_links_per_source(found_links),
    }
    if config.get("excluded_paths"):
        result["left_out"] = {"applied": left_out, "kept_in": kept_in}
    return result


def _is_whole_permissioned_drive(path: str) -> bool:
    """Whether the path is the whole of an NTFS or ReFS drive.

    Only those keep folders of Windows' own at the root that a backup cannot
    open (the drives the folder chooser, the manager and Setup refuse whole).
    False when the file system cannot be read.
    """
    drive, tail = ntpath.splitdrive(path)
    if not drive or tail not in ("", "\\", "/"):
        return False
    try:
        return windows_volume_metadata(Path(path)).filesystem in ("NTFS", "REFS")
    except (OSError, ValueError):
        return False


def source_preflight_error(preflight: dict[str, Any]) -> SourcePreflightFailed:
    """The failure a run records for a preflight that is not ready.

    One problem is named, the one only its own words would explain: a different
    drive, then a folder that is now reached through a link, then a protected
    drive that cannot be walked because of Windows' own folders, then anything
    else that is missing or unreadable, and online-only files when that is all
    that is wrong.
    """
    message = "source preflight failed: " + "; ".join(preflight["failures"])
    records = preflight["sources"]
    if any(record["overall_status"] == "volume_mismatch" for record in records):
        return SourceVolumeMismatch(message)
    if any(record.get("link_path") for record in records):
        return SourceFolderLinked(message)
    if any(
        record["overall_status"] == "cloud_classification_inaccessible"
        and _is_whole_permissioned_drive(str(record.get("canonical_path", "")))
        for record in records
    ):
        return SourceWholeDrive(message)
    if any(record["overall_status"] not in ("ready", "cloud_only") for record in records):
        return SourcePreflightFailed(message)
    online_only = sum(
        int((record.get("cloud_scan") or {}).get("cloud_only_count", 0))
        for record in records
        if record["overall_status"] == "cloud_only"
    )
    if online_only:
        return SourceOnlineOnly(message, {"cloud_only_count": online_only})
    return SourcePreflightFailed(message)


def _unarchivable_links_per_source(
    found_links: list[tuple[str, dict[str, Any]]],
    *,
    limit: int = UNARCHIVABLE_LINK_LIMIT,
    sample_limit: int = SOURCE_PREFLIGHT_SAMPLE_LIMIT,
) -> list[dict[str, Any]]:
    """Each source's WSL special files to leave out, and those that stay in, with why.

    Over the limit across all sources, none is left out: each one stays in with
    the reason "over_limit", so the run keeps today's behaviour and stays visible.
    """
    over_limit = sum(links["found"] for _source, links in found_links) > limit
    per_source: list[dict[str, Any]] = []
    for configured_source, links in found_links:
        reasons = dict(links["not_left_out_reasons"])
        samples = list(links["not_left_out_samples"])
        entries = list(links["candidates"])
        if over_limit:
            if links["candidate_count"]:
                reasons["over_limit"] = links["candidate_count"]
            samples.extend(
                {**entry, "reason": "over_limit"}
                for entry in entries[: max(0, sample_limit - len(samples))]
            )
            entries = []
        per_source.append(
            {
                "configured_path": configured_source,
                "entries": entries,
                "not_left_out": {
                    "count": sum(reasons.values()),
                    "reasons": reasons,
                    "samples": samples,
                },
            }
        )
    return per_source


def validate_repository_volume(config: dict[str, Any]) -> None:
    repository = Path(config["repository"])
    mode = repository_storage_mode(config)
    metadata: WindowsVolumeMetadata | None = None
    if mode == "google_drivefs_stream":
        raw_root = config.get("drivefs_my_drive_root")
        if not isinstance(raw_root, str) or not raw_root.strip():
            raise RuntimeError(
                "google_drivefs_stream requires drivefs_my_drive_root"
            )
        drivefs_root = Path(raw_root)
        if (
            not _is_within(repository, drivefs_root)
            or _normalized_windows_path(repository)
            == _normalized_windows_path(drivefs_root)
        ):
            raise RuntimeError(
                "repository is not strictly beneath the configured Google DriveFS root"
            )
        if not drivefs_root.is_dir():
            raise RuntimeError(
                f"configured Google DriveFS root is unavailable: {drivefs_root}"
            )
        metadata = windows_volume_metadata(repository)
        actual = metadata.serial
    else:
        actual = volume_serial(repository)

    expected = str(config["repository_volume_serial"]).upper()
    if actual != expected:
        raise RepositoryVolumeMismatch(
            f"repository volume mismatch: expected {expected}, observed {actual}"
        )
    if metadata is None:
        return
    if metadata.drive_type != DRIVE_FIXED:
        raise RuntimeError(
            "Google DriveFS repository is not on a fixed virtual drive"
        )
    if metadata.filesystem not in GOOGLE_DRIVEFS_FILESYSTEMS:
        raise RuntimeError(
            "Google DriveFS repository filesystem is unsupported: "
            + (metadata.filesystem or "<unknown>")
        )
    if not metadata.flags & FILE_SUPPORTS_REMOTE_STORAGE:
        raise RuntimeError(
            "Google DriveFS repository volume lacks remote-storage capability"
        )
    if metadata.maximum_component_length < 64:
        raise RuntimeError(
            "Google DriveFS repository volume cannot represent Restic object names"
        )


def _probe_repository_atomic_write(repository: Path) -> None:
    """Prove create, durable write, same-directory rename, read, and cleanup."""
    token = secrets.token_hex(16)
    original = repository / f".resticbackuper-readiness-{token}.tmp"
    renamed = repository / f".resticbackuper-readiness-{token}.committed"
    payload = ("ResticBackuper DriveFS readiness " + token + "\n").encode("ascii")
    try:
        with original.open("xb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(original, renamed)
        if original.exists() or not renamed.is_file():
            raise RuntimeError(
                "Google DriveFS did not expose the atomic readiness rename"
            )
        with renamed.open("rb") as handle:
            observed = handle.read(len(payload) + 1)
        if observed != payload:
            raise RuntimeError(
                "Google DriveFS readiness probe content did not round-trip"
            )
    finally:
        original.unlink(missing_ok=True)
        renamed.unlink(missing_ok=True)


def _running_drivefs_process_names() -> frozenset[str]:
    """Read exact process image names without optional process libraries."""
    try:
        result = subprocess.run(
            [
                "tasklist.exe",
                "/FO",
                "CSV",
                "/NH",
                "/FI",
                f"IMAGENAME eq {EXPECTED_DRIVEFS_PROCESS}",
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=10,
            check=False,
            creationflags=CREATE_NO_WINDOW,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise RuntimeError(
            "could not inspect Google DriveFS process state"
        ) from error
    if result.returncode != 0:
        raise RuntimeError("could not inspect Google DriveFS process state")
    names: set[str] = set()
    for row in csv.reader(result.stdout.splitlines()):
        if row and row[0].casefold().endswith(".exe"):
            names.add(row[0].casefold())
    return frozenset(names)


def _minimum_drivefs_cache_free_bytes(config: dict[str, Any]) -> int:
    raw = config.get("minimum_free_gib", 0)
    if (
        isinstance(raw, bool)
        or not isinstance(raw, (int, float))
        or not math.isfinite(float(raw))
        or float(raw) < 0
    ):
        raise RuntimeError("minimum_free_gib is invalid for DriveFS cache checks")
    return max(
        int(float(raw) * 1024**3),
        MINIMUM_DRIVEFS_CACHE_FREE_BYTES,
    )


def _scan_drivefs_repository_objects(repository: Path) -> dict[str, int]:
    """Inventory every object and enforce DriveFS's strict FAT32 size ceiling."""
    file_count = 0
    total_bytes = 0
    maximum_bytes = 0

    def fail_on_walk_error(error: OSError) -> None:
        raise RuntimeError(
            "could not enumerate every DriveFS repository object"
        ) from error

    for directory, directory_names, file_names in os.walk(
        repository,
        topdown=True,
        onerror=fail_on_walk_error,
        followlinks=False,
    ):
        directory_path = Path(directory)
        for name in directory_names:
            child = directory_path / name
            if child.is_symlink():
                raise RuntimeError(
                    "DriveFS repository contains a symbolic-link directory"
                )
        for name in file_names:
            child = directory_path / name
            if child.is_symlink():
                raise RuntimeError(
                    "DriveFS repository contains a symbolic-link object"
                )
            metadata = child.stat()
            if not stat.S_ISREG(metadata.st_mode):
                raise RuntimeError(
                    "DriveFS repository contains a non-file object"
                )
            size = metadata.st_size
            if size >= MAX_DRIVEFS_OBJECT_BYTES:
                raise RuntimeError(
                    "DriveFS repository object is not strictly smaller than 4 GiB: "
                    + canonical_windows_path(child)
                )
            file_count += 1
            total_bytes += size
            maximum_bytes = max(maximum_bytes, size)
    return {
        "file_count": file_count,
        "total_bytes": total_bytes,
        "maximum_object_bytes": maximum_bytes,
        "object_size_limit_bytes_exclusive": MAX_DRIVEFS_OBJECT_BYTES,
    }


# How long a verified backup may spend adding up the size of the backup folder.
# A local folder of tens of thousands of pack files takes well under a second
# (the size comes from the folder listing), and on Google Drive the readiness
# check walked the same folder minutes earlier.
REPOSITORY_SIZE_TIME_LIMIT_SECONDS = 15.0


def _repository_entry_kind(metadata: Any) -> str:
    """How the backup-size walk treats one entry, from its own metadata.

    "file": a regular file, counted by the size its folder listing records, also
    when it carries the reparse attribute (cloud placeholders and deduplicated
    files do), because reading that size never follows anything. "folder": a
    plain folder to walk into. "linked_folder": a folder that is a symbolic
    link, junction or other reparse point, which the walk never enters.
    "other": anything else, such as a link to a file, which is skipped.
    """
    mode = metadata.st_mode
    attributes = getattr(metadata, "st_file_attributes", 0)
    if stat.S_ISDIR(mode) or attributes & FILE_ATTRIBUTE_DIRECTORY:
        if stat.S_ISLNK(mode) or attributes & FILE_ATTRIBUTE_REPARSE_POINT:
            return "linked_folder"
        return "folder"
    if stat.S_ISLNK(mode):
        return "other"
    if stat.S_ISREG(mode):
        return "file"
    return "other"


def _walk_repository_bytes(
    repository: Path,
    deadline: float,
    clock: Callable[[], float],
    abandoned: threading.Event,
) -> int | None:
    """The walk itself (see measure_repository_bytes), on its own thread.

    Between folders it stops once its time is up or the caller has stopped
    waiting for it, so a walk left behind ends as soon as the listing it was
    stuck in returns.
    """
    try:
        if _repository_entry_kind(os.stat(repository, follow_symlinks=False)) != "folder":
            return None
        total = 0
        pending = [os.fspath(repository)]
        while pending:
            if abandoned.is_set() or clock() > deadline:
                return None
            folder = pending.pop()
            with os.scandir(folder) as entries:
                for entry in entries:
                    metadata = entry.stat(follow_symlinks=False)
                    kind = _repository_entry_kind(metadata)
                    if kind == "file":
                        total += metadata.st_size
                    elif kind == "folder":
                        pending.append(entry.path)
                    elif kind == "linked_folder":
                        return None
        return total
    except (OSError, ValueError):
        return None


def measure_repository_bytes(
    repository: Path,
    *,
    time_limit_seconds: float = REPOSITORY_SIZE_TIME_LIMIT_SECONDS,
    clock: Callable[[], float] = time.monotonic,
) -> int | None:
    """Total size of the regular files under the backup location, for the dashboard.

    Read-only and best effort: nothing is opened, written or followed, and no
    name or path is recorded. It returns None, and never raises for these, when
    the location is not a plain folder, when any folder inside it is a link,
    junction or other reparse point (the total would leave out what is behind
    it, and Restic never makes one), on any OSError or ValueError, or once the
    walk passes the time limit. A verified backup must never fail because its
    size could not be measured, so the caller guards the call as well.

    The time limit holds even when one folder listing never returns (a Google
    Drive for desktop that hangs): the walk runs on a daemon thread, and once
    the limit passes the caller stops waiting, gives no size and leaves that
    thread behind. The thread holds no lock and writes nothing, and it ends by
    itself when the listing returns, or with the process.
    """
    outcome: list[int | None] = []
    abandoned = threading.Event()

    def walk() -> None:
        try:
            outcome.append(
                _walk_repository_bytes(
                    repository, clock() + time_limit_seconds, clock, abandoned
                )
            )
        except Exception:
            outcome.append(None)

    try:
        worker = threading.Thread(
            target=walk, name="repository-size-walk", daemon=True
        )
        worker.start()
        worker.join(max(0.0, time_limit_seconds))
    except Exception:
        abandoned.set()
        return None
    if worker.is_alive() or not outcome:
        abandoned.set()
        return None
    return outcome[0]


def _validate_drivefs_provider(
    config: dict[str, Any],
    *,
    volume_validated: bool,
) -> dict[str, Any]:
    raw_root = config.get("drivefs_my_drive_root")
    if not isinstance(raw_root, str) or not raw_root.strip():
        raise RuntimeError(
            "google_drivefs_stream requires drivefs_my_drive_root"
        )
    drivefs_root = Path(raw_root)
    repository = Path(config["repository"])
    if (
        _normalized_windows_path(drivefs_root)
        != _normalized_windows_path(EXPECTED_DRIVEFS_MY_DRIVE_ROOT)
    ):
        raise RuntimeError(
            rf"Google DriveFS binding must be exactly {EXPECTED_DRIVEFS_MY_DRIVE_ROOT}"
        )
    if (
        not _is_within(repository, drivefs_root)
        or _normalized_windows_path(repository)
        == _normalized_windows_path(drivefs_root)
    ):
        raise RuntimeError(
            "DriveFS repository must be a strict descendant of "
            + EXPECTED_DRIVEFS_MY_DRIVE_ROOT
        )
    if not drivefs_root.is_dir():
        raise RuntimeError("bound Google DriveFS My Drive root is unavailable")
    if not volume_validated:
        validate_repository_volume(config)

    process_names = _running_drivefs_process_names()
    if EXPECTED_DRIVEFS_PROCESS.casefold() not in process_names:
        raise RuntimeError("Google DriveFS provider process is not running")

    raw_cache = config.get("drivefs_cache_directory")
    if not isinstance(raw_cache, str) or not raw_cache.strip():
        raise RuntimeError(
            "google_drivefs_stream requires drivefs_cache_directory"
        )
    cache_directory = Path(raw_cache)
    local_app_data = os.environ.get("LOCALAPPDATA")
    if not local_app_data:
        raise RuntimeError("LOCALAPPDATA is unavailable for DriveFS cache binding")
    expected_cache = Path(local_app_data) / "Google" / "DriveFS"
    if (
        _normalized_windows_path(cache_directory)
        != _normalized_windows_path(expected_cache)
    ):
        raise RuntimeError(
            "configured DriveFS cache is not the current user's "
            "Google DriveFS cache"
        )
    if not cache_directory.is_dir():
        raise RuntimeError(
            "configured Google DriveFS cache directory is unavailable"
        )
    protected_local_paths: dict[str, str] = {}
    for name, raw_path, allowed_drive_types in (
        (
            "drivefs_cache_directory",
            str(cache_directory),
            {DRIVE_FIXED},
        ),
        (
            "state_directory",
            config.get("state_directory"),
            {DRIVE_FIXED, DRIVE_REMOVABLE},
        ),
        (
            "recovery_tools_directory",
            config.get("recovery_tools_directory"),
            {DRIVE_FIXED, DRIVE_REMOVABLE},
        ),
    ):
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise RuntimeError(f"google_drivefs_stream requires {name}")
        path = Path(raw_path)
        if (
            not path.is_dir()
            or path.is_symlink()
            or (hasattr(path, "is_junction") and path.is_junction())
        ):
            raise RuntimeError(
                f"{name} is unavailable or is not a normal local directory"
            )
        metadata = windows_volume_metadata(path)
        if (
            metadata.filesystem != "NTFS"
            or metadata.drive_type not in allowed_drive_types
        ):
            raise RuntimeError(f"{name} must remain on a local NTFS volume")
        protected_local_paths[name] = str(path)
    cache_free = shutil.disk_usage(cache_directory).free
    minimum_cache_free = _minimum_drivefs_cache_free_bytes(config)
    if cache_free < minimum_cache_free:
        cache_drive = ntpath.splitdrive(str(cache_directory))[0].upper()
        raise DriveCacheLowSpace(
            f"Google DriveFS cache free space is inadequate on {cache_drive}: "
            f"{cache_free / 1024**3:.1f} GiB available; "
            f"{minimum_cache_free / 1024**3:.1f} GiB required",
            {
                "cache_drive": cache_drive,
                "free_bytes": cache_free,
                "required_bytes": minimum_cache_free,
            },
        )
    return {
        "drivefs_root": str(drivefs_root),
        "provider_process": EXPECTED_DRIVEFS_PROCESS,
        "cache_directory": str(cache_directory),
        "cache_free_bytes": cache_free,
        "minimum_cache_free_bytes": minimum_cache_free,
        "protected_local_paths": protected_local_paths,
    }


def validate_repository_storage_readiness(
    config: dict[str, Any],
    *,
    volume_validated: bool = False,
) -> dict[str, Any]:
    """Fail closed when an explicitly configured repository backend is not ready."""
    mode = repository_storage_mode(config)
    if not volume_validated:
        validate_repository_volume(config)
        volume_validated = True
    if mode == "local_ntfs":
        return {"mode": mode, "status": "ready"}

    repository = Path(config["repository"])
    provider = _validate_drivefs_provider(
        config,
        volume_validated=True,
    )
    config_file = repository / "config"
    if not repository.is_dir() or not config_file.is_file():
        raise RepositoryMissing(
            f"initialized Google DriveFS Restic repository is unavailable: {repository}"
        )
    try:
        with config_file.open("rb") as handle:
            prefix = handle.read(1)
    except OSError as error:
        raise RuntimeError(
            "Google DriveFS Restic repository config is not locally readable"
        ) from error
    if not prefix:
        raise RuntimeError("Google DriveFS Restic repository config is empty")
    inventory = _scan_drivefs_repository_objects(repository)
    try:
        _probe_repository_atomic_write(repository)
    except OSError as error:
        raise RuntimeError(
            "Google DriveFS repository failed its atomic write/readiness probe"
        ) from error
    return {
        "mode": mode,
        "status": "ready",
        "atomic_write_probe": "passed",
        **provider,
        **inventory,
    }


def read_recorded_repository_id(config: dict[str, Any]) -> str | None:
    """Read a non-secret repository ID only from its bound local state record."""
    record_path = Path(config["state_directory"]) / "repository.json"
    try:
        record = json.loads(record_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, UnicodeError):
        return None
    if not isinstance(record, dict):
        return None
    if not isinstance(record.get("repository"), str) or (
        _normalized_windows_path(record["repository"])
        != _normalized_windows_path(config["repository"])
    ):
        return None
    repository_id = record.get("repository_id")
    if not isinstance(repository_id, str) or not re.fullmatch(
        r"[0-9A-Fa-f]{64}", repository_id
    ):
        return None
    return repository_id.lower()


# Unusual changes that are waiting for the person to confirm them. A backup that holds for review writes this record
# (backup.update_pending_anomaly_review), so a later backup, which compares itself with the changed files and finds nothing
# unusual, cannot clear the question. Only a confirmation answers it (anomaly_review.py writes the acknowledgement), and the
# next verified backup then removes it.
PENDING_ANOMALY_REVIEW_NAME = "anomaly-pending.json"
PENDING_ANOMALY_REVIEW_SCHEMA = "ResticBackuper.PendingAnomalyReview.v1"
ANOMALY_ACKNOWLEDGEMENT_NAME = "anomaly-acknowledgement.json"
MAX_ANOMALY_RECORD_BYTES = 256 * 1024


def _read_state_record(path: Path) -> tuple[dict[str, Any], str] | None:
    """One small JSON object from the protected state folder with the SHA-256 of its bytes, or None."""
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_ANOMALY_RECORD_BYTES:
            return None
        data = path.read_bytes()
        value = json.loads(data.decode("utf-8-sig"))
    except (OSError, UnicodeError, json.JSONDecodeError):
        return None
    if not isinstance(value, dict):
        return None
    return value, hashlib.sha256(data).hexdigest()


def read_pending_anomaly_review(
    state_directory: Path, plan_id: Any, repository_id: Any
) -> tuple[dict[str, Any], str] | None:
    """The record of unconfirmed unusual changes for this plan and these backups, with its SHA-256, or None.

    A record left by another plan or another set of backups says nothing about this one. The configuration
    generation is deliberately not compared: a folder added since does not answer the question.
    """
    loaded = _read_state_record(state_directory / PENDING_ANOMALY_REVIEW_NAME)
    if loaded is None:
        return None
    record = loaded[0]
    if (
        record.get("schema") != PENDING_ANOMALY_REVIEW_SCHEMA
        or record.get("schema_version") != 1
        or record.get("plan_id") != plan_id
        or record.get("repository_id") != repository_id
        or not isinstance(record.get("run_id"), str)
        or not isinstance(record.get("snapshot_id"), str)
        or not isinstance(record.get("change_anomaly"), dict)
    ):
        return None
    return loaded


def anomaly_review_confirmed(state_directory: Path, record: dict[str, Any], record_sha256: str) -> bool:
    """Whether the person has confirmed this record: an approval of its exact bytes, or of its newest backup.

    Counted only as the dashboard counts it (TrustedAcknowledgement and ApplyPendingAnomalyReview in Telemetry.cs): an
    approval that nobody but Administrators or SYSTEM can change, for this plan and these backups.
    """
    path = state_directory / ANOMALY_ACKNOWLEDGEMENT_NAME
    loaded = _read_state_record(path)
    if loaded is None:
        return False
    try:
        verify_admin_only_record(path)
    except (OSError, RuntimeError):
        return False
    approval = loaded[0]
    scope = approval.get("scope")
    if (
        approval.get("schema") != "ResticBackuper.AnomalyReview.v1"
        or approval.get("decision") != "approved"
        or not isinstance(scope, list)
        or "anomaly_review_acknowledgement" not in scope
        or approval.get("plan_id") != record.get("plan_id")
        or approval.get("repository_id") != record.get("repository_id")
    ):
        return False
    return approval.get("backup_evidence_sha256") == record_sha256 or (
        approval.get("run_id") == record.get("run_id")
        and approval.get("snapshot_id") == record.get("snapshot_id")
    )


def read_pinned_restic_version(config: dict[str, Any]) -> str | None:
    """Return the signed-release version only when it binds the configured EXE."""
    metadata_path = PROJECT_DIRECTORY / "restic-release.json"
    try:
        metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
        expected_hash = metadata.get("executable_sha256")
        version = metadata.get("version")
        if (
            not isinstance(expected_hash, str)
            or not re.fullmatch(r"[0-9A-Fa-f]{64}", expected_hash)
            or not isinstance(version, str)
            or not re.fullmatch(r"[0-9A-Za-z.+_-]{1,40}", version)
            or not metadata.get("checksums_signature_verified") is True
        ):
            return None
        if sha256_file(Path(config["restic_executable"])) != expected_hash.lower():
            return None
        return version
    except (OSError, json.JSONDecodeError, UnicodeError):
        return None


def validate_and_record_plan_state(
    config: dict[str, Any],
    state_directory: Path,
) -> dict[str, Any]:
    """Persist the highest observed generation and reject plan/config rollback."""
    state_directory.mkdir(parents=True, exist_ok=True)
    plan_state_path = state_directory / "plan-state.json"
    observed_plan_ids: set[str] = set()
    highest_generation = 0

    def consume(document: Any, label: str, *, required: bool = False) -> None:
        nonlocal highest_generation
        if not isinstance(document, dict):
            if required:
                raise RuntimeError(f"{label} is not a JSON object")
            return
        plan_id = document.get("plan_id")
        generation = document.get("config_generation")
        if plan_id is None and generation is None and not required:
            return
        if (
            not isinstance(plan_id, str)
            or not isinstance(generation, int)
            or isinstance(generation, bool)
            or generation <= 0
            or generation > MAX_CONFIG_GENERATION
        ):
            raise RuntimeError(f"{label} contains an invalid backup-plan identity")
        try:
            canonical_plan_id = str(uuid.UUID(plan_id))
        except ValueError as error:
            raise RuntimeError(
                f"{label} contains an invalid backup-plan identity"
            ) from error
        if canonical_plan_id != plan_id:
            raise RuntimeError(f"{label} contains a noncanonical backup-plan identity")
        observed_plan_ids.add(plan_id)
        highest_generation = max(highest_generation, generation)

    if plan_state_path.exists():
        try:
            plan_state = json.loads(plan_state_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError, UnicodeError) as error:
            raise RuntimeError("backup plan state is unreadable or corrupt") from error
        if not isinstance(plan_state, dict) or plan_state.get("schema_version") != 1:
            raise RuntimeError("backup plan state has an unsupported schema")
        consume(plan_state, "backup plan state", required=True)

    for name in ("last-success.json", "status.json"):
        history_path = state_directory / name
        if not history_path.is_file():
            continue
        try:
            history = json.loads(history_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError, UnicodeError):
            continue
        consume(history, name)

    configured_plan = config["plan_id"]
    configured_generation = config["config_generation"]
    if (
        type(configured_generation) is not int
        or configured_generation <= 0
        or configured_generation > MAX_CONFIG_GENERATION
    ):
        raise RuntimeError("configured config_generation is outside the supported range")
    if observed_plan_ids and observed_plan_ids != {configured_plan}:
        raise RuntimeError(
            "configured plan_id does not match the durable backup plan state"
        )
    if configured_generation < highest_generation:
        raise RuntimeError(
            "config_generation rollback detected: "
            f"configured {configured_generation}, previously observed {highest_generation}"
        )

    record = {
        "schema_version": 1,
        "plan_id": configured_plan,
        "config_generation": max(configured_generation, highest_generation),
        "updated_utc": utc_now(),
    }
    atomic_write_json(plan_state_path, record)
    return record


def ensure_free_space(config: dict[str, Any]) -> int:
    free = shutil.disk_usage(Path(config["repository"]).anchor).free
    minimum = int(float(config.get("minimum_free_gib", 0)) * 1024**3)
    if free < minimum:
        raise RepositoryLowSpace(
            f"repository volume has {free / 1024**3:.1f} GiB free; "
            f"at least {minimum / 1024**3:.1f} GiB is required"
        )
    return free


def password_command(config: dict[str, Any]) -> str:
    if repository_access(config) == "no_password":
        # Restic runs a password command before it refuses one next to --insecure-no-password, so for these backups none
        # is ever built: an older install's DPAPI file at secret_file is left alone.
        raise RuntimeError("these backups open without a key, so no key reveal is built for them")
    helper = PROJECT_DIRECTORY / "secret_store.py"
    # Restic parses --password-command with POSIX shellword rules even on
    # Windows. Forward slashes prevent drive paths such as C:\\Users from being
    # split at backslash escapes before CreateProcess receives them.
    arguments = [
        config["python_executable"].replace("\\", "/"),
        "-I",
        "-S",
        "-B",
        str(helper).replace("\\", "/"),
        "reveal",
        "--secret-file",
        config["secret_file"].replace("\\", "/"),
    ]
    return subprocess.list2cmdline(arguments)


def restic_credential_arguments(config: dict[str, Any]) -> list[str]:
    """The arguments that let Restic open these backups: the DPAPI password command, or the empty-password flag."""
    if repository_access(config) == "no_password":
        return [NO_PASSWORD_FLAG]
    return ["--password-command", password_command(config)]


def restic_base(config: dict[str, Any], *, json_output: bool = False) -> list[str]:
    cache = Path(config["state_directory"]) / "cache"
    cache.mkdir(parents=True, exist_ok=True)
    command = [
        config["restic_executable"],
        "--repo",
        config["repository"],
        *restic_credential_arguments(config),
        "--cache-dir",
        str(cache),
        "--retry-lock",
        "5m",
    ]
    if json_output:
        command.append("--json")
    return command


def sanitized_command(command: list[str]) -> list[str]:
    result = list(command)
    try:
        index = result.index("--password-command")
        result[index + 1] = "<DPAPI password command>"
    except (ValueError, IndexError):
        pass
    return result


def process_start_filetime(process_handle: int | None = None) -> str:
    """Return a Windows process creation FILETIME as an exact decimal string."""
    import ctypes
    from ctypes import wintypes

    if os.name != "nt":
        raise OSError("Windows process identity is required")

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.GetCurrentProcess.argtypes = []
    kernel32.GetCurrentProcess.restype = wintypes.HANDLE
    kernel32.GetProcessTimes.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(wintypes.FILETIME),
        ctypes.POINTER(wintypes.FILETIME),
        ctypes.POINTER(wintypes.FILETIME),
        ctypes.POINTER(wintypes.FILETIME),
    ]
    kernel32.GetProcessTimes.restype = wintypes.BOOL

    handle = (
        kernel32.GetCurrentProcess()
        if process_handle is None
        else wintypes.HANDLE(process_handle)
    )
    creation = wintypes.FILETIME()
    exit_time = wintypes.FILETIME()
    kernel_time = wintypes.FILETIME()
    user_time = wintypes.FILETIME()
    if not kernel32.GetProcessTimes(
        handle,
        ctypes.byref(creation),
        ctypes.byref(exit_time),
        ctypes.byref(kernel_time),
        ctypes.byref(user_time),
    ):
        raise ctypes.WinError(ctypes.get_last_error())
    value = (int(creation.dwHighDateTime) << 32) | int(creation.dwLowDateTime)
    return str(value)


@dataclass(frozen=True)
class CancellationIdentity:
    channel_id: str
    channel_fingerprint: str
    event_name: str
    launcher_pid: int
    launcher_start_filetime: str


class CancellationToken(AbstractContextManager["CancellationToken"]):
    """Read-only view of the launcher's protected per-run cancellation event."""

    def __init__(
        self,
        identity: CancellationIdentity | None = None,
        handle: int | None = None,
    ) -> None:
        self.identity = identity
        self.handle = handle
        self.kernel32 = None
        self.requested_utc: str | None = None
        self.resolution: str | None = None

    @property
    def enabled(self) -> bool:
        return self.identity is not None and self.handle is not None

    @classmethod
    def from_environment(cls, environ: Any = None) -> "CancellationToken":
        values = os.environ if environ is None else environ
        names = CANCEL_ENVIRONMENT_NAMES
        present = [name in values for name in names]
        if not any(present):
            return cls()
        if not all(present):
            missing = [name for name, exists in zip(names, present) if not exists]
            raise ValueError(
                "incomplete launcher cancellation identity: " + ", ".join(missing)
            )

        channel_id = str(values[CANCEL_CHANNEL_ID_ENV])
        event_name = str(values[CANCEL_EVENT_NAME_ENV])
        fingerprint = str(values[CANCEL_CHANNEL_FINGERPRINT_ENV])
        if CANCEL_CHANNEL_ID_PATTERN.fullmatch(channel_id) is None:
            raise ValueError("launcher cancellation channel identifier is invalid")
        expected_name = CANCEL_EVENT_PREFIX + channel_id
        if event_name != expected_name:
            raise ValueError("launcher cancellation event name is not derived from its channel")
        expected_fingerprint = hashlib.sha256(event_name.encode("utf-8")).hexdigest()
        if not secrets.compare_digest(fingerprint, expected_fingerprint):
            raise ValueError("launcher cancellation channel fingerprint is invalid")

        launcher_pid_text = str(values[CANCEL_LAUNCHER_PID_ENV])
        launcher_filetime = str(values[CANCEL_LAUNCHER_START_FILETIME_ENV])
        if (
            not launcher_pid_text.isascii()
            or not launcher_pid_text.isdecimal()
            or not launcher_filetime.isascii()
            or not launcher_filetime.isdecimal()
        ):
            raise ValueError("launcher process identity is invalid")
        launcher_pid = int(launcher_pid_text)
        launcher_start = int(launcher_filetime)
        if not (1 <= launcher_pid <= 0xFFFFFFFF) or not (
            1 <= launcher_start <= 0xFFFFFFFFFFFFFFFF
        ):
            raise ValueError("launcher process identity is out of range")
        if os.name != "nt":
            raise OSError("launcher cancellation events are supported only on Windows")

        import ctypes
        from ctypes import wintypes

        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.OpenEventW.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.LPCWSTR]
        kernel32.OpenEventW.restype = wintypes.HANDLE
        kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
        kernel32.WaitForSingleObject.restype = wintypes.DWORD
        kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        kernel32.CloseHandle.restype = wintypes.BOOL
        handle = kernel32.OpenEventW(SYNCHRONIZE, False, event_name)
        if not handle:
            raise ctypes.WinError(ctypes.get_last_error())

        token = cls(
            CancellationIdentity(
                channel_id=channel_id,
                channel_fingerprint=fingerprint,
                event_name=event_name,
                launcher_pid=launcher_pid,
                launcher_start_filetime=launcher_filetime,
            ),
            int(handle),
        )
        token.kernel32 = kernel32
        return token

    def poll(self) -> bool:
        if not self.enabled or self.resolution is not None:
            return False
        if self.kernel32 is None or self.handle is None:
            raise RuntimeError("cancellation event handle is unavailable")
        result = int(self.kernel32.WaitForSingleObject(self.handle, 0))
        if result == WAIT_TIMEOUT:
            return False
        if result != WAIT_OBJECT_0:
            import ctypes

            raise ctypes.WinError(ctypes.get_last_error())
        if self.requested_utc is None:
            self.requested_utc = utc_now()
        return True

    def disarm(self, resolution: str) -> None:
        """Resolve the one-shot request after the child wins the exit race."""
        if not resolution:
            raise ValueError("cancellation resolution must not be empty")
        self.resolution = resolution

    def close(self) -> None:
        if self.handle is not None and self.kernel32 is not None:
            handle = self.handle
            self.handle = None
            self.kernel32.CloseHandle(handle)

    def __exit__(self, exc_type, exc_value, traceback) -> None:
        self.close()


class BackupCancelled(RuntimeError):
    """Raised only after a cancellation checkpoint or supervised child exit."""

    def __init__(
        self,
        requested_utc: str,
        *,
        signal_sent_utc: str | None = None,
        process_returncode: int | None = None,
        signal_error: str | None = None,
    ) -> None:
        self.requested_utc = requested_utc
        self.signal_sent_utc = signal_sent_utc
        self.process_returncode = process_returncode
        self.signal_error = signal_error
        if signal_error is not None:
            message = f"cancellation signal failed: {signal_error}"
        elif process_returncode is None:
            message = "backup cancelled at a phase checkpoint"
        else:
            message = f"Restic exited {process_returncode} after cancellation"
        super().__init__(message)

    @property
    def cooperative(self) -> bool:
        return self.process_returncode in (None, 130)

    @property
    def outcome(self) -> str:
        if self.process_returncode is None:
            return "cancelled_at_checkpoint"
        if self.process_returncode == 130:
            return "restic_exit_130"
        if self.signal_error is not None:
            return "ctrl_break_signal_failed"
        return f"restic_exit_{self.process_returncode}_after_signal"


CancellationCallback = Callable[[str, str], None]
_CONSOLE_LOCK = threading.Lock()


class _WindowsCtrlBreakConsole(AbstractContextManager["_WindowsCtrlBreakConsole"]):
    """Provide an invisible console shared with a dedicated child process group."""

    def __init__(self, enabled: bool) -> None:
        self.enabled = enabled
        self.allocated = False
        self.locked = False
        self.kernel32 = None

    @property
    def creationflags(self) -> int:
        return CREATE_NEW_PROCESS_GROUP if self.enabled else CREATE_NO_WINDOW

    def __enter__(self) -> "_WindowsCtrlBreakConsole":
        if not self.enabled:
            return self
        if os.name != "nt":
            raise OSError("Ctrl-Break cancellation is supported only on Windows")

        import ctypes
        from ctypes import wintypes

        _CONSOLE_LOCK.acquire()
        self.locked = True
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        user32 = ctypes.WinDLL("user32", use_last_error=True)
        kernel32.GetConsoleCP.argtypes = []
        kernel32.GetConsoleCP.restype = wintypes.UINT
        kernel32.AllocConsole.argtypes = []
        kernel32.AllocConsole.restype = wintypes.BOOL
        kernel32.FreeConsole.argtypes = []
        kernel32.FreeConsole.restype = wintypes.BOOL
        kernel32.GetConsoleWindow.argtypes = []
        kernel32.GetConsoleWindow.restype = wintypes.HWND
        kernel32.GenerateConsoleCtrlEvent.argtypes = [wintypes.DWORD, wintypes.DWORD]
        kernel32.GenerateConsoleCtrlEvent.restype = wintypes.BOOL
        user32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]
        user32.ShowWindow.restype = wintypes.BOOL
        user32.IsWindowVisible.argtypes = [wintypes.HWND]
        user32.IsWindowVisible.restype = wintypes.BOOL

        try:
            if kernel32.GetConsoleCP() == 0:
                if not kernel32.AllocConsole():
                    raise ctypes.WinError(ctypes.get_last_error())
                self.allocated = True
                window = kernel32.GetConsoleWindow()
                if window:
                    user32.ShowWindow(window, SW_HIDE)
                    if user32.IsWindowVisible(window):
                        raise RuntimeError(
                            "the private cancellation console could not be hidden safely"
                        )
            self.kernel32 = kernel32
            return self
        except BaseException:
            self.close()
            raise

    def send_ctrl_break(self, process_id: int) -> None:
        if not self.enabled or self.kernel32 is None:
            raise RuntimeError("private cancellation console is not active")
        if not self.kernel32.GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, process_id):
            import ctypes

            raise ctypes.WinError(ctypes.get_last_error())

    def close(self) -> None:
        try:
            if self.allocated and self.kernel32 is not None:
                self.kernel32.FreeConsole()
        finally:
            self.allocated = False
            self.kernel32 = None
            if self.locked:
                self.locked = False
                _CONSOLE_LOCK.release()

    def __exit__(self, exc_type, exc_value, traceback) -> None:
        self.close()


class _WindowsKillOnCloseJob(AbstractContextManager["_WindowsKillOnCloseJob"]):
    """Keep a process tree tied to the lifetime of its Python supervisor."""

    def __init__(self) -> None:
        self.handle = None
        self.kernel32 = None

    def __enter__(self) -> "_WindowsKillOnCloseJob":
        import ctypes
        from ctypes import wintypes

        class JobObjectBasicLimitInformation(ctypes.Structure):
            _fields_ = [
                ("PerProcessUserTimeLimit", ctypes.c_int64),
                ("PerJobUserTimeLimit", ctypes.c_int64),
                ("LimitFlags", wintypes.DWORD),
                ("MinimumWorkingSetSize", ctypes.c_size_t),
                ("MaximumWorkingSetSize", ctypes.c_size_t),
                ("ActiveProcessLimit", wintypes.DWORD),
                ("Affinity", ctypes.c_size_t),
                ("PriorityClass", wintypes.DWORD),
                ("SchedulingClass", wintypes.DWORD),
            ]

        class IoCounters(ctypes.Structure):
            _fields_ = [
                ("ReadOperationCount", ctypes.c_uint64),
                ("WriteOperationCount", ctypes.c_uint64),
                ("OtherOperationCount", ctypes.c_uint64),
                ("ReadTransferCount", ctypes.c_uint64),
                ("WriteTransferCount", ctypes.c_uint64),
                ("OtherTransferCount", ctypes.c_uint64),
            ]

        class JobObjectExtendedLimitInformation(ctypes.Structure):
            _fields_ = [
                ("BasicLimitInformation", JobObjectBasicLimitInformation),
                ("IoInfo", IoCounters),
                ("ProcessMemoryLimit", ctypes.c_size_t),
                ("JobMemoryLimit", ctypes.c_size_t),
                ("PeakProcessMemoryUsed", ctypes.c_size_t),
                ("PeakJobMemoryUsed", ctypes.c_size_t),
            ]

        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.CreateJobObjectW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
        kernel32.CreateJobObjectW.restype = wintypes.HANDLE
        kernel32.SetInformationJobObject.argtypes = [
            wintypes.HANDLE,
            ctypes.c_int,
            ctypes.c_void_p,
            wintypes.DWORD,
        ]
        kernel32.SetInformationJobObject.restype = wintypes.BOOL
        kernel32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
        kernel32.AssignProcessToJobObject.restype = wintypes.BOOL
        kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        kernel32.CloseHandle.restype = wintypes.BOOL

        handle = kernel32.CreateJobObjectW(None, None)
        if not handle:
            raise ctypes.WinError(ctypes.get_last_error())

        information = JobObjectExtendedLimitInformation()
        information.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if not kernel32.SetInformationJobObject(
            handle,
            JOB_OBJECT_EXTENDED_LIMIT_INFORMATION,
            ctypes.byref(information),
            ctypes.sizeof(information),
        ):
            error = ctypes.get_last_error()
            kernel32.CloseHandle(handle)
            raise ctypes.WinError(error)

        self.handle = handle
        self.kernel32 = kernel32
        return self

    def assign(self, process: subprocess.Popen[str]) -> None:
        import ctypes
        from ctypes import wintypes

        if self.handle is None or self.kernel32 is None:
            raise RuntimeError("process job is not active")
        process_handle = getattr(process, "_handle", None)
        if process_handle is None:
            raise RuntimeError("Python did not expose the child process handle")
        if not self.kernel32.AssignProcessToJobObject(
            self.handle,
            wintypes.HANDLE(int(process_handle)),
        ):
            error = ctypes.get_last_error()
            if process.poll() is None:
                raise ctypes.WinError(error)

    def close(self) -> None:
        if self.handle is not None and self.kernel32 is not None:
            handle = self.handle
            self.handle = None
            self.kernel32.CloseHandle(handle)

    def __exit__(self, exc_type, exc_value, traceback) -> None:
        self.close()


def _stop_process(process: subprocess.Popen[str]) -> None:
    """Best-effort child cleanup that never masks the triggering exception."""
    try:
        if process.poll() is not None:
            return
    except OSError:
        pass
    try:
        process.terminate()
    except OSError:
        pass
    try:
        process.wait(timeout=PROCESS_STOP_TIMEOUT_SECONDS)
        return
    except (OSError, subprocess.TimeoutExpired):
        pass
    try:
        process.kill()
    except OSError:
        pass
    try:
        process.wait(timeout=PROCESS_STOP_TIMEOUT_SECONDS)
    except (OSError, subprocess.TimeoutExpired):
        pass


def cancellation_checkpoint(
    cancellation: CancellationToken | None,
    on_cancellation: CancellationCallback | None = None,
) -> None:
    """Raise before starting more work when the per-run event is set."""
    if cancellation is None or not cancellation.poll():
        return
    requested_utc = cancellation.requested_utc or utc_now()
    if on_cancellation is not None:
        on_cancellation("requested", requested_utc)
    raise BackupCancelled(requested_utc)


def windows_directory() -> Path:
    """Return the shared Windows folder as Windows reports it.

    Elevated helpers never take it from SystemRoot or windir: their own
    environment is built from the user's profile, which the user can change
    without approval.
    """
    import ctypes
    from ctypes import wintypes

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.GetSystemWindowsDirectoryW.argtypes = [wintypes.LPWSTR, wintypes.UINT]
    kernel32.GetSystemWindowsDirectoryW.restype = wintypes.UINT
    buffer = ctypes.create_unicode_buffer(32768)
    length = kernel32.GetSystemWindowsDirectoryW(buffer, len(buffer))
    if length == 0 or length >= len(buffer):
        raise ctypes.WinError(ctypes.get_last_error())
    return Path(buffer.value)


def running_restic_processes(
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> list[int]:
    """The IDs of every restic.exe that Windows says is running on this computer; raises when it can't be asked."""
    # An elevated caller's SystemRoot comes from the user's profile; the Windows API names the real system folder.
    tasklist = windows_directory() / "System32" / "tasklist.exe"
    result = runner(
        [str(tasklist), "/FI", "IMAGENAME eq restic.exe", "/FO", "CSV", "/NH"],
        check=False,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
        shell=False,
        creationflags=CREATE_NO_WINDOW,
    )
    if result.returncode != 0:
        raise RuntimeError("Windows process inspection failed, so no repository lock was removed.")
    processes: list[int] = []
    for line in result.stdout.splitlines():
        if not line.strip() or line.lstrip().startswith("INFO:"):
            continue
        try:
            row = next(csv.reader([line]))
        except (csv.Error, StopIteration) as error:
            raise RuntimeError("Windows returned invalid process metadata.") from error
        if len(row) < 2 or row[0].casefold() != "restic.exe":
            continue
        try:
            processes.append(int(row[1].replace(",", "")))
        except ValueError as error:
            raise RuntimeError("Windows returned an invalid Restic process ID.") from error
    return processes


def repository_lock_files(repository: Path) -> int | None:
    """How many Restic lock files the repository holds, or None when its locks folder can't be listed."""
    try:
        with os.scandir(Path(repository) / "locks") as entries:
            return sum(1 for entry in entries if RESTIC_LOCK_NAME.fullmatch(entry.name))
    except FileNotFoundError:
        return 0
    except OSError:
        return None


def remove_stale_locks(
    repository: Path,
    unlock_command: list[str],
    run: Callable[[list[str]], subprocess.CompletedProcess[str]],
    *,
    process_reader: Callable[[], list[int]] | None = None,
) -> dict[str, Any] | None:
    """Clear the locks that a Restic which was cut off (a power cut, a forced stop, a pulled drive) left behind.

    Only a caller that holds run.lock calls this, before its first Restic command that needs a lock. `unlock_command` is
    `restic ... unlock` without --remove-all, so Restic removes only the locks it judges stale itself: those older than 30
    minutes, or made on this computer by a process that no longer runs. It runs only when a lock is there, and not while
    any Restic process runs on this computer: a restore someone started by hand can look stale after a long sleep.

    Returns what happened, for the caller's log, or None when the repository holds no lock. Nothing here fails the run: a
    lock that stays is met by the next command, which says so.
    """
    found = repository_lock_files(repository)
    if found == 0:
        return None
    event: dict[str, Any] = {"locks_found": found}
    try:
        running = (process_reader or running_restic_processes)()
    except (OSError, RuntimeError) as error:
        return {**event, "outcome": "not_attempted", "reason": str(error)}
    if running:
        return {**event, "outcome": "not_attempted", "reason": "a Restic process is running on this computer"}
    try:
        result = run(unlock_command)
    except OSError as error:
        return {**event, "outcome": "failed", "reason": str(error)}
    return {
        **event,
        "outcome": "unlocked" if result.returncode == 0 else "failed",
        "restic_exit_code": result.returncode,
        "locks_left": repository_lock_files(repository),
    }


def _prepare_restic_temp_directory(command: list[str] | None) -> Path | None:
    """Create and return the protected folder for Restic's temporary packs.

    Engine commands come from restic_base(), whose --cache-dir is
    <state_directory>\\cache, so the sibling <state_directory>\\temp keeps the
    protected state permissions instead of the user's own temp folder.
    """
    if not command or "--cache-dir" not in command:
        return None
    index = command.index("--cache-dir")
    if index + 1 >= len(command):
        return None
    directory = Path(command[index + 1]).parent / CHILD_TEMP_DIRECTORY_NAME
    directory.mkdir(parents=True, exist_ok=True)
    metadata = os.lstat(directory)
    if not stat.S_ISDIR(metadata.st_mode) or (
        getattr(metadata, "st_file_attributes", 0) & FILE_ATTRIBUTE_REPARSE_POINT
    ):
        raise RuntimeError(
            f"Restic's temporary folder is not a normal local folder: {directory}"
        )
    return directory


def restic_child_environment(
    command: list[str] | None = None,
    *,
    password: str | None = None,
) -> dict[str, str]:
    """Build the complete environment of a Restic child from an allow-list.

    Nothing is inherited. An elevated helper's environment comes from the
    user's profile, and Restic and rclone read their settings from it:
    RESTIC_PASSWORD_COMMAND or an rclone remote type would run a command with
    the helper's rights, and RESTIC_PASSWORD_FILE, RESTIC_REPOSITORY_FILE or
    RESTIC_PACK_SIZE would make every backup fail. The Windows values come
    from the Windows API, TEMP and TMP point at the protected folder next to
    the command's --cache-dir, and RESTIC_PASSWORD is set only when the caller
    passes one. The launcher's cancellation channel is never included.

    A command that opens backups without a password (NO_PASSWORD_FLAG) may
    carry no password source: Restic refuses that pair, and only after it has
    run the password command, so this refuses it first.
    """
    assert_no_password_source_with_flag(command, password=password)
    windows = windows_directory()
    system = windows / "System32"
    environment = {
        "SystemRoot": str(windows),
        "windir": str(windows),
        "SystemDrive": windows.drive,
        "ComSpec": str(system / "cmd.exe"),
        "PATH": ";".join(
            str(path)
            for path in (
                system,
                windows,
                system / "Wbem",
                system / "WindowsPowerShell" / "v1.0",
            )
        ),
        "PATHEXT": CHILD_PATHEXT,
        "OS": "Windows_NT",
        "NUMBER_OF_PROCESSORS": str(os.cpu_count() or 1),
    }
    architecture = os.environ.get("PROCESSOR_ARCHITECTURE")
    if architecture in CHILD_PROCESSOR_ARCHITECTURES:
        environment["PROCESSOR_ARCHITECTURE"] = architecture
    temp_directory = _prepare_restic_temp_directory(command)
    if temp_directory is not None:
        environment["TEMP"] = str(temp_directory)
        environment["TMP"] = str(temp_directory)
    if password is not None:
        environment["RESTIC_PASSWORD"] = password
    return environment


def assert_no_password_source_with_flag(
    command: list[str] | None, *, password: str | None = None
) -> None:
    """Refuse a Restic command that has NO_PASSWORD_FLAG and also a password option, or is given a password."""
    if command is None or NO_PASSWORD_FLAG not in command:
        return
    if password is not None:
        raise ValueError("a command for backups without a key was given a key")
    for argument in command:
        for option in PASSWORD_SOURCE_OPTIONS:
            if argument == option or argument.startswith(option + "="):
                raise ValueError(f"a command for backups without a key also has {option}")


def probe_repository_access(
    restic_executable: str | Path,
    repository: str | Path,
    *,
    timeout_seconds: float = ACCESS_PROBE_TIMEOUT_SECONDS,
    runner: Callable[..., Any] | None = None,
) -> str:
    """Find out, without changing anything, how an existing backup location opens.

    Runs `restic --repo <repository> --insecure-no-password --no-lock --no-cache cat config` with an allow-listed
    environment, stdin closed and a time limit, and returns exactly one of:
    "no_password" (exit 0: it opens without a password; a backup that also has password keys answers this too),
    "password" (exit 12: no key opens with an empty password, so it needs one; an empty or not yet downloaded keys
    folder answers the same), "missing" (exit 10 and no config file there: there is no backup), or "unknown"
    (anything else, including exit 10 next to a config file, a time-out and a program that can't be started).
    Restic's own text is never returned, logged or shown.
    """
    command = [
        str(restic_executable),
        "--repo",
        str(repository),
        NO_PASSWORD_FLAG,
        "--no-lock",
        "--no-cache",
        "cat",
        "config",
    ]
    run = runner if runner is not None else subprocess.run
    try:
        result = run(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout_seconds,
            env=restic_child_environment(command),
            shell=False,
            creationflags=CREATE_NO_WINDOW,
        )
    except (subprocess.TimeoutExpired, OSError):
        return "unknown"
    if result.returncode == 0:
        return "no_password"
    if result.returncode == 12:
        return "password"
    if result.returncode == 10:
        try:
            config_present = (Path(repository) / "config").exists()
        except OSError:
            return "unknown"
        return "unknown" if config_present else "missing"
    return "unknown"


def _child_environment_without_cancellation_identity(
    command: list[str] | None = None,
) -> dict[str, str]:
    """Do not disclose the launcher's privileged control channel to Restic."""
    return restic_child_environment(command)


def _wait_for_cancellable_process(
    process: subprocess.Popen[str],
    streams: dict[str, Any],
    console: _WindowsCtrlBreakConsole,
    cancellation: CancellationToken | None,
    on_cancellation: CancellationCallback | None,
    on_output: Callable[[str, str], None],
) -> int:
    output_queue: queue.Queue[tuple[str, str | None, BaseException | None]] = (
        queue.Queue()
    )
    readers: list[threading.Thread] = []

    def read_stream(name: str, stream: Any) -> None:
        try:
            for line in stream:
                output_queue.put((name, line, None))
        except BaseException as error:
            output_queue.put((name, None, error))
        finally:
            output_queue.put((name, None, None))

    for name, stream in streams.items():
        reader = threading.Thread(
            target=read_stream,
            args=(name, stream),
            name=f"restic-{name}-reader",
            daemon=True,
        )
        reader.start()
        readers.append(reader)

    finished_streams: set[str] = set()
    cancellation_seen = False
    signal_sent_utc: str | None = None
    signal_error: str | None = None
    try:
        while process.poll() is None or len(finished_streams) != len(streams):
            if (
                not cancellation_seen
                and cancellation is not None
                and cancellation.poll()
                and process.poll() is None
            ):
                cancellation_seen = True
                requested_utc = cancellation.requested_utc or utc_now()
                if on_cancellation is not None:
                    on_cancellation("requested", requested_utc)
                try:
                    console.send_ctrl_break(int(process.pid))
                except BaseException as error:
                    signal_error = str(error)
                    cancellation.disarm("ctrl_break_signal_failed")
                    if on_cancellation is not None:
                        on_cancellation("ctrl_break_signal_failed", utc_now())
                    # The request is resolved and must not be retried or used
                    # to reinterpret a later independent child exit.
                    cancellation_seen = False
                else:
                    signal_sent_utc = utc_now()
                    if on_cancellation is not None:
                        on_cancellation("signal_sent", signal_sent_utc)

            try:
                stream_name, line, reader_error = output_queue.get(
                    timeout=PROCESS_POLL_INTERVAL_SECONDS
                )
            except queue.Empty:
                continue
            if reader_error is not None:
                raise reader_error
            if line is None:
                finished_streams.add(stream_name)
            else:
                on_output(stream_name, line)

        return_code = process.wait()
        for reader in readers:
            reader.join(timeout=PROCESS_STOP_TIMEOUT_SECONDS)
            if reader.is_alive():
                raise RuntimeError("child output reader did not finish")
        if (
            not cancellation_seen
            and cancellation is not None
            and cancellation.poll()
        ):
            # The child result is already final, so a request first observed
            # here must not be reinterpreted by the next phase checkpoint.
            # Preserve success for normal verification and preserve every
            # nonzero result for the caller's ordinary failure handling.
            requested_utc = cancellation.requested_utc or utc_now()
            if on_cancellation is not None:
                on_cancellation("requested", requested_utc)
            resolution = (
                "finished_before_cancellation_took_effect"
                if return_code == 0
                else "child_exit_won_cancellation_race"
            )
            cancellation.disarm(resolution)
            if on_cancellation is not None:
                on_cancellation(resolution, utc_now())
        if cancellation_seen and return_code == 130:
            raise BackupCancelled(
                cancellation.requested_utc or utc_now(),
                signal_sent_utc=signal_sent_utc,
                process_returncode=return_code,
                signal_error=signal_error,
            )
        if cancellation_seen:
            resolution = (
                "ctrl_break_signal_failed"
                if signal_error is not None
                else (
                    "finished_before_cancellation_took_effect"
                    if return_code == 0
                    else "non_130_exit_after_cancellation_signal"
                )
            )
            cancellation.disarm(resolution)
            if on_cancellation is not None:
                on_cancellation(resolution, utc_now())
        return return_code
    except BaseException:
        # Callback, pipe, and supervisor failures still require immediate child
        # containment. Cancellation itself is raised only after the child exits.
        _stop_process(process)
        raise
    finally:
        for stream in streams.values():
            try:
                stream.close()
            except OSError:
                pass


def run_capture(
    command: list[str],
    *,
    cwd: Path = PROJECT_DIRECTORY,
    cancellation: CancellationToken | None = None,
    on_cancellation: CancellationCallback | None = None,
) -> subprocess.CompletedProcess[str]:
    cancellation_checkpoint(cancellation, on_cancellation)
    with _WindowsCtrlBreakConsole(bool(cancellation and cancellation.enabled)) as console:
        with _WindowsKillOnCloseJob() as job:
            process = subprocess.Popen(
                command,
                cwd=cwd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
                shell=False,
                creationflags=console.creationflags,
                env=restic_child_environment(command),
            )
            assigned = False
            try:
                job.assign(process)
                assigned = True
                assert process.stdout is not None
                assert process.stderr is not None
                output: dict[str, list[str]] = {"stdout": [], "stderr": []}

                def capture(stream_name: str, line: str) -> None:
                    output[stream_name].append(line)

                return_code = _wait_for_cancellable_process(
                    process,
                    {"stdout": process.stdout, "stderr": process.stderr},
                    console,
                    cancellation,
                    on_cancellation,
                    capture,
                )
                return subprocess.CompletedProcess(
                    command,
                    return_code,
                    "".join(output["stdout"]),
                    "".join(output["stderr"]),
                )
            except BaseException:
                if not assigned:
                    _stop_process(process)
                raise


def _is_progress_line(line: str) -> bool:
    """Whether a line of Restic's output is one of its --json progress updates."""
    if '"status"' not in line:
        return False
    try:
        value = json.loads(line)
    except json.JSONDecodeError:
        return False
    return isinstance(value, dict) and value.get("message_type") == "status"


def stream_command(
    command: list[str],
    log_handle,
    on_line: Callable[[str], None] | None = None,
    *,
    cwd: Path = PROJECT_DIRECTORY,
    cancellation: CancellationToken | None = None,
    on_cancellation: CancellationCallback | None = None,
) -> int:
    """Run a command and write its output to the run log, passing every line to on_line.

    The log gets every line except most of Restic's progress updates (see PROGRESS_LOG_INTERVAL_SECONDS).
    """
    cancellation_checkpoint(cancellation, on_cancellation)
    progress_logged = float("-inf")
    with _WindowsCtrlBreakConsole(bool(cancellation and cancellation.enabled)) as console:
        with _WindowsKillOnCloseJob() as job:
            process = subprocess.Popen(
                command,
                cwd=cwd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                bufsize=1,
                shell=False,
                creationflags=console.creationflags,
                env=restic_child_environment(command),
            )
            assigned = False
            try:
                job.assign(process)
                assigned = True
                assert process.stdout is not None

                def consume(_stream_name: str, line: str) -> None:
                    nonlocal progress_logged
                    keep = True
                    if _is_progress_line(line):
                        now = time.monotonic()
                        keep = now - progress_logged >= PROGRESS_LOG_INTERVAL_SECONDS
                        if keep:
                            progress_logged = now
                    if keep:
                        log_handle.write(line)
                        log_handle.flush()
                    if on_line is not None:
                        on_line(line.rstrip("\r\n"))

                return _wait_for_cancellable_process(
                    process,
                    {"stdout": process.stdout},
                    console,
                    cancellation,
                    on_cancellation,
                    consume,
                )
            except BaseException:
                if not assigned:
                    _stop_process(process)
                raise


class RunLockUnavailable(RuntimeError):
    """Raised when another protected operation owns byte zero of run.lock."""


class PendingJournalPresent(RuntimeError):
    """Raised while an unfinished protected change (a move of the backup location, say) blocks everything that takes the
    run lock."""

    # What a backup that could not start records (backup.record_start_failure).
    failure_code = "unfinished_change"


class SourceUpdateJournalPresent(PendingJournalPresent):
    """Raised until the protected source manager reconciles an interrupted update."""

    failure_code = "unfinished_folder_change"


# Whoever holds byte zero of run.lock keeps every backup and protected change from
# starting, and Windows lets any handle that can read a file lock its bytes. So
# run.lock grants access to Administrators and SYSTEM only, never to the user the
# state folder is readable by. The dashboard never opens it.
RUN_LOCK_SDDL = "O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)"
_RUN_LOCK_BUSY_ERRORS = frozenset({32, 33})  # sharing and lock violations


def is_administrator() -> bool:
    """True for an elevated administrator token or SYSTEM."""
    if os.name != "nt":
        return False
    import ctypes

    return bool(ctypes.windll.shell32.IsUserAnAdmin())


def _run_lock_sddl() -> str | None:
    """The descriptor run.lock must carry, or None when this process cannot set it.

    Every protected caller runs elevated. A disposable unelevated run (tests and
    their fixtures) could not make Administrators the owner, so it keeps the
    folder's inherited permissions.
    """
    return RUN_LOCK_SDDL if is_administrator() else None


def _sddl_owner_and_dacl(sddl: str) -> tuple[str | None, bool, tuple[str, ...]]:
    """Owner, whether the DACL is protected, and its entries in a stable order."""
    owner = re.search(r"O:(.*?)(?=[GDS]:|$)", sddl)
    dacl_start = sddl.find("D:")
    if dacl_start < 0:
        return (owner.group(1) if owner else None), False, ()
    dacl = sddl[dacl_start + 2 :]
    flags = dacl.split("(", 1)[0]
    protected = re.fullmatch(r"(?:P|AI|AR)*", flags) is not None and "P" in re.findall(
        r"P|AI|AR", flags
    )
    entries = tuple(sorted(re.findall(r"\(([^)]*)\)", dacl)))
    return (owner.group(1) if owner else None), protected, entries


def _run_lock_descriptor_matches(actual: str, expected: str) -> bool:
    actual_owner, actual_protected, actual_entries = _sddl_owner_and_dacl(actual)
    expected_owner, _expected_protected, expected_entries = _sddl_owner_and_dacl(expected)
    return (
        actual_protected
        and actual_entries == expected_entries
        and (expected_owner is None or actual_owner == expected_owner)
    )


def _run_lock_security_api():
    import ctypes
    from ctypes import wintypes
    from types import SimpleNamespace

    class SecurityAttributes(ctypes.Structure):
        _fields_ = [
            ("nLength", wintypes.DWORD),
            ("lpSecurityDescriptor", ctypes.c_void_p),
            ("bInheritHandle", wintypes.BOOL),
        ]

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel32.CreateFileW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        ctypes.POINTER(SecurityAttributes),
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    ]
    kernel32.CreateFileW.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.CloseHandle.restype = wintypes.BOOL
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]
    kernel32.LocalFree.restype = ctypes.c_void_p
    from_string = advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW
    from_string.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(wintypes.ULONG),
    ]
    from_string.restype = wintypes.BOOL
    to_string = advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW
    to_string.argtypes = [
        ctypes.c_void_p,
        wintypes.DWORD,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.LPWSTR),
        ctypes.POINTER(wintypes.ULONG),
    ]
    to_string.restype = wintypes.BOOL
    advapi32.GetSecurityInfo.argtypes = [
        wintypes.HANDLE,
        ctypes.c_int,
        wintypes.DWORD,
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(ctypes.c_void_p),
    ]
    advapi32.GetSecurityInfo.restype = wintypes.DWORD
    advapi32.SetSecurityInfo.argtypes = [
        wintypes.HANDLE,
        ctypes.c_int,
        wintypes.DWORD,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    advapi32.SetSecurityInfo.restype = wintypes.DWORD
    advapi32.GetSecurityDescriptorOwner.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(wintypes.BOOL),
    ]
    advapi32.GetSecurityDescriptorOwner.restype = wintypes.BOOL
    advapi32.GetSecurityDescriptorDacl.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(wintypes.BOOL),
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(wintypes.BOOL),
    ]
    advapi32.GetSecurityDescriptorDacl.restype = wintypes.BOOL
    return SimpleNamespace(
        ctypes=ctypes,
        wintypes=wintypes,
        SecurityAttributes=SecurityAttributes,
        kernel32=kernel32,
        advapi32=advapi32,
        from_string=from_string,
        to_string=to_string,
        invalid_handle=ctypes.c_void_p(-1).value,
    )


def _security_descriptor_from_sddl(api, sddl: str):
    descriptor = api.ctypes.c_void_p()
    if not api.from_string(sddl, 1, api.ctypes.byref(descriptor), None):
        raise api.ctypes.WinError(api.ctypes.get_last_error())
    return descriptor


def _handle_owner_and_dacl_sddl(api, handle: int) -> str:
    ctypes = api.ctypes
    descriptor = ctypes.c_void_p()
    information = 0x1 | 0x4  # OWNER and DACL
    error = api.advapi32.GetSecurityInfo(
        handle,
        1,  # SE_FILE_OBJECT
        information,
        None,
        None,
        None,
        None,
        ctypes.byref(descriptor),
    )
    if error:
        raise ctypes.WinError(error)
    try:
        text = api.wintypes.LPWSTR()
        if not api.to_string(descriptor, 1, information, ctypes.byref(text), None):
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            return text.value
        finally:
            api.kernel32.LocalFree(text)
    finally:
        api.kernel32.LocalFree(descriptor)


def _open_protected_run_lock(path: Path, sddl: str):
    """Open run.lock so that a new file has the protected descriptor from its first moment."""
    api = _run_lock_security_api()
    ctypes = api.ctypes
    descriptor = _security_descriptor_from_sddl(api, sddl)
    try:
        attributes = api.SecurityAttributes(
            ctypes.sizeof(api.SecurityAttributes), descriptor, False
        )
        access = 0x80000000 | 0x40000000 | 0x00040000  # read, write, WRITE_DAC
        if sddl.startswith("O:"):
            access |= 0x00080000  # WRITE_OWNER
        handle = api.kernel32.CreateFileW(
            str(path),
            access,
            0x1 | 0x2,  # the same read and write sharing the managers and verifiers use
            ctypes.byref(attributes),
            4,  # OPEN_ALWAYS
            0x80,  # FILE_ATTRIBUTE_NORMAL
            None,
        )
        if handle is None or handle == api.invalid_handle:
            error = ctypes.get_last_error()
            if error in _RUN_LOCK_BUSY_ERRORS:
                # A program that holds an older, user-readable run.lock open without
                # sharing blocks this open, but not a repair: changing permissions
                # needs no access to the contents. Repair it anyway, so that program
                # cannot open the file again once it lets go.
                _protect_existing_run_lock(path, sddl)
                raise RunLockUnavailable(
                    "another backup process already holds the run lock"
                )
            failure = ctypes.WinError(error)
            failure.filename = str(path)
            raise failure
    finally:
        api.kernel32.LocalFree(descriptor)
    try:
        descriptor_number = msvcrt.open_osfhandle(handle, os.O_RDWR | os.O_BINARY)
    except BaseException:
        api.kernel32.CloseHandle(handle)
        raise
    try:
        return os.fdopen(descriptor_number, "r+b", buffering=0)
    except BaseException:
        os.close(descriptor_number)
        raise


def _protect_existing_run_lock(path: Path, sddl: str) -> None:
    """Repair run.lock through a handle that can change its permissions, not its contents.

    Windows applies share modes only to access to a file's contents, so no other open
    handle can keep this one from opening. A file that is not there needs nothing: the
    next open creates it with the protected descriptor.
    """
    api = _run_lock_security_api()
    ctypes = api.ctypes
    access = 0x00020000 | 0x00040000  # READ_CONTROL, WRITE_DAC
    if sddl.startswith("O:"):
        access |= 0x00080000  # WRITE_OWNER
    handle = api.kernel32.CreateFileW(
        str(path),
        access,
        0x1 | 0x2 | 0x4,  # share read, write and delete
        None,
        3,  # OPEN_EXISTING
        0x00200000,  # FILE_FLAG_OPEN_REPARSE_POINT: never repair what a link points at
        None,
    )
    if handle is None or handle == api.invalid_handle:
        error = ctypes.get_last_error()
        if error in (2, 3):  # file or path not found
            return
        failure = ctypes.WinError(error)
        failure.filename = str(path)
        raise failure
    try:
        _protect_run_lock_handle(api, handle, path, sddl)
    finally:
        api.kernel32.CloseHandle(handle)


def _protect_run_lock(handle, path: Path, sddl: str) -> None:
    """Give an open run.lock exactly the protected descriptor, or fail closed."""
    api = _run_lock_security_api()
    _protect_run_lock_handle(api, msvcrt.get_osfhandle(handle.fileno()), path, sddl)


def _protect_run_lock_handle(api, os_handle: int, path: Path, sddl: str) -> None:
    ctypes = api.ctypes
    if _run_lock_descriptor_matches(_handle_owner_and_dacl_sddl(api, os_handle), sddl):
        return
    descriptor = _security_descriptor_from_sddl(api, sddl)
    try:
        owner = ctypes.c_void_p()
        owner_defaulted = api.wintypes.BOOL()
        if not api.advapi32.GetSecurityDescriptorOwner(
            descriptor, ctypes.byref(owner), ctypes.byref(owner_defaulted)
        ):
            raise ctypes.WinError(ctypes.get_last_error())
        dacl_present = api.wintypes.BOOL()
        dacl = ctypes.c_void_p()
        dacl_defaulted = api.wintypes.BOOL()
        if not api.advapi32.GetSecurityDescriptorDacl(
            descriptor,
            ctypes.byref(dacl_present),
            ctypes.byref(dacl),
            ctypes.byref(dacl_defaulted),
        ):
            raise ctypes.WinError(ctypes.get_last_error())
        information = 0x4 | 0x80000000  # DACL, protected from inheritance
        if owner.value:
            information |= 0x1  # OWNER
        error = api.advapi32.SetSecurityInfo(
            os_handle, 1, information, owner, None, dacl, None
        )
    finally:
        api.kernel32.LocalFree(descriptor)
    if error:
        raise RuntimeError(
            f"could not limit the run lock {path} to Administrators and SYSTEM "
            f"(Windows error {error}); an administrator can delete it so the next "
            "backup creates it again"
        ) from ctypes.WinError(error)
    actual = _handle_owner_and_dacl_sddl(api, os_handle)
    if not _run_lock_descriptor_matches(actual, sddl):
        raise RuntimeError(
            f"the run lock {path} still allows other access after its repair: {actual}"
        )


class RunLock(AbstractContextManager["RunLock"]):
    def __init__(self, path: Path):
        self.path = path
        self.handle = None

    def __enter__(self) -> "RunLock":
        self.path.parent.mkdir(parents=True, exist_ok=True)
        sddl = _run_lock_sddl()
        if sddl is None:
            self.handle = self.path.open("a+b", buffering=0)
        else:
            self.handle = _open_protected_run_lock(self.path, sddl)
        try:
            if sddl is not None:
                # An older run.lock, or one an ACL reset touched, may still be
                # readable by the user. Repair it before taking the lock, so a
                # handle that blocks the lock now cannot be opened again later.
                _protect_run_lock(self.handle, self.path, sddl)
            self.handle.seek(0, os.SEEK_END)
            if self.handle.tell() == 0:
                self.handle.write(b"\0")
            self.handle.seek(0)
            try:
                msvcrt.locking(self.handle.fileno(), msvcrt.LK_NBLCK, 1)
            except OSError as error:
                raise RunLockUnavailable(
                    "another backup process already holds the run lock"
                ) from error
        except BaseException:
            self.handle.close()
            self.handle = None
            raise
        return self

    def __exit__(self, exc_type, exc_value, traceback) -> None:
        if self.handle is not None:
            handle = self.handle
            self.handle = None
            try:
                handle.seek(0)
                msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
            finally:
                # Closing releases Windows byte locks even if seek/unlock fails.
                handle.close()


def _same_windows_path(left: Path, right: Path) -> bool:
    return ntpath.normcase(ntpath.abspath(str(left))) == ntpath.normcase(
        ntpath.abspath(str(right))
    )


def _preliminary_state_directory(config_path: Path) -> Path:
    """Choose only the lock location; authoritative config is loaded later."""
    if _same_windows_path(config_path, PROTECTED_CONFIG):
        return PROTECTED_STATE_DIRECTORY
    preliminary = json.loads(config_path.read_text(encoding="utf-8"))
    if not isinstance(preliminary, dict):
        raise ValueError("backup configuration must be one JSON object")
    state_value = preliminary.get("state_directory")
    if not isinstance(state_value, str) or not state_value:
        raise ValueError("configuration has no valid state_directory for its run lock")
    return Path(state_value).resolve(strict=False)


def state_directory_for(config_path: Path) -> Path:
    """The state folder a configuration names, also when the configuration itself can't be loaded.

    Only for recording why a run could not start: the protected configuration's state folder is fixed, so it is found
    even when the file is gone or damaged.
    """
    return _preliminary_state_directory(Path(os.path.abspath(str(config_path))))


def load_config_under_lock(
    path: Path = DEFAULT_CONFIG,
    *,
    require_repository: bool = True,
    before_lock: Callable[[], None] | None = None,
    allowed_pending_journals: frozenset[str] = frozenset(),
) -> tuple[dict[str, Any], RunLock]:
    """Acquire the shared byte lock, then load and validate current config.

    Protected scheduled runs choose the fixed ProgramData lock without reading
    configuration first. Disposable/manual configurations read only their lock
    directory before locking, then reload the full configuration and reject a
    state-directory change. Thus a process paused before Lock cannot later run
    source paths that a completed source-manager transaction replaced.
    """
    config_path = path.resolve(strict=True)
    lock_state = _preliminary_state_directory(config_path)
    if before_lock is not None:
        before_lock()
    run_lock = RunLock(lock_state / "run.lock")
    run_lock.__enter__()
    try:
        pending_journals = (
            lock_state / SOURCE_UPDATE_JOURNAL_NAME,
            lock_state / "repository-relocation.journal.json",
            lock_state / "plan-migration.journal.json",
            lock_state / "credential-rotation.journal.json",
        )
        pending_journal = next(
            (
                journal
                for journal in pending_journals
                if journal.name not in allowed_pending_journals
                and (journal.exists() or journal.is_symlink())
            ),
            None,
        )
        if pending_journal is not None:
            message = (
                f"a pending protected-operation journal ({pending_journal.name}) "
                "blocks backups until the transaction is recovered"
            )
            if pending_journal.name == SOURCE_UPDATE_JOURNAL_NAME:
                raise SourceUpdateJournalPresent(
                    "source-update recovery is pending; " + message
                )
            raise PendingJournalPresent(message)
        config = load_config(config_path, require_repository=require_repository)
        authoritative_state = Path(config["state_directory"]).resolve(strict=False)
        if not _same_windows_path(authoritative_state, lock_state):
            raise RuntimeError(
                "configuration state_directory changed while waiting for the run lock"
            )
        return config, run_lock
    except BaseException:
        run_lock.__exit__(None, None, None)
        raise


def windows_snapshot_path(path: Path) -> str:
    absolute = ntpath.abspath(str(path))
    drive, tail = ntpath.splitdrive(absolute)
    if not drive or drive.startswith("\\"):
        raise ValueError(f"unsupported canary path form: {absolute}")
    components = [part for part in tail.replace("\\", "/").split("/") if part]
    return "/" + "/".join([drive.rstrip(":"), *components])
