#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="ChannelHelper"
PROJECT_PATH="${ROOT_DIR}/${APP_NAME}.xcodeproj"
DIST_DIR="${ROOT_DIR}/dist"
DERIVED_DATA_DIR="${ROOT_DIR}/build/DerivedData"
APP_DIR="${DIST_DIR}/${APP_NAME}.app"
BUILT_APP="${DERIVED_DATA_DIR}/Build/Products/Release/${APP_NAME}.app"

# Set CODESIGN_IDENTITY to a stable local certificate (e.g. a self-signed code signing cert
# or Developer ID) to prevent macOS Keychain from re-prompting after rebuilds.
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

cd "${ROOT_DIR}"

xcodebuild \
    -project "${PROJECT_PATH}" \
    -scheme "${APP_NAME}" \
    -configuration Release \
    -derivedDataPath "${DERIVED_DATA_DIR}" \
    CODE_SIGN_IDENTITY="${CODESIGN_IDENTITY}" \
    build

if [[ ! -d "${BUILT_APP}" ]]; then
    echo "Release app bundle not found at ${BUILT_APP}" >&2
    exit 1
fi

mkdir -p "${DIST_DIR}"
rm -rf "${APP_DIR}"
cp -R "${BUILT_APP}" "${APP_DIR}"

echo "Built ${APP_DIR}"
