#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Project Prism for macOS — Pinned & Verified Prebuilt CEF Downloader
# ==============================================================================
# Supply-chain hardening (SEC-08 / CWE-327 / CWE-494):
# - Pins an audited macOS arm64 minimal CEF release version and strong SHA-256
#   digests locally (archive + framework Mach-O binaries) instead of trusting
#   remote JSON SHA-1 metadata.
# - Enforces HTTPS-only downloads (`--proto '=https' --proto-redir '=https'
#   --tlsv1.2`) and fails closed when selecting any unpinned version without an
#   explicit `PRISM_CEF_EXPECTED_SHA256` (or `--sha256`).
# - Inspects archive paths prior to extraction (blocks absolute/`..` traversal).
# - Validates extracted `Chromium Embedded Framework.framework` layout, headers,
#   `Info.plist`, arm64 Mach-O architecture, `codesign` signature integrity, and
#   pinned Mach-O SHA-256 digests before installing into `macos/ThirdParty/CEF`.
# ==============================================================================

# ------------------------------------------------------------------------------
# Audited Pinned CEF Release Manifest (Read-Only Single Source of Truth)
# ------------------------------------------------------------------------------
# Verification provenance for pinned version 156.0.35+gee5e2fa+chromium-156.0.8078.149:
# - Archive SHA-256 verified against official Spotify CDN `.sha256` sidecar AND
#   independently computed via `shasum -a 256` over the downloaded `.tar.xz`.
# - Framework binary & `Libraries/*.dylib` SHA-256 independently computed via
#   `shasum -a 256` and cross-checked bit-for-bit against the extracted archive.
# - SHA-1 is retained solely for backward-compatible diagnostic output; ALL
#   integrity decisions strictly enforce SHA-256.
# ------------------------------------------------------------------------------
readonly PINNED_CEF_PLATFORM="macosarm64"
readonly PINNED_CEF_VERSION="156.0.35+gee5e2fa+chromium-156.0.8078.149"
readonly PINNED_CHROMIUM_VERSION="156.0.8078.149"
readonly PINNED_CEF_CHANNEL="stable"
readonly PINNED_ARCHIVE_NAME="cef_binary_156.0.35+gee5e2fa+chromium-156.0.8078.149_macosarm64_minimal.tar.xz"
readonly PINNED_ARCHIVE_SIZE="105549160"
readonly PINNED_LAST_MODIFIED="2026-12-14T07:39:20.042000Z"
readonly PINNED_ARCHIVE_SHA256="0e5581353f2afa0dcc514a11e64a69e3b168da04d5e85d92b8c820b69847d6fd"
readonly PINNED_ARCHIVE_SHA1="14032aaff696366d738ad54868cb7e52f4c610cb"
readonly PINNED_FRAMEWORK_BINARY_SHA256="29681aac1cf9272b34bda3b5374cba4f5681a56b6753c6e1d26049446b45f241"
readonly PINNED_DYLIB_LIBCEF_SANDBOX_SHA256="be9305734ce15107ad9c06f8476d3c9b097c654c90442e6f88bcf4194af89a06"
readonly PINNED_DYLIB_LIBVK_SWIFTSHADER_SHA256="c8da9c5b24686c0ed9fa5b903b51cc15ed4b5e8c6fb6c7411f5a18876975f3ed"
readonly PINNED_DYLIB_LIBVULKAN_SHA256="e9c53dbe6ca60a0f3feeb25c7cb36fb714cda00fa4c20b25ee3dcc2effa3ffa5"

# Pinned CEF 158 macOS arm64 distribution built from official CEF/Chromium source
# with `proprietary_codecs=true` and `ffmpeg_branding="Chrome"` (H.264, AAC, HEVC / MP4 playback).
readonly PINNED_PROP_CEF_VERSION="158.0.7+g8900448+chromium-158.0.8127.108"
readonly PINNED_PROP_CHROMIUM_VERSION="158.0.8127.108"
readonly PINNED_PROP_CEF_CHANNEL="stable"
readonly PINNED_PROP_ARCHIVE_NAME="cef_binary_158.0.7+g8900448+chromium-158.0.8127.108_macosarm64_minimal.tar.bz2"
readonly PINNED_PROP_ARCHIVE_SIZE="141558291"
readonly PINNED_PROP_DOWNLOAD_URL="https://github.com/anomalyco/cef-builds/releases/download/158.0.7%2Bg8900448%2Bchromium-158.0.8127.108/cef_binary_158.0.7%2Bg8900448%2Bchromium-158.0.8127.108_macosarm64_minimal.tar.bz2"
readonly PINNED_PROP_ARCHIVE_SHA256="cdf694e055f7158de553ce39f71d65f69cba7f315092114ae72fa6dba66a72da"
readonly PINNED_PROP_FRAMEWORK_BINARY_SHA256="dd10fd941ef101913e6880fc6ac7a950aa6d04585f32a6bd33f2a9411958b8ac"

readonly CEF_INDEX_URL="${PRISM_CEF_INDEX_URL:-https://cef-builds.spotifycdn.com/index.json}"
readonly CEF_CDN_BASE="${PRISM_CEF_CDN_BASE:-https://cef-builds.spotifycdn.com}"
readonly CEF_PLATFORM="${PRISM_CEF_PLATFORM:-${PINNED_CEF_PLATFORM}}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN=0
FORCE=0
VERIFY_ONLY=0
PROPRIETARY_CODECS=0
VERIFY_ARCHIVE_PATH=""
LOCAL_ARCHIVE_PATH=""
REQUESTED_VERSION=""
CLI_EXPECTED_SHA256=""
ENV_EXPECTED_SHA256="${PRISM_CEF_EXPECTED_SHA256:-}"
EXPECTED_FRAMEWORK_SHA256_ENV="${PRISM_CEF_EXPECTED_FRAMEWORK_SHA256:-}"
DEST_DIR="${MACOS_DIR}/ThirdParty/CEF"

