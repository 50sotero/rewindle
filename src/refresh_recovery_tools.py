"""Validate the standalone recovery folder and the configurations it has to agree with.

Setup and Change location write the folder. Recovery readiness uses these checks to say whether it is complete, unaltered
and about the same backups as the protected configuration. Nothing here writes, and Restic is never invoked.
"""

from __future__ import annotations

import hashlib
import json
import ntpath
import os
from pathlib import Path
import re
from typing import Any, Mapping
import uuid


PAYLOAD_NAMES = (
    "restic.exe",
    "restore.py",
    "secret_store.py",
    "backup-config.json",
    "RECOVERY.md",
    "restic-release.json",
)
MANIFEST_NAME = "recovery-manifest.json"
EXPECTED_ENTRIES = frozenset((*PAYLOAD_NAMES, MANIFEST_NAME))
MAX_CONFIG_GENERATION = 2**63 - 1
LOCAL_NTFS_MODE = "local_ntfs"
GOOGLE_DRIVEFS_MODE = "google_drivefs_stream"
STORAGE_MODES = frozenset({LOCAL_NTFS_MODE, GOOGLE_DRIVEFS_MODE})
# How Restic opens the backups ("repository_access"): the same values and default as restic_common, of which this is a
# copy. The live configuration and the recovery folder must always agree, and a difference is refused.
REPOSITORY_ACCESS_VALUES = ("password", "no_password")
DEFAULT_REPOSITORY_ACCESS = "password"
EXPECTED_DRIVEFS_MY_DRIVE_ROOT = r"G:\My Drive"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def is_reparse(path: Path) -> bool:
    return path.is_symlink() or (
        hasattr(os.path, "isjunction") and os.path.isjunction(path)
    )


def require_normal_file(path: Path) -> None:
    if not path.is_file() or is_reparse(path):
        raise RuntimeError(f"expected a regular non-reparse file: {path}")


def load_json(path: Path) -> dict[str, Any]:
    require_normal_file(path)
    value = json.loads(path.read_text(encoding="utf-8-sig"))
    if not isinstance(value, dict):
        raise RuntimeError(f"expected a JSON object: {path}")
    return value


def json_bytes(value: dict[str, Any]) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode("utf-8")


def canonical_source(value: str) -> str:
    if value.startswith("\\\\") or not ntpath.isabs(value):
        raise RuntimeError(f"source is not an absolute local path: {value}")
    drive, _ = ntpath.splitdrive(value)
    if len(drive) != 2 or drive[1] != ":":
        raise RuntimeError(f"source is not a drive-letter path: {value}")
    return ntpath.normcase(ntpath.normpath(value))


def is_within(candidate: str, parent: str) -> bool:
    normalized_candidate = canonical_source(candidate)
    normalized_parent = canonical_source(parent)
    return normalized_candidate == normalized_parent or normalized_candidate.startswith(
        normalized_parent.rstrip("\\") + "\\"
    )


def repository_access(config: Mapping[str, Any]) -> str:
    """The rule of restic_common.repository_access: "password" (also when the key is absent) or "no_password"."""
    value = config.get("repository_access", DEFAULT_REPOSITORY_ACCESS)
    if not isinstance(value, str) or value not in REPOSITORY_ACCESS_VALUES:
        raise ValueError("unsupported repository_access")
    return value


def validate_access_config(config: Mapping[str, Any], label: str) -> str:
    try:
        return repository_access(config)
    except ValueError as error:
        raise RuntimeError(f"{label} repository_access is invalid") from error


