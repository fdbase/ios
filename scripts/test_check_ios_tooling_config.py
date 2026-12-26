#!/usr/bin/env python3
"""Unit tests for scripts/check-ios-tooling-config.py (stdlib only)."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import shutil
import tempfile
import unittest

SCRIPT_PATH = Path(__file__).resolve().parent / "check-ios-tooling-config.py"
REPO_ROOT = SCRIPT_PATH.parent.parent

SPEC = importlib.util.spec_from_file_location("check_ios_tooling_config", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
CHECKER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECKER)


def _clone_minimal_repo(dst: Path) -> None:
    """Copy only the files inspected by check-ios-tooling-config.py into a temp dir."""
    rel_files = (
        "VERSION",
        "Package.swift",
        "project.yml",
        ".swiftformat",
        ".swiftlint.yml",
        "App/FDBaseApp.swift",
        "App/Resources/Info.plist",
        "App/Resources/PrivacyInfo.xcprivacy",
        "UITests/FDBaseUITests.swift",
        "FDBase.xcodeproj/project.pbxproj",
    )
    for rel in rel_files:
        src_file = REPO_ROOT / rel
        dst_file = dst / rel
        dst_file.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_file, dst_file)

    assets_dst = dst / "App" / "Resources" / "Assets.xcassets"
    assets_dst.mkdir(parents=True, exist_ok=True)


class TestCheckIOSToolingConfig(unittest.TestCase):
    def test_repo_tooling_configs_pass(self) -> None:
        rc = CHECKER.main(["--repo-root", str(REPO_ROOT)])
        self.assertEqual(rc, 0)

    def test_yaml_parser_rejects_tabs(self) -> None:
        with self.assertRaises(CHECKER.SimpleYAMLParseError):
            CHECKER.parse_simple_yaml("name: FDBase\n\tinvalid: true\n")

    def test_version_drift_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _clone_minimal_repo(root)
            (root / "VERSION").write_text("9.9.9\n", encoding="utf-8")
            errors: list[str] = []
            CHECKER.check_project_yml(root, errors)
            self.assertTrue(any("MARKETING_VERSION" in e for e in errors), errors)

    def test_missing_app_shell_dependency_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _clone_minimal_repo(root)
            proj = root / "project.yml"
            proj.write_text(
                proj.read_text(encoding="utf-8").replace("product: FDBAppShell", "product: FDBCore"),
                encoding="utf-8",
            )
            errors: list[str] = []
            CHECKER.check_project_yml(root, errors)
            self.assertTrue(any("FDBAppShell" in e for e in errors), errors)

    def test_missing_warnings_as_errors_and_release_lto_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _clone_minimal_repo(root)
            proj = root / "project.yml"
            mutated = (
                proj.read_text(encoding="utf-8")
                .replace("SWIFT_TREAT_WARNINGS_AS_ERRORS: YES", "SWIFT_TREAT_WARNINGS_AS_ERRORS: NO")
                .replace("LLVM_LTO: YES_THIN", "LLVM_LTO: NO")
                .replace("DEAD_CODE_STRIPPING: YES", "DEAD_CODE_STRIPPING: NO")
            )
            proj.write_text(mutated, encoding="utf-8")
            errors: list[str] = []
            CHECKER.check_project_yml(root, errors)
            self.assertTrue(any("SWIFT_TREAT_WARNINGS_AS_ERRORS" in e for e in errors), errors)
            self.assertTrue(any("LLVM_LTO" in e for e in errors), errors)
            self.assertTrue(any("DEAD_CODE_STRIPPING" in e for e in errors), errors)

    def test_missing_info_plist_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _clone_minimal_repo(root)
            (root / "App" / "Resources" / "Info.plist").unlink()
            errors: list[str] = []
            CHECKER.check_project_yml(root, errors)
            self.assertTrue(any("Info.plist" in e for e in errors), errors)

    def test_swiftformat_missing_generated_exclude_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _clone_minimal_repo(root)
            fmt = root / ".swiftformat"
            fmt.write_text(
                fmt.read_text(encoding="utf-8").replace("Sources/ToneUI/Generated,", ""),
                encoding="utf-8",
            )
            errors: list[str] = []
            CHECKER.check_swiftformat(root, errors)
            self.assertTrue(any("Sources/ToneUI/Generated" in e for e in errors), errors)

    def test_swiftlint_missing_generated_exclude_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _clone_minimal_repo(root)
            lint = root / ".swiftlint.yml"
            lint.write_text(
                lint.read_text(encoding="utf-8").replace("  - contracts/generated\n", ""),
                encoding="utf-8",
            )
            errors: list[str] = []
            CHECKER.check_swiftlint(root, errors)
            self.assertTrue(any("contracts/generated" in e for e in errors), errors)

    def test_swiftlint_missing_redline_rule_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _clone_minimal_repo(root)
            lint = root / ".swiftlint.yml"
            mutated = lint.read_text(encoding="utf-8").replace(
                "force_unwrapping: error", "force_unwrapping: warning"
            )
            lint.write_text(mutated, encoding="utf-8")
            errors: list[str] = []
            CHECKER.check_swiftlint(root, errors)
            self.assertTrue(any("force_unwrapping" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()
