#!/bin/bash
set -e

BACKEND_URL="${1:?BACKEND_URL required}"
PROFILE_UID="${2:?PROFILE_UID required}"

# Exit code for wine crashes
EXIT_WINE_CRASH=14

# Check if current user can write
if ! touch /opt/tarkov/.write_test 2>/dev/null; then
    echo "[Fika] ERROR: UID $(id -u) does not have write permissions for /opt/tarkov!"
    exit 1
else
    rm -f /opt/tarkov/.write_test
fi

ERROR_FLAG=/tmp/wine_crash_detected
LOG=/opt/tarkov/wine.log

rm -f "$ERROR_FLAG"
touch "$LOG"

setsid xvfb-run -a wine /opt/tarkov/EscapeFromTarkov.exe \
    -batchmode \
    -nographics \
    -token="$PROFILE_UID" \
    -config="{\"BackendUrl\":\"$BACKEND_URL\",\"Version\":\"live\"}" &

WINE_PID=$!

# Write PID to file for entrypoint.sh to use
echo "$WINE_PID" > /tmp/wine.pid

# background watchdog to monitor tarkov for hard crashes
# wine likes to attach a debugger and halt, we want to restart
(
    tail -f -n0 "$LOG" | \
    grep -m1 "^A crash has been intercepted by the crash handler" && \
    echo "[Wine] Crash detected in wine.log" && \
    touch "$ERROR_FLAG" && \
    kill -TERM -"$WINE_PID" 2>/dev/null || kill -TERM "$WINE_PID" 2>/dev/null || true
) &

WATCHDOG_PID=$!

wait "$WINE_PID"
WINE_EXIT_CODE=$?

kill "$WATCHDOG_PID" 2>/dev/null || true

# If crash was detected, exit with wine crash code
if [ -f "$ERROR_FLAG" ]; then
    exit $EXIT_WINE_CRASH
fi

# Otherwise exit with wine's exit code
exit $WINE_EXIT_CODE