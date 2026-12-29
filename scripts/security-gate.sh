#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Project Prism — CI Security & Contract Integrity Gate (`scripts/security-gate.sh`)
# ==============================================================================
# Enforces 5 mandatory security & quality gates before merge/release:
#   1. Contract SHA-256 fingerprint lock (`shasum -a 256 -c scripts/contracts.sha256`)
#      + zero untracked/extra files under `contracts/`.
#   2. Hardcoded API key / secret leak scan (`gitleaks detect` when installed,
#      otherwise built-in high-precision regex scanner excluding test fixtures).
#   3. Rust dependency vulnerability audit (`cargo audit` when installed;
#      explicitly marked SKIPPED if `cargo-audit` is not installed).
#   4. Rust formatting & strict lint gate (`cargo fmt --all -- --check` +
#      `cargo clippy --workspace --all-targets -- -D warnings`).
#   5. Prebuilt CEF binary integrity & code signature gate
#      (`macos/scripts/download-cef.sh --verify-only`).
# ==============================================================================

usage() {
  cat <<'EOF'
Usage: scripts/security-gate.sh [OPTIONS]

Run Project Prism CI security gates (contract SHA-256 lock, secret scan,
cargo-audit, cargo fmt/clippy, and CEF binary verification).

Options:
  -h, --help    Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[security-gate] ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONTRACTS_MANIFEST="${REPO_ROOT}/scripts/contracts.sha256"

cd "${REPO_ROOT}"

GATE1_STATUS="PENDING"
GATE2_STATUS="PENDING"
GATE3_STATUS="PENDING"
GATE4_STATUS="PENDING"
GATE5_STATUS="PENDING"

# ------------------------------------------------------------------------------
# Gate 1: Contract SHA-256 Fingerprint Lock (Read-Only Single Source of Truth)
# ------------------------------------------------------------------------------
echo "==> [Gate 1/5] Verifying contracts/* SHA-256 fingerprints (scripts/contracts.sha256)..."
if [[ ! -f "${CONTRACTS_MANIFEST}" ]]; then
  echo "[security-gate] ERROR: Missing contract fingerprint manifest: ${CONTRACTS_MANIFEST}" >&2
  exit 1
fi

MANIFEST_COUNT="$(awk 'NF >= 2 { count++ } END { print count + 0 }' "${CONTRACTS_MANIFEST}")"
ACTUAL_CONTRACT_COUNT="$(find contracts -type f | wc -l | tr -d '[:space:]')"
if [[ "${MANIFEST_COUNT}" -ne 4 || "${ACTUAL_CONTRACT_COUNT}" -ne "${MANIFEST_COUNT}" ]]; then
  echo "[security-gate] ERROR: Contract file count drift detected (manifest=${MANIFEST_COUNT}, actual=${ACTUAL_CONTRACT_COUNT})." >&2
  exit 1
fi

shasum -a 256 -c "${CONTRACTS_MANIFEST}"
GATE1_STATUS="PASS (4/4 contracts verified)"

# ------------------------------------------------------------------------------
# Gate 2: Hardcoded API Key & Secret Scanner
# ------------------------------------------------------------------------------
echo "==> [Gate 2/5] Scanning repository for hardcoded API keys and secrets..."
if command -v gitleaks >/dev/null 2>&1; then
  gitleaks detect --source "${REPO_ROOT}" --no-git --redact
  GATE2_STATUS="PASS (gitleaks)"
else
  echo "    gitleaks not installed; running built-in high-precision secret regex scanner..."
  python3 - "${REPO_ROOT}" <<'PYEOF'
import os
import re
import sys

repo_root = os.path.abspath(sys.argv[1])

EXCLUDED_DIRS = {
    ".git",
    "target",
    ".build",
    "build",
    "ThirdParty",
    "Frameworks",
    "node_modules",
    ".swiftpm",
    "__pycache__",
}

EXCLUDED_EXTENSIONS = {
    ".png", ".jpg", ".jpeg", ".gif", ".icns", ".ico", ".car", ".pdf",
    ".dmg", ".zip", ".tar", ".xz", ".gz", ".bz2", ".a", ".o", ".dylib",
    ".so", ".framework", ".sqlite", ".db", ".lock", ".xcframework",
}

# Skip test fixtures / test suites that intentionally carry synthetic dummy tokens.
def is_test_fixture_path(rel_path: str) -> bool:
    parts = rel_path.replace("\\", "/").split("/")
    base = parts[-1].lower()
    if any(p in ("tests", "Tests", "fixtures", "testdata") for p in parts):
        return True
    if base.endswith("tests.swift") or base.endswith("_test.rs") or base.endswith("_tests.rs"):
        return True
    return False

SECRET_PATTERNS = [
    ("OpenAI Project/Secret API Key", re.compile(r"\bsk-(?:proj|live|svcacct)-[A-Za-z0-9_-]{20,}\b")),
    ("OpenAI Legacy API Key", re.compile(r"\bsk-[A-Za-z0-9]{40,}\b")),
    ("OpenRouter API Key", re.compile(r"\bsk-or-v1-[0-9a-fA-F]{40,}\b")),
    ("Anthropic API Key", re.compile(r"\bsk-ant-api03-[A-Za-z0-9_-]{20,}\b")),
    ("GitHub Personal Access Token", re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36,}\b")),
    ("GitHub Fine-Grained PAT", re.compile(r"\bgithub_pat_[A-Za-z0-9_]{40,}\b")),
    ("AWS Access Key ID", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("Google API Key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b")),
    ("Slack Token", re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{10,}\b")),
    ("Stripe Live Secret Key", re.compile(r"\bsk_live_[0-9A-Za-z]{24,}\b")),
    ("Private Key PEM Header", re.compile(r"-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----")),
]

PLACEHOLDER_MARKERS = (
    "example",
    "placeholder",
    "dummy",
    "fake",
    "sample",
    "your_api_key",
    "your-api-key",
    "replace_me",
    "xxxxxxxx",
    "00000000",
    "aaaaaaaa",
    "redacted",
)

def is_obviously_synthetic(line: str, matched_value: str) -> bool:
    lowered_match = matched_value.lower()
    lowered_line = line.lower()
    if any(marker in lowered_match for marker in PLACEHOLDER_MARKERS):
        return True
    if "${" in line or "PRISM_MCP_TOKEN" in line:
        return True
    if "sk-or-v1-test" in lowered_match or "sk-test" in lowered_match:
        return True
    if "test_key" in lowered_line or "mock" in lowered_line and "assert" in lowered_line:
        return True
    return False

scanned_files = 0
findings = []

for dirpath, dirnames, filenames in os.walk(repo_root):
    dirnames[:] = [d for d in dirnames if d not in EXCLUDED_DIRS]
    for filename in filenames:
        full_path = os.path.join(dirpath, filename)
        rel_path = os.path.relpath(full_path, repo_root)
        _, ext = os.path.splitext(filename.lower())
        if ext in EXCLUDED_EXTENSIONS:
            continue
        if is_test_fixture_path(rel_path):
            continue
        # Skip self (contains pattern definitions).
        if rel_path.replace("\\", "/") == "scripts/security-gate.sh":
            continue
        try:
            with open(full_path, "rb") as fh:
                raw = fh.read()
        except OSError:
            continue
        if b"\x00" in raw[:4096]:
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue

        scanned_files += 1
        is_rust_file = ext == ".rs"
        pending_cfg_test = False
        cfg_test_brace_depth = 0

        for lineno, line in enumerate(text.splitlines(), start=1):
            if is_rust_file:
                stripped = line.strip()
                if cfg_test_brace_depth > 0:
                    cfg_test_brace_depth += line.count("{") - line.count("}")
                    if cfg_test_brace_depth <= 0:
                        cfg_test_brace_depth = 0
                    continue
                if stripped.startswith("#[cfg(test)]"):
                    pending_cfg_test = True
                    continue
                if pending_cfg_test:
                    if not stripped or stripped.startswith("#[") or stripped.startswith("//"):
                        continue
                    opens = line.count("{")
                    closes = line.count("}")
                    if opens > 0:
                        cfg_test_brace_depth = max(0, opens - closes)
                        pending_cfg_test = False
                        continue
                    # Single-line item under #[cfg(test)] (e.g. `mod tests;`)
                    if stripped.endswith(";"):
                        pending_cfg_test = False
                        continue

            for rule_name, pattern in SECRET_PATTERNS:
                for match in pattern.finditer(line):
                    val = match.group(0)
                    if is_obviously_synthetic(line, val):
                        continue
                    redacted = val[:8] + "...[REDACTED]"
                    findings.append((rel_path, lineno, rule_name, redacted))

if findings:
    sys.stderr.write(f"[security-gate] ERROR: Detected {len(findings)} potential hardcoded secret(s):\n")
    for rel_path, lineno, rule_name, redacted in findings:
        sys.stderr.write(f"  - {rel_path}:{lineno}: [{rule_name}] {redacted}\n")
    sys.exit(1)

print(f"    Built-in secret scanner PASSED ({scanned_files} non-test source/config files scanned, 0 leaks).")
PYEOF
  GATE2_STATUS="PASS (built-in regex scanner; gitleaks not installed)"
fi

# ------------------------------------------------------------------------------
# Gate 3: Rust Dependency Vulnerability Audit (`cargo-audit`)
# ------------------------------------------------------------------------------
echo "==> [Gate 3/5] Running Rust dependency vulnerability audit (cargo-audit)..."
if command -v cargo-audit >/dev/null 2>&1 || cargo audit --version >/dev/null 2>&1; then
  cargo audit
  GATE3_STATUS="PASS (cargo audit)"
else
  echo "    [SKIPPED] cargo-audit is not installed in PATH (install via 'cargo install cargo-audit' to enable advisory scanning)."
  GATE3_STATUS="SKIPPED (cargo-audit not installed)"
fi

# ------------------------------------------------------------------------------
# Gate 4: Rust Formatting & Strict Clippy Gate
# ------------------------------------------------------------------------------
echo "==> [Gate 4/5] Running cargo fmt --all -- --check and cargo clippy --workspace --all-targets -- -D warnings..."
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
GATE4_STATUS="PASS (cargo fmt + cargo clippy -D warnings)"

# ------------------------------------------------------------------------------
# Gate 5: Prebuilt CEF Binary Integrity & Signature Verification
# ------------------------------------------------------------------------------
echo "==> [Gate 5/5] Verifying prebuilt CEF installation (macos/scripts/download-cef.sh --verify-only)..."
"${REPO_ROOT}/macos/scripts/download-cef.sh" --verify-only
GATE5_STATUS="PASS (download-cef.sh --verify-only)"

echo ""
echo "=============================================================================="
echo "[security-gate] Summary"
echo "  Gate 1 (Contracts SHA-256): ${GATE1_STATUS}"
echo "  Gate 2 (Secret Scanning):   ${GATE2_STATUS}"
echo "  Gate 3 (Cargo Audit):       ${GATE3_STATUS}"
echo "  Gate 4 (Rust Fmt & Clippy): ${GATE4_STATUS}"
echo "  Gate 5 (CEF Verification):  ${GATE5_STATUS}"
echo "=============================================================================="
