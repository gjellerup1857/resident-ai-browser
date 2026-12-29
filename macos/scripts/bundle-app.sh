#!/usr/bin/env bash
set -euo pipefail

# Project Prism for macOS — Assemble native Prism.app bundle
# Usage:
#   ./macos/scripts/bundle-app.sh [--release | --debug] [--skip-mcp-build]
#                                 [--version <ver>] [--build-number <num>]
#                                 [--output <path/to/Prism.app>]
#                                 [--scratch-path <path>]

CONFIG="release"
CUSTOM_OUTPUT=""
SKIP_MCP_BUILD=0
QUIT_RUNNING=0
ALLOW_OVERWRITE_RUNNING=0
APP_VERSION="1.0.0-alpha.1"
BUILD_NUMBER="100"
SCRATCH_PATH="${PRISM_SWIFT_SCRATCH_PATH:-}"

SPARKLE_FEED_URL="${PRISM_SPARKLE_FEED_URL:-https://releases.projectprism.app/macos/appcast.xml}"
# 32-byte Base64 placeholder public key; override via PRISM_SPARKLE_PUBLIC_ED_KEY in release CI.
SPARKLE_PUBLIC_ED_KEY="${PRISM_SPARKLE_PUBLIC_ED_KEY:-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=}"

usage() {
  cat <<'EOF'
Usage: bundle-app.sh [OPTIONS]

Assemble the native macOS Prism.app bundle (Swift/AppKit executable, bundled
prism-mcp-server + optional prism-mcp-stdio, Zero-AI security contract, Sparkle 2
metadata, and optional prebuilt CEF framework + multi-process Helper Apps).

Options:
  --release                 Build PrismApp in release configuration (default).
  --debug                   Build PrismApp in debug configuration.
  --skip-mcp-build          Skip invoking `cargo build` if prism-mcp-server / prism-mcp-stdio
                            are missing; still embeds already-built binaries if found in target/.
  --version <ver>           CFBundleShortVersionString (default: 1.0.0-alpha.1).
  --build-number <num>      CFBundleVersion (default: 100).
  --output <path>           Destination .app path (default: macos/build/Prism.app).
  --scratch-path <path>     Optional SwiftPM scratch path (or set PRISM_SWIFT_SCRATCH_PATH).
  --quit-running            Gracefully quit any running Prism.app instance launched from the
                            destination bundle path before assembling to prevent CEF version skew.
  --allow-overwrite-running Proceed even if the destination Prism.app is currently running
                            (not recommended: may cause CEF Mojo IPC version mismatch until restart).
  -h, --help                Show this help message.
EOF
}

xml_escape() {
  local raw="$1"
  raw="${raw//&/&amp;}"
  raw="${raw//</&lt;}"
  raw="${raw//>/&gt;}"
  raw="${raw//\"/&quot;}"
  raw="${raw//\'/&apos;}"
  printf '%s' "${raw}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release)
      CONFIG="release"
      shift
      ;;
    --debug)
      CONFIG="debug"
      shift
      ;;
    --skip-mcp-build)
      SKIP_MCP_BUILD=1
      shift
      ;;
    --version)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --version requires a non-empty value" >&2
        exit 1
      fi
      APP_VERSION="$2"
      shift 2
      ;;
    --build-number)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --build-number requires a non-empty value" >&2
        exit 1
      fi
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --output)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --output requires a path argument" >&2
        exit 1
      fi
      CUSTOM_OUTPUT="$2"
      shift 2
      ;;
    --scratch-path)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --scratch-path requires a directory argument" >&2
        exit 1
      fi
      SCRATCH_PATH="$2"
      shift 2
      ;;
    --quit-running)
      QUIT_RUNNING=1
      shift
      ;;
    --allow-overwrite-running)
      ALLOW_OVERWRITE_RUNNING=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${MACOS_DIR}/.." && pwd)"
CARGO_TARGET="${CARGO_TARGET_DIR:-${REPO_ROOT}/target}"

APP_BUNDLE="${CUSTOM_OUTPUT:-${MACOS_DIR}/build/Prism.app}"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_BIN_DIR="${CONTENTS_DIR}/MacOS"
FRAMEWORKS_DIR="${CONTENTS_DIR}/Frameworks"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