usage() {
  cat <<EOF
Usage: download-cef.sh [OPTIONS]

Download, verify (SHA-256 + Mach-O + codesign), and install prebuilt CEF
(Chromium Embedded Framework) for macOS arm64.

Pinned Default Release:
  Platform: ${PINNED_CEF_PLATFORM}
  Version:  ${PINNED_CEF_VERSION}
  SHA-256:  ${PINNED_ARCHIVE_SHA256}

Options:
  --dry-run                Print resolved CEF version, HTTPS URL, and expected SHA-256
                           without downloading.
  --proprietary-codecs     Select the pinned macOS arm64 CEF 158 release built with
                           H.264 / AAC / HEVC MP4 proprietary media codecs enabled.
  --verify-only            Verify an existing CEF installation at --dest (layout, headers,
                           Info.plist, Mach-O architecture, codesign, and pinned binary
                           SHA-256) without downloading.
  --verify-archive <path>  Verify a local CEF archive's SHA-256 and tar member paths
                           without extracting or modifying --dest.
  --archive <path>         Install from a local archive instead of downloading over the
                           network; still enforces full SHA-256, tar safety, Mach-O, and
                           codesign verification before installation.
  --version <ver>          Select a specific CEF version. Unpinned versions FAIL CLOSED
                           unless PRISM_CEF_EXPECTED_SHA256 (or --sha256) is supplied.
  --sha256 <64-hex>        Expected SHA-256 digest for archive verification (equivalent to
                           PRISM_CEF_EXPECTED_SHA256). Required for unpinned versions.
  --dest <dir>             Target directory for extracted CEF
                           (default: macos/ThirdParty/CEF).
  --force                  Re-download and re-extract even if a verified installation is
                           already present.
  -h, --help               Show this help message.

Environment Variables:
  PRISM_CEF_EXPECTED_SHA256            Required 64-hex SHA-256 for unpinned versions.
  PRISM_CEF_EXPECTED_FRAMEWORK_SHA256  Required 64-hex framework Mach-O SHA-256 for unpinned
                                       --verify-only; optional for unpinned installs.
  PRISM_CEF_PLATFORM                   Target macOS platform (default: ${PINNED_CEF_PLATFORM}).
  PRISM_CEF_CDN_BASE                   HTTPS CDN base URL (https:// required).
  PRISM_CEF_INDEX_URL                  HTTPS index URL for unpinned lookups (https:// required).
EOF
}

to_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

validate_sha256_hex() {
  local label="$1"
  local raw="$2"
  local lowered
  lowered="$(to_lower "${raw}")"
  local hex_re='^[0-9a-f]{64}$'
  if [[ ! "${lowered}" =~ ${hex_re} ]]; then
    echo "[download-cef] ERROR: ${label} must be a valid 64-character hexadecimal SHA-256 digest (got '${raw}')." >&2
    return 1
  fi
  printf '%s' "${lowered}"
}

validate_https_url() {
  local label="$1"
  local url="$2"
  local https_re='^https://[^[:space:]]+$'
  if [[ -z "${url}" || ! "${url}" =~ ${https_re} ]]; then
    echo "[download-cef] ERROR: ${label} must use https:// with no whitespace (got '${url}'). Non-HTTPS schemes are forbidden." >&2
    return 1
  fi
}

expected_arch_for_platform() {
  local platform="$1"
  case "${platform}" in
    macosarm64)
      printf '%s' "arm64"
      ;;
    macosx64)
      printf '%s' "x86_64"
      ;;
    *)
      echo "[download-cef] ERROR: Unsupported CEF platform '${platform}'. Project Prism macOS supports 'macosarm64' (default) or 'macosx64' only." >&2
      return 1
      ;;
  esac
}

require_commands() {
  local cmd
  for cmd in "$@"; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      echo "[download-cef] ERROR: Required command '${cmd}' not found in PATH." >&2
      return 1
    fi
  done
}

build_https_download_url() {
  local cdn_base="$1"
  local filename="$2"
  local encoded
  encoded="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "${filename}")"
  local url="${cdn_base%/}/${encoded}"
  validate_https_url "DOWNLOAD_URL" "${url}"
  printf '%s' "${url}"
}

verify_archive_sha256() {
  local archive_path="$1"
  local expected_sha256="$2"

  if [[ ! -f "${archive_path}" || ! -s "${archive_path}" ]]; then
    echo "[download-cef] ERROR: Archive file does not exist or is empty: ${archive_path}" >&2
    return 1
  fi

  expected_sha256="$(validate_sha256_hex "EXPECTED_SHA256" "${expected_sha256}")"

  echo "[download-cef] Verifying SHA-256 checksum via shasum -a 256..." >&2
  local actual_sha256
  actual_sha256="$(shasum -a 256 "${archive_path}" | awk '{print tolower($1)}')"
  if [[ "${actual_sha256}" != "${expected_sha256}" ]]; then
    echo "[download-cef] ERROR: SHA-256 checksum mismatch! Refusing to extract untrusted archive." >&2
    echo "  archive:  ${archive_path}" >&2
    echo "  expected: ${expected_sha256}" >&2
    echo "  actual:   ${actual_sha256}" >&2
    return 1
  fi

  echo "[download-cef] SHA-256 verified OK: ${actual_sha256}" >&2
  printf '%s' "${actual_sha256}"
}

inspect_archive_safety() {
  local archive_path="$1"

  echo "[download-cef] Inspecting archive members, links, and types before extraction..." >&2
  if ! python3 - "${archive_path}" <<'PYEOF'
import os
import posixpath
import sys
import tarfile

archive_path = sys.argv[1]
VIRTUAL_ROOT = "/__prism_extract_root__"


def fail(msg: str) -> None:
    sys.stderr.write(f"[download-cef] ERROR: {msg}\n")
    sys.exit(1)


def is_within_root(resolved: str, allow_root: bool = False) -> bool:
    if resolved == VIRTUAL_ROOT:
        return allow_root
    return resolved.startswith(VIRTUAL_ROOT + "/")


def validate_rel_path(label: str, raw: str, allow_dotdot: bool) -> str:
    if not raw:
        fail(f"Empty {label} in archive.")
    if "\x00" in raw or "\n" in raw or "\r" in raw:
        fail(f"Control character in archive {label}: {raw!r}")
    if raw.startswith("/") or raw.startswith("\\") or os.path.isabs(raw):
        fail(f"Unsafe absolute {label} in archive: {raw}")
    posix_raw = raw.replace("\\", "/")
    parts = posix_raw.split("/")
    if not allow_dotdot and ".." in parts:
        fail(f"Unsafe parent traversal in archive {label}: {raw}")
    return posix_raw


def resolve_with_symlinks(path_within_root: str, symlinks: dict) -> str:
    """Resolve a path under VIRTUAL_ROOT while expanding any previously seen symlinks."""
    current = VIRTUAL_ROOT
    rel = path_within_root[len(VIRTUAL_ROOT):].lstrip("/")
    queue = [p for p in rel.split("/") if p and p != "."]
    hops = 0
    while queue:
        part = queue.pop(0)
        if part == "..":
            current = posixpath.dirname(current)
            if not is_within_root(current, allow_root=True):
                fail(f"Path traversal escapes extraction root via symlink chain: {path_within_root}")
            continue
        nxt = posixpath.join(current, part)
        if not is_within_root(nxt, allow_root=False):
            fail(f"Resolved path escapes extraction root: {nxt}")
        if nxt in symlinks:
            hops += 1
            if hops > 40:
                fail(f"Symlink loop or excessive symlink depth in archive at: {nxt}")
            target = symlinks[nxt]
            target_resolved = posixpath.normpath(posixpath.join(posixpath.dirname(nxt), target))
            if not is_within_root(target_resolved, allow_root=True):
                fail(f"Symlink target escapes extraction root: {nxt} -> {target}")
            rem = [p for p in target_resolved[len(VIRTUAL_ROOT):].lstrip("/").split("/") if p and p != "."]
            current = VIRTUAL_ROOT
            queue = rem + queue
        else:
            current = nxt
    return current


try:
    with tarfile.open(archive_path, "r:*") as tf:
        members = tf.getmembers()
except Exception as exc:
    fail(f"Failed to inspect tar archive '{archive_path}': {exc}")

if not members:
    fail("Archive contains no entries.")

seen_symlinks = {}

for m in members:
    if m.isdev() or m.ischr() or m.isblk() or m.isfifo():
        fail(f"Forbidden device/FIFO member in archive: {m.name} (type={m.type!r})")
    if not (m.isreg() or m.isdir() or m.issym() or m.islnk()):
        fail(f"Unsupported or unsafe tar member type in archive: {m.name} (type={m.type!r})")

    posix_name = validate_rel_path("member path", m.name, allow_dotdot=False)
    norm_rel = posixpath.normpath(posix_name)
    if norm_rel in (".", "..") or norm_rel.startswith("../"):
        fail(f"Unsafe normalized member path in archive: {m.name}")

    member_virtual = posixpath.normpath(posixpath.join(VIRTUAL_ROOT, norm_rel))
    if not is_within_root(member_virtual, allow_root=False):
        fail(f"Archive member escapes extraction root: {m.name}")

    # Resolve parent directory chain (accounting for earlier symlinks) and verify it stays within root.
    parent_virtual = posixpath.dirname(member_virtual)
    if parent_virtual != VIRTUAL_ROOT:
        resolved_parent = resolve_with_symlinks(parent_virtual, seen_symlinks)
    else:
        resolved_parent = VIRTUAL_ROOT

    resolved_member_virtual = posixpath.normpath(
        posixpath.join(resolved_parent, posixpath.basename(member_virtual))
    )
    if not is_within_root(resolved_member_virtual, allow_root=False):
        fail(f"Archive member escapes extraction root via parent symlink: {m.name}")

    if m.issym():
        # Symlink target is relative to the member's (resolved) parent directory.
        link_posix = validate_rel_path(f"symlink target for '{m.name}'", m.linkname, allow_dotdot=True)
        resolved_link_raw = posixpath.normpath(posixpath.join(parent_virtual, link_posix))
        if not is_within_root(resolved_link_raw, allow_root=True):
            fail(f"Unsafe symlink escape in archive: {m.name} -> {m.linkname}")
        resolved_link = posixpath.normpath(posixpath.join(resolved_parent, link_posix))
        if not is_within_root(resolved_link, allow_root=True):
            fail(f"Unsafe chained symlink escape in archive: {m.name} -> {m.linkname}")
        if resolved_link != VIRTUAL_ROOT:
            resolve_with_symlinks(resolved_link, seen_symlinks)
        seen_symlinks[member_virtual] = link_posix
        seen_symlinks[resolved_member_virtual] = link_posix
    elif m.islnk():
        # Hardlink target is relative to the extraction root; disallow absolute paths and '..'.
        link_posix = validate_rel_path(f"hardlink target for '{m.name}'", m.linkname, allow_dotdot=False)
        norm_link = posixpath.normpath(link_posix)
        if norm_link in (".", "..") or norm_link.startswith("../"):
            fail(f"Unsafe hardlink target in archive: {m.name} -> {m.linkname}")
        resolved_hardlink = posixpath.normpath(posixpath.join(VIRTUAL_ROOT, norm_link))
        if not is_within_root(resolved_hardlink, allow_root=False):
            fail(f"Unsafe hardlink escape in archive: {m.name} -> {m.linkname}")
        resolve_with_symlinks(resolved_hardlink, seen_symlinks)

# Second pass: verify all symlinks (including forward-referenced chains) cannot resolve outside root.
for sym_path in list(seen_symlinks.keys()):
    resolve_with_symlinks(sym_path, seen_symlinks)
PYEOF
  then
    echo "[download-cef] ERROR: Archive safety inspection failed; refusing to extract." >&2
    return 1
  fi
}

