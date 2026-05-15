#!/bin/bash
set -e

PUID="${PUID:-1000}"
PGID="${PGID:-1000}"
USER_NAME="${USER_NAME:-fika}"
GROUP_NAME="${GROUP_NAME:-fika}"
BACKEND_PORT="${BACKEND_PORT:-6969}"
BACKEND_IP="${BACKEND_IP:-127.0.0.1}"
PROFILE_UID="${PROFILE_UID:-GENERATED_PROFILE_ID}"
BACKEND_URL="https://$BACKEND_IP:$BACKEND_PORT"
HALT_ON_CRASH="${HALT_ON_CRASH:-false}"
VERBOSE_LOGS="${VERBOSE_LOGS:-false}"

BUILDDATE="$(cat /etc/build_date 2>/dev/null || echo 'XXXX.XX.XX')"

# Exit codes
EXIT_EMPTY_ERROR=10
EXIT_EARLY_DISCONNECT=11
EXIT_PLUGIN_LOAD_ERROR=12
EXIT_GENERAL_ERROR=13
EXIT_WINE_CRASH=14
EXIT_BACKEND_DISCONNECTED=15
EXIT_CONFIG_CHANGED=16

# ============================================================
# FUNCTIONS
# ============================================================

print_header() {
    echo "============================================================"
    echo "==            FIKA HEADLESS | BUILD $BUILDDATE            =="
    echo "============================================================"
}

validate_installation() {
    if [ ! -d "/opt/tarkov/BepInEx" ]; then
        echo "ERROR: /opt/tarkov does not exist!"
        echo "    You must bind mount a valid SPT client install to /opt/tarkov"
        echo "    Example: docker run -v path/to/client/files:/opt/tarkov"
        exit 1
    fi

    local FIKA_PLUGIN_DIR="/opt/tarkov/BepInEx/plugins/Fika"

    if [ ! -d "$FIKA_PLUGIN_DIR" ]; then
        echo "ERROR: Fika plugin folder not found!"
        sleep infinity
        exit 1
    fi

    if [ ! -f "$FIKA_PLUGIN_DIR/Fika.Core.dll" ]; then
        echo "ERROR: Missing Fika.Core.dll in $FIKA_PLUGIN_DIR"
        sleep infinity
        exit 1
    fi

    if [ ! -f "$FIKA_PLUGIN_DIR/Fika.Headless.dll" ]; then
        echo "ERROR: Missing Fika.Headless.dll in $FIKA_PLUGIN_DIR"
        sleep infinity
        exit 1
    fi
}

setup_timezone() {
    if [ -n "$TZ" ] && [ -e "/usr/share/zoneinfo/$TZ" ]; then
        ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime
        echo "$TZ" >/etc/timezone
    fi
}

setup_user_and_group() {
    echo "Starting Fika Headless with UserID $PUID and GroupID $PGID"

    local EXISTING_GROUP="$(getent group "$PGID" | cut -d: -f1 || true)"
    local EXISTING_USER="$(getent passwd "$PUID" | cut -d: -f1 || true)"

    if [ -n "$EXISTING_GROUP" ]; then
        GROUP_NAME="$EXISTING_GROUP"
    else
        echo "Creating group '$GROUP_NAME'"
        groupadd -g "$PGID" "$GROUP_NAME"
    fi

    if [ -n "$EXISTING_USER" ]; then
        USER_NAME="$EXISTING_USER"
    else
        echo "Creating user '$USER_NAME'"
        useradd -u "$PUID" -g "$PGID" -d /wine -s /bin/sh "$USER_NAME"
    fi
}