def validate_storage_config(config: dict[str, Any], label: str) -> dict[str, str | None]:
    repository = config.get("repository")
    if not isinstance(repository, str) or not repository.strip():
        raise RuntimeError(f"{label} repository path is invalid")
    canonical_repository = canonical_source(repository)
    serial = config.get("repository_volume_serial")
    if not isinstance(serial, str) or not re.fullmatch(r"[0-9A-Fa-f]{8}", serial):
        raise RuntimeError(f"{label} repository_volume_serial is invalid")
    role_paths = {"repository": canonical_repository}
    for name in ("state_directory", "recovery_tools_directory"):
        value = config.get(name)
        if not isinstance(value, str) or not value.strip():
            raise RuntimeError(f"{label} configuration is missing {name}")
        role_paths[name] = canonical_source(value)
    role_items = list(role_paths.items())
    for index, (name, path) in enumerate(role_items):
        for other_name, other_path in role_items[:index]:
            if is_within(path, other_path) or is_within(other_path, path):
                raise RuntimeError(
                    f"{label} protected roles overlap: {other_name} and {name}"
                )

    mode = config.get("repository_storage_mode", LOCAL_NTFS_MODE)
    if not isinstance(mode, str) or mode not in STORAGE_MODES:
        raise RuntimeError(f"{label} repository_storage_mode is invalid")
    # As restic_common.repository_storage_mode: only Google Drive's My Drive folder needs the Google Drive mode, not
    # every drive that happens to be lettered G:.
    if mode != GOOGLE_DRIVEFS_MODE and is_within(
        canonical_repository, EXPECTED_DRIVEFS_MY_DRIVE_ROOT
    ):
        raise RuntimeError(
            rf"{label} repository in G:\My Drive requires google_drivefs_stream"
        )

    root = config.get("drivefs_my_drive_root")
    legacy_root = config.get("repository_drivefs_root")
    cache = config.get("drivefs_cache_directory")
    if mode == LOCAL_NTFS_MODE:
        if root is not None or legacy_root is not None or cache is not None:
            raise RuntimeError(
                f"{label} local_ntfs configuration contains DriveFS bindings"
            )
        return {"mode": mode, "root": None, "cache": None}

    if root is None:
        root = legacy_root
    elif (
        legacy_root is not None
        and isinstance(root, str)
        and isinstance(legacy_root, str)
        and canonical_source(root) != canonical_source(legacy_root)
    ):
        raise RuntimeError(
            f"{label} drivefs_my_drive_root conflicts with its legacy alias"
        )
    if not isinstance(root, str) or not root.strip():
        raise RuntimeError(f"{label} drivefs_my_drive_root is invalid")
    if cache is None and legacy_root is not None:
        local_app_data = os.environ.get("LOCALAPPDATA")
        if local_app_data:
            cache = str(Path(local_app_data) / "Google" / "DriveFS")
    if not isinstance(cache, str) or not cache.strip():
        raise RuntimeError(f"{label} drivefs_cache_directory is invalid")
    canonical_root = canonical_source(root)
    canonical_cache = canonical_source(cache)
    if canonical_root != canonical_source(EXPECTED_DRIVEFS_MY_DRIVE_ROOT):
        raise RuntimeError(
            f"{label} DriveFS root must be {EXPECTED_DRIVEFS_MY_DRIVE_ROOT}"
        )
    if canonical_repository == canonical_root or not is_within(
        canonical_repository, canonical_root
    ):
        raise RuntimeError(
            f"{label} DriveFS repository must be strictly beneath My Drive"
        )
    if is_within(canonical_cache, canonical_root):
        raise RuntimeError(
            f"{label} drivefs_cache_directory must remain outside Google DriveFS"
        )
    for name in (
        "state_directory",
        "secret_file",
        "recovery_key_file",
        "recovery_tools_directory",
        "restic_executable",
        "python_executable",
        "exclude_file",
    ):
        value = config.get(name)
        if not isinstance(value, str) or not value.strip():
            raise RuntimeError(f"{label} configuration is missing {name}")
        if is_within(value, canonical_root):
            raise RuntimeError(f"{label} {name} must remain outside Google DriveFS")
    return {"mode": mode, "root": canonical_root, "cache": canonical_cache}


def validate_plan_config(config: dict[str, Any], label: str) -> list[str]:
    if config.get("schema_version") != 1:
        raise RuntimeError(f"{label} configuration schema is invalid")
    plan_id = config.get("plan_id")
    try:
        canonical_plan_id = str(uuid.UUID(plan_id)) if isinstance(plan_id, str) else ""
    except ValueError as error:
        raise RuntimeError(f"{label} plan_id is invalid") from error
    if plan_id != canonical_plan_id:
        raise RuntimeError(f"{label} plan_id is not a canonical lowercase UUID")
    generation = config.get("config_generation")
    if (
        isinstance(generation, bool)
        or not isinstance(generation, int)
        or generation <= 0
        or generation > MAX_CONFIG_GENERATION
    ):
        raise RuntimeError(f"{label} config_generation is invalid")
    if config.get("cloud_placeholder_policy") not in {"strict", "allow"}:
        raise RuntimeError(f"{label} cloud_placeholder_policy is invalid")
    validate_storage_config(config, label)
    validate_access_config(config, label)

    sources = config.get("sources")
    if not isinstance(sources, list) or not sources or not all(
        isinstance(item, str) and bool(item.strip()) for item in sources
    ):
        raise RuntimeError(f"{label} configuration has an invalid sources list")
    normalized: list[str] = []
    for item in sources:
        canonical = canonical_source(item)
        if canonical in normalized:
            raise RuntimeError(f"{label} configuration contains a duplicate root: {item}")
        for existing in normalized:
            if canonical.startswith(existing.rstrip("\\") + "\\") or existing.startswith(
                canonical.rstrip("\\") + "\\"
            ):
                raise RuntimeError(f"{label} configuration contains nested roots")
        normalized.append(canonical)

    identities = config.get("source_identities")
    if not isinstance(identities, dict):
        raise RuntimeError(f"{label} source_identities is invalid")
    normalized_identities: dict[str, str] = {}
    for source, identity in identities.items():
        if not isinstance(source, str) or not isinstance(identity, dict):
            raise RuntimeError(f"{label} source_identities contains an invalid entry")
        canonical = canonical_source(source)
        serial = identity.get("expected_volume_serial")
        if canonical in normalized_identities or not isinstance(serial, str) or not re.fullmatch(
            r"[0-9A-Fa-f]{8}", serial
        ):
            raise RuntimeError(f"{label} source_identities contains an invalid entry")
        normalized_identities[canonical] = serial.upper()
    if set(normalized_identities) != set(normalized):
        raise RuntimeError(f"{label} source_identities does not exactly match sources")

    use_vss = config.get("use_vss")
    if not isinstance(use_vss, bool):
        raise RuntimeError(f"{label} configuration use_vss must be a Boolean")
    topology = config.get("topology_paths", {})
    if not isinstance(topology, dict) or any(
        not isinstance(key, str)
        or not key.strip()
        or not isinstance(value, str)
        or not value.strip()
        for key, value in topology.items()
    ):
        raise RuntimeError(f"{label} topology_paths is invalid")
    return list(sources)


