#!/usr/bin/env bash
set -euo pipefail

# Project Prism for macOS — Inside-out Hardened Runtime Signing, DMG Packaging & Apple Notarization
# Usage:
#   ./macos/scripts/sign-and-notarize.sh --adhoc --skip-notarize
#   ./macos/scripts/sign-and-notarize.sh --identity "Developer ID Application: ..." \
#                                        --notary-profile "prism-notary"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_PATH="${MACOS_DIR}/build/Prism.app"
DMG_PATH="${MACOS_DIR}/build/ProjectPrism-macOS-arm64.dmg"
MAIN_ENTITLEMENTS="${MACOS_DIR}/Packaging/Prism.entitlements"
HELPER_ENTITLEMENTS="${MACOS_DIR}/Packaging/PrismHelper.entitlements"

ADHOC=0
SIGN_IDENTITY="${DEVELOPER_ID_APP:-}"
EXPLICIT_IDENTITY=0
NOTARY_PROFILE="${APPLE_NOTARY_PROFILE:-}"
SKIP_NOTARIZE=0

usage() {
  cat <<'EOF'
Usage: sign-and-notarize.sh [OPTIONS]

Perform inside-out Hardened Runtime code signing on Prism.app, verify signature
integrity (`codesign --verify --deep --strict`), package a verified UDZO `.dmg`
(`hdiutil verify`), and optionally submit for Apple Notarization & stapling.

Options:
  --app <path>                  Path to Prism.app bundle
                                (default: macos/build/Prism.app).
  --dmg <path>                  Destination .dmg path
                                (default: macos/build/ProjectPrism-macOS-arm64.dmg).
  --adhoc                       Sign locally with ad-hoc identity `-` and embedded
                                entitlements (without --options runtime so CEF
                                dlopen succeeds; requires --skip-notarize).
  --identity "<name>"           Apple Developer ID Application signing identity
                                (or set DEVELOPER_ID_APP). Enables --timestamp
                                and --options runtime.
  --notary-profile "<profile>"  Keychain profile for `xcrun notarytool`
                                (or set APPLE_NOTARY_PROFILE).
  --skip-notarize               Skip online Apple Notarization and stapling; still
                                executes full signing, strict verification, and
                                verified `.dmg` packaging.
  --entitlements <path>         Main app entitlements plist
                                (default: macos/Packaging/Prism.entitlements).
  --helper-entitlements <path>  CEF Helper entitlements plist
                                (default: macos/Packaging/PrismHelper.entitlements).
  -h, --help                    Show this help message.

Examples:
  # Local / CI verification without a paid Developer ID certificate:
  ./macos/scripts/sign-and-notarize.sh --adhoc --skip-notarize

  # Production release with Developer ID signing + Apple Notarization:
  ./macos/scripts/sign-and-notarize.sh \
    --identity "Developer ID Application: Your Name (TEAMID)" \
    --notary-profile "prism-notary"
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --app requires a path argument" >&2
        exit 2
      fi
      APP_PATH="$2"
      shift 2
      ;;
    --dmg)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --dmg requires a path argument" >&2
        exit 2
      fi
      DMG_PATH="$2"
      shift 2
      ;;
    --adhoc)
      ADHOC=1
      shift
      ;;
    --identity)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --identity requires a signing identity string" >&2
        exit 2
      fi
      SIGN_IDENTITY="$2"
      EXPLICIT_IDENTITY=1
      shift 2
      ;;
    --notary-profile)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --notary-profile requires a keychain profile name" >&2
        exit 2
      fi
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=1
      shift
      ;;
    --entitlements)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --entitlements requires a path argument" >&2
        exit 2
      fi
      MAIN_ENTITLEMENTS="$2"
      shift 2
      ;;
    --helper-entitlements)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --helper-entitlements requires a path argument" >&2
        exit 2
      fi
      HELPER_ENTITLEMENTS="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# Validate argument combinations.
if [[ "${ADHOC}" -eq 1 && "${EXPLICIT_IDENTITY}" -eq 1 ]]; then
  echo "Error: --adhoc and --identity cannot be used together." >&2
  exit 2
fi

if [[ "${ADHOC}" -eq 1 ]]; then
  SIGN_IDENTITY="-"
  if [[ "${SKIP_NOTARIZE}" -eq 0 ]]; then
    echo "Error: Apple Notarization requires a Developer ID Application certificate; pass --skip-notarize with --adhoc." >&2
    exit 2
  fi
else
  if [[ -z "${SIGN_IDENTITY}" ]]; then
    echo "Error: No signing identity specified. Provide --identity \"Developer ID Application: ...\", set DEVELOPER_ID_APP, or use --adhoc --skip-notarize for local verification." >&2
    exit 2
  fi
  if [[ "${SKIP_NOTARIZE}" -eq 0 && -z "${NOTARY_PROFILE}" ]]; then
    echo "Error: No notarization keychain profile specified. Provide --notary-profile <profile>, set APPLE_NOTARY_PROFILE, or pass --skip-notarize." >&2
    exit 2
  fi