verify_path_within_dir() {
  local base_dir="$1"
  local target_path="$2"

  python3 -c '
import os, sys
base = os.path.realpath(sys.argv[1])
target = os.path.realpath(sys.argv[2])
try:
    common = os.path.commonpath([base, target])
except ValueError:
    sys.exit(1)
if common != base:
    sys.stderr.write(f"[download-cef] ERROR: Path escapes expected directory: {target} (outside {base})\n")
    sys.exit(1)
' "${base_dir}" "${target_path}"
}

verify_macho_binary() {
  local binary_path="$1"
  local expected_arch="$2"

  if [[ ! -f "${binary_path}" || ! -s "${binary_path}" ]]; then
    echo "[download-cef] ERROR: Missing or empty Mach-O binary: ${binary_path}" >&2
    return 1
  fi

  local file_desc
  file_desc="$(file -bL "${binary_path}")"
  if [[ "${file_desc}" != *"Mach-O 64-bit"* || "${file_desc}" != *"${expected_arch}"* ]]; then
    echo "[download-cef] ERROR: Unexpected binary format for '${binary_path}'." >&2
    echo "  expected: Mach-O 64-bit (${expected_arch})" >&2
    echo "  actual:   ${file_desc}" >&2
    return 1
  fi

  local archs
  if ! archs="$(lipo -archs "${binary_path}" 2>&1)"; then
    echo "[download-cef] ERROR: lipo failed to inspect architectures of '${binary_path}': ${archs}" >&2
    return 1
  fi

  local found_arch=0
  local arch_token
  for arch_token in ${archs}; do
    if [[ "${arch_token}" == "${expected_arch}" ]]; then
      found_arch=1
      break
    fi
  done

  if [[ "${found_arch}" -ne 1 ]]; then
    echo "[download-cef] ERROR: Binary '${binary_path}' does not contain required architecture '${expected_arch}' (found: ${archs})." >&2
    return 1
  fi
}

