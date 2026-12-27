#!/usr/bin/env bash
set -euo pipefail

# Project Prism for macOS — Build PrismCore.xcframework & Swift UniFFI Bindings
# Usage:
#   ./macos/scripts/build-xcframework.sh [--release | --debug]

PROFILE="release"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release)
      PROFILE="release"
      shift
      ;;
    --debug)
      PROFILE="debug"
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--release | --debug]"
      exit 0
      ;;
    *)
      echo "Error: Unknown argument: $1" >&2
      echo "Usage: $0 [--release | --debug]" >&2
      exit 1
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${MACOS_DIR}/.." && pwd)"
UDL_PATH="${REPO_ROOT}/contracts/uniffi/prism_core.udl"
TARGET_DIR="${CARGO_TARGET_DIR:-${REPO_ROOT}/target}"
BINDINGS_DIR="${MACOS_DIR}/Sources/PrismCoreBindings"
XCFRAMEWORK_DIR="${MACOS_DIR}/Frameworks/PrismCore.xcframework"

if [[ ! -f "${UDL_PATH}" ]]; then
  echo "Error: UniFFI contract not found at ${UDL_PATH}" >&2
  exit 1
fi

HOST_ARCH="$(uname -m)"
case "${HOST_ARCH}" in
  arm64|aarch64)
    APPLE_ARCH="arm64"
    SLICE_ID="macos-arm64"
    ;;
  x86_64)
    APPLE_ARCH="x86_64"
    SLICE_ID="macos-x86_64"
    ;;
  *)
    echo "Error: Unsupported macOS architecture: ${HOST_ARCH}" >&2
    exit 1
    ;;
esac

CARGO_PROFILE_ARGS=()
if [[ "${PROFILE}" == "release" ]]; then
  CARGO_PROFILE_ARGS+=(--release)
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/prism-uniffi.XXXXXX")"
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "==> [1/4] Building prism-core (${PROFILE}, ${SLICE_ID}, macOS ${MACOSX_DEPLOYMENT_TARGET:-14.0}+)..."
MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}" \
CARGO_TARGET_DIR="${TARGET_DIR}" cargo build \
  --manifest-path "${REPO_ROOT}/Cargo.toml" \
  ${CARGO_PROFILE_ARGS[@]+"${CARGO_PROFILE_ARGS[@]}"} \
  -p prism-core \
  --lib

STATIC_LIB="${TARGET_DIR}/${PROFILE}/libprism_core.a"
if [[ ! -f "${STATIC_LIB}" ]]; then
  echo "Error: Expected static library not found at ${STATIC_LIB}" >&2
  exit 1
fi

echo "==> [2/4] Generating Swift bindings via uniffi-bindgen..."
GEN_DIR="${TMP_DIR}/generated"
UDL_STAGE_DIR="${TMP_DIR}/udl-crate"
mkdir -p "${GEN_DIR}" "${UDL_STAGE_DIR}/src"
# UniFFI 0.28 UDL mode requires the UDL file to reside under a Cargo crate root.
# Stage a temporary crate manifest + copy of the canonical contract UDL so
# `contracts/` and `crates/prism-core/src/` remain untouched.
cat > "${UDL_STAGE_DIR}/Cargo.toml" <<'EOF'
[package]
name = "prism-core"
version = "0.1.0"
edition = "2021"

[lib]
name = "prism_core"
EOF
cp "${UDL_PATH}" "${UDL_STAGE_DIR}/src/prism_core.udl"

MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}" \
CARGO_TARGET_DIR="${TARGET_DIR}" cargo run \
  --manifest-path "${REPO_ROOT}/Cargo.toml" \
  ${CARGO_PROFILE_ARGS[@]+"${CARGO_PROFILE_ARGS[@]}"} \
  -p prism-core \
  --features bindgen-cli \
  --bin uniffi-bindgen -- \
  generate "${UDL_STAGE_DIR}/src/prism_core.udl" \
  --crate prism_core \
  --no-format \
  --language swift \
  --out-dir "${GEN_DIR}"

for required in "prism_core.swift" "prism_coreFFI.h" "prism_coreFFI.modulemap"; do
  if [[ ! -f "${GEN_DIR}/${required}" ]]; then
    echo "Error: Missing generated UniFFI artifact: ${GEN_DIR}/${required}" >&2
    exit 1
  fi
done

if ! grep -q "module prism_coreFFI" "${GEN_DIR}/prism_coreFFI.modulemap"; then
  echo "Error: Generated modulemap does not declare 'module prism_coreFFI'" >&2
  exit 1
fi

echo "==> [3/4] Installing Swift bindings into ${BINDINGS_DIR}..."
mkdir -p "${BINDINGS_DIR}"
cp "${GEN_DIR}/prism_core.swift" "${BINDINGS_DIR}/prism_core.swift"

HEADERS_STAGE="${TMP_DIR}/headers"
mkdir -p "${HEADERS_STAGE}"
cp "${GEN_DIR}/prism_coreFFI.h" "${HEADERS_STAGE}/prism_coreFFI.h"
cp "${GEN_DIR}/prism_coreFFI.modulemap" "${HEADERS_STAGE}/module.modulemap"

echo "==> [4/4] Assembling ${XCFRAMEWORK_DIR}..."
rm -rf "${XCFRAMEWORK_DIR}"
mkdir -p "$(dirname "${XCFRAMEWORK_DIR}")"

if command -v xcodebuild >/dev/null 2>&1 && xcodebuild -version >/dev/null 2>&1; then
  echo "    Using xcodebuild -create-xcframework"
  xcodebuild -create-xcframework \
    -library "${STATIC_LIB}" \
    -headers "${HEADERS_STAGE}" \
    -output "${XCFRAMEWORK_DIR}"
else
  echo "    xcodebuild unavailable (CommandLineTools-only environment); assembling Apple XCFramework 1.0 layout directly"
  SLICE_DIR="${XCFRAMEWORK_DIR}/${SLICE_ID}"
  mkdir -p "${SLICE_DIR}/Headers"
  cp "${STATIC_LIB}" "${SLICE_DIR}/libprism_core.a"
  cp "${HEADERS_STAGE}/prism_coreFFI.h" "${SLICE_DIR}/Headers/prism_coreFFI.h"
  cp "${HEADERS_STAGE}/module.modulemap" "${SLICE_DIR}/Headers/module.modulemap"

  cat > "${XCFRAMEWORK_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>BinaryPath</key>
			<string>libprism_core.a</string>
			<key>HeadersPath</key>
			<string>Headers</string>
			<key>LibraryIdentifier</key>
			<string>${SLICE_ID}</string>
			<key>LibraryPath</key>
			<string>libprism_core.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>${APPLE_ARCH}</string>
			</array>
			<key>SupportedPlatform</key>
			<string>macos</string>
		</dict>
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
EOF

  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "${XCFRAMEWORK_DIR}/Info.plist"
  fi
fi

LIB_SIZE="$(du -sh "${XCFRAMEWORK_DIR}/${SLICE_ID}/libprism_core.a" | awk '{print $1}')"
echo "==> Done! PrismCore.xcframework ready (${SLICE_ID}, libprism_core.a=${LIB_SIZE})"
