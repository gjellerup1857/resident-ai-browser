#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Project Prism for macOS — Prebuilt CEF Downloader (Spotify Automated Builds)
# ==============================================================================
# Queries https://cef-builds.spotifycdn.com/index.json for macOS arm64 minimal
# distributions, verifies SHA-1 via `shasum -a 1`, extracts headers & framework,
# and validates layout integrity for `macos/CefBridge` and `bundle-app.sh`.
# ==============================================================================

readonly CEF_INDEX_URL="${PRISM_CEF_INDEX_URL:-https://cef-builds.spotifycdn.com/index.json}"
readonly CEF_CDN_BASE="${PRISM_CEF_CDN_BASE:-https://cef-builds.spotifycdn.com}"
readonly CEF_PLATFORM="${PRISM_CEF_PLATFORM:-macosarm64}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN=0
FORCE=0
REQUESTED_VERSION=""
DEST_DIR="${MACOS_DIR}/ThirdParty/CEF"

usage() {
  cat <<'EOF'
Usage: download-cef.sh [OPTIONS]

Download and verify prebuilt CEF (Chromium Embedded Framework) for macOS arm64
from Spotify CEF Automated Builds (https://cef-builds.spotifycdn.com/index.json).

Options:
  --dry-run            Query Spotify index and print version, URL, and SHA-1 without downloading.
  --version <ver>      Select a specific CEF version (exact or prefix match, e.g. 156.0.33).
  --dest <dir>         Target directory for extracted CEF (default: macos/ThirdParty/CEF).
  --force              Re-download and re-extract even if matching version is already installed.
  -h, --help           Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --version)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "[download-cef] ERROR: --version requires a value." >&2
        exit 2
      fi
      REQUESTED_VERSION="$2"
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

for cmd in curl python3 shasum tar; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "[download-cef] ERROR: Required command '${cmd}' not found in PATH." >&2
    exit 1
  fi
done

echo "[download-cef] Querying Spotify CEF Automated Builds index (${CEF_PLATFORM})..." >&2

read -r -d '' QUERY_PY_SCRIPT <<'PYEOF' || true
import json
import sys
import urllib.parse

platform = sys.argv[1]
requested_version = sys.argv[2].strip()
cdn_base = sys.argv[3].rstrip("/")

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
        if isinstance(f, dict) and f.get("type") == "minimal" and f.get("name") and f.get("sha1")
    ]
    if not minimal_files:
        return None
    # Prefer .tar.bz2 if the same version ships both; otherwise take the first minimal archive (.tar.xz/.tar.bz2).
    for f in minimal_files:
        if f["name"].endswith(".tar.bz2"):
            return f
    return minimal_files[0]

def select_release():
    if requested_version:
        # Pass 1: exact cef_version match (prefer stable)
        for channel_filter in ("stable", None):
            for v in versions:
                if channel_filter and v.get("channel") != channel_filter:
                    continue
                if v.get("cef_version") == requested_version:
                    mf = pick_minimal_file(v)
                    if mf:
                        return v, mf
        # Pass 2: prefix match on cef_version or chromium_version (prefer stable)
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

    # Default: latest stable minimal release for platform (index is ordered newest-first).
    for v in versions:
        if v.get("channel") != "stable":
            continue
        mf = pick_minimal_file(v)
        if mf:
            return v, mf
    return None, None

selected_ver, selected_file = select_release()
if not selected_ver or not selected_file:
    if requested_version:
        sys.stderr.write(
            f"[download-cef] ERROR: No minimal '{platform}' release matching version '{requested_version}'.\n"
        )
    else:
        sys.stderr.write(
            f"[download-cef] ERROR: No stable minimal release found for platform '{platform}'.\n"
        )
    sys.exit(1)

filename = selected_file["name"]
download_url = f"{cdn_base}/{urllib.parse.quote(filename, safe='')}"
cef_version = str(selected_ver.get("cef_version", ""))
chromium_version = str(selected_ver.get("chromium_version", ""))
channel = str(selected_ver.get("channel", ""))
sha1 = str(selected_file.get("sha1", "")).lower()
size_bytes = str(selected_file.get("size", 0))
last_modified = str(selected_file.get("last_modified", ""))

# Emit tab-separated fields on a single line for safe shell parsing.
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
  curl -fsSL --retry 3 --retry-delay 1 --connect-timeout 15 --max-time 60 "${CEF_INDEX_URL}" \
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

if [[ -z "${CEF_VERSION}" || -z "${DOWNLOAD_URL}" || -z "${EXPECTED_SHA1}" ]]; then
  echo "[download-cef] ERROR: Incomplete metadata parsed from Spotify CEF index." >&2
  exit 1
fi

echo "CEF_PLATFORM=${CEF_PLATFORM}"
echo "CEF_VERSION=${CEF_VERSION}"
echo "CHROMIUM_VERSION=${CHROMIUM_VERSION}"
echo "CEF_CHANNEL=${CEF_CHANNEL}"
echo "ARCHIVE_NAME=${ARCHIVE_NAME}"
echo "DOWNLOAD_URL=${DOWNLOAD_URL}"
echo "SHA1=${EXPECTED_SHA1}"
echo "SIZE_BYTES=${ARCHIVE_SIZE}"
echo "LAST_MODIFIED=${LAST_MODIFIED}"
echo "DEST_DIR=${DEST_DIR}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "[download-cef] Dry-run complete (no archive downloaded)."
  exit 0
