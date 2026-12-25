#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="ChannelHelper"
SRC_APP="${ROOT_DIR}/dist/${APP_NAME}.app"
DEST_APP="/Applications/${APP_NAME}.app"

"${ROOT_DIR}/scripts/build-app.sh"

# Gracefully terminate any running instance before replacing the app bundle.
if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    pkill -TERM -x "${APP_NAME}" || true
    for _ in $(seq 1 30); do
        if ! pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done
    if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
        pkill -KILL -x "${APP_NAME}" || true
        sleep 0.2
    fi
fi

rm -rf "${DEST_APP}"
cp -R "${SRC_APP}" "${DEST_APP}"
echo "Installed ${DEST_APP}"

open "${DEST_APP}"
