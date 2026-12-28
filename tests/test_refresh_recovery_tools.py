from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import unittest


PROJECT = Path(__file__).resolve().parents[1]
SOURCE = PROJECT / "src"
sys.path.insert(0, str(SOURCE))

from refresh_recovery_tools import (  # noqa: E402
    MANIFEST_NAME,
    PAYLOAD_NAMES,
    json_bytes,
    sha256_file,
    validate_bundle,
    validate_config_pair,
    validate_storage_config,
)


import refresh_recovery_tools as refresher  # noqa: E402
import restic_common  # noqa: E402


PLAN_ID = "7f51ea2a-a888-4c46-83a6-d572bf234847"


def identity_map(sources: list[str], serial: str = "2CFA222D") -> dict[str, object]:
    return {
        source: {"expected_volume_serial": serial}
        for source in sources
    }


def plan_config(
    sources: list[str],
    *,
    generation: int = 1,
    use_vss: bool = False,
) -> dict[str, object]:
    return {
        "schema_version": 1,
        "plan_id": PLAN_ID,
        "config_generation": generation,
        "repository": r"D:\Backups\Repository",
        "repository_volume_serial": "A1B2C3D4",
        "restic_executable": r"D:\Backups\RecoveryTools\restic.exe",
        "python_executable": r"C:\PortablePython\python.exe",
        "state_directory": r"C:\RecoveryState",
        "secret_file": r"C:\RecoveryState\repository-password.dpapi.json",
        "recovery_key_file": r"F:\Offline\RecoveryKey.txt",
        "exclude_file": r"C:\RecoveryState\excludes.txt",
        "canary_file": r"C:\RecoveryState\backup-canary.txt",
        "recovery_tools_directory": r"D:\Backups\RecoveryTools",
        "hostname": "EXAMPLE-PC",
        "scheduled_tag": "scheduled",
        "minimum_free_gib": 50,
        "cloud_placeholder_policy": "strict",
        "source_identities": identity_map(sources),
        "use_vss": use_vss,
        "sources": sources,
    }


def create_bundle(bundle: Path, config: dict[str, object]) -> None:
    bundle.mkdir()
    for name in PAYLOAD_NAMES:
        if name == "backup-config.json":
            (bundle / name).write_bytes(json_bytes(config))
        else:
            (bundle / name).write_bytes(f"test payload: {name}\n".encode())
    manifest = {
        "schema_version": 1,
        "created_utc": "2026-01-01T00:00:00Z",
        "repository": config["repository"],
        "files": [
            {
                "name": name,
                "bytes": (bundle / name).stat().st_size,
                "sha256": sha256_file(bundle / name),
            }
            for name in PAYLOAD_NAMES
        ],
        "note": "The repository password is intentionally not stored in this bundle.",
        "standalone_marker": {"keep": True},
    }
    (bundle / MANIFEST_NAME).write_bytes(json_bytes(manifest))