verify_framework_codesign() {
  local framework_dir="$1"
  local main_binary="$2"
  local expected_arch="$3"

  echo "[download-cef] Verifying Chromium Embedded Framework Mach-O architecture (${expected_arch}) & code signature..." >&2

  verify_path_within_dir "${framework_dir}" "${main_binary}"
  verify_macho_binary "${main_binary}" "${expected_arch}"

  local sig_info=""
  if ! sig_info="$(codesign -dvv "${framework_dir}" 2>&1)"; then
    echo "[download-cef] ERROR: CEF framework has no readable code signature (${framework_dir}):" >&2
    echo "${sig_info}" >&2
    return 1
  fi

  if [[ "${sig_info}" != *"CodeDirectory"* || "${sig_info}" != *"hashes="* ]]; then
    echo "[download-cef] ERROR: CEF framework signature metadata is missing embedded CodeDirectory page hashes." >&2
    echo "${sig_info}" >&2
    return 1
  fi

  local code_sig_dir="${framework_dir}/_CodeSignature"
  local code_resources="${code_sig_dir}/CodeResources"
  local versioned_code_sig_dir="${framework_dir}/Versions/Current/_CodeSignature"
  local versioned_code_resources="${versioned_code_sig_dir}/CodeResources"

  if [[ -f "${code_resources}" || -f "${versioned_code_resources}" ]]; then
    # Full bundle signature present (Developer ID or sealed ad-hoc bundle): enforce strict deep verify.
    local full_verify_out=""
    if ! full_verify_out="$(codesign --verify --deep --strict --verbose=2 "${framework_dir}" 2>&1)"; then
      echo "[download-cef] ERROR: codesign --verify --deep --strict failed for sealed CEF framework:" >&2
      echo "${full_verify_out}" >&2
      return 1
    fi
    echo "[download-cef] Framework bundle signature verified OK (full sealed bundle: codesign --verify --deep --strict)." >&2
  else
    # A partial/corrupted _CodeSignature directory without CodeResources is never valid.
    if [[ -e "${code_sig_dir}" || -e "${versioned_code_sig_dir}" ]]; then
      echo "[download-cef] ERROR: Incomplete or tampered _CodeSignature directory (missing CodeResources) in ${framework_dir}." >&2
      return 1
    fi

    # Attempt strict deep verification first; official Spotify prebuilt CEF ships
    # arm64 linker-signed ad-hoc Mach-O binaries without `_CodeSignature/CodeResources`,
    # causing macOS codesign to report "code has no resources but signature indicates they must be present".
    local deep_verify_out=""
    if deep_verify_out="$(codesign --verify --deep --strict --verbose=2 "${framework_dir}" 2>&1)"; then
      echo "[download-cef] Framework bundle signature verified OK (codesign --verify --deep --strict)." >&2
    else
      if [[ "${deep_verify_out}" != *"code has no resources"* ]] \
         || [[ "${deep_verify_out}" == *"invalid signature"* ]] \
         || [[ "${deep_verify_out}" == *"modified"* ]] \
         || [[ "${deep_verify_out}" == *"not signed"* ]]; then
        echo "[download-cef] ERROR: CEF framework failed codesign --verify --deep --strict:" >&2
        echo "${deep_verify_out}" >&2
        return 1
      fi

      if [[ "${sig_info}" != *"linker-signed"* || "${sig_info}" != *"Sealed Resources=none"* ]]; then
        echo "[download-cef] ERROR: CEF framework failed bundle verification and is not a standard prebuilt linker-signed framework." >&2
        echo "  codesign --verify output: ${deep_verify_out}" >&2
        echo "  codesign -dvv metadata:" >&2
        echo "${sig_info}" >&2
        return 1
      fi

      # Verify every embedded 4KB code-page hash in the main Mach-O CodeDirectory.
      local bin_verify_out=""
      if ! bin_verify_out="$(codesign --verify --strict --ignore-resources --verbose=2 "${main_binary}" 2>&1)"; then
        echo "[download-cef] ERROR: CEF main Mach-O failed CodeDirectory integrity verification (possible tampering):" >&2
        echo "${bin_verify_out}" >&2
        return 1
      fi
      echo "[download-cef] Framework main Mach-O CodeDirectory verified OK (prebuilt adhoc,linker-signed; embedded page hashes intact)." >&2
    fi
  fi

  # Verify all bundled Mach-O dylibs under Libraries/ (strict codesign without --ignore-resources).
  local libraries_dir="${framework_dir}/Libraries"
  if [[ ! -d "${libraries_dir}" ]]; then
    echo "[download-cef] ERROR: Missing 'Libraries' directory inside ${framework_dir}." >&2
    return 1
  fi

  local dylib_count=0
  local dylib_path
  while IFS= read -r -d '' dylib_path; do
    dylib_count=$((dylib_count + 1))
    verify_path_within_dir "${framework_dir}" "${dylib_path}"
    verify_macho_binary "${dylib_path}" "${expected_arch}"
    local dylib_verify_out=""
    if ! dylib_verify_out="$(codesign --verify --strict --verbose=2 "${dylib_path}" 2>&1)"; then
      echo "[download-cef] ERROR: Bundled dylib failed codesign --verify --strict: ${dylib_path}" >&2
      echo "${dylib_verify_out}" >&2
      return 1
    fi
  done < <(find "${libraries_dir}/" -maxdepth 2 \( -type f -o -type l \) -name '*.dylib' -print0)

  if [[ "${dylib_count}" -eq 0 ]]; then
    echo "[download-cef] ERROR: No Mach-O '*.dylib' libraries found under ${libraries_dir}." >&2
    return 1
  fi

  echo "[download-cef] Verified ${dylib_count} bundled CEF dylib(s) (Mach-O ${expected_arch} + codesign --verify --strict)." >&2
}

verify_binary_sha256() {
  local label="$1"
  local file_path="$2"
  local expected_hash="$3"

  if [[ ! -f "${file_path}" ]]; then
    echo "[download-cef] ERROR: Missing expected file for SHA-256 verification (${label}): ${file_path}" >&2
    return 1
  fi

  expected_hash="$(validate_sha256_hex "${label}" "${expected_hash}")"
  local actual_hash
  actual_hash="$(shasum -a 256 "${file_path}" | awk '{print tolower($1)}')"
  if [[ "${actual_hash}" != "${expected_hash}" ]]; then
    echo "[download-cef] ERROR: ${label} SHA-256 mismatch (possible post-extraction tampering or ad-hoc re-signing)!" >&2
    echo "  file:     ${file_path}" >&2
    echo "  expected: ${expected_hash}" >&2
    echo "  actual:   ${actual_hash}" >&2
    return 1
  fi
}

verify_cef_installation() {
  local cef_root="$1"
  local expected_arch="$2"
  local enforce_pinned_hashes="$3"
  local override_fw_sha256="${4:-}"

  local framework_rel="Release/Chromium Embedded Framework.framework"
  local framework_dir="${cef_root}/${framework_rel}"
  local main_binary="${framework_dir}/Chromium Embedded Framework"
  local info_plist="${framework_dir}/Resources/Info.plist"

  if [[ ! -d "${framework_dir}" ]]; then
    echo "[download-cef] ERROR: Missing '${framework_rel}' in '${cef_root}'." >&2
    return 1
  fi

  if [[ ! -f "${main_binary}" || ! -s "${main_binary}" ]]; then
    echo "[download-cef] ERROR: Missing or empty CEF framework binary inside '${framework_rel}'." >&2
    return 1
  fi

  if [[ ! -f "${info_plist}" ]]; then
    echo "[download-cef] ERROR: Missing '${framework_rel}/Resources/Info.plist'." >&2
    return 1
  fi

  verify_path_within_dir "${framework_dir}" "${info_plist}"
  if command -v plutil >/dev/null 2>&1; then
    if ! plutil -lint "${info_plist}" >/dev/null 2>&1; then
      echo "[download-cef] ERROR: Invalid plist at '${info_plist}'." >&2
      return 1
    fi
  fi

  local required_headers=(
    "include/cef_app.h"
    "include/cef_browser.h"
    "include/cef_client.h"
    "include/cef_load_handler.h"
    "include/cef_request_handler.h"
    "include/cef_life_span_handler.h"
  )
  local hdr
  for hdr in "${required_headers[@]}"; do
    if [[ ! -f "${cef_root}/${hdr}" ]]; then
      echo "[download-cef] ERROR: Missing required CEF header '${hdr}' in '${cef_root}'." >&2
      return 1
    fi
  done

  verify_framework_codesign "${framework_dir}" "${main_binary}" "${expected_arch}"

  if [[ "${enforce_pinned_hashes}" -eq 1 ]]; then
    echo "[download-cef] Verifying pinned SHA-256 digests of CEF Mach-O binaries..." >&2
    verify_binary_sha256 "Chromium Embedded Framework" "${main_binary}" "${PINNED_FRAMEWORK_BINARY_SHA256}"
    verify_binary_sha256 "libcef_sandbox.dylib" "${framework_dir}/Libraries/libcef_sandbox.dylib" "${PINNED_DYLIB_LIBCEF_SANDBOX_SHA256}"
    verify_binary_sha256 "libvk_swiftshader.dylib" "${framework_dir}/Libraries/libvk_swiftshader.dylib" "${PINNED_DYLIB_LIBVK_SWIFTSHADER_SHA256}"
    verify_binary_sha256 "libvulkan.dylib" "${framework_dir}/Libraries/libvulkan.dylib" "${PINNED_DYLIB_LIBVULKAN_SHA256}"
    echo "[download-cef] Pinned framework & dylib SHA-256 digests verified OK." >&2
  elif [[ -n "${override_fw_sha256}" ]]; then
    echo "[download-cef] Verifying caller-supplied framework binary SHA-256..." >&2
    verify_binary_sha256 "PRISM_CEF_EXPECTED_FRAMEWORK_SHA256" "${main_binary}" "${override_fw_sha256}"
    echo "[download-cef] Framework binary SHA-256 verified OK." >&2
  fi
}