init_wine_prefix() {
    local WINEPREFIX=/wine/.wine
    local INIT_COMPLETE=$WINEPREFIX/.init_complete
    local LOG_FILE=/wine/wine_init.log
    local CHECKSUM_FILE=/wine/.binary_checksum

    mkdir -p /wine

    read -r CUR_UID CUR_GID < <(stat -c "%u %g" /wine)

    if [[ "$CUR_UID" -ne "$PUID" || "$CUR_GID" -ne "$PGID" ]]; then
        echo "[Wine] Adjusting wine prefix ownership"
        chown -R "$PUID:$PGID" /wine
    fi

    # Calculate checksum of wine binaries
    CURRENT_CHECKSUM=$(sha256sum /wine-tkg/bin/wine /wine-tkg/bin/wineserver | sha256sum | awk '{print $1}')
    
    # Check if wine version has changed or checksum file is missing
    if [ -f "$CHECKSUM_FILE" ]; then
        STORED_CHECKSUM=$(cat "$CHECKSUM_FILE")
        if [ "$STORED_CHECKSUM" != "$CURRENT_CHECKSUM" ]; then
            echo "[Wine] Wine binaries have changed"
            echo "[Wine] Removing old wine prefix to reinitialize with current version"
            rm -rf "$WINEPREFIX"
            rm -f "$INIT_COMPLETE"
        fi
    else
        # Checksum file missing - could be first run or corrupted state
        if [ -e "$WINEPREFIX" ]; then
            echo "[Wine] Binary checksum file missing, removing wine prefix as precaution"
            rm -rf "$WINEPREFIX"
            rm -f "$INIT_COMPLETE"
        fi
    fi

    if [ ! -f "$INIT_COMPLETE" ]; then
        echo "[Wine] Initializing wine prefix"

        if [ -e "$WINEPREFIX" ]; then
            rm -rf "$WINEPREFIX"
        fi

        touch "$LOG_FILE"
        chown "$PUID:$PGID" "$LOG_FILE"

        gosu "$USER_NAME:$GROUP_NAME" env \
            HOME=/wine \
            WINEPREFIX="$WINEPREFIX" \
            INIT_COMPLETE="$INIT_COMPLETE" \
            LOG_FILE="$LOG_FILE" \
            WINEARCH=win64 \
            WINEDEBUG=-all \
            WINEDLLOVERRIDES="winemenubuilder.exe=d" \
            sh -c '
                set -e

                echo "[Wine] Wine initialization log file: $LOG_FILE"
                wineboot --init >> "$LOG_FILE" 2>&1
                wineserver -w >/dev/null 2>&1

                echo "[Wine] Adding necessary registry values"
                xvfb-run -a wine reg add "HKCU\\Software\\Wine\\DllOverrides" /v winhttp /d native,builtin /f \
                    >> "$LOG_FILE" 2>&1

                echo "[Wine] Installing fonts with winetricks"
                winetricks -q arial times >> "$LOG_FILE" 2>&1
                
                touch "$INIT_COMPLETE"
                echo "[Wine] Initialization succeeded"
            '
        
        # Store the checksum of current wine version after successful initialization
        echo "$CURRENT_CHECKSUM" > "$CHECKSUM_FILE"
        chown "$PUID:$PGID" "$CHECKSUM_FILE"
    else
        echo "[Wine] Wine prefix already exists, skipping init"
    fi
}