class RecoveryRefreshTests(unittest.TestCase):
    def test_storage_config_rejects_nested_state_and_recovery_roles(self) -> None:
        config = plan_config([r"E:\Projects"])
        config["state_directory"] = r"C:\ProgramData\ResticBackuper"
        config["recovery_tools_directory"] = (
            r"C:\ProgramData\ResticBackuper\RecoveryTools"
        )
        with self.assertRaisesRegex(RuntimeError, "protected roles overlap"):
            validate_storage_config(config, "test")

    def test_drivefs_bundle_rejects_recovery_material_inside_my_drive(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory(prefix="recovery-refresh-drivefs-bad-") as root_text:
            bundle = Path(root_text) / "RecoveryTools"
            recovery_config = plan_config([r"E:\Projects"])
            recovery_config.update(
                {
                    "repository": r"G:\My Drive\ResticBackups\Personal",
                    "repository_storage_mode": "google_drivefs_stream",
                    "drivefs_my_drive_root": r"G:\My Drive",
                    "drivefs_cache_directory": (
                        r"C:\Users\you\AppData\Local\Google\DriveFS"
                    ),
                    "recovery_tools_directory": r"G:\My Drive\ResticBackups\RecoveryTools",
                }
            )
            create_bundle(bundle, recovery_config)

            with self.assertRaisesRegex(
                RuntimeError,
                "recovery_tools_directory must remain outside",
            ):
                validate_bundle(bundle)

    def test_rejects_generation_rollback_duplicate_or_nested_roots(self) -> None:
        recovery_config = plan_config([r"E:\Projects"], generation=2)

        rollback = plan_config([r"E:\Projects"], generation=1)
        with self.assertRaisesRegex(RuntimeError, "roll back"):
            validate_config_pair(rollback, recovery_config)

        for sources in (
            [r"E:\Projects", r"e:\PROJECTS"],
            [r"E:\Projects", r"E:\Projects\project"],
        ):
            invalid = plan_config(sources, generation=2)
            with self.assertRaisesRegex(RuntimeError, "duplicate|nested"):
                validate_config_pair(invalid, recovery_config)


class RepositoryAccessTests(unittest.TestCase):
    """Whether the backups have a password (repository_access): carried by the bundle, never silently changed."""

    UNSUPPORTED = ("No_Password", "PASSWORD", "", None, 5, True, ["no_password"], {"mode": "no_password"})

    def config_with(self, access: object = None, **changes: object) -> dict[str, object]:
        config = plan_config([r"E:\Projects"], **changes)
        if access is not None:
            config["repository_access"] = access
        return config

    def make_bundle(self, root: Path, config: dict[str, object], manifest_access: object = None) -> Path:
        bundle = root / "RecoveryTools"
        create_bundle(bundle, config)
        if manifest_access is not None:
            manifest = json.loads((bundle / MANIFEST_NAME).read_text(encoding="utf-8"))
            manifest["repository_access"] = manifest_access
            (bundle / MANIFEST_NAME).write_bytes(json_bytes(manifest))
        return bundle

    def test_the_rule_is_the_one_restic_common_has(self) -> None:
        self.assertEqual(restic_common.REPOSITORY_ACCESS_VALUES, refresher.REPOSITORY_ACCESS_VALUES)
        self.assertEqual(restic_common.DEFAULT_REPOSITORY_ACCESS, refresher.DEFAULT_REPOSITORY_ACCESS)
        for config in ({}, {"repository_access": "password"}, {"repository_access": "no_password"}):
            with self.subTest(config=config):
                self.assertEqual(restic_common.repository_access(config), refresher.repository_access(config))
        for value in self.UNSUPPORTED:
            with self.subTest(value=value):
                with self.assertRaises(ValueError) as ours:
                    refresher.repository_access({"repository_access": value})
                with self.assertRaises(ValueError) as theirs:
                    restic_common.repository_access({"repository_access": value})
                self.assertEqual("unsupported repository_access", str(ours.exception))
                self.assertEqual(str(theirs.exception), str(ours.exception))

    def test_a_difference_between_the_live_configuration_and_the_bundle_is_refused(self) -> None:
        cases = (
            ("no_password", None),
            (None, "no_password"),
            ("password", "no_password"),
            ("no_password", "password"),
        )
        for live, recorded in cases:
            with self.subTest(live=live, bundle=recorded):
                with self.assertRaisesRegex(RuntimeError, "different repository_access"):
                    validate_config_pair(self.config_with(live, generation=2, use_vss=True), self.config_with(recorded))

    def test_a_missing_key_and_the_word_password_are_the_same_mode(self) -> None:
        for live, recorded in ((None, "password"), ("password", None)):
            with self.subTest(live=live, bundle=recorded):
                validate_config_pair(self.config_with(live, generation=2), self.config_with(recorded))

    def test_an_unsupported_value_is_refused_on_either_side(self) -> None:
        for value in self.UNSUPPORTED:
            for side in ("live", "bundle"):
                with self.subTest(value=value, side=side):
                    live_config = self.config_with(generation=2)
                    bundle_config = self.config_with()
                    (live_config if side == "live" else bundle_config)["repository_access"] = value
                    with self.assertRaisesRegex(RuntimeError, "repository_access is invalid"):
                        validate_config_pair(live_config, bundle_config)

    def test_a_manifest_that_disagrees_with_its_configuration_is_not_a_valid_bundle(self) -> None:
        cases = (
            ("the configuration has none, the manifest says no_password", None, "no_password"),
            ("the configuration says password, the manifest says no_password", "password", "no_password"),
            ("the configuration says no_password, the manifest has none", "no_password", None),
            ("the configuration says no_password, the manifest says password", "no_password", "password"),
        )
        for label, configured, recorded in cases:
            with self.subTest(label):
                with tempfile.TemporaryDirectory(prefix="recovery-refresh-access-bundle-") as root_text:
                    bundle = self.make_bundle(Path(root_text), self.config_with(configured), manifest_access=recorded)
                    with self.assertRaisesRegex(RuntimeError, "recovery manifest and configuration repository_access mismatch"):
                        validate_bundle(bundle)

    def test_an_unsupported_manifest_value_is_not_a_valid_bundle(self) -> None:
        for value in self.UNSUPPORTED:
            if value is None:
                continue  # the helper leaves the key out for None
            with self.subTest(value=value):
                with tempfile.TemporaryDirectory(prefix="recovery-refresh-access-manifest-bad-") as root_text:
                    bundle = self.make_bundle(Path(root_text), self.config_with(), manifest_access=value)
                    with self.assertRaisesRegex(RuntimeError, "recovery manifest repository_access is invalid"):
                        validate_bundle(bundle)

    def test_bundles_that_agree_on_either_mode_are_valid(self) -> None:
        for access in (None, "password", "no_password"):
            with self.subTest(access=access):
                with tempfile.TemporaryDirectory(prefix="recovery-refresh-access-valid-") as root_text:
                    bundle = self.make_bundle(Path(root_text), self.config_with(access), manifest_access=access)
                    validate_bundle(bundle)


if __name__ == "__main__":
    unittest.main()
