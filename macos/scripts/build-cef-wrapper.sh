#!/usr/bin/env bash
set -euo pipefail

# Project Prism for macOS — Build prebuilt CEF's libcef_dll_wrapper.a via CMake
# Usage:
#   ./macos/scripts/build-cef-wrapper.sh [--force] [-h|--help]

FORCE_REBUILD=0

usage() {
  cat <<'EOF'
Usage: build-cef-wrapper.sh [OPTIONS]

Build CEF's C++ wrapper static library (libcef_dll_wrapper.a) for macOS arm64
from macos/ThirdParty/CEF using CMake.

Output path:
  macos/ThirdParty/CEF/build/libcef_dll_wrapper/libcef_dll_wrapper.a

Options:
  --force       Clean macos/ThirdParty/CEF/build and rebuild from scratch.
  -h, --help    Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)
      FORCE_REBUILD=1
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
CEF_ROOT="${PRISM_CEF_ROOT:-${MACOS_DIR}/ThirdParty/CEF}"
CEF_BUILD_DIR="${CEF_ROOT}/build"
TARGET_DIR="${CEF_BUILD_DIR}/libcef_dll_wrapper"
TARGET_LIB="${TARGET_DIR}/libcef_dll_wrapper.a"

validate_arm64_static_lib() {
  local lib_path="$1"
  [[ -s "${lib_path}" ]] || return 1

  if command -v lipo >/dev/null 2>&1; then
    local archs
    archs="$(lipo -archs "${lib_path}" 2>/dev/null || true)"
    [[ " ${archs} " == *" arm64 "* ]] || return 1
  elif command -v file >/dev/null 2>&1; then
    file -b "${lib_path}" 2>/dev/null | grep -qi "archive" || return 1
  fi

  if command -v ar >/dev/null 2>&1; then
    ar -t "${lib_path}" >/dev/null 2>&1 || return 1
  fi

  return 0
}

find_cmake() {
  if command -v cmake >/dev/null 2>&1; then
    command -v cmake
    return 0
  fi
  for candidate in /opt/homebrew/bin/cmake /usr/local/bin/cmake; do
    if [[ -x "${candidate}" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  return 1
}

if [[ ! -d "${CEF_ROOT}" || ! -f "${CEF_ROOT}/CMakeLists.txt" || ! -f "${CEF_ROOT}/libcef_dll/CMakeLists.txt" ]]; then
  echo "Error: Prebuilt CEF distribution not found at ${CEF_ROOT}." >&2
  echo "Run ./macos/scripts/download-cef.sh first to download CEF for macosarm64." >&2
  exit 1
fi

# Fast idempotent skip when a valid arm64 libcef_dll_wrapper.a is already built.
if [[ "${FORCE_REBUILD}" -eq 0 ]] && validate_arm64_static_lib "${TARGET_LIB}"; then
  LIB_SIZE="$(du -sh "${TARGET_LIB}" | awk '{print $1}')"
  LIB_ARCHS="$(lipo -archs "${TARGET_LIB}" 2>/dev/null || echo "arm64")"
  echo "==> libcef_dll_wrapper.a already built and valid (${TARGET_LIB}, size=${LIB_SIZE}, arch=${LIB_ARCHS}); skipping. Pass --force to rebuild."
  exit 0
fi

CMAKE_BIN="$(find_cmake || true)"
if [[ -z "${CMAKE_BIN}" ]]; then
  echo "Error: cmake not found in PATH, /opt/homebrew/bin/cmake, or /usr/local/bin/cmake." >&2
  echo "Install CMake (e.g. 'brew install cmake') and retry." >&2
  exit 1
fi

CMAKE_VERSION="$("${CMAKE_BIN}" --version | head -n 1)"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

if [[ "${FORCE_REBUILD}" -eq 1 && -d "${CEF_BUILD_DIR}" ]]; then
  echo "==> Cleaning previous CEF build directory: ${CEF_BUILD_DIR}"
  rm -rf "${CEF_BUILD_DIR}"
fi

echo "==> Configuring libcef_dll_wrapper via ${CMAKE_VERSION} (${CMAKE_BIN})..."
"${CMAKE_BIN}" \
  -S "${CEF_ROOT}" \
  -B "${CEF_BUILD_DIR}" \
  -DPROJECT_ARCH=arm64 \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_BUILD_TYPE=Release \
  -DUSE_SANDBOX=OFF

echo "==> Building target libcef_dll_wrapper (Release, arm64, jobs=${JOBS})..."
"${CMAKE_BIN}" --build "${CEF_BUILD_DIR}" \
  --target libcef_dll_wrapper \
  --config Release \
  -j "${JOBS}"

# Ensure the static library exists at the exact required path even for multi-config generators.
if [[ ! -f "${TARGET_LIB}" ]]; then
  FOUND_LIB=""
  for candidate in \
    "${TARGET_DIR}/Release/libcef_dll_wrapper.a" \
    "${CEF_BUILD_DIR}/Release/libcef_dll_wrapper.a"; do
    if [[ -f "${candidate}" ]]; then
      FOUND_LIB="${candidate}"
      break
    fi
  done

  if [[ -z "${FOUND_LIB}" ]]; then
    FOUND_LIB="$(find "${CEF_BUILD_DIR}" -maxdepth 4 -type f -name "libcef_dll_wrapper.a" | head -n 1 || true)"
  fi

  if [[ -z "${FOUND_LIB}" || ! -f "${FOUND_LIB}" ]]; then
    echo "Error: Build succeeded but libcef_dll_wrapper.a was not found under ${CEF_BUILD_DIR}." >&2
    exit 1
  fi

  mkdir -p "${TARGET_DIR}"
  cp -f "${FOUND_LIB}" "${TARGET_LIB}"
fi

if ! validate_arm64_static_lib "${TARGET_LIB}"; then
  echo "Error: Produced library at ${TARGET_LIB} failed arm64 static archive validation." >&2
  exit 1
fi

LIB_SIZE="$(du -sh "${TARGET_LIB}" | awk '{print $1}')"
LIB_BYTES="$(stat -f%z "${TARGET_LIB}" 2>/dev/null || wc -c < "${TARGET_LIB}" | tr -d ' ')"
LIB_ARCHS="$(lipo -archs "${TARGET_LIB}" 2>/dev/null || echo "arm64")"
OBJ_COUNT="$(ar -t "${TARGET_LIB}" | grep -c '\.o$' || true)"

echo "==> Done! Built libcef_dll_wrapper.a at ${TARGET_LIB} (size=${LIB_SIZE} / ${LIB_BYTES} bytes, arch=${LIB_ARCHS}, objects=${OBJ_COUNT})"