# ------------------------------------------------------------------------------
# Argument Parsing
# ------------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --proprietary-codecs)
      PROPRIETARY_CODECS=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --verify-only)
      VERIFY_ONLY=1
      shift
      ;;
    --verify-archive)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "[download-cef] ERROR: --verify-archive requires a file path." >&2
        exit 2
      fi
      VERIFY_ARCHIVE_PATH="$2"
      shift 2
      ;;
    --archive)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "[download-cef] ERROR: --archive requires a file path." >&2
        exit 2
      fi
      LOCAL_ARCHIVE_PATH="$2"
      shift 2
      ;;
    --version)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "[download-cef] ERROR: --version requires a value." >&2
        exit 2
      fi
      REQUESTED_VERSION="$2"
      shift 2
      ;;
    --sha256)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "[download-cef] ERROR: --sha256 requires a 64-character hex digest." >&2
        exit 2
      fi
      CLI_EXPECTED_SHA256="$2"
      shift 2
      ;;
    --dest)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "[download-cef] ERROR: --dest requires a directory path." >&2
        exit 2
      fi
      DEST_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[download-cef] ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "${VERIFY_ONLY}" -eq 1 && ( -n "${VERIFY_ARCHIVE_PATH}" || -n "${LOCAL_ARCHIVE_PATH}" || "${DRY_RUN}" -eq 1 ) ]]; then
  echo "[download-cef] ERROR: --verify-only cannot be combined with --dry-run, --archive, or --verify-archive." >&2
  exit 2
fi

if [[ -n "${VERIFY_ARCHIVE_PATH}" && -n "${LOCAL_ARCHIVE_PATH}" ]]; then
  echo "[download-cef] ERROR: --verify-archive and --archive cannot be used together." >&2
  exit 2
fi

EXPECTED_ARCH="$(expected_arch_for_platform "${CEF_PLATFORM}")"
validate_https_url "CEF_INDEX_URL" "${CEF_INDEX_URL}"
validate_https_url "CEF_CDN_BASE" "${CEF_CDN_BASE}"

# Normalize and validate caller-supplied SHA-256 overrides (if any).
USER_EXPECTED_SHA256=""
if [[ -n "${CLI_EXPECTED_SHA256}" ]]; then
  CLI_EXPECTED_SHA256="$(validate_sha256_hex "--sha256" "${CLI_EXPECTED_SHA256}")"
  USER_EXPECTED_SHA256="${CLI_EXPECTED_SHA256}"
fi
if [[ -n "${ENV_EXPECTED_SHA256}" ]]; then
  ENV_EXPECTED_SHA256="$(validate_sha256_hex "PRISM_CEF_EXPECTED_SHA256" "${ENV_EXPECTED_SHA256}")"
  if [[ -n "${USER_EXPECTED_SHA256}" && "${USER_EXPECTED_SHA256}" != "${ENV_EXPECTED_SHA256}" ]]; then
    echo "[download-cef] ERROR: Conflicting SHA-256 values between --sha256 and PRISM_CEF_EXPECTED_SHA256." >&2
    exit 2
  fi
  USER_EXPECTED_SHA256="${ENV_EXPECTED_SHA256}"
fi

OVERRIDE_FRAMEWORK_SHA256=""
if [[ -n "${EXPECTED_FRAMEWORK_SHA256_ENV}" ]]; then
  OVERRIDE_FRAMEWORK_SHA256="$(validate_sha256_hex "PRISM_CEF_EXPECTED_FRAMEWORK_SHA256" "${EXPECTED_FRAMEWORK_SHA256_ENV}")"
fi

# ------------------------------------------------------------------------------
# Mode 1: Standalone Existing-Installation Verification (--verify-only)
# ------------------------------------------------------------------------------
if [[ "${VERIFY_ONLY}" -eq 1 ]]; then
  require_commands python3 shasum codesign file lipo

  if [[ ! -d "${DEST_DIR}" ]]; then
    echo "[download-cef] ERROR: CEF installation directory not found: ${DEST_DIR}" >&2
    exit 1
  fi

  VERSION_STAMP="${DEST_DIR}/CEF_VERSION.txt"
  INSTALLED_VERSION=""
  INSTALLED_SHA256=""
  if [[ -f "${VERSION_STAMP}" ]]; then
    INSTALLED_VERSION="$(awk -F= '$1=="CEF_VERSION"{sub(/^[^=]*=/, ""); print; exit}' "${VERSION_STAMP}")"
    INSTALLED_SHA256="$(awk -F= '$1=="SHA256"{sub(/^[^=]*=/, ""); print tolower($0); exit}' "${VERSION_STAMP}")"
  fi

  ENFORCE_PINNED_HASHES=0
  if [[ "${CEF_PLATFORM}" == "${PINNED_CEF_PLATFORM}" ]] \
     && [[ -z "${REQUESTED_VERSION}" || "${REQUESTED_VERSION}" == "${PINNED_CEF_VERSION}" ]]; then
    # Default/pinned --verify-only MUST fail closed on missing/mismatched CEF_VERSION.txt
    # and NEVER silently downgrade ENFORCE_PINNED_HASHES to 0.
    if [[ ! -f "${VERSION_STAMP}" || -z "${INSTALLED_VERSION}" ]]; then
      echo "[download-cef] ERROR: Missing CEF_VERSION.txt or CEF_VERSION stamp at '${DEST_DIR}'; refusing to downgrade pinned verification." >&2
      exit 1
    fi
    if [[ "${INSTALLED_VERSION}" != "${PINNED_CEF_VERSION}" ]]; then
      echo "[download-cef] ERROR: Installed CEF version '${INSTALLED_VERSION}' does not match pinned version '${PINNED_CEF_VERSION}'." >&2
      echo "[download-cef] Refusing to bypass pinned SHA-256 checks. Pass --version '${INSTALLED_VERSION}' with PRISM_CEF_EXPECTED_FRAMEWORK_SHA256=<64-hex> to verify an unpinned installation explicitly." >&2
      exit 1
    fi

    ENFORCE_PINNED_HASHES=1
    if [[ -n "${INSTALLED_SHA256}" && "${INSTALLED_SHA256}" != "${PINNED_ARCHIVE_SHA256}" ]]; then
      echo "[download-cef] ERROR: CEF_VERSION.txt SHA256 (${INSTALLED_SHA256}) does not match pinned SHA-256 (${PINNED_ARCHIVE_SHA256})." >&2
      exit 1
    fi
    if [[ -n "${USER_EXPECTED_SHA256}" && "${USER_EXPECTED_SHA256}" != "${PINNED_ARCHIVE_SHA256}" ]]; then
      echo "[download-cef] ERROR: Provided SHA-256 does not match pinned archive SHA-256 (${PINNED_ARCHIVE_SHA256})." >&2
      exit 1
    fi
    if [[ -n "${OVERRIDE_FRAMEWORK_SHA256}" && "${OVERRIDE_FRAMEWORK_SHA256}" != "${PINNED_FRAMEWORK_BINARY_SHA256}" ]]; then
      echo "[download-cef] ERROR: PRISM_CEF_EXPECTED_FRAMEWORK_SHA256 does not match pinned framework binary SHA-256." >&2
      exit 1
    fi
  else
    # Unpinned --verify-only (explicit non-pinned --version or non-default platform)
    # MUST fail closed unless caller provides a valid 64-hex framework binary SHA-256.
    if [[ -z "${OVERRIDE_FRAMEWORK_SHA256}" ]]; then
      echo "[download-cef] ERROR: Refusing unpinned --verify-only (platform='${CEF_PLATFORM}', version='${REQUESTED_VERSION:-<default>}') without explicit PRISM_CEF_EXPECTED_FRAMEWORK_SHA256=<64-hex>." >&2
      exit 1
    fi
    if [[ -n "${REQUESTED_VERSION}" ]]; then
      if [[ ! -f "${VERSION_STAMP}" || -z "${INSTALLED_VERSION}" ]]; then
        echo "[download-cef] ERROR: Missing CEF_VERSION.txt or CEF_VERSION stamp at '${DEST_DIR}' while verifying requested version '${REQUESTED_VERSION}'." >&2
        exit 1
      fi
      if [[ "${INSTALLED_VERSION}" != "${REQUESTED_VERSION}" ]]; then
        echo "[download-cef] ERROR: Installed CEF version '${INSTALLED_VERSION}' does not match requested '${REQUESTED_VERSION}'." >&2
        exit 1
      fi
    fi
  fi

  verify_cef_installation "${DEST_DIR}" "${EXPECTED_ARCH}" "${ENFORCE_PINNED_HASHES}" "${OVERRIDE_FRAMEWORK_SHA256}"

  echo "[download-cef] Verification PASSED for CEF installation at ${DEST_DIR} (version=${INSTALLED_VERSION:-unknown}, arch=${EXPECTED_ARCH}, pinned_binary_hashes=${ENFORCE_PINNED_HASHES})."
  exit 0
