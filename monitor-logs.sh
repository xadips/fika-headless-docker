#!/bin/bash
set -e

LOG_FILE="${1:-/opt/tarkov/BepInEx/LogOutput.log}"
VERBOSE_LOGS="${2:-false}"

# Color codes
RED='\033[1;31m'
YELLOW='\033[0;33m'
RESET='\033[0m'

# Exit codes for different error conditions
EXIT_EMPTY_ERROR=10
EXIT_EARLY_DISCONNECT=11
EXIT_PLUGIN_LOAD_ERROR=12
EXIT_GENERAL_ERROR=13
EXIT_BACKEND_DISCONNECTED=15

# State tracking
PLUGIN_LOADING=false
PLUGIN_COUNT=0
RAID_ACTIVE=false
RAID_LOADING=false  # Between "Started Fika Server" and "Raid init complete"
RAID_INIT_COMPLETE=false

#echo "[Monitor] Starting log monitor for $LOG_FILE"

# Wait for log file to exist
while [ ! -f "$LOG_FILE" ]; do
    sleep 0.5
done

# Start tailing the log
tail -f -n 0 "$LOG_FILE" | while IFS= read -r line; do
    
    # ===== CLIENT STARTUP =====
    if echo "$line" | grep -q "Chainloader started"; then
        echo "[Client] Starting client plugin loading..."
        PLUGIN_LOADING=true
        continue
    fi
    
    # ===== PLUGIN LOADING =====
    if [ "$PLUGIN_LOADING" = true ]; then
        # Count total plugins to load
        if echo "$line" | grep -q "plugins to load"; then
            PLUGIN_COUNT=$(echo "$line" | grep -oP '\d+(?= plugins to load)')
            echo "[Client] Loading $PLUGIN_COUNT client plugins"
            continue
        fi
        
        # Individual plugin loading
        if echo "$line" | grep -q "Loading \["; then
            if [ "$VERBOSE_LOGS" = "true" ]; then
                plugin_info=$(echo "$line" | grep -oP 'Loading \[\K[^\]]+')
                echo " + $plugin_info"
            fi
            continue
        fi
        
        # Plugin load errors
        if echo "$line" | grep -qE "\[Error\s+:\s+BepInEx\]"; then
            error_msg=$(echo "$line" | grep -oP '\[Error\s+:\s+BepInEx\]\s*\K.*')
            echo -e "${RED}[ERROR] $error_msg${RESET}"
            # If it's a dependency error, this requires user intervention
            if echo "$error_msg" | grep -q "missing dependencies"; then
                echo -e "${RED}[FATAL] Plugin dependency error detected - requires user intervention${RESET}"
                echo -e "${RED}[FATAL] Container will park for inspection. Fix the plugin issue and restart.${RESET}"
                touch /tmp/.requires_user_intervention
                exit $EXIT_PLUGIN_LOAD_ERROR
            fi
            continue
        fi
        
        # Chainloader complete
        if echo "$line" | grep -q "Chainloader startup complete"; then
            echo "[Client] All plugins loaded successfully"
            PLUGIN_LOADING=false
            continue
        fi
    fi
    
    # ===== BUNDLE LOADING =====
    if echo "$line" | grep -q "/singleplayer/bundles"; then
        echo "[Backend] Loading bundles..."
        continue
    fi
    
    # ===== BACKEND CONNECTION =====
    if echo "$line" | grep -q "Profile verified"; then
        echo "[Backend] Profile verified"
        continue
    fi
    
    if echo "$line" | grep -q "Plugin validation completed"; then
        echo "[Backend] Plugin validation completed"
        continue
    fi
    
    if echo "$line" | grep -q "Connected to HeadlessWebSocket"; then
        echo "[Headless] Startup complete, ready to host raids"
        # Touch ready flag for health checks
        touch /tmp/.ready_to_host
        continue
    fi
    
    # ===== RAID EVENTS =====
    
    # Raid starting
    if echo "$line" | grep -q "Starting on location:"; then
        location=$(echo "$line" | grep -oP 'Starting on location: \K\w+')
        echo "[Raid] Starting raid on $location"
        RAID_ACTIVE=true
        RAID_INIT_COMPLETE=false
        continue
    fi
    
    # Fika Server started - begin raid loading phase
    if echo "$line" | grep -qE "\[Info\s+:\s*Fika\.Server\]\s*Started Fika Server"; then
        echo "[Raid] Raid created, waiting for clients..."
        RAID_LOADING=true
        continue
    fi
    
    # Client connection
    if echo "$line" | grep -qE "\[Info\s+:\s*Fika\.Server\]\s*Connection established with"; then
        connection_info=$(echo "$line" | grep -oP 'Connection established with\s+\K[^,]+')
        echo "[Raid] Client connected from $connection_info"
        continue
    fi
    
    # Raid started
    if echo "$line" | grep -q "Raid has been started"; then
        echo "[Raid] START RAID clicked, finishing loading process..."
        continue
    fi
    
    # All players loaded
    if echo "$line" | grep -q "All players are loaded"; then
        echo "[Raid] All players successfully loaded"
        continue
    fi
    
    # Raid init complete
    if echo "$line" | grep -qE "\[Info\s+:\s*Fika\.Headless\]\s*Raid init complete"; then
        echo "[Raid] Raid initialization complete"
        RAID_INIT_COMPLETE=true
        RAID_LOADING=false  # Exit the critical loading phase
        continue
    fi
    
    # Peer disconnection
    if echo "$line" | grep -qE "\[Info\s+:\s*Fika\.Server\]\s*Peer disconnected"; then
        disconnected_port=$(echo "$line" | grep -oP 'Peer disconnected\s+\K\d+')
        disconnect_reason=$(echo "$line" | grep -oP 'info:\s*\K\w+')
        echo "[Raid] Client disconnected (port: $disconnected_port, reason: $disconnect_reason)"
        
        # ANY disconnect during raid loading is fatal
        if [ "$RAID_LOADING" = true ]; then
            echo -e "${RED}[FATAL] Client disconnected during raid loading phase, exiting to restart${RESET}"
            exit $EXIT_EARLY_DISCONNECT
        fi
        continue
    fi
    
    # Raid ended
    if echo "$line" | grep -q "Destroyed FikaServer"; then
        echo "[Raid] Raid ended, cleaning up..."
        RAID_ACTIVE=false
        RAID_LOADING=false
        RAID_INIT_COMPLETE=false
        continue
    fi
    
    # ===== RAID COUNTER & RESTART =====
    if echo "$line" | grep -q "Headless has done.*raids, and is set to restart after"; then
        raids_done=$(echo "$line" | grep -oP 'Headless has done \K\d+')
        restart_after=$(echo "$line" | grep -oP 'restart after \K\d+')
        
        if [ "$raids_done" = "$restart_after" ]; then
            echo "[Headless] Raid limit reached ($raids_done/$restart_after), exiting for restart"
        else
            echo "[Headless] Completed $raids_done raids (will restart after $restart_after raids)"
        fi
        continue
    fi
    
    # ===== ERROR HANDLING =====
    
    # Backend disconnection (WebSocket exception)
    if echo "$line" | grep -qE "\[Info\s+:\s+Console\].*WebSocketSharp\.WebSocketException"; then
        # Only restart if not in an active raid
        if [ "$RAID_ACTIVE" = false ]; then
            echo -e "${RED}[FATAL] Backend connection failed${RESET}"
            exit $EXIT_BACKEND_DISCONNECTED
        else
            echo -e "${YELLOW}[Warning] Backend connection failed during raid${RESET}"
        fi
    fi
    
    # Ignore specific non-critical error
    if echo "$line" | grep -qE "\[Error\s+:\s*Fika\.Core\]\s*\[ShowFikaMessage\]:\s*You are trying to show error screen from non-main thread"; then
        continue
    fi
    
    # Fatal: Empty error from ModulePatch (only when not in raid)
    if echo "$line" | grep -q "\[Warning:ModulePatch\] Received an empty error"; then
        if [ "$RAID_ACTIVE" = false ]; then
            echo -e "${RED}[FATAL] ModulePatch received empty error while idle, restarting${RESET}"
            exit $EXIT_EMPTY_ERROR
        else
            echo -e "${YELLOW}[Warning] ModulePatch empty error detected during raid, ignoring${RESET}"
        fi
    fi
    
    # Missing server-side mod component
    if echo "$line" | grep -qE "\[Error\s+:\s+Client\]\s*System\.Exception.*Http response status code: NotFound"; then
        echo -e "${RED}[ERROR] HTTP 404 NotFound - A client plugin is missing its server mod component${RESET}"
        echo -e "${RED}[ERROR] Inspect BepInEx/LogOutput.log or the server console for which client plugin is throwing an error${RESET}"
        touch /tmp/.requires_user_intervention
        exit $EXIT_PLUGIN_LOAD_ERROR
    fi
    
    # Generic critical errors (optional - can be expanded)
    if echo "$line" | grep -qiE "\[Error\s+:.*\]\s*.*(exception|fatal|critical)"; then
        error_msg=$(echo "$line" | grep -oP '\[Error\s+:.*?\]\s*\K.*')
        # Only log, don't kill - we have specific error handlers above
        echo -e "${RED}[ERROR] $error_msg${RESET}"
        continue
    fi
    
done