ZERO_AI_TOML="${REPO_ROOT}/contracts/security/zero_ai_domains.toml"
APP_ICON_SRC="${MACOS_DIR}/Packaging/AppIcon.icns"
APP_ASSETS_CAR_SRC="${MACOS_DIR}/Packaging/Assets.car"
CEF_ROOT="${PRISM_CEF_ROOT:-${MACOS_DIR}/ThirdParty/CEF}"
CEF_WRAPPER_LIB="${CEF_ROOT}/build/libcef_dll_wrapper/libcef_dll_wrapper.a"
if [[ -n "${PRISM_CEF_FRAMEWORK_SRC:-}" ]]; then
  CEF_FRAMEWORK_SRC="${PRISM_CEF_FRAMEWORK_SRC}"
elif [[ -d "${CEF_ROOT}/Release/Chromium Embedded Framework.framework" ]]; then
  CEF_FRAMEWORK_SRC="${CEF_ROOT}/Release/Chromium Embedded Framework.framework"
else
  CEF_FRAMEWORK_SRC="${CEF_ROOT}/Chromium Embedded Framework.framework"
fi

# Automatically build libcef_dll_wrapper.a when prebuilt CEF sources are present
# and the static wrapper library has not been built yet.
if [[ -f "${CEF_ROOT}/CMakeLists.txt" && -f "${CEF_ROOT}/libcef_dll/CMakeLists.txt" && ! -s "${CEF_WRAPPER_LIB}" ]]; then
  echo "==> [0/5] Prebuilt CEF detected without libcef_dll_wrapper.a; running build-cef-wrapper.sh..."
  "${SCRIPT_DIR}/build-cef-wrapper.sh"
fi

SWIFT_BUILD_ARGS=(-c "${CONFIG}" --package-path "${MACOS_DIR}")
if [[ -n "${SCRATCH_PATH}" ]]; then
  SWIFT_BUILD_ARGS+=(--scratch-path "${SCRATCH_PATH}")
fi

echo "==> [1/5] Building PrismApp (${CONFIG}) via SwiftPM..."
swift build "${SWIFT_BUILD_ARGS[@]}" --product PrismApp

BIN_DIR="$(swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path)"
BUILT_BINARY="${BIN_DIR}/PrismApp"

if [[ ! -f "${BUILT_BINARY}" ]]; then
  echo "Error: Built executable not found at ${BUILT_BINARY}" >&2
  exit 1
fi

echo "==> [2/5] Resolving prism-mcp-server binary..."
MCP_RELEASE_BIN="${CARGO_TARGET}/release/prism-mcp-server"
MCP_DEBUG_BIN="${CARGO_TARGET}/debug/prism-mcp-server"
MCP_SERVER_SRC=""
MCP_EMBEDDED="no"

if [[ "${CONFIG}" == "release" ]]; then
  if [[ -x "${MCP_RELEASE_BIN}" ]]; then
    MCP_SERVER_SRC="${MCP_RELEASE_BIN}"
  elif [[ "${SKIP_MCP_BUILD}" -eq 0 ]]; then
    echo "    Building prism-mcp-server (release) via cargo..."
    MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}" \
    CARGO_TARGET_DIR="${CARGO_TARGET}" cargo build \
      --manifest-path "${REPO_ROOT}/Cargo.toml" \
      --release \
      -p prism-core \
      --bin prism-mcp-server
    MCP_SERVER_SRC="${MCP_RELEASE_BIN}"
  elif [[ -x "${MCP_DEBUG_BIN}" ]]; then
    MCP_SERVER_SRC="${MCP_DEBUG_BIN}"
  fi
else
  if [[ -x "${MCP_DEBUG_BIN}" ]]; then
    MCP_SERVER_SRC="${MCP_DEBUG_BIN}"
  elif [[ -x "${MCP_RELEASE_BIN}" ]]; then
    MCP_SERVER_SRC="${MCP_RELEASE_BIN}"
  elif [[ "${SKIP_MCP_BUILD}" -eq 0 ]]; then
    echo "    Building prism-mcp-server (debug) via cargo..."
    MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}" \
    CARGO_TARGET_DIR="${CARGO_TARGET}" cargo build \
      --manifest-path "${REPO_ROOT}/Cargo.toml" \
      -p prism-core \
      --bin prism-mcp-server
    MCP_SERVER_SRC="${MCP_DEBUG_BIN}"
  fi
fi

if [[ -n "${MCP_SERVER_SRC}" && ! -x "${MCP_SERVER_SRC}" ]]; then
  echo "Error: Resolved prism-mcp-server is missing or not executable at ${MCP_SERVER_SRC}" >&2
  exit 1
fi