fi

# ------------------------------------------------------------------------------
# Release Resolution: Pinned Local Manifest vs. Fail-Closed Custom Version
# ------------------------------------------------------------------------------
USE_PINNED=0
USE_PINNED_PROPRIETARY=0
if [[ "${PROPRIETARY_CODECS}" -eq 1 ]] \
   && [[ "${CEF_PLATFORM}" == "${PINNED_CEF_PLATFORM}" ]] \
   && [[ -z "${REQUESTED_VERSION}" || "${REQUESTED_VERSION}" == "${PINNED_PROP_CEF_VERSION}" ]]; then
  USE_PINNED_PROPRIETARY=1
elif [[ "${PROPRIETARY_CODECS}" -eq 0 ]] \
   && [[ "${CEF_PLATFORM}" == "${PINNED_CEF_PLATFORM}" ]] \
   && [[ -z "${REQUESTED_VERSION}" || "${REQUESTED_VERSION}" == "${PINNED_CEF_VERSION}" ]]; then
  USE_PINNED=1
fi

CEF_VERSION=""
CHROMIUM_VERSION=""
CEF_CHANNEL=""
ARCHIVE_NAME=""
DOWNLOAD_URL=""
EXPECTED_SHA256=""
EXPECTED_SHA1=""
ARCHIVE_SIZE=""
LAST_MODIFIED=""
PIN_MODE=""

if [[ "${USE_PINNED_PROPRIETARY}" -eq 1 ]]; then
  require_commands python3 shasum

  if [[ -n "${USER_EXPECTED_SHA256}" && "${USER_EXPECTED_SHA256}" != "${PINNED_PROP_ARCHIVE_SHA256}" ]]; then
    echo "[download-cef] ERROR: Supplied SHA-256 conflicts with pinned proprietary-codecs SHA-256 for ${PINNED_PROP_CEF_VERSION}." >&2
    exit 1
  fi
  if [[ -n "${OVERRIDE_FRAMEWORK_SHA256}" && "${OVERRIDE_FRAMEWORK_SHA256}" != "${PINNED_PROP_FRAMEWORK_BINARY_SHA256}" ]]; then
    echo "[download-cef] ERROR: Supplied PRISM_CEF_EXPECTED_FRAMEWORK_SHA256 conflicts with pinned proprietary-codecs framework SHA-256." >&2
    exit 1
  fi

  CEF_VERSION="${PINNED_PROP_CEF_VERSION}"
  CHROMIUM_VERSION="${PINNED_PROP_CHROMIUM_VERSION}"
  CEF_CHANNEL="${PINNED_PROP_CEF_CHANNEL}"
  ARCHIVE_NAME="${PINNED_PROP_ARCHIVE_NAME}"
  DOWNLOAD_URL="${PINNED_PROP_DOWNLOAD_URL}"
  validate_https_url "DOWNLOAD_URL" "${DOWNLOAD_URL}"
  EXPECTED_SHA256="${PINNED_PROP_ARCHIVE_SHA256}"
  OVERRIDE_FRAMEWORK_SHA256="${PINNED_PROP_FRAMEWORK_BINARY_SHA256}"
  EXPECTED_SHA1=""
  ARCHIVE_SIZE="${PINNED_PROP_ARCHIVE_SIZE}"
  LAST_MODIFIED=""
  PIN_MODE="pinned-proprietary-codecs"
elif [[ "${USE_PINNED}" -eq 1 ]]; then
  require_commands python3 shasum

  if [[ -n "${USER_EXPECTED_SHA256}" && "${USER_EXPECTED_SHA256}" != "${PINNED_ARCHIVE_SHA256}" ]]; then
    echo "[download-cef] ERROR: Supplied SHA-256 (${USER_EXPECTED_SHA256}) conflicts with pinned SHA-256 (${PINNED_ARCHIVE_SHA256}) for ${PINNED_CEF_VERSION}. Refusing to weaken local pin." >&2
    exit 1
  fi
  if [[ -n "${OVERRIDE_FRAMEWORK_SHA256}" && "${OVERRIDE_FRAMEWORK_SHA256}" != "${PINNED_FRAMEWORK_BINARY_SHA256}" ]]; then
    echo "[download-cef] ERROR: Supplied PRISM_CEF_EXPECTED_FRAMEWORK_SHA256 conflicts with pinned framework SHA-256 for ${PINNED_CEF_VERSION}." >&2
    exit 1
  fi

  CEF_VERSION="${PINNED_CEF_VERSION}"
  CHROMIUM_VERSION="${PINNED_CHROMIUM_VERSION}"
  CEF_CHANNEL="${PINNED_CEF_CHANNEL}"
  ARCHIVE_NAME="${PINNED_ARCHIVE_NAME}"
  DOWNLOAD_URL="$(build_https_download_url "${CEF_CDN_BASE}" "${ARCHIVE_NAME}")"
  EXPECTED_SHA256="${PINNED_ARCHIVE_SHA256}"
  EXPECTED_SHA1="${PINNED_ARCHIVE_SHA1}"
  ARCHIVE_SIZE="${PINNED_ARCHIVE_SIZE}"
  LAST_MODIFIED="${PINNED_LAST_MODIFIED}"
  PIN_MODE="pinned"
