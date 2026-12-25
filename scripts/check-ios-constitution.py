#!/usr/bin/env python3
"""FDBase iOS Engineering Constitution, DAG & TONE-IOS-001..012 Static Gate (stdlib only).

Enforces docs/IOS_CONSTITUTION.md:
  1. Byte-for-byte parity between shared/generated/ios/ToneTokens.swift and
     ios/Sources/ToneUI/Generated/ToneTokens.swift.
  2. Strict compile-time & source-level DAG in ios/Package.swift and Swift imports
     (FDBCore zero SwiftUI/UIKit; ToneUI zero FDBCore/infra; Feature* zero cross-feature
     or infra imports; every target declares Swift 6 language mode).
  3. All TONE-IOS-001..012 guardrails across ios/Sources/** and ios/App/**.
  4. Apple PrivacyInfo.xcprivacy (Required Reason APIs CA92.1 / C617.1 / E174.1,
     NSPrivacyTracking = false) and Info.plist (CFBundleURLSchemes = [fdb],
     NSAllowsLocalNetworking = YES, NO NSAllowsArbitraryLoads).
"""

from __future__ import annotations

from pathlib import Path
import plistlib
import re
import sys

FEATURE_TARGETS = frozenset({
    "FeatureOnboarding",
    "FeatureHub",
    "FeatureChat",
    "FeatureApprovals",
    "FeatureSpaces",
    "FeatureSettings",
})

UI_LAYER_TARGETS = FEATURE_TARGETS | frozenset({
    "ToneUI",
    "ToneIR",
    "FDBAppShell",
})

ALL_LOCAL_TARGETS = frozenset({
    "FDBCore",
    "ToneUI",
    "ToneIR",
    "FDBSecurity",
    "FDBNetworking",
    "FDBPersistence",
    "FDBDiagnostics",
    "FDBAppShell",
}) | FEATURE_TARGETS

ALLOWED_LOCAL_DEPS: dict[str, frozenset[str]] = {
    "FDBCore": frozenset(),
    "ToneUI": frozenset(),
    "ToneIR": frozenset({"ToneUI", "FDBCore"}),
    "FDBSecurity": frozenset({"FDBCore"}),
    "FDBNetworking": frozenset({"FDBCore", "FDBSecurity"}),
    "FDBPersistence": frozenset({"FDBCore"}),
    "FDBDiagnostics": frozenset({"FDBCore"}),
    "FeatureOnboarding": frozenset({"FDBCore", "ToneUI", "ToneIR"}),
    "FeatureHub": frozenset({"FDBCore", "ToneUI", "ToneIR"}),
    "FeatureChat": frozenset({"FDBCore", "ToneUI", "ToneIR"}),
    "FeatureApprovals": frozenset({"FDBCore", "ToneUI", "ToneIR"}),
    "FeatureSpaces": frozenset({"FDBCore", "ToneUI", "ToneIR"}),
    "FeatureSettings": frozenset({"FDBCore", "ToneUI", "ToneIR"}),
    "FDBAppShell": ALL_LOCAL_TARGETS - {"FDBAppShell"},
}

IMPORT_RE = re.compile(r"^\s*(?:@\w+\s+)*import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?([A-Za-z_][A-Za-z0-9_]*)")

# TONE-IOS-001: Hardcoded color literals outside Generated/ToneTokens.swift
HARDCODED_COLOR_RE = re.compile(
    r"\bColor\s*\(\s*(?:red:|hue:|white:|\.sRGB|\.displayP3|#)"
    r"|\bUIColor\s*\(\s*(?:red:|white:|displayP3Red:)"
    r"|\b0x[0-9A-Fa-f]{6}\b"
)

# TONE-IOS-002: System default blue / naked accent color
SYSTEM_BLUE_RE = re.compile(
    r"\bColor\.blue\b|\.tint\(\s*\.blue\s*\)|\.foregroundStyle\(\s*\.blue\s*\)|\bColor\.accentColor\b|\.accentColor\s*\("
)

# TONE-IOS-003: Liquid Glass / Material abuse outside ToneChrome.swift
GLASS_ABUSE_RE = re.compile(
    r"\.glassEffect\s*\(|\.(?:ultraThinMaterial|thinMaterial|regularMaterial|thickMaterial)\b|\bUIVisualEffectView\b"
)

# TONE-IOS-004: Infinite idle animation & deprecated non-continuous cornerRadius
REPEAT_FOREVER_RE = re.compile(r"\.repeatForever\s*\(")
LEGACY_CORNER_RADIUS_RE = re.compile(r"\.cornerRadius\s*\(")

