#!/usr/bin/env bash
set -euo pipefail

# Project Prism for macOS — Assemble native Prism.app bundle
# Usage:
#   ./macos/scripts/bundle-app.sh [--release | --debug] [--output <Prism.app>]

CONFIG="release"
CUSTOM_OUTPUT=""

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
    --output)
      if [[ $# -lt 2 ]]; then
        echo "Error: --output requires a path argument" >&2
        exit 1
      fi
      CUSTOM_OUTPUT="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--release | --debug] [--output <path/to/Prism.app>]"
      exit 0
      ;;
    *)
      echo "Error: Unknown argument: $1" >&2
      echo "Usage: $0 [--release | --debug] [--output <path/to/Prism.app>]" >&2
      exit 1
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${MACOS_DIR}/.." && pwd)"

APP_BUNDLE="${CUSTOM_OUTPUT:-${MACOS_DIR}/build/Prism.app}"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_BIN_DIR="${CONTENTS_DIR}/MacOS"
FRAMEWORKS_DIR="${CONTENTS_DIR}/Frameworks"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

ZERO_AI_TOML="${REPO_ROOT}/contracts/security/zero_ai_domains.toml"
CEF_FRAMEWORK_SRC="${MACOS_DIR}/ThirdParty/CEF/Chromium Embedded Framework.framework"

echo "==> [1/4] Building PrismApp (${CONFIG}) via SwiftPM..."
swift build -c "${CONFIG}" --package-path "${MACOS_DIR}" --product PrismApp

BIN_DIR="$(swift build -c "${CONFIG}" --package-path "${MACOS_DIR}" --show-bin-path)"
BUILT_BINARY="${BIN_DIR}/PrismApp"

if [[ ! -f "${BUILT_BINARY}" ]]; then
  echo "Error: Built executable not found at ${BUILT_BINARY}" >&2
  exit 1
fi

echo "==> [2/4] Assembling bundle structure at ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_BIN_DIR}" "${FRAMEWORKS_DIR}" "${RESOURCES_DIR}"

cp "${BUILT_BINARY}" "${MACOS_BIN_DIR}/PrismApp"
chmod +x "${MACOS_BIN_DIR}/PrismApp"

# Embed read-only Zero-AI security contract so the standalone .app resolves it without repo paths.
if [[ -f "${ZERO_AI_TOML}" ]]; then
  cp "${ZERO_AI_TOML}" "${RESOURCES_DIR}/zero_ai_domains.toml"
fi

# Package prebuilt CEF framework if downloaded via download-cef.sh.
CEF_EMBEDDED="no"
if [[ -d "${CEF_FRAMEWORK_SRC}" ]]; then
  echo "==> Embedding prebuilt Chromium Embedded Framework.framework..."
  CEF_FRAMEWORK_REAL="$(cd "${CEF_FRAMEWORK_SRC}" && pwd -P)"
  if command -v ditto >/dev/null 2>&1; then
    ditto "${CEF_FRAMEWORK_REAL}" "${FRAMEWORKS_DIR}/Chromium Embedded Framework.framework"
  else
    cp -RL "${CEF_FRAMEWORK_REAL}" "${FRAMEWORKS_DIR}/Chromium Embedded Framework.framework"
  fi
  CEF_EMBEDDED="yes"

  if command -v install_name_tool >/dev/null 2>&1; then
    if ! otool -l "${MACOS_BIN_DIR}/PrismApp" 2>/dev/null | grep -q "@executable_path/../Frameworks"; then
      install_name_tool -add_rpath "@executable_path/../Frameworks" "${MACOS_BIN_DIR}/PrismApp" || true
    fi
  fi
else
  echo "==> Prebuilt CEF framework not found at ${CEF_FRAMEWORK_SRC}; bundling bridge-host build without CEF framework."
fi

echo "==> [3/4] Writing Contents/Info.plist..."
cat > "${CONTENTS_DIR}/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Project Prism</string>
	<key>CFBundleExecutable</key>
	<string>PrismApp</string>
	<key>CFBundleIdentifier</key>
	<string>com.projectprism.browser.macos</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Prism</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.2.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.productivity</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
</dict>
</plist>
EOF

echo "==> [4/4] Validating Prism.app bundle..."
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "${CONTENTS_DIR}/Info.plist"
fi

if [[ ! -x "${MACOS_BIN_DIR}/PrismApp" ]]; then
  echo "Error: Bundled PrismApp binary is missing or not executable" >&2
  exit 1
fi

BIN_SIZE="$(du -sh "${MACOS_BIN_DIR}/PrismApp" | awk '{print $1}')"
echo "==> Done! Prism.app ready at ${APP_BUNDLE} (config=${CONFIG}, binary=${BIN_SIZE}, cef_embedded=${CEF_EMBEDDED})"
