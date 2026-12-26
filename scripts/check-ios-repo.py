#!/usr/bin/env python3
"""FDBase iOS standalone repository hygiene, contract lock, constitution & CI gate (stdlib only).

Enforces:
  1. Governance docs: AGENTS.md budget (<= 75 lines / <= 8192 bytes), required core
     files present, no nested ios/ or android/ folders, and valid relative Markdown links
     across README.md, AGENTS.md, and docs/**.
  2. Standalone contracts & upstream SSOT lock:
     - Valid JSON in contracts/tone-tokens.json, contracts/tone-ir-golden.json (14 blocks +
       9 charts), and contracts/diagnostics-redaction-golden.json (8 vectors).
     - Valid contracts/upstream-lock.json pinning fdbase/fdbase 40-char commit SHA with
       exact SHA-256 checksum verification for every locked contract file.
  3. Deterministic Swift token codegen parity: runs scripts/generate-tone-tokens.py --check.
  4. iOS Engineering Constitution, Swift 6 DAG & TONE-IOS-001..012 static rules:
     runs scripts/check-ios-constitution.py.
  5. Workflow & supply-chain security: 100% 40-char lowercase SHA-pinned GitHub Actions
     in .github/workflows/*.yml and valid YAML (enforced when --require-yaml is passed).
  6. Public-repo sanitization: zero workstation home paths and zero private keys /
     high-confidence secret tokens across all tracked/untracked non-ignored text files.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Any
from urllib.parse import unquote, urlsplit

MAX_AGENTS_LINES = 75
MAX_AGENTS_BYTES = 8192

REQUIRED_FILES = (
    "README.md",
    "AGENTS.md",
    "VERSION",
    "LICENSE",
    "COMMERCIAL_LICENSE.md",
    "NOTICE",
    "TRADEMARK.md",
    "Package.swift",
    "FDBase.xcodeproj/project.pbxproj",
    "docs/IOS_CONSTITUTION.md",
    "docs/MOBILE_ARCHITECTURE.md",
    "docs/TONE_UI_MOBILE_SPEC.md",
    "contracts/tone-tokens.json",
    "contracts/tone-ir-golden.json",
    "contracts/diagnostics-redaction-golden.json",
    "contracts/upstream-lock.json",
    "contracts/upstream-openapi-paths.json",
    "contracts/generated/ToneTokens.swift",
    "Sources/ToneUI/Generated/ToneTokens.swift",
)

LOCKED_CONTRACT_FILES = (
    "contracts/tone-tokens.json",
    "contracts/tone-ir-golden.json",
    "contracts/diagnostics-redaction-golden.json",
)

CANONICAL_TONE_BLOCK_KINDS = frozenset({
    "AppPage",
    "SplitMasterDetail",
    "TabsContainer",
    "PropertyDrawer",
    "MetricStrip",
    "ChartBlock",
    "DataGridBlock",
    "KanbanBlock",
    "FilterBarBlock",
    "FormBlock",
    "DiffReviewBlock",
    "ApprovalActionCard",
    "ExportDocButton",
    "RunAgentButton",
})

CANONICAL_TONE_CHART_KINDS = frozenset({
    "LineArea",
    "Bar",
    "Combo",
    "Donut",
    "Funnel",
    "Heatmap",
    "MatrixHeatmap",
    "RadialGauge",
    "BreakdownBar",
})

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")

# Dynamically built patterns so this script does not match its own source code.
LOCAL_HOME_PATH_RE = re.compile(
    r"(?:"
    + r"/Users"
    + r"/[A-Za-z0-9._-]{2,}/"
    + r"|"
    + r"/home"
    + r"/(?!runner/)[A-Za-z0-9._-]{2,}/"
    + r"|(?<![A-Za-z0-9_])"
    + r"C:\\Users"
    + r"\\[A-Za-z0-9._-]{2,}\\"
    + r")"
)
PRIVATE_KEY_RE = re.compile(
    r"-----BEGIN " + r"(?:RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----"
)
SECRET_TOKEN_RE = re.compile(
    r"\b(?:"
    + r"ghp" + r"_[A-Za-z0-9]{20,}"
    + r"|" + r"github_pat" + r"_[A-Za-z0-9_]{20,}"
    + r"|" + r"gho" + r"_[A-Za-z0-9]{20,}"
    + r"|" + r"AKIA" + r"[0-9A-Z]{16}"
    + r"|" + r"sk" + r"-(?!ant-xxx|proj-xxx|live-xxx|test-xxx)[A-Za-z0-9]{28,}"
    + r")\b"
)

BINARY_SUFFIXES = {
    ".png", ".icns", ".ico", ".jpg", ".jpeg", ".gif", ".webp",
    ".woff", ".woff2", ".ttf", ".otf", ".zip", ".gz", ".tar",
    ".ipa", ".dylib", ".bin",
}

SANITIZATION_ALLOWLIST = frozenset({
    # Intentional cross-platform redaction golden test vectors (ADR-0009)
    "contracts/diagnostics-redaction-golden.json",
})

USES_LINE_RE = re.compile(r"^\s*(?:-\s*)?uses\s*:\s*([^\s#]+)")
SHA_PIN_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_./-]+)?@[0-9a-f]{40}$")
FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})")
INLINE_CODE_RE = re.compile(r"`[^`\n]*`")
MD_LINK_RE = re.compile(r"!?\[[^\]]*\]\(\s*(?:<([^>\n]+)>|([^\s)\n]+))(?:\s+[\"'][^\"']*[\"'])?\s*\)")


def check_layout_and_agents(repo_root: Path, errors: list[str]) -> None:
    for forbidden_dir in ("android", "ios", "shared"):
        if (repo_root / forbidden_dir).exists():
            errors.append(f"Standalone fdbase/ios repo must not contain top-level '{forbidden_dir}/'")

    missing = [rel for rel in REQUIRED_FILES if not (repo_root / rel).is_file()]
    if missing:
        for rel in missing:
            errors.append(f"Missing required repository file: {rel}")
    else:
        print(f"PASS: all {len(REQUIRED_FILES)} required standalone iOS files present")

    agents = repo_root / "AGENTS.md"
    if agents.is_file():
        raw = agents.read_bytes()
        lines = raw.decode("utf-8").splitlines()
        if len(lines) > MAX_AGENTS_LINES:
            errors.append(f"AGENTS.md exceeds line budget: {len(lines)} > {MAX_AGENTS_LINES}")
        if len(raw) > MAX_AGENTS_BYTES:
            errors.append(f"AGENTS.md exceeds byte budget: {len(raw)} > {MAX_AGENTS_BYTES}")
        if len(lines) <= MAX_AGENTS_LINES and len(raw) <= MAX_AGENTS_BYTES:
            print(f"PASS: AGENTS.md budget ({len(lines)}/{MAX_AGENTS_LINES} lines, {len(raw)}/{MAX_AGENTS_BYTES} bytes)")

    check_version_parity(repo_root, errors)


def check_version_parity(repo_root: Path, errors: list[str]) -> None:
    version_file = repo_root / "VERSION"
    pbxproj_file = repo_root / "FDBase.xcodeproj" / "project.pbxproj"
    fdb_version_file = repo_root / "Sources" / "FDBCore" / "Models" / "FDBVersion.swift"
    if not version_file.is_file() or not pbxproj_file.is_file():
        return

    canonical_version = version_file.read_text(encoding="utf-8").strip()
    if not re.match(r"^\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?$", canonical_version):
        errors.append(f"VERSION must contain a valid semantic version (got: {canonical_version!r})")
        return

    pbx_text = pbxproj_file.read_text(encoding="utf-8")
    marketing_versions = re.findall(r"MARKETING_VERSION\s*=\s*([^;\s]+)\s*;", pbx_text)
    if not marketing_versions:
        errors.append("FDBase.xcodeproj/project.pbxproj missing MARKETING_VERSION setting")
    else:
        drifted = sorted({v for v in marketing_versions if v != canonical_version})
        if drifted:
            errors.append(
                f"Version drift: VERSION is {canonical_version!r} but project.pbxproj has MARKETING_VERSION {drifted}"
            )

    if not fdb_version_file.is_file():
        errors.append("Missing Sources/FDBCore/Models/FDBVersion.swift single version SSOT")
    else:
        swift_ver_text = fdb_version_file.read_text(encoding="utf-8")
        m = re.search(r'public\s+static\s+let\s+current\s*=\s*"([^"]+)"', swift_ver_text)
        if not m or m.group(1) != canonical_version:
            found = m.group(1) if m else None
            errors.append(
                f"Version drift: VERSION is {canonical_version!r} but FDBVersion.current is {found!r}"
            )

    if not any("Version drift" in e or "FDBVersion" in e for e in errors):
        print(f"PASS: VERSION ({canonical_version}) synced across project.pbxproj & FDBVersion.current")


def check_markdown_links(repo_root: Path, errors: list[str]) -> None:
    md_files: list[Path] = []
    for root_name in ("README.md", "AGENTS.md"):
        p = repo_root / root_name
        if p.is_file():
            md_files.append(p)
    docs_dir = repo_root / "docs"
    if docs_dir.is_dir():
        md_files.extend(sorted(docs_dir.rglob("*.md")))

    checked_links = 0
    for md_path in md_files:
        rel_doc = md_path.relative_to(repo_root).as_posix()
        in_fence = False
        fence_char = ""
        for lineno, line in enumerate(md_path.read_text(encoding="utf-8").splitlines(), 1):
            fm = FENCE_RE.match(line)
            if fm:
                token = fm.group(1)
                if not in_fence:
                    in_fence = True
                    fence_char = token[0]
                elif token[0] == fence_char:
                    in_fence = False
                continue
            if in_fence:
                continue
            scrubbed = INLINE_CODE_RE.sub("", line)
            for lm in MD_LINK_RE.finditer(scrubbed):
                target = (lm.group(1) or lm.group(2) or "").strip()
                if not target or target.startswith("#"):
                    continue
                parsed = urlsplit(target)
                if parsed.scheme in {"http", "https", "mailto", "fdb", "ontology", "action"}:
                    continue
                rel_target = unquote(parsed.path)
                if not rel_target:
                    continue
                checked_links += 1
                resolved = (md_path.parent / rel_target).resolve()
                if not resolved.exists():
                    errors.append(f"Broken relative link in {rel_doc}:{lineno} -> {target}")

    print(f"PASS: validated {checked_links} relative Markdown link(s) across {len(md_files)} doc(s)")


def _collect_tone_ir_kinds(obj: Any, found_blocks: set[str], found_charts: set[str]) -> None:
    if isinstance(obj, dict):
        for v in obj.values():
            if isinstance(v, str):
                if v in CANONICAL_TONE_BLOCK_KINDS:
                    found_blocks.add(v)
                if v in CANONICAL_TONE_CHART_KINDS:
                    found_charts.add(v)
            else:
                _collect_tone_ir_kinds(v, found_blocks, found_charts)
    elif isinstance(obj, list):
        for item in obj:
            if isinstance(item, str):
                if item in CANONICAL_TONE_BLOCK_KINDS:
                    found_blocks.add(item)
                if item in CANONICAL_TONE_CHART_KINDS:
                    found_charts.add(item)
            else:
                _collect_tone_ir_kinds(item, found_blocks, found_charts)


def check_contracts_and_lock(repo_root: Path, errors: list[str]) -> None:
    tokens_path = repo_root / "contracts" / "tone-tokens.json"
    if tokens_path.is_file():
        try:
            tokens_data = json.loads(tokens_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errors.append(f"Invalid JSON in contracts/tone-tokens.json: {exc}")
            tokens_data = None

        if isinstance(tokens_data, dict):
            missing_sections: list[str] = []
            if not isinstance(tokens_data.get("colors"), dict) or not tokens_data["colors"]:
                missing_sections.append("colors")
            if not isinstance(tokens_data.get("spacing"), dict) or not tokens_data["spacing"]:
                missing_sections.append("spacing")
            if not (isinstance(tokens_data.get("radii"), dict) or isinstance(tokens_data.get("radius"), dict)):
                missing_sections.append("radii")
            if not isinstance(tokens_data.get("typography"), dict) or not tokens_data["typography"]:
                missing_sections.append("typography")
            if not (isinstance(tokens_data.get("motion"), dict) or isinstance(tokens_data.get("springs"), dict)):
                missing_sections.append("motion/springs")
            if missing_sections:
                errors.append(
                    f"contracts/tone-tokens.json missing required section(s): {', '.join(missing_sections)}"
                )
            else:
                print("PASS: contracts/tone-tokens.json schema valid")
        elif tokens_data is not None:
            errors.append("contracts/tone-tokens.json root must be a JSON object")

    golden_path = repo_root / "contracts" / "tone-ir-golden.json"
    if golden_path.is_file():
        try:
            golden_data = json.loads(golden_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errors.append(f"Invalid JSON in contracts/tone-ir-golden.json: {exc}")
            golden_data = None

        if golden_data is not None:
            found_blocks: set[str] = set()
            found_charts: set[str] = set()
            _collect_tone_ir_kinds(golden_data, found_blocks, found_charts)
            missing_blocks = sorted(CANONICAL_TONE_BLOCK_KINDS - found_blocks)
            missing_charts = sorted(CANONICAL_TONE_CHART_KINDS - found_charts)
            if missing_blocks:
                errors.append(
                    "contracts/tone-ir-golden.json missing L1 Tone IR block kind(s): "
                    + ", ".join(missing_blocks)
                )
            if missing_charts:
                errors.append(
                    "contracts/tone-ir-golden.json missing L1 Tone IR chart kind(s): "
                    + ", ".join(missing_charts)
                )
            if not missing_blocks and not missing_charts:
                print(
                    f"PASS: contracts/tone-ir-golden.json covers all "
                    f"{len(CANONICAL_TONE_BLOCK_KINDS)} L1 Tone IR blocks & "
                    f"{len(CANONICAL_TONE_CHART_KINDS)} chart kinds"
                )

    diag_path = repo_root / "contracts" / "diagnostics-redaction-golden.json"
    if diag_path.is_file():
        try:
            diag_data = json.loads(diag_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errors.append(f"Invalid JSON in contracts/diagnostics-redaction-golden.json: {exc}")
            diag_data = None
        if isinstance(diag_data, dict):
            cases = diag_data.get("cases")
            if not isinstance(cases, list) or len(cases) < 8:
                errors.append("contracts/diagnostics-redaction-golden.json must contain >= 8 golden cases")
            else:
                print(f"PASS: contracts/diagnostics-redaction-golden.json schema valid ({len(cases)} vectors)")

    lock_path = repo_root / "contracts" / "upstream-lock.json"
    if lock_path.is_file():
        try:
            lock_data = json.loads(lock_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errors.append(f"Invalid JSON in contracts/upstream-lock.json: {exc}")
            lock_data = None

        if isinstance(lock_data, dict):
            upstream_repo = lock_data.get("upstream_repo")
            commit = lock_data.get("commit")
            files = lock_data.get("files")
            if upstream_repo != "fdbase/fdbase":
                errors.append(
                    f"contracts/upstream-lock.json upstream_repo must be 'fdbase/fdbase' (got {upstream_repo!r})"
                )
            if not isinstance(commit, str) or not SHA40_RE.match(commit):
                errors.append(
                    f"contracts/upstream-lock.json commit must be a 40-char lowercase SHA (got {commit!r})"
                )
            if not isinstance(files, dict) or not files:
                errors.append("contracts/upstream-lock.json missing non-empty 'files' mapping")
            else:
                for required_rel in LOCKED_CONTRACT_FILES:
                    if required_rel not in files:
                        errors.append(f"contracts/upstream-lock.json missing required entry: {required_rel}")
                lock_ok = True
                for local_rel, meta in sorted(files.items()):
                    if not isinstance(meta, dict):
                        errors.append(f"contracts/upstream-lock.json entry {local_rel!r} must be an object")
                        lock_ok = False
                        continue
                    up_path = meta.get("upstream_path")
                    expected_sha = meta.get("sha256")
                    if not isinstance(up_path, str) or not up_path.startswith("docs/contracts/mobile/"):
                        errors.append(
                            f"contracts/upstream-lock.json entry {local_rel!r} has invalid upstream_path: {up_path!r}"
                        )
                        lock_ok = False
                    if not isinstance(expected_sha, str) or not SHA256_RE.match(expected_sha):
                        errors.append(
                            f"contracts/upstream-lock.json entry {local_rel!r} has invalid sha256: {expected_sha!r}"
                        )
                        lock_ok = False
                        continue
                    local_file = repo_root / local_rel
                    if not local_file.is_file():
                        errors.append(f"contracts/upstream-lock.json references missing local file: {local_rel}")
                        lock_ok = False
                        continue
                    actual_sha = hashlib.sha256(local_file.read_bytes()).hexdigest()
                    if actual_sha != expected_sha:
                        errors.append(
                            f"contracts/upstream-lock.json SHA-256 mismatch for {local_rel}: "
                            f"expected {expected_sha}, got {actual_sha}"
                        )
                        lock_ok = False
                if lock_ok and isinstance(commit, str) and SHA40_RE.match(commit):
                    print(
                        f"PASS: contracts/upstream-lock.json verified ({len(files)} file(s) pinned to fdbase/fdbase@{commit[:12]})"
                    )
        elif lock_data is not None:
            errors.append("contracts/upstream-lock.json root must be a JSON object")

    gen_script = repo_root / "scripts" / "generate-tone-tokens.py"
    if gen_script.is_file() and tokens_path.is_file():
        proc = subprocess.run(
            [sys.executable, str(gen_script), "--check"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            msg = (proc.stderr or proc.stdout).strip()
            errors.append(f"Tone token drift check failed: {msg}")
        else:
            print(proc.stdout.strip() or "PASS: Tone UI generated Swift tokens in sync")


def check_ios_constitution(repo_root: Path, errors: list[str]) -> None:
    script = repo_root / "scripts" / "check-ios-constitution.py"
    if not script.is_file():
        errors.append("Missing scripts/check-ios-constitution.py")
        return
    proc = subprocess.run(
        [sys.executable, str(script)],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
    )
    if proc.stdout.strip():
        for line in proc.stdout.strip().splitlines():
            if not line.startswith("ALL iOS constitution"):
                print(line)
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        errors.append(f"iOS constitution gate failed:\n{detail}")


def check_openapi_parity(repo_root: Path, errors: list[str]) -> None:
    script = repo_root / "scripts" / "check-ios-openapi-parity.py"
    if not script.is_file():
        errors.append("Missing scripts/check-ios-openapi-parity.py")
        return
    proc = subprocess.run(
        [sys.executable, str(script)],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
    )
    if proc.stdout.strip():
        for line in proc.stdout.strip().splitlines():
            print(line)
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        errors.append(f"OpenAPI route parity gate failed:\n{detail}")


def list_repo_files(repo_root: Path) -> list[Path]:
    tracked = subprocess.check_output(
        ["git", "-C", str(repo_root), "-c", "core.quotePath=false", "ls-files", "-z"]
    ).decode("utf-8")
    untracked = subprocess.check_output(
        [
            "git",
            "-C",
            str(repo_root),
            "-c",
            "core.quotePath=false",
            "ls-files",
            "--others",
            "--exclude-standard",
            "-z",
        ]
    ).decode("utf-8")
    rels = sorted({p for p in (tracked + untracked).split("\0") if p})
    return [repo_root / rel for rel in rels if (repo_root / rel).is_file()]


def check_sanitization(repo_root: Path, errors: list[str]) -> None:
    checked = 0
    for path in list_repo_files(repo_root):
        if path.suffix.lower() in BINARY_SUFFIXES:
            continue
        rel = path.relative_to(repo_root).as_posix()
        if rel in SANITIZATION_ALLOWLIST or rel.startswith(".gemini-task/"):
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        checked += 1
        for lineno, line in enumerate(text.splitlines(), 1):
            if LOCAL_HOME_PATH_RE.search(line):
                errors.append(f"Local workstation home path leaked in {rel}:{lineno}")
            if PRIVATE_KEY_RE.search(line):
                errors.append(f"Private key material detected in {rel}:{lineno}")
            if SECRET_TOKEN_RE.search(line):
                errors.append(f"High-confidence secret token detected in {rel}:{lineno}")
    print(f"PASS: sanitization scan checked {checked} text file(s)")


def check_workflows_and_yaml(repo_root: Path, require_yaml: bool, errors: list[str]) -> None:
    workflows_dir = repo_root / ".github" / "workflows"
    workflow_files = sorted(workflows_dir.glob("*.yml")) + sorted(workflows_dir.glob("*.yaml"))
    if not workflow_files:
        errors.append("No workflow files found in .github/workflows/")
        return

    try:
        import yaml  # type: ignore
    except ImportError:
        yaml = None
        if require_yaml:
            errors.append("PyYAML is required (--require-yaml) to validate workflow YAML")
            return

    for ypath in workflow_files:
        rel = ypath.relative_to(repo_root).as_posix()
        text = ypath.read_text(encoding="utf-8")
        if yaml is not None:
            try:
                parsed = yaml.safe_load(text)
                if parsed is None:
                    errors.append(f"Empty YAML document: {rel}")
            except Exception as exc:
                errors.append(f"Invalid YAML in {rel}: {exc}")

        for lineno, line in enumerate(text.splitlines(), 1):
            if line.lstrip().startswith("#"):
                continue
            m = USES_LINE_RE.match(line)
            if not m:
                continue
            ref = m.group(1).strip().strip("'\"")
            if ref.startswith("./") or ref.startswith("docker://"):
                continue
            if not SHA_PIN_RE.match(ref):
                errors.append(
                    f"Unpinned GitHub Action in {rel}:{lineno}: {ref!r} "
                    "(must pin to full 40-char lowercase commit SHA)"
                )

    print(
        f"PASS: verified {len(workflow_files)} workflow(s) (100% 40-char SHA-pinned"
        + (", YAML parsed)" if yaml is not None else ", PyYAML not installed)")
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="FDBase iOS standalone repo hygiene, contract & constitution gate")
    parser.add_argument(
        "--require-yaml",
        action="store_true",
        help="Fail if PyYAML is unavailable instead of skipping YAML parsing",
    )
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    errors: list[str] = []

    check_layout_and_agents(repo_root, errors)
    check_markdown_links(repo_root, errors)
    check_contracts_and_lock(repo_root, errors)
    check_ios_constitution(repo_root, errors)
    check_openapi_parity(repo_root, errors)
    check_workflows_and_yaml(repo_root, args.require_yaml, errors)
    check_sanitization(repo_root, errors)

    if errors:
        print("\nFAILED iOS repository hygiene & constitution checks:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("\nALL iOS repository hygiene, contract lock, constitution & CI gates PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