# TONE-IOS-005: Font size < 12pt
SMALL_FONT_RE = re.compile(
    r"\.system\s*\(\s*size:\s*(?:[0-9]|1[01])(?:\.\d+)?\b"
    r"|\bFont\.custom\s*\([^)]*,\s*size:\s*(?:[0-9]|1[01])(?:\.\d+)?\b"
    r"|\.font\s*\(\s*\.caption2\s*\)"
)

# TONE-IOS-006: Production force unwrap / force try / force cast / fatalError
FORCE_UNWRAP_RE = re.compile(r"(?:[A-Za-z0-9_)\]])!(?!=)")
FORCE_CRASH_API_RE = re.compile(r"\btry!|\bas!|\bfatalError\s*\(")

# TONE-IOS-007: Console prints
CONSOLE_PRINT_RE = re.compile(r"(?<![.\w])(?:print|debugPrint|NSLog)\s*\(")

# TONE-IOS-008: UserDefaults storing credentials/secrets
USER_DEFAULTS_SECRET_RE = re.compile(
    r"UserDefaults[^\n]*(?:token|secret|password|cookie|session|credential|key|pin)",
    re.IGNORECASE,
)

# TONE-IOS-009: Raw system error leakage in Features / ToneUI
RAW_ERROR_LEAK_RE = re.compile(r"\.localizedDescription\b|String\s*\(\s*describing:\s*(?:err|error)\b")

# TONE-IOS-011: Un-audited concurrency escape hatches
UNSAFE_CONCURRENCY_RE = re.compile(r"@unchecked\s+Sendable\b|nonisolated\s*\(\s*unsafe\s*\)|\bTask\.detached\b")

# TONE-IOS-012: L0 technical jargon & 3-segment dot chains in Feature UI strings
L0_JARGON_RE = re.compile(
    r"\b(?:localhost|127\.0\.0\.1|SPKI|JWKS|PKCE|PG17|goroutines|Acme|Lorem\s+ipsum)\b"
    r"|HTTP\s*[45][0-9xX]{2}"
)
THREE_SEGMENT_DOT_CHAIN_RE = re.compile(r"[^\n·]+·[^\n·]+·[^\n·]+")


def strip_comments_and_strings(source: str) -> list[str]:
    '''Return per-line Swift code with comments and string literals (standard, multiline,
    and Swift raw strings `#+"..."#+` / `#+"""..."""#+`) blanked out so regex rules avoid
    false positives or quote misalignment.'''
    out: list[str] = []
    i = 0
    n = len(source)
    block_depth = 0

    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""

        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
            continue

        if ch == "/" and nxt == "/":
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue

        if ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue

        # Raw or standard string literal: #*"..."#* or #*"""..."""#*
        if ch == "#" or ch == '"':
            hash_count = 0
            j = i
            while j < n and source[j] == "#":
                hash_count += 1
                j += 1
            if j < n and source[j] == '"':
                is_multiline = source[j : j + 3] == '"""'
                delim_len = 3 if is_multiline else 1
                # Emit opening delimiter placeholder
                out.append(" " * hash_count + '"')
                i = j + delim_len
                while i < n:
                    # Handle escaped quotes inside standard/raw strings: \#*"
                    if source[i] == "\\":
                        esc_end = i + 1
                        esc_hashes = 0
                        while esc_end < n and esc_hashes < hash_count and source[esc_end] == "#":
                            esc_hashes += 1
                            esc_end += 1
                        if esc_hashes == hash_count and esc_end < n:
                            out.append(" " * (esc_end - i + 1))
                            i = esc_end + 1
                            continue
                    if is_multiline:
                        if source[i : i + 3] == '"""' and source[i + 3 : i + 3 + hash_count] == "#" * hash_count:
                            out.append('"' + " " * hash_count)
                            i += 3 + hash_count
                            break
                    else:
                        if source[i] == '"' and source[i + 1 : i + 1 + hash_count] == "#" * hash_count:
                            out.append('"' + " " * hash_count)
                            i += 1 + hash_count
                            break
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue

        out.append(ch)
        i += 1

    return "".join(out).splitlines()