fi

# Check whether an identical verified CEF distribution is already installed.
VERSION_STAMP="${DEST_DIR}/CEF_VERSION.txt"
if [[ "${FORCE}" -eq 0 && -f "${VERSION_STAMP}" ]]; then
  if grep -qx "CEF_VERSION=${CEF_VERSION}" "${VERSION_STAMP}" \
     && grep -qx "SHA1=${EXPECTED_SHA1}" "${VERSION_STAMP}" \
     && [[ -d "${DEST_DIR}/include" ]] \
     && [[ -d "${DEST_DIR}/Release/Chromium Embedded Framework.framework" ]]; then
    echo "[download-cef] Verified CEF ${CEF_VERSION} is already installed at ${DEST_DIR}."
    exit 0
  fi
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/prism-cef-download.XXXXXX")"
cleanup() {
  rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

ARCHIVE_PATH="${TMP_ROOT}/${ARCHIVE_NAME}"
EXTRACT_DIR="${TMP_ROOT}/extracted"
mkdir -p "${EXTRACT_DIR}"

echo "[download-cef] Downloading ${ARCHIVE_NAME} (${ARCHIVE_SIZE} bytes)..." >&2
curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar \
  -o "${ARCHIVE_PATH}" "${DOWNLOAD_URL}"

echo "[download-cef] Verifying SHA-1 checksum via shasum -a 1..." >&2
ACTUAL_SHA1="$(shasum -a 1 "${ARCHIVE_PATH}" | awk '{print tolower($1)}')"
if [[ "${ACTUAL_SHA1}" != "${EXPECTED_SHA1}" ]]; then
  echo "[download-cef] ERROR: SHA-1 mismatch!" >&2
  echo "  expected: ${EXPECTED_SHA1}" >&2
  echo "  actual:   ${ACTUAL_SHA1}" >&2
  rm -f "${ARCHIVE_PATH}"
  exit 1
fi
echo "[download-cef] SHA-1 verified OK: ${ACTUAL_SHA1}" >&2

echo "[download-cef] Extracting ${ARCHIVE_NAME}..." >&2
case "${ARCHIVE_NAME}" in
  *.tar.bz2)
    tar -xjf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"
    ;;
  *.tar.xz)
    tar -xJf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"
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

# Validate required CEF framework and header layout before installing into DEST_DIR.
FRAMEWORK_REL="Release/Chromium Embedded Framework.framework"
if [[ ! -d "${EXTRACTED_TOP}/${FRAMEWORK_REL}" ]]; then
  echo "[download-cef] ERROR: Missing '${FRAMEWORK_REL}' in extracted CEF archive." >&2
  exit 1
fi

if [[ ! -f "${EXTRACTED_TOP}/${FRAMEWORK_REL}/Chromium Embedded Framework" ]]; then
  echo "[download-cef] ERROR: Missing CEF framework binary inside '${FRAMEWORK_REL}'." >&2
  exit 1
fi

REQUIRED_HEADERS=(
  "include/cef_app.h"
  "include/cef_browser.h"
  "include/cef_client.h"
  "include/cef_load_handler.h"
  "include/cef_request_handler.h"
  "include/cef_life_span_handler.h"
)
for hdr in "${REQUIRED_HEADERS[@]}"; do
  if [[ ! -f "${EXTRACTED_TOP}/${hdr}" ]]; then
    echo "[download-cef] ERROR: Missing required CEF header '${hdr}'." >&2
    exit 1
  fi
done

mkdir -p "$(dirname "${DEST_DIR}")"
rm -rf "${DEST_DIR}"
mv "${EXTRACTED_TOP}" "${DEST_DIR}"

# Provide a top-level symlink so bundle-app.sh and linker paths can find the framework
# directly at `${DEST_DIR}/Chromium Embedded Framework.framework` as well as `Release/...`.
ln -sfn "${FRAMEWORK_REL}" "${DEST_DIR}/Chromium Embedded Framework.framework"

cat > "${DEST_DIR}/CEF_VERSION.txt" <<EOF
CEF_PLATFORM=${CEF_PLATFORM}
CEF_VERSION=${CEF_VERSION}
CHROMIUM_VERSION=${CHROMIUM_VERSION}
CEF_CHANNEL=${CEF_CHANNEL}
ARCHIVE_NAME=${ARCHIVE_NAME}
DOWNLOAD_URL=${DOWNLOAD_URL}
SHA1=${ACTUAL_SHA1}
EOF

echo "[download-cef] Installed and verified CEF ${CEF_VERSION} at ${DEST_DIR}"
echo "[download-cef] Framework: ${DEST_DIR}/Chromium Embedded Framework.framework"
echo "[download-cef] Headers:   ${DEST_DIR}/include"