echo "==> [2b/5] Resolving optional prism-mcp-stdio binary..."
MCP_STDIO_RELEASE_BIN="${CARGO_TARGET}/release/prism-mcp-stdio"
MCP_STDIO_DEBUG_BIN="${CARGO_TARGET}/debug/prism-mcp-stdio"
MCP_STDIO_SRC=""
MCP_STDIO_EMBEDDED="no"

find_mcp_stdio_cargo_package() {
  local cargo_toml
  for cargo_toml in "${REPO_ROOT}/crates/prism-core/Cargo.toml" "${REPO_ROOT}/crates/prism-mcp/Cargo.toml"; do
    if [[ -f "${cargo_toml}" ]] && grep -qE 'name[[:space:]]*=[[:space:]]*"prism-mcp-stdio"' "${cargo_toml}"; then
      basename "$(dirname "${cargo_toml}")"
      return 0
    fi
  done
  if [[ -f "${REPO_ROOT}/crates/prism-core/src/bin/prism-mcp-stdio.rs" ]]; then
    echo "prism-core"
    return 0
  fi
  if [[ -f "${REPO_ROOT}/crates/prism-mcp/src/bin/prism-mcp-stdio.rs" ]]; then
    echo "prism-mcp"
    return 0
  fi
  return 1
}

MCP_STDIO_PACKAGE=""
if MCP_STDIO_PACKAGE="$(find_mcp_stdio_cargo_package)"; then
  :
else
  MCP_STDIO_PACKAGE=""
fi

if [[ "${CONFIG}" == "release" ]]; then
  if [[ -x "${MCP_STDIO_RELEASE_BIN}" ]]; then
    MCP_STDIO_SRC="${MCP_STDIO_RELEASE_BIN}"
  elif [[ "${SKIP_MCP_BUILD}" -eq 0 && -n "${MCP_STDIO_PACKAGE}" ]]; then
    echo "    Building prism-mcp-stdio (release, -p ${MCP_STDIO_PACKAGE}) via cargo..."
    MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}" \
    CARGO_TARGET_DIR="${CARGO_TARGET}" cargo build \
      --manifest-path "${REPO_ROOT}/Cargo.toml" \
      --release \
      -p "${MCP_STDIO_PACKAGE}" \
      --bin prism-mcp-stdio
    MCP_STDIO_SRC="${MCP_STDIO_RELEASE_BIN}"
  elif [[ -x "${MCP_STDIO_DEBUG_BIN}" ]]; then
    MCP_STDIO_SRC="${MCP_STDIO_DEBUG_BIN}"
  fi
else
  if [[ -x "${MCP_STDIO_DEBUG_BIN}" ]]; then
    MCP_STDIO_SRC="${MCP_STDIO_DEBUG_BIN}"
  elif [[ -x "${MCP_STDIO_RELEASE_BIN}" ]]; then
    MCP_STDIO_SRC="${MCP_STDIO_RELEASE_BIN}"
  elif [[ "${SKIP_MCP_BUILD}" -eq 0 && -n "${MCP_STDIO_PACKAGE}" ]]; then
    echo "    Building prism-mcp-stdio (debug, -p ${MCP_STDIO_PACKAGE}) via cargo..."
    MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}" \
    CARGO_TARGET_DIR="${CARGO_TARGET}" cargo build \
      --manifest-path "${REPO_ROOT}/Cargo.toml" \
      -p "${MCP_STDIO_PACKAGE}" \
      --bin prism-mcp-stdio
    MCP_STDIO_SRC="${MCP_STDIO_DEBUG_BIN}"
  fi
fi

if [[ -n "${MCP_STDIO_SRC}" && ! -x "${MCP_STDIO_SRC}" ]]; then
  echo "Error: Resolved prism-mcp-stdio is missing or not executable at ${MCP_STDIO_SRC}" >&2
  exit 1
fi

echo "==> [3/5] Assembling bundle structure at ${APP_BUNDLE}..."