def extract_string_literals_from_line(raw_line: str) -> list[str]:
    """Extract string literal payloads from a single Swift source line, supporting
    both standard `"..."` and Swift raw strings `#+"..."#+`."""
    literals: list[str] = []
    i = 0
    n = len(raw_line)
    while i < n:
        if raw_line[i] == "/" and i + 1 < n and raw_line[i + 1] == "/":
            break
        if raw_line[i] == "#" or raw_line[i] == '"':
            hash_count = 0
            j = i
            while j < n and raw_line[j] == "#":
                hash_count += 1
                j += 1
            if j < n and raw_line[j] == '"':
                start = j + 1
                k = start
                while k < n:
                    if raw_line[k] == "\\" and hash_count == 0:
                        k += 2
                        continue
                    if raw_line[k] == '"' and raw_line[k + 1 : k + 1 + hash_count] == "#" * hash_count:
                        literals.append(raw_line[start:k])
                        k += 1 + hash_count
                        break
                    k += 1
                i = k
                continue
        i += 1
    return literals


def check_tone_tokens_parity(repo_root: Path, errors: list[str]) -> None:
    ssot = repo_root / "shared" / "generated" / "ios" / "ToneTokens.swift"
    target = repo_root / "ios" / "Sources" / "ToneUI" / "Generated" / "ToneTokens.swift"
    if not ssot.is_file():
        errors.append("Missing SSOT generated token file: shared/generated/ios/ToneTokens.swift")
        return
    if not target.is_file():
        errors.append("Missing ToneUI generated token file: ios/Sources/ToneUI/Generated/ToneTokens.swift")
        return
    if ssot.read_bytes() != target.read_bytes():
        errors.append(
            "TONE-IOS-001/drift: ios/Sources/ToneUI/Generated/ToneTokens.swift differs from "
            "shared/generated/ios/ToneTokens.swift"
        )
    else:
        print("PASS: ToneTokens.swift byte-for-byte parity verified")


def check_package_manifest_dag(repo_root: Path, errors: list[str]) -> None:
    pkg_path = repo_root / "ios" / "Package.swift"
    if not pkg_path.is_file():
        errors.append("Missing ios/Package.swift")
        return

    text = pkg_path.read_text(encoding="utf-8")
    first_line = text.splitlines()[0].strip() if text.splitlines() else ""
    if not re.match(r"^//\s*swift-tools-version:\s*6\.\d+", first_line):
        errors.append(f"ios/Package.swift must declare swift-tools-version: 6.0+ (got: {first_line!r})")

    if ".swiftLanguageMode(.v6)" not in text:
        errors.append("ios/Package.swift must enable .swiftLanguageMode(.v6) on targets")

    # Parse every .target( ... ) declaration cleanly via balanced parentheses
    found_targets: dict[str, set[str]] = {}
    for match in re.finditer(r"\.(target|testTarget)\s*\(", text):
        kind = match.group(1)
        start = match.end()
        depth = 1
        idx = start
        while idx < len(text) and depth > 0:
            if text[idx] == "(":
                depth += 1
            elif text[idx] == ")":
                depth -= 1
            idx += 1
        body = text[start : idx - 1]
        name_m = re.search(r'name\s*:\s*"([^"]+)"', body)
        if not name_m:
            continue
        tname = name_m.group(1)
        if "swiftSettings" not in body:
            errors.append(f"ios/Package.swift target '{tname}' missing swiftSettings (.swiftLanguageMode(.v6))")
        if kind == "testTarget":
            continue

        deps: set[str] = set()
        deps_m = re.search(r"dependencies\s*:\s*\[([^\]]*)\]", body, re.DOTALL)
        if deps_m:
            deps.update(re.findall(r'"([^"]+)"', deps_m.group(1)))
        found_targets[tname] = deps

    missing_targets = sorted(ALL_LOCAL_TARGETS - set(found_targets.keys()))
    if missing_targets:
        errors.append("ios/Package.swift missing required DAG target(s): " + ", ".join(missing_targets))

    for tname, declared_deps in sorted(found_targets.items()):
        allowed = ALLOWED_LOCAL_DEPS.get(tname)
        if allowed is None:
            continue
        local_deps = declared_deps & ALL_LOCAL_TARGETS
        disallowed = sorted(local_deps - allowed)
        if disallowed:
            errors.append(
                f"TONE-IOS-010 DAG violation in ios/Package.swift: target '{tname}' "
                f"must not depend on {', '.join(disallowed)}"
            )

    if not any("Package.swift" in e for e in errors):
        print(f"PASS: ios/Package.swift Swift 6 & DAG verified ({len(found_targets)} library targets)")