fi

# Verify required macOS tooling.
for cmd in codesign hdiutil plutil; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Error: Required macOS tool '${cmd}' not found in PATH." >&2
    exit 1
  fi
done

if [[ "${SKIP_NOTARIZE}" -eq 0 ]]; then
  if ! command -v xcrun >/dev/null 2>&1; then
    echo "Error: 'xcrun' is required for Apple Notarization." >&2
    exit 1
  fi
fi

# Validate input bundle and entitlements.
if [[ ! -d "${APP_PATH}" || ! -f "${APP_PATH}/Contents/Info.plist" ]]; then
  echo "Error: Valid .app bundle not found at ${APP_PATH}" >&2
  exit 1
fi

for ent in "${MAIN_ENTITLEMENTS}" "${HELPER_ENTITLEMENTS}"; do
  if [[ ! -f "${ent}" ]]; then
    echo "Error: Entitlements plist not found at ${ent}" >&2
    exit 1
  fi
  plutil -lint "${ent}" >/dev/null
done

# Guardrail: ensure main app entitlements never weaken library validation or enable unsigned executable memory.
check_forbidden_entitlement() {
  local plist_file="$1"
  local key="$2"
  local value
  if value="$(/usr/libexec/PlistBuddy -c "Print :${key}" "${plist_file}" 2>/dev/null)"; then
    if [[ "${value}" == "true" ]]; then
      echo "Error: Main entitlements MUST NOT enable '${key}'." >&2
      exit 1
    fi
  fi
}

check_forbidden_entitlement "${MAIN_ENTITLEMENTS}" "com.apple.security.cs.disable-library-validation"
check_forbidden_entitlement "${MAIN_ENTITLEMENTS}" "com.apple.security.cs.allow-unsigned-executable-memory"
check_forbidden_entitlement "${MAIN_ENTITLEMENTS}" "com.apple.security.cs.allow-jit"
check_forbidden_entitlement "${MAIN_ENTITLEMENTS}" "com.apple.security.get-task-allow"

if [[ "${ADHOC}" -eq 1 ]]; then
  # Ad-hoc signatures have no Team ID; enabling Hardened Runtime (--options runtime)
  # enforces Library Validation and causes macOS to block dlopen() of
  # Chromium Embedded Framework.framework. Keep entitlements embedded for local runs.
  COMMON_SIGN_FLAGS=(--force --sign "${SIGN_IDENTITY}")
  HARDENED_RUNTIME_LABEL="no(adhoc-local)"
else
  COMMON_SIGN_FLAGS=(--force --sign "${SIGN_IDENTITY}" --options runtime --timestamp)
  HARDENED_RUNTIME_LABEL="yes"
fi

sign_item() {
  local target="$1"
  local entitlements="${2:-}"
  if [[ -n "${entitlements}" ]]; then
    codesign "${COMMON_SIGN_FLAGS[@]}" --entitlements "${entitlements}" "${target}"
  else
    codesign "${COMMON_SIGN_FLAGS[@]}" "${target}"
  fi
}

echo "==> [1/5] Preparing ${APP_PATH} (removing Finder detritus)..."
find "${APP_PATH}" -name ".DS_Store" -delete 2>/dev/null || true
if command -v xattr >/dev/null 2>&1; then
  xattr -cr "${APP_PATH}" 2>/dev/null || true
fi

FRAMEWORKS_DIR="${APP_PATH}/Contents/Frameworks"
MACOS_BIN_DIR="${APP_PATH}/Contents/MacOS"

echo "==> [2/5] Signing inside-out (identity=${SIGN_IDENTITY}, hardened-runtime=${HARDENED_RUNTIME_LABEL})..."