else
  # Fail-Closed gate for any unpinned version or non-default platform.
  if [[ -z "${USER_EXPECTED_SHA256}" ]]; then
    echo "[download-cef] ERROR: Refusing unpinned CEF release (platform='${CEF_PLATFORM}', version='${REQUESTED_VERSION:-<default>}') without explicit SHA-256." >&2
    echo "[download-cef] Set PRISM_CEF_EXPECTED_SHA256=<64-hex> or pass --sha256 <64-hex> to verify an unpinned release." >&2
    exit 1
  fi

  EXPECTED_SHA256="${USER_EXPECTED_SHA256}"
  PIN_MODE="custom-sha256"

  if [[ -n "${VERIFY_ARCHIVE_PATH}" || -n "${LOCAL_ARCHIVE_PATH}" ]]; then
    require_commands python3 shasum tar
    CEF_VERSION="${REQUESTED_VERSION:-custom-local}"
    CHROMIUM_VERSION="unknown"
    CEF_CHANNEL="custom"
    ARCHIVE_NAME="$(basename "${VERIFY_ARCHIVE_PATH:-${LOCAL_ARCHIVE_PATH}}")"
    DOWNLOAD_URL="${CEF_CDN_BASE%/}/$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "${ARCHIVE_NAME}")"
    validate_https_url "DOWNLOAD_URL" "${DOWNLOAD_URL}"
    ARCHIVE_SIZE="0"
    LAST_MODIFIED=""
  else
    require_commands curl python3 shasum

    echo "[download-cef] Querying Spotify CEF Automated Builds index (${CEF_PLATFORM}, version=${REQUESTED_VERSION}) over HTTPS..." >&2

    read -r -d '' QUERY_PY_SCRIPT <<'PYEOF' || true
import json
import sys
import urllib.parse

platform = sys.argv[1]
requested_version = sys.argv[2].strip()
cdn_base = sys.argv[3].rstrip("/")

if not cdn_base.startswith("https://"):
    sys.stderr.write("[download-cef] ERROR: CDN base must use https://\n")
    sys.exit(1)

try:
    index = json.load(sys.stdin)
except Exception as exc:
    sys.stderr.write(f"[download-cef] ERROR: Failed to parse Spotify CEF index JSON: {exc}\n")
    sys.exit(1)

platform_entry = index.get(platform)
if not isinstance(platform_entry, dict):
    sys.stderr.write(f"[download-cef] ERROR: Platform '{platform}' not found in index.\n")
    sys.exit(1)

versions = platform_entry.get("versions", [])
if not isinstance(versions, list) or not versions:
    sys.stderr.write(f"[download-cef] ERROR: No versions listed for platform '{platform}'.\n")
    sys.exit(1)

def pick_minimal_file(ver_entry):
    files = ver_entry.get("files", [])
    minimal_files = [
        f for f in files
        if isinstance(f, dict) and f.get("type") == "minimal" and f.get("name")
    ]
    if not minimal_files:
        return None
    for f in minimal_files:
        if f["name"].endswith(".tar.xz"):
            return f
    for f in minimal_files:
        if f["name"].endswith(".tar.bz2"):
            return f
    return minimal_files[0]

def select_release():
    if requested_version:
        for channel_filter in ("stable", None):
            for v in versions:
                if channel_filter and v.get("channel") != channel_filter:
                    continue
                if v.get("cef_version") == requested_version:
                    mf = pick_minimal_file(v)
                    if mf:
                        return v, mf
        for channel_filter in ("stable", None):
            for v in versions:
                if channel_filter and v.get("channel") != channel_filter:
                    continue
                cef_v = str(v.get("cef_version", ""))
                chr_v = str(v.get("chromium_version", ""))
                if cef_v.startswith(requested_version) or chr_v.startswith(requested_version):
                    mf = pick_minimal_file(v)
                    if mf:
                        return v, mf
        return None, None

    for v in versions:
        if v.get("channel") != "stable":
            continue
        mf = pick_minimal_file(v)
        if mf:
            return v, mf
    return None, None

selected_ver, selected_file = select_release()
if not selected_ver or not selected_file:
    sys.stderr.write(
        f"[download-cef] ERROR: No minimal '{platform}' release matching version '{requested_version}'.\n"
    )
    sys.exit(1)

filename = selected_file["name"]
if filename.startswith("-") or "/" in filename or "\\" in filename or ".." in filename:
    sys.stderr.write(f"[download-cef] ERROR: Unsafe archive filename from remote index: {filename}\n")
    sys.exit(1)

download_url = f"{cdn_base}/{urllib.parse.quote(filename, safe='')}"
cef_version = str(selected_ver.get("cef_version", ""))
chromium_version = str(selected_ver.get("chromium_version", ""))
channel = str(selected_ver.get("channel", ""))
sha1 = str(selected_file.get("sha1", "")).lower()
size_bytes = str(selected_file.get("size", 0))
last_modified = str(selected_file.get("last_modified", ""))

print("\t".join([
    cef_version,
    chromium_version,
    channel,
    filename,
    download_url,
    sha1,
    size_bytes,
    last_modified,
]))
PYEOF

    METADATA_OUTPUT="$(
      curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --retry 3 --retry-delay 1 --connect-timeout 15 --max-time 60 "${CEF_INDEX_URL}" \
      | python3 -c "${QUERY_PY_SCRIPT}" "${CEF_PLATFORM}" "${REQUESTED_VERSION}" "${CEF_CDN_BASE}"
    )"

    IFS=$'\t' read -r \
      CEF_VERSION \
      CHROMIUM_VERSION \
      CEF_CHANNEL \
      ARCHIVE_NAME \
      DOWNLOAD_URL \
      EXPECTED_SHA1 \
      ARCHIVE_SIZE \
      LAST_MODIFIED <<< "${METADATA_OUTPUT}"

    if [[ -z "${CEF_VERSION}" || -z "${DOWNLOAD_URL}" ]]; then
      echo "[download-cef] ERROR: Incomplete metadata parsed from Spotify CEF index." >&2
      exit 1
    fi
    validate_https_url "DOWNLOAD_URL" "${DOWNLOAD_URL}"
  fi
fi

# ------------------------------------------------------------------------------
# Mode 2: Standalone Archive Verification (--verify-archive)
# ------------------------------------------------------------------------------
if [[ -n "${VERIFY_ARCHIVE_PATH}" ]]; then
  require_commands python3 shasum tar
  ACTUAL_SHA256="$(verify_archive_sha256 "${VERIFY_ARCHIVE_PATH}" "${EXPECTED_SHA256}")"
  inspect_archive_safety "${VERIFY_ARCHIVE_PATH}"
  echo "[download-cef] Archive verification PASSED: ${VERIFY_ARCHIVE_PATH} (SHA256=${ACTUAL_SHA256})"
  exit 0
fi

# Emit resolved metadata summary (retains SHA1 for legacy test compatibility;
# SHA256 is authoritative for all integrity enforcement).
echo "CEF_PLATFORM=${CEF_PLATFORM}"
echo "CEF_VERSION=${CEF_VERSION}"
echo "CHROMIUM_VERSION=${CHROMIUM_VERSION}"
echo "CEF_CHANNEL=${CEF_CHANNEL}"
echo "PIN_MODE=${PIN_MODE}"
if [[ "${PROPRIETARY_CODECS}" -eq 1 ]]; then
  echo "PROPRIETARY_CODECS=true"
  echo "FRAMEWORK_SHA256=${PINNED_PROP_FRAMEWORK_BINARY_SHA256}"