def check_swift_sources(repo_root: Path, errors: list[str]) -> None:
    ios_root = repo_root / "ios"
    scan_roots = [ios_root / "Sources", ios_root / "App"]
    swift_files: list[Path] = []
    for root in scan_roots:
        if root.is_dir():
            swift_files.extend(sorted(root.rglob("*.swift")))

    for path in swift_files:
        rel = path.relative_to(repo_root).as_posix()
        raw_text = path.read_text(encoding="utf-8")
        raw_lines = raw_text.splitlines()
        code_lines = strip_comments_and_strings(raw_text)

        is_generated_tokens = rel == "ios/Sources/ToneUI/Generated/ToneTokens.swift"
        is_tone_chrome = rel == "ios/Sources/ToneUI/Surface/ToneChrome.swift"
        is_human_error = rel == "ios/Sources/FDBCore/Errors/HumanError.swift"
        is_skeleton = path.name.startswith("ToneSkeleton")

        # Identify target name if under ios/Sources/<Target>/
        target_name: str | None = None
        rel_parts = path.relative_to(ios_root).parts
        if len(rel_parts) >= 2 and rel_parts[0] == "Sources":
            target_name = rel_parts[1]

        # 1. Import & DAG checks
        for lineno, code_line in enumerate(code_lines, 1):
            m = IMPORT_RE.match(code_line)
            if not m:
                continue
            imported = m.group(1)
            if target_name == "FDBCore":
                if imported in {"SwiftUI", "UIKit"}:
                    errors.append(f"DAG violation: {rel}:{lineno} FDBCore must not import {imported}")
                if imported in ALL_LOCAL_TARGETS and imported != "FDBCore":
                    errors.append(f"DAG violation: {rel}:{lineno} FDBCore must not import {imported}")
            elif target_name == "ToneUI":
                if imported in ALL_LOCAL_TARGETS and imported != "ToneUI":
                    errors.append(f"DAG violation: {rel}:{lineno} ToneUI must not import {imported}")
            elif target_name in ALLOWED_LOCAL_DEPS:
                allowed = ALLOWED_LOCAL_DEPS[target_name] | {target_name}
                if imported in ALL_LOCAL_TARGETS and imported not in allowed:
                    errors.append(
                        f"TONE-IOS-010 DAG violation: {rel}:{lineno} target '{target_name}' "
                        f"must not import '{imported}'"
                    )

        # 2. TONE-IOS-001..012 rule checks
        for lineno, (raw_line, code_line) in enumerate(zip(raw_lines, code_lines), 1):
            prev_raw = raw_lines[lineno - 2] if lineno >= 2 else ""

            if not is_generated_tokens and HARDCODED_COLOR_RE.search(code_line):
                errors.append(f"TONE-IOS-001 hardcoded color in {rel}:{lineno}")

            if SYSTEM_BLUE_RE.search(code_line):
                errors.append(f"TONE-IOS-002 system blue/accentColor in {rel}:{lineno}")

            if not is_tone_chrome and GLASS_ABUSE_RE.search(code_line):
                errors.append(f"TONE-IOS-003 glass/material abuse outside ToneChrome.swift in {rel}:{lineno}")

            if REPEAT_FOREVER_RE.search(code_line) and not (is_skeleton and "reduceMotion" in raw_text):
                errors.append(f"TONE-IOS-004 repeatForever idle animation in {rel}:{lineno}")

            if LEGACY_CORNER_RADIUS_RE.search(code_line):
                errors.append(f"TONE-IOS-004 deprecated .cornerRadius( in {rel}:{lineno} (use .clipShape(.rect(..., style: .continuous)))")

            if SMALL_FONT_RE.search(code_line):
                errors.append(f"TONE-IOS-005 font size < 12pt in {rel}:{lineno}")

            if FORCE_CRASH_API_RE.search(code_line) or FORCE_UNWRAP_RE.search(code_line):
                errors.append(f"TONE-IOS-006 force unwrap/try!/as!/fatalError in {rel}:{lineno}")

            if CONSOLE_PRINT_RE.search(code_line):
                errors.append(f"TONE-IOS-007 console print/NSLog in {rel}:{lineno}")

            if USER_DEFAULTS_SECRET_RE.search(raw_line):
                errors.append(f"TONE-IOS-008 UserDefaults secret storage in {rel}:{lineno}")

            is_ui_target = (target_name in UI_LAYER_TARGETS) or rel.startswith("ios/App/")

            if is_ui_target and not is_human_error:
                if RAW_ERROR_LEAK_RE.search(code_line):
                    errors.append(f"TONE-IOS-009 raw error leakage in {rel}:{lineno}")

            if UNSAFE_CONCURRENCY_RE.search(code_line):
                has_audit = "safety-audit:" in raw_line or "safety-audit:" in prev_raw
                if not has_audit:
                    errors.append(f"TONE-IOS-011 un-audited concurrency escape hatch in {rel}:{lineno}")

            if is_ui_target and not is_generated_tokens:
                is_l2_context = "l2-diagnostic" in raw_line or "l2-diagnostic" in prev_raw
                if not is_l2_context:
                    for literal in extract_string_literals_from_line(raw_line):
                        if L0_JARGON_RE.search(literal) or THREE_SEGMENT_DOT_CHAIN_RE.search(literal):
                            errors.append(f"TONE-IOS-012 L0 jargon or 3-segment dot chain in {rel}:{lineno}: {literal!r}")

    print(f"PASS: scanned {len(swift_files)} production Swift file(s) for DAG & TONE-IOS-001..012")