# Step 2.1: Embedded Frameworks & dynamic libraries (deepest Mach-O files first).
if [[ -d "${FRAMEWORKS_DIR}" ]]; then
  while IFS= read -r -d '' fw_path; do
    echo "    Signing embedded dylibs/helpers inside $(basename "${fw_path}")..."
    while IFS= read -r -d '' dylib_path; do
      sign_item "${dylib_path}"
    done < <(find "${fw_path}" -type f \( -name "*.dylib" -o -name "*.so" \) -print0)

    while IFS= read -r -d '' nested_exec; do
      if file -b "${nested_exec}" 2>/dev/null | grep -q "Mach-O"; then
        sign_item "${nested_exec}"
      fi
    done < <(find "${fw_path}" -type f -perm -111 ! -name "*.dylib" ! -name "*.so" -print0)

    echo "    Signing framework $(basename "${fw_path}")..."
    sign_item "${fw_path}"
  done < <(find "${FRAMEWORKS_DIR}" -maxdepth 1 -type d -name "*.framework" -print0)

  while IFS= read -r -d '' top_dylib; do
    echo "    Signing library $(basename "${top_dylib}")..."
    sign_item "${top_dylib}"
  done < <(find "${FRAMEWORKS_DIR}" -maxdepth 1 -type f \( -name "*.dylib" -o -name "*.so" \) -print0)

  # Step 2.2: CEF Helper App bundles (Renderer, GPU, Plugin) with PrismHelper.entitlements.
  while IFS= read -r -d '' helper_app; do
    echo "    Signing Helper App $(basename "${helper_app}") with PrismHelper.entitlements..."
    sign_item "${helper_app}" "${HELPER_ENTITLEMENTS}"
  done < <(find "${FRAMEWORKS_DIR}" -maxdepth 1 -type d -name "*.app" -print0)
fi

# Step 2.3: Standalone auxiliary binaries inside Contents/MacOS (e.g., prism-mcp-server).
MAIN_EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${APP_PATH}/Contents/Info.plist" 2>/dev/null || echo "PrismApp")"
if [[ -d "${MACOS_BIN_DIR}" ]]; then
  while IFS= read -r -d '' aux_bin; do
    aux_name="$(basename "${aux_bin}")"
    if [[ "${aux_name}" == "${MAIN_EXEC_NAME}" ]]; then
      continue
    fi
    echo "    Signing auxiliary binary Contents/MacOS/${aux_name} with Prism.entitlements..."
    sign_item "${aux_bin}" "${MAIN_ENTITLEMENTS}"
  done < <(find "${MACOS_BIN_DIR}" -maxdepth 1 -type f -print0)
fi

# Step 2.4: Main application bundle with Prism.entitlements.
echo "    Signing main app bundle $(basename "${APP_PATH}") with Prism.entitlements..."
sign_item "${APP_PATH}" "${MAIN_ENTITLEMENTS}"

echo "==> [3/5] Verifying code signature strictly..."
codesign --verify --deep --strict --verbose=2 "${APP_PATH}"

echo "==> [4/5] Packaging and verifying UDZO .dmg at ${DMG_PATH}..."
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/prism-dmg-stage.XXXXXX")"
cleanup() {
  rm -rf "${STAGE_DIR}"
}
trap cleanup EXIT

APP_BASENAME="$(basename "${APP_PATH}")"
if command -v ditto >/dev/null 2>&1; then
  ditto "${APP_PATH}" "${STAGE_DIR}/${APP_BASENAME}"
else
  cp -a "${APP_PATH}" "${STAGE_DIR}/${APP_BASENAME}"
fi
ln -s /Applications "${STAGE_DIR}/Applications"

mkdir -p "$(dirname "${DMG_PATH}")"
rm -f "${DMG_PATH}"

hdiutil create \
  -volname "Project Prism" \
  -srcfolder "${STAGE_DIR}" \
  -ov \
  -format UDZO \
  "${DMG_PATH}"

if [[ "${ADHOC}" -eq 0 ]]; then
  echo "    Signing .dmg container with Developer ID..."
  codesign --force --sign "${SIGN_IDENTITY}" --timestamp "${DMG_PATH}"
fi

echo "    Running hdiutil verify on ${DMG_PATH}..."
hdiutil verify "${DMG_PATH}"

if [[ "${SKIP_NOTARIZE}" -eq 1 ]]; then
  DMG_SIZE="$(du -sh "${DMG_PATH}" | awk '{print $1}')"
  echo "==> [5/5] Skipping online Apple Notarization (--skip-notarize)."
  echo "==> Done! Signed app verified & DMG ready at ${DMG_PATH} (${DMG_SIZE}, mode=$( [[ "${ADHOC}" -eq 1 ]] && echo "adhoc" || echo "developer-id" ))."
  exit 0
fi

echo "==> [5/5] Submitting to Apple Notarization, stapling, and assessing Gatekeeper..."
xcrun notarytool submit "${DMG_PATH}" \
  --keychain-profile "${NOTARY_PROFILE}" \
  --wait

xcrun stapler staple "${APP_PATH}"
xcrun stapler staple "${DMG_PATH}"
xcrun stapler validate "${APP_PATH}"
xcrun stapler validate "${DMG_PATH}"

if command -v spctl >/dev/null 2>&1; then
  spctl --assess --type execute --verbose=4 "${APP_PATH}"
  spctl --assess --type open --context context:primary-signature --verbose=4 "${DMG_PATH}"
fi

DMG_SIZE="$(du -sh "${DMG_PATH}" | awk '{print $1}')"
echo "==> Done! Signed, notarized, stapled, and verified DMG ready at ${DMG_PATH} (${DMG_SIZE})."