configure_fika_settings() {
    local FIKA_CONFIG="/opt/tarkov/BepInEx/config/com.fika.core.cfg"
    
    if [ ! -f "$FIKA_CONFIG" ]; then
        echo "[Fika] Config file not found, skipping configuration"
        return
    fi
    
    local CHANGES_MADE=false
    
    # Force IP
    if [ -n "${FIKA_FORCE_IP:-}" ]; then
        CURRENT_VALUE=$(grep "^Force IP = " "$FIKA_CONFIG" | sed 's/^Force IP = //' | tr -d '\r')
        if [ "$CURRENT_VALUE" != "$FIKA_FORCE_IP" ]; then
            sed -i "s/^Force IP = .*/Force IP = $FIKA_FORCE_IP/" "$FIKA_CONFIG"
            echo "[Fika] Set Force IP to '$FIKA_FORCE_IP' (was '$CURRENT_VALUE')"
            CHANGES_MADE=true
        fi
    fi
    
    # Force Bind IP
    if [ -n "${FIKA_FORCE_BIND_IP:-}" ]; then
        CURRENT_VALUE=$(grep "^Force Bind IP = " "$FIKA_CONFIG" | sed 's/^Force Bind IP = //' | tr -d '\r')
        if [ "$CURRENT_VALUE" != "$FIKA_FORCE_BIND_IP" ]; then
            sed -i "s/^Force Bind IP = .*/Force Bind IP = $FIKA_FORCE_BIND_IP/" "$FIKA_CONFIG"
            echo "[Fika] Set Force Bind IP to '$FIKA_FORCE_BIND_IP' (was '$CURRENT_VALUE')"
            CHANGES_MADE=true
        fi
    fi
    
    # UDP Port
    if [ -n "${FIKA_UDP_PORT:-}" ]; then
        CURRENT_VALUE=$(grep "^UDP Port = " "$FIKA_CONFIG" | sed 's/^UDP Port = //' | tr -d '\r')
        if [ "$CURRENT_VALUE" != "$FIKA_UDP_PORT" ]; then
            sed -i "s/^UDP Port = .*/UDP Port = $FIKA_UDP_PORT/" "$FIKA_CONFIG"
            echo "[Fika] Set UDP Port to '$FIKA_UDP_PORT' (was '$CURRENT_VALUE')"
            CHANGES_MADE=true
        fi
    fi
    
    # Use UPnP (boolean: true/false)
    if [ -n "${FIKA_USE_UPNP:-}" ]; then
        CURRENT_VALUE=$(grep "^Use UPnP = " "$FIKA_CONFIG" | sed 's/^Use UPnP = //' | tr -d '\r')
        if [ "$CURRENT_VALUE" != "$FIKA_USE_UPNP" ]; then
            sed -i "s/^Use UPnP = .*/Use UPnP = $FIKA_USE_UPNP/" "$FIKA_CONFIG"
            echo "[Fika] Set Use UPnP to '$FIKA_USE_UPNP' (was '$CURRENT_VALUE')"
            CHANGES_MADE=true
        fi
    fi
    
    # Use NAT Punching (boolean: true/false)
    if [ -n "${FIKA_USE_NAT_PUNCHING:-}" ]; then
        CURRENT_VALUE=$(grep "^Use NAT Punching = " "$FIKA_CONFIG" | sed 's/^Use NAT Punching = //' | tr -d '\r')
        if [ "$CURRENT_VALUE" != "$FIKA_USE_NAT_PUNCHING" ]; then
            sed -i "s/^Use NAT Punching = .*/Use NAT Punching = $FIKA_USE_NAT_PUNCHING/" "$FIKA_CONFIG"
            echo "[Fika] Set Use NAT Punching to '$FIKA_USE_NAT_PUNCHING' (was '$CURRENT_VALUE')"
            CHANGES_MADE=true
        fi
    fi
    
    # Use Fika NAT Punch Server (boolean: true/false)
    if [ -n "${FIKA_USE_NAT_PUNCH_SERVER:-}" ]; then
        CURRENT_VALUE=$(grep "^Use Fika NAT Punch Server = " "$FIKA_CONFIG" | sed 's/^Use Fika NAT Punch Server = //' | tr -d '\r')
        if [ "$CURRENT_VALUE" != "$FIKA_USE_NAT_PUNCH_SERVER" ]; then
            sed -i "s/^Use Fika NAT Punch Server = .*/Use Fika NAT Punch Server = $FIKA_USE_NAT_PUNCH_SERVER/" "$FIKA_CONFIG"
            echo "[Fika] Set Use Fika NAT Punch Server to '$FIKA_USE_NAT_PUNCH_SERVER' (was '$CURRENT_VALUE')"
            CHANGES_MADE=true
        fi
    fi
    
    if [ "$CHANGES_MADE" = true ]; then
        echo "[Fika] Configuration updated, restarting to apply changes..."
        exit $EXIT_CONFIG_CHANGED
    fi
}