def check_app_manifests(repo_root: Path, errors: list[str]) -> None:
    info_path = repo_root / "ios" / "App" / "Resources" / "Info.plist"
    if not info_path.is_file():
        errors.append("Missing ios/App/Resources/Info.plist")
    else:
        try:
            with info_path.open("rb") as fp:
                info = plistlib.load(fp)
        except Exception as exc:
            errors.append(f"Invalid Info.plist: {exc}")
            info = {}

        url_types = info.get("CFBundleURLTypes", [])
        schemes: set[str] = set()
        if isinstance(url_types, list):
            for entry in url_types:
                if isinstance(entry, dict):
                    for scheme in entry.get("CFBundleURLSchemes", []):
                        if isinstance(scheme, str):
                            schemes.add(scheme)
        if "fdb" not in schemes:
            errors.append("Info.plist must register CFBundleURLSchemes containing 'fdb'")

        ats = info.get("NSAppTransportSecurity", {})
        if not isinstance(ats, dict):
            errors.append("Info.plist must declare NSAppTransportSecurity dictionary")
        else:
            if ats.get("NSAllowsLocalNetworking") is not True:
                errors.append("Info.plist NSAppTransportSecurity.NSAllowsLocalNetworking must be true")
            if "NSAllowsArbitraryLoads" in ats:
                errors.append("Info.plist MUST NOT declare NSAllowsArbitraryLoads")

    privacy_path = repo_root / "ios" / "App" / "Resources" / "PrivacyInfo.xcprivacy"
    if not privacy_path.is_file():
        errors.append("Missing ios/App/Resources/PrivacyInfo.xcprivacy")
    else:
        try:
            with privacy_path.open("rb") as fp:
                privacy = plistlib.load(fp)
        except Exception as exc:
            errors.append(f"Invalid PrivacyInfo.xcprivacy: {exc}")
            privacy = {}

        if privacy.get("NSPrivacyTracking") is not False:
            errors.append("PrivacyInfo.xcprivacy must set NSPrivacyTracking = false")

        required_apis = {
            "NSPrivacyAccessedAPICategoryUserDefaults": "CA92.1",
            "NSPrivacyAccessedAPICategoryFileTimestamp": "C617.1",
            "NSPrivacyAccessedAPICategoryDiskSpace": "E174.1",
        }
        declared: dict[str, set[str]] = {}
        for item in privacy.get("NSPrivacyAccessedAPITypes", []):
            if isinstance(item, dict):
                api_type = item.get("NSPrivacyAccessedAPIType")
                reasons = item.get("NSPrivacyAccessedAPITypeReasons", [])
                if isinstance(api_type, str) and isinstance(reasons, list):
                    declared[api_type] = {r for r in reasons if isinstance(r, str)}
        for category, reason in required_apis.items():
            if reason not in declared.get(category, set()):
                errors.append(
                    f"PrivacyInfo.xcprivacy missing Required Reason API {category} ({reason})"
                )

    if not any("Info.plist" in e or "PrivacyInfo.xcprivacy" in e for e in errors):
        print("PASS: Info.plist (fdb:// + strict ATS) and PrivacyInfo.xcprivacy verified")


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent.parent
    errors: list[str] = []

    check_tone_tokens_parity(repo_root, errors)
    check_package_manifest_dag(repo_root, errors)
    check_swift_sources(repo_root, errors)
    check_app_manifests(repo_root, errors)

    if errors:
        print("\nFAILED iOS constitution checks:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("\nALL iOS constitution, DAG, token parity & manifest gates PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