# Guard against overwriting an actively running Prism.app in-place, which can leave an
# older CEF browser process spawning newer CEF Helper processes (Mojo IPC version mismatch
# -> renderer crashes / blank tabs).
APP_BUNDLE_NORM="${APP_BUNDLE%/}"
TARGET_EXEC_PATTERN="${APP_BUNDLE_NORM}/Contents/MacOS/PrismApp"
RUNNING_PIDS="$(pgrep -f "${TARGET_EXEC_PATTERN}" 2>/dev/null || true)"
if [[ -n "${RUNNING_PIDS}" ]]; then
  if [[ "${QUIT_RUNNING}" -eq 1 ]]; then
    echo "    Detected running Prism.app at ${APP_BUNDLE_NORM} (PIDs: ${RUNNING_PIDS//$'\n'/, }); quitting gracefully..."
    if command -v osascript >/dev/null 2>&1; then
      osascript -e 'tell application id "com.projectprism.browser.macos" to quit' >/dev/null 2>&1 || true
    fi
    WAIT_ATTEMPTS=0
    while [[ ${WAIT_ATTEMPTS} -lt 25 ]]; do
      if ! pgrep -f "${TARGET_EXEC_PATTERN}" >/dev/null 2>&1; then
        break
      fi
      sleep 0.2
      WAIT_ATTEMPTS=$((WAIT_ATTEMPTS + 1))
    done
    STILL_RUNNING="$(pgrep -f "${TARGET_EXEC_PATTERN}" 2>/dev/null || true)"
    if [[ -n "${STILL_RUNNING}" ]]; then
      echo "    Sending SIGTERM to remaining PrismApp processes (${STILL_RUNNING//$'\n'/, })..."
      kill -TERM ${STILL_RUNNING} 2>/dev/null || true
      sleep 1
    fi
  elif [[ "${ALLOW_OVERWRITE_RUNNING}" -eq 1 ]]; then
    echo "    WARNING: Overwriting running Prism.app at ${APP_BUNDLE_NORM}. Quit and relaunch Prism.app immediately to avoid CEF Helper Mojo IPC mismatches." >&2
  else
    echo "Error: Prism.app is currently running from ${APP_BUNDLE_NORM} (PIDs: ${RUNNING_PIDS//$'\n'/, })." >&2
    echo "       Overwriting a running bundle in-place can cause CEF browser/helper version skew (blank pages / renderer crashes)." >&2
    echo "       Quit Prism.app (Cmd+Q) first, pass --quit-running, or choose a different --output path." >&2
    exit 1
  fi
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_BIN_DIR}" "${FRAMEWORKS_DIR}" "${RESOURCES_DIR}"

cp "${BUILT_BINARY}" "${MACOS_BIN_DIR}/PrismApp"
chmod 0755 "${MACOS_BIN_DIR}/PrismApp"

if [[ -n "${MCP_SERVER_SRC}" && -x "${MCP_SERVER_SRC}" ]]; then
  echo "    Embedding prism-mcp-server from ${MCP_SERVER_SRC}"
  cp "${MCP_SERVER_SRC}" "${MACOS_BIN_DIR}/prism-mcp-server"
  chmod 0755 "${MACOS_BIN_DIR}/prism-mcp-server"
  MCP_EMBEDDED="yes"
else
  echo "    Skipping prism-mcp-server (--skip-mcp-build set and no prebuilt binary found in ${CARGO_TARGET})."
fi

if [[ -n "${MCP_STDIO_SRC}" && -x "${MCP_STDIO_SRC}" ]]; then
  echo "    Embedding prism-mcp-stdio from ${MCP_STDIO_SRC}"
  cp "${MCP_STDIO_SRC}" "${MACOS_BIN_DIR}/prism-mcp-stdio"
  chmod 0755 "${MACOS_BIN_DIR}/prism-mcp-stdio"
  MCP_STDIO_EMBEDDED="yes"
else
  echo "    Skipping prism-mcp-stdio (binary not present in ${CARGO_TARGET} or target not yet built)."
fi

# Embed read-only Zero-AI security contract so standalone .app & prism-mcp-server resolve it without repo paths.
if [[ -f "${ZERO_AI_TOML}" ]]; then
  cp "${ZERO_AI_TOML}" "${RESOURCES_DIR}/zero_ai_domains.toml"
fi

ICON_EMBEDDED="no"
if [[ -f "${APP_ICON_SRC}" ]]; then
  cp "${APP_ICON_SRC}" "${RESOURCES_DIR}/AppIcon.icns"
  ICON_EMBEDDED="yes"
fi

ASSETS_CAR_EMBEDDED="no"
CF_BUNDLE_ICON_NAME_PLIST=""
if [[ -f "${APP_ASSETS_CAR_SRC}" ]]; then
  cp "${APP_ASSETS_CAR_SRC}" "${RESOURCES_DIR}/Assets.car"
  ASSETS_CAR_EMBEDDED="yes"
  CF_BUNDLE_ICON_NAME_PLIST=$'\t<key>CFBundleIconName</key>\n\t<string>AppIcon</string>\n'
fi