def validate_config_pair(
    source: dict[str, Any], recovery: dict[str, Any]
) -> tuple[list[str], bool]:
    sources = validate_plan_config(source, "source")
    validate_plan_config(recovery, "recovery")
    source_storage = validate_storage_config(source, "source")
    recovery_storage = validate_storage_config(recovery, "recovery")
    if source.get("repository") != recovery.get("repository"):
        raise RuntimeError("source and recovery configurations name different repositories")
    if source.get("repository_volume_serial") != recovery.get(
        "repository_volume_serial"
    ):
        raise RuntimeError("source and recovery configurations name different volumes")
    if source["plan_id"] != recovery["plan_id"]:
        raise RuntimeError("source and recovery configurations name different backup plans")
    if source_storage != recovery_storage:
        raise RuntimeError(
            "source and recovery configurations have different repository storage bindings"
        )
    # Compared as normalised values (absent == "password").
    if validate_access_config(source, "source") != validate_access_config(recovery, "recovery"):
        raise RuntimeError(
            "source and recovery configurations have different repository_access"
        )
    if source["config_generation"] < recovery["config_generation"]:
        raise RuntimeError("source configuration would roll back the recovery generation")
    return sources, bool(source["use_vss"])


def validate_bundle(directory: Path) -> dict[str, Any]:
    if not directory.is_dir() or is_reparse(directory):
        raise RuntimeError(f"recovery directory is not a normal directory: {directory}")
    entries = {item.name for item in directory.iterdir()}
    if entries != EXPECTED_ENTRIES:
        missing = sorted(EXPECTED_ENTRIES - entries)
        unexpected = sorted(entries - EXPECTED_ENTRIES)
        raise RuntimeError(
            f"recovery entry mismatch; missing={missing}, unexpected={unexpected}"
        )
    for name in EXPECTED_ENTRIES:
        require_normal_file(directory / name)

    manifest = load_json(directory / MANIFEST_NAME)
    if manifest.get("schema_version") != 1:
        raise RuntimeError("recovery manifest schema is invalid")
    rows = manifest.get("files")
    if not isinstance(rows, list):
        raise RuntimeError("recovery manifest files list is invalid")
    names = [row.get("name") for row in rows if isinstance(row, dict)]
    if len(rows) != len(PAYLOAD_NAMES) or set(names) != set(PAYLOAD_NAMES):
        raise RuntimeError("recovery manifest payload set is invalid")
    if len(names) != len(set(names)):
        raise RuntimeError("recovery manifest contains duplicate payload names")
    for row in rows:
        name = row.get("name")
        digest = row.get("sha256")
        path = directory / name
        if (
            not isinstance(row.get("bytes"), int)
            or isinstance(row.get("bytes"), bool)
            or not isinstance(digest, str)
            or not re.fullmatch(r"[0-9a-f]{64}", digest)
            or row["bytes"] != path.stat().st_size
            or digest != sha256_file(path)
        ):
            raise RuntimeError(f"recovery manifest mismatch: {name}")
    config = load_json(directory / "backup-config.json")
    if manifest.get("repository") != config.get("repository"):
        raise RuntimeError("recovery manifest and configuration repository mismatch")
    storage = validate_storage_config(config, "recovery")
    configured_access = validate_access_config(config, "recovery")
    if validate_access_config(manifest, "recovery manifest") != configured_access:
        raise RuntimeError("recovery manifest and configuration repository_access mismatch")
    manifest_mode = manifest.get("repository_storage_mode")
    if manifest_mode is not None and manifest_mode != storage["mode"]:
        raise RuntimeError(
            "recovery manifest and configuration storage modes mismatch"
        )
    if storage["mode"] == GOOGLE_DRIVEFS_MODE:
        for name, expected in (
            ("drivefs_my_drive_root", config.get("drivefs_my_drive_root")),
            ("drivefs_cache_directory", config.get("drivefs_cache_directory")),
        ):
            actual = manifest.get(name)
            if actual is not None and (
                not isinstance(actual, str)
                or not isinstance(expected, str)
                or canonical_source(actual) != canonical_source(expected)
            ):
                raise RuntimeError(
                    f"recovery manifest and configuration {name} mismatch"
                )
    return {"manifest": manifest, "config": config}