wait_for_backend() {
    echo "Checking backend server availability..."

    # First immediate check
    if curl --insecure --silent --fail \
        --header "responsecompressed:0" \
        "$BACKEND_URL/launcher/ping" >/dev/null 2>&1; then

        echo "Backend server is ready!"
        return
    fi

    echo "Initial backend connection failed, will retry every 30 seconds..."

    local ATTEMPT=0
    local MAX_ATTEMPTS=720   # 6 hours / 30s

    until curl --insecure --silent --fail \
        --header "responsecompressed:0" \
        "$BACKEND_URL/launcher/ping" >/dev/null 2>&1; do

        ATTEMPT=$((ATTEMPT + 1))

        if [ "$ATTEMPT" -ge "$MAX_ATTEMPTS" ]; then
            echo "[ERROR] Backend not reachable after $MAX_ATTEMPTS attempts. Exiting."
            exit 1
        fi

        if [ "$VERBOSE_LOGS" = "true" ]; then
            echo "Backend not ready, retrying in 30s... (attempt $ATTEMPT/$MAX_ATTEMPTS)"
        fi

        sleep 30
    done

    echo "Backend server is ready!"
}


prepare_logs() {
    # rotate logs
    [ -f /opt/tarkov/BepInEx/LogOutput.log ] &&
        mv /opt/tarkov/BepInEx/LogOutput.log /opt/tarkov/BepInEx/LogOutput_prev.log
    [ -f /opt/tarkov/wine.log ] &&
        mv /opt/tarkov/wine.log /opt/tarkov/wine_prev.log

    touch /opt/tarkov/BepInEx/LogOutput.log
    touch /opt/tarkov/wine.log

    mkdir -p /opt/tarkov/Logs
    mkdir -p /opt/tarkov/SPT

    chown -R "$PUID:$PGID" /opt/tarkov/BepInEx /opt/tarkov/SPT /opt/tarkov/Logs
    chown "$PUID:$PGID" /opt/tarkov/* 2>/dev/null || true

    # Clean up any previous state files
    rm -f /tmp/.ready_to_host /tmp/.requires_user_intervention /tmp/wine.pid
}

kill_wine() {
    if [ -f /tmp/wine.pid ]; then
        local WINE_PID=$(cat /tmp/wine.pid)
        echo "Terminating wine process (PID: $WINE_PID)"
        # Try to kill process group first, then individual PID
        kill -TERM -"$WINE_PID" 2>/dev/null || kill -TERM "$WINE_PID" 2>/dev/null || true
        # Wait a moment for graceful shutdown
        sleep 2
        # Force kill if still running
        kill -KILL -"$WINE_PID" 2>/dev/null || kill -KILL "$WINE_PID" 2>/dev/null || true
    fi
}

calculate_runtime() {
    local START_TIME=$1
    local END_TIME=$(date +%s)
    local RUNTIME=$((END_TIME - START_TIME))

    local hours=$((RUNTIME / 3600))
    local minutes=$(((RUNTIME % 3600) / 60))
    local seconds=$((RUNTIME % 60))

    printf '%dh %dm %ds\n' "$hours" "$minutes" "$seconds" | sed -E 's/^0h ?//; s/^0m ?//; s/ 0m / /'
}

handle_exit_codes() {
    local FINAL_EXIT_CODE=$1
    local RUNTIME=$2

    # Handle plugin dependency errors - requires user intervention
    if [ "$FINAL_EXIT_CODE" -eq "$EXIT_PLUGIN_LOAD_ERROR" ]; then
        echo "============================================================"
        echo "== FATAL ERROR: USER INTERVENTION REQUIRED"
        echo "============================================================"
        echo "Plugin dependency error detected. Container is parked."
        echo "Inspect BepInEx/LogOutput.log and/or server console/logs."
        echo "Fix the plugin issues and restart the container."
        echo "============================================================"
        sleep infinity
    fi

    # If the game exited very quickly, treat it as a failure
    if [ "$RUNTIME" -le 30 ]; then
        echo "============================================================"
        echo "Game exited too quickly ($RUNTIME seconds), likely a crash."
        echo "Container is intentionally parked for inspection."
        echo "Inspect wine.log and /BepInEx/LogOutput.log for errors."
        echo "============================================================"
        sleep infinity
    fi

    # Handle wine crashes if HALT_ON_CRASH is enabled
    if [[ "$HALT_ON_CRASH" == "true" && "$FINAL_EXIT_CODE" -eq "$EXIT_WINE_CRASH" ]]; then
        echo "============================================================"
        echo "Detected a wine-related crash and halted due to user setting."
        echo "Inspect wine.log for errors."
        echo "============================================================"
        sleep infinity
    fi

    # Exit with appropriate code for Docker to handle
    case $FINAL_EXIT_CODE in
        0)
            echo "Headless client exited normally"
            exit 0
            ;;
        $EXIT_EMPTY_ERROR)
            echo "Exiting due to ModulePatch empty error"
            exit $EXIT_EMPTY_ERROR
            ;;
        $EXIT_EARLY_DISCONNECT)
            echo "Exiting due to early client disconnect"
            exit $EXIT_EARLY_DISCONNECT
            ;;
        $EXIT_WINE_CRASH)
            echo "Exiting due to wine crash"
            exit $EXIT_WINE_CRASH
            ;;
        $EXIT_BACKEND_DISCONNECTED)
            echo "Exiting due to backend disconnection"
            exit $EXIT_BACKEND_DISCONNECTED
            ;;
        $EXIT_CONFIG_CHANGED)
            echo "Exiting due to configuration changes"
            exit $EXIT_CONFIG_CHANGED
            ;;
        *)
            echo "Exiting with code $FINAL_EXIT_CODE"
            exit $FINAL_EXIT_CODE
            ;;
    esac
}

# ============================================================
# MAIN EXECUTION
# ============================================================

print_header
validate_installation
setup_timezone
setup_user_and_group
init_wine_prefix
configure_fika_settings

echo "Starting client with URL '$BACKEND_URL' and ProfileID '$PROFILE_UID'"

wait_for_backend

START_TIME=$(date +%s)

prepare_logs

# Disable set -e for process orchestration - we need explicit exit code handling
set +e

# Start the game in background
gosu "$USER_NAME:$GROUP_NAME" env \
    HOME=/wine \
    WINEPREFIX=/wine/.wine \
    WINEDEBUG=-all \
    WINEDLLOVERRIDES="winemenubuilder.exe=d" \
    "/usr/bin/run-game.sh" \
    "$BACKEND_URL" \
    "$PROFILE_UID" \
    &>/opt/tarkov/wine.log &

GAME_PID=$!

# Start the log monitor in background
/usr/bin/monitor-logs.sh /opt/tarkov/BepInEx/LogOutput.log "$VERBOSE_LOGS" &
MONITOR_PID=$!

# Wait for either process to exit
wait -n $GAME_PID $MONITOR_PID
FIRST_EXIT_CODE=$?
FIRST_EXIT_PID=$!

RUNTIME_STR=$(calculate_runtime $START_TIME)

# Determine which process exited
if [ "$FIRST_EXIT_PID" = "$MONITOR_PID" ]; then
    echo "Log monitor exited with code $FIRST_EXIT_CODE after $RUNTIME_STR"
    MONITOR_EXIT_CODE=$FIRST_EXIT_CODE
    
    # Kill the game if monitor detected an issue
    if [ "$MONITOR_EXIT_CODE" -ne 0 ]; then
        kill_wine
    fi
    
    # Wait for game to exit
    wait $GAME_PID 2>/dev/null || true
else
    echo "Game process exited with code $FIRST_EXIT_CODE after $RUNTIME_STR"
    GAME_EXIT_CODE=$FIRST_EXIT_CODE
    
    # Kill the monitor
    kill $MONITOR_PID 2>/dev/null || true
    wait $MONITOR_PID 2>/dev/null || true
    MONITOR_EXIT_CODE=$?
fi

rm -f /tmp/.ready_to_host

# Decide what to do based on exit codes
FINAL_EXIT_CODE=${MONITOR_EXIT_CODE:-${GAME_EXIT_CODE:-0}}
RUNTIME=$(($(date +%s) - START_TIME))

handle_exit_codes $FINAL_EXIT_CODE $RUNTIME