ESCAPED_VERSION="$(xml_escape "${APP_VERSION}")"
ESCAPED_BUILD_NUMBER="$(xml_escape "${BUILD_NUMBER}")"
ESCAPED_FEED_URL="$(xml_escape "${SPARKLE_FEED_URL}")"
ESCAPED_PUBLIC_KEY="$(xml_escape "${SPARKLE_PUBLIC_ED_KEY}")"

binary_has_rpath() {
  local binary="$1"
  local expected_rpath="$2"
  if command -v objdump >/dev/null 2>&1; then
    objdump --macho --private-headers "${binary}" 2>/dev/null | grep -Fq "path ${expected_rpath} "
    return $?
  elif command -v xcrun >/dev/null 2>&1 && xcrun -f dyld_info >/dev/null 2>&1; then
    xcrun dyld_info -rpaths "${binary}" 2>/dev/null | awk -v target="${expected_rpath}" '$1 == target { found = 1 } END { exit !found }'
    return $?
  else
    otool -l "${binary}" 2>/dev/null | grep -Fq "path ${expected_rpath} "
    return $?
  fi
}

create_cef_helper_bundle() {
  local helper_suffix="$1"
  local bundle_id_suffix="$2"
  local helper_name="Prism Helper (${helper_suffix})"
  local helper_bundle="${FRAMEWORKS_DIR}/${helper_name}.app"
  local helper_contents="${helper_bundle}/Contents"
  local helper_macos="${helper_contents}/MacOS"
  local helper_exec="${helper_macos}/${helper_name}"

  mkdir -p "${helper_macos}"

  # Reuse an explicit helper executable if built separately; otherwise use the native arm64
  # PrismApp Mach-O entry binary so codesign --verify --deep --strict validates cleanly.
  local helper_src="${BUILT_BINARY}"
  if [[ -x "${BIN_DIR}/PrismHelper" ]]; then
    helper_src="${BIN_DIR}/PrismHelper"
  fi
  cp "${helper_src}" "${helper_exec}"
  chmod 0755 "${helper_exec}"

  if command -v install_name_tool >/dev/null 2>&1; then
    if ! binary_has_rpath "${helper_exec}" "@executable_path/../../.."; then
      install_name_tool -add_rpath "@executable_path/../../.." "${helper_exec}"
      codesign --force --sign - "${helper_exec}" >/dev/null 2>&1 || true
    fi
    if ! binary_has_rpath "${helper_exec}" "@executable_path/../../.."; then
      echo "Error: Failed to verify @rpath '@executable_path/../../..' on ${helper_exec}" >&2
      exit 1
    fi
  fi

  cat > "${helper_contents}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh-Hant</string>
	<key>CFBundleLocalizations</key>
	<array>
		<string>zh-Hant</string>
		<string>zh-Hans</string>
		<string>en</string>
		<string>ja</string>
	</array>
	<key>CFBundleDisplayName</key>
	<string>${helper_name}</string>
	<key>CFBundleExecutable</key>
	<string>${helper_name}</string>
	<key>CFBundleIdentifier</key>
	<string>com.projectprism.browser.macos.helper.${bundle_id_suffix}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${helper_name}</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${ESCAPED_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${ESCAPED_BUILD_NUMBER}</string>
	<key>LSBackgroundOnly</key>
	<true/>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
</dict>
</plist>
EOF

  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "${helper_contents}/Info.plist" >/dev/null
  fi
}

# Package prebuilt CEF framework and standard multi-process Helper Apps if available.
CEF_EMBEDDED="no"
CEF_HELPERS_COUNT=0
if [[ -d "${CEF_FRAMEWORK_SRC}" ]]; then
  echo "    Embedding prebuilt Chromium Embedded Framework.framework..."
  CEF_FRAMEWORK_REAL="$(cd "${CEF_FRAMEWORK_SRC}" && pwd -P)"
  CEF_FRAMEWORK_DST="${FRAMEWORKS_DIR}/Chromium Embedded Framework.framework"

  # Use standard versioned macOS framework structure (Versions/A + relative symlinks)
  # per CEF 156 / Xcode 26+ bundle signing requirements when source is unversioned.
  if [[ -d "${CEF_FRAMEWORK_REAL}/Versions/A" ]]; then
    if command -v ditto >/dev/null 2>&1; then
      ditto "${CEF_FRAMEWORK_REAL}" "${CEF_FRAMEWORK_DST}"
    else
      cp -RL "${CEF_FRAMEWORK_REAL}" "${CEF_FRAMEWORK_DST}"
    fi
  else
    mkdir -p "${CEF_FRAMEWORK_DST}/Versions/A"
    if command -v ditto >/dev/null 2>&1; then
      ditto "${CEF_FRAMEWORK_REAL}" "${CEF_FRAMEWORK_DST}/Versions/A"
    else
      cp -RL "${CEF_FRAMEWORK_REAL}/." "${CEF_FRAMEWORK_DST}/Versions/A/"
    fi
    ln -sfn "A" "${CEF_FRAMEWORK_DST}/Versions/Current"
    ln -sfn "Versions/Current/Chromium Embedded Framework" "${CEF_FRAMEWORK_DST}/Chromium Embedded Framework"
    if [[ -d "${CEF_FRAMEWORK_DST}/Versions/A/Libraries" ]]; then
      ln -sfn "Versions/Current/Libraries" "${CEF_FRAMEWORK_DST}/Libraries"
    fi
    if [[ -d "${CEF_FRAMEWORK_DST}/Versions/A/Resources" ]]; then
      ln -sfn "Versions/Current/Resources" "${CEF_FRAMEWORK_DST}/Resources"
    fi
  fi
  CEF_EMBEDDED="yes"

  if command -v install_name_tool >/dev/null 2>&1; then
    if ! binary_has_rpath "${MACOS_BIN_DIR}/PrismApp" "@executable_path/../Frameworks"; then
      install_name_tool -add_rpath "@executable_path/../Frameworks" "${MACOS_BIN_DIR}/PrismApp"
      codesign --force --sign - "${MACOS_BIN_DIR}/PrismApp" >/dev/null 2>&1 || true
    fi
    if ! binary_has_rpath "${MACOS_BIN_DIR}/PrismApp" "@executable_path/../Frameworks"; then
      echo "Error: Failed to verify @rpath '@executable_path/../Frameworks' on ${MACOS_BIN_DIR}/PrismApp" >&2
      exit 1
    fi
  fi

  echo "    Generating standard CEF Helper App bundles (Renderer, GPU, Plugin)..."
  create_cef_helper_bundle "Renderer" "renderer"
  create_cef_helper_bundle "GPU" "gpu"
  create_cef_helper_bundle "Plugin" "plugin"
  CEF_HELPERS_COUNT=3
else
  echo "    Prebuilt CEF framework not found at ${CEF_FRAMEWORK_SRC}; bundling bridge-host build without CEF framework."
fi

echo "==> [4/5] Writing Contents/Info.plist..."
cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh-Hant</string>
	<key>CFBundleLocalizations</key>
	<array>
		<string>zh-Hant</string>
		<string>zh-Hans</string>
		<string>en</string>
		<string>ja</string>
	</array>
	<key>CFBundleDisplayName</key>
	<string>Project Prism</string>
	<key>CFBundleExecutable</key>
	<string>PrismApp</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
${CF_BUNDLE_ICON_NAME_PLIST}	<key>CFBundleIdentifier</key>
	<string>com.projectprism.browser.macos</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Prism</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${ESCAPED_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${ESCAPED_BUILD_NUMBER}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.productivity</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>PrismCefApplication</string>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
	<key>SUEnableAutomaticChecks</key>
	<true/>
	<key>SUFeedURL</key>
	<string>${ESCAPED_FEED_URL}</string>
	<key>SUPublicEDKey</key>
	<string>${ESCAPED_PUBLIC_KEY}</string>
</dict>
</plist>
EOF

echo "==> [5/5] Validating Prism.app bundle..."
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "${CONTENTS_DIR}/Info.plist"
fi

if [[ ! -x "${MACOS_BIN_DIR}/PrismApp" ]]; then
  echo "Error: Bundled PrismApp binary is missing or not executable" >&2
  exit 1
fi

BIN_SIZE="$(du -sh "${MACOS_BIN_DIR}/PrismApp" | awk '{print $1}')"
echo "==> Done! Prism.app ready at ${APP_BUNDLE} (config=${CONFIG}, version=${APP_VERSION} (${BUILD_NUMBER}), binary=${BIN_SIZE}, icon_embedded=${ICON_EMBEDDED}, assets_car_embedded=${ASSETS_CAR_EMBEDDED}, mcp_embedded=${MCP_EMBEDDED}, mcp_stdio_embedded=${MCP_STDIO_EMBEDDED}, cef_embedded=${CEF_EMBEDDED}, cef_helpers=${CEF_HELPERS_COUNT})"