fi
echo "ARCHIVE_NAME=${ARCHIVE_NAME}"
echo "DOWNLOAD_URL=${DOWNLOAD_URL}"
echo "SHA256=${EXPECTED_SHA256}"
if [[ "${USE_PINNED}" -eq 1 ]]; then
  echo "FRAMEWORK_SHA256=${PINNED_FRAMEWORK_BINARY_SHA256}"
fi
if [[ -n "${EXPECTED_SHA1}" ]]; then
  echo "SHA1=${EXPECTED_SHA1}"
fi
echo "SIZE_BYTES=${ARCHIVE_SIZE}"
echo "LAST_MODIFIED=${LAST_MODIFIED}"
echo "DEST_DIR=${DEST_DIR}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "[download-cef] Dry-run complete (no archive downloaded)."
  exit 0
fi

# ------------------------------------------------------------------------------
# Mode 3: Download (or Local Archive) + SHA-256 + Extract + Full Verification
# ------------------------------------------------------------------------------
require_commands curl python3 shasum tar codesign file lipo

# Check whether an identical and intact CEF installation is already present.
VERSION_STAMP="${DEST_DIR}/CEF_VERSION.txt"
if [[ "${FORCE}" -eq 0 && -z "${LOCAL_ARCHIVE_PATH}" && -f "${VERSION_STAMP}" ]]; then
  STAMP_VERSION="$(awk -F= '$1=="CEF_VERSION"{sub(/^[^=]*=/, ""); print; exit}' "${VERSION_STAMP}")"
  STAMP_SHA256="$(awk -F= '$1=="SHA256"{sub(/^[^=]*=/, ""); print tolower($0); exit}' "${VERSION_STAMP}")"
  if [[ "${STAMP_VERSION}" == "${CEF_VERSION}" ]] \
     && [[ ( -n "${STAMP_SHA256}" && "${STAMP_SHA256}" == "${EXPECTED_SHA256}" ) || ( -z "${STAMP_SHA256}" && "${USE_PINNED}" -eq 1 ) ]]; then
    if verify_cef_installation "${DEST_DIR}" "${EXPECTED_ARCH}" "${USE_PINNED}" "${OVERRIDE_FRAMEWORK_SHA256}"; then
      echo "[download-cef] Verified CEF ${CEF_VERSION} is already installed and intact at ${DEST_DIR}."
      exit 0
    else
      echo "[download-cef] WARN: Existing CEF installation at ${DEST_DIR} failed integrity checks; re-installing cleanly..." >&2
    fi
  fi
fi

TMP_BASE="${TMPDIR:-/tmp}"
TMP_ROOT="$(mktemp -d "${TMP_BASE%/}/prism-cef-download.XXXXXX")"
cleanup() {
  rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

EXTRACT_DIR="${TMP_ROOT}/extracted"
mkdir -p "${EXTRACT_DIR}"

if [[ -n "${LOCAL_ARCHIVE_PATH}" ]]; then
  ARCHIVE_PATH="${LOCAL_ARCHIVE_PATH}"
  ARCHIVE_NAME="$(basename "${LOCAL_ARCHIVE_PATH}")"
  echo "[download-cef] Using local archive ${ARCHIVE_PATH}..." >&2
else
  validate_https_url "DOWNLOAD_URL" "${DOWNLOAD_URL}"
  ARCHIVE_PATH="${TMP_ROOT}/${ARCHIVE_NAME}"
  echo "[download-cef] Downloading ${ARCHIVE_NAME} (${ARCHIVE_SIZE} bytes) over HTTPS..." >&2
  curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar \
    -o "${ARCHIVE_PATH}" "${DOWNLOAD_URL}"
fi

# Strictly enforce SHA-256 BEFORE touching tar or extracting anything.
if ! ACTUAL_SHA256="$(verify_archive_sha256 "${ARCHIVE_PATH}" "${EXPECTED_SHA256}")"; then
  if [[ -z "${LOCAL_ARCHIVE_PATH}" ]]; then
    rm -f "${ARCHIVE_PATH}"
  fi
  exit 1
fi

inspect_archive_safety "${ARCHIVE_PATH}"

echo "[download-cef] Extracting ${ARCHIVE_NAME}..." >&2
case "${ARCHIVE_NAME}" in
  *.tar.bz2)
    tar -xjf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"
    ;;
  *.tar.xz)
    tar -xJf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"
    ;;
  *.tar.gz|*.tgz)
    tar -xzf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"
    ;;
  *)
    tar -xf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"
    ;;
esac

# Locate the top-level extracted cef_binary_* directory.
EXTRACTED_TOP="$(find "${EXTRACT_DIR}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [[ -z "${EXTRACTED_TOP}" || ! -d "${EXTRACTED_TOP}" ]]; then
  echo "[download-cef] ERROR: Extracted archive did not contain a top-level directory." >&2
  exit 1
fi

# Validate extracted CEF framework, headers, Mach-O architecture, codesign, and
# pinned binary digests BEFORE moving anything into DEST_DIR.
verify_cef_installation "${EXTRACTED_TOP}" "${EXPECTED_ARCH}" "${USE_PINNED}" "${OVERRIDE_FRAMEWORK_SHA256}"

FRAMEWORK_REL="Release/Chromium Embedded Framework.framework"
ACTUAL_FRAMEWORK_SHA256="$(shasum -a 256 "${EXTRACTED_TOP}/${FRAMEWORK_REL}/Chromium Embedded Framework" | awk '{print tolower($1)}')"

mkdir -p "$(dirname "${DEST_DIR}")"
rm -rf "${DEST_DIR}"
mv "${EXTRACTED_TOP}" "${DEST_DIR}"

# Provide a top-level symlink so bundle-app.sh and linker paths can find the framework
# directly at `${DEST_DIR}/Chromium Embedded Framework.framework` as well as `Release/...`.
ln -sfn "${FRAMEWORK_REL}" "${DEST_DIR}/Chromium Embedded Framework.framework"

{
  echo "CEF_PLATFORM=${CEF_PLATFORM}"
  echo "CEF_VERSION=${CEF_VERSION}"
  echo "CHROMIUM_VERSION=${CHROMIUM_VERSION}"
  echo "CEF_CHANNEL=${CEF_CHANNEL}"
  echo "PIN_MODE=${PIN_MODE}"
  echo "ARCHIVE_NAME=${ARCHIVE_NAME}"
  echo "DOWNLOAD_URL=${DOWNLOAD_URL}"
  echo "SHA256=${ACTUAL_SHA256}"
  echo "FRAMEWORK_SHA256=${ACTUAL_FRAMEWORK_SHA256}"
  if [[ -n "${EXPECTED_SHA1}" ]]; then
    echo "SHA1=${EXPECTED_SHA1}"
  fi
} > "${DEST_DIR}/CEF_VERSION.txt"

echo "[download-cef] Installed and verified CEF ${CEF_VERSION} at ${DEST_DIR}"
echo "[download-cef] Archive SHA-256:   ${ACTUAL_SHA256}"
echo "[download-cef] Framework SHA-256: ${ACTUAL_FRAMEWORK_SHA256}"
echo "[download-cef] Framework:         ${DEST_DIR}/Chromium Embedded Framework.framework"
echo "[download-cef] Headers:           ${DEST_DIR}/include"
