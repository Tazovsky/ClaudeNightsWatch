#!/bin/bash

# Claude Nights Watch Daemon - Autonomous Task Execution
# State machine with configurable recovery for missed 5-hour windows

# --- File paths ---
LOG_FILE="${CLAUDE_NIGHTS_WATCH_DIR:-$(dirname "$0")}/logs/claude-nights-watch-daemon.log"
PID_FILE="${CLAUDE_NIGHTS_WATCH_DIR:-$(dirname "$0")}/logs/claude-nights-watch-daemon.pid"
STATE_FILE="${CLAUDE_NIGHTS_WATCH_DIR:-$(dirname "$0")}/logs/claude-nights-watch-state"
TASK_OUTPUT_FILE="${CLAUDE_NIGHTS_WATCH_DIR:-$(dirname "$0")}/logs/claude-nights-watch-last-output"
LAST_ACTIVITY_FILE="$HOME/.claude-last-activity"
START_TIME_FILE="${CLAUDE_NIGHTS_WATCH_DIR:-$(dirname "$0")}/logs/claude-nights-watch-start-time"
TASK_FILE="task.md"
RULES_FILE="rules.md"
TASK_DIR="${CLAUDE_NIGHTS_WATCH_DIR:-$(pwd)}"

# --- State machine variables ---
DAEMON_STATE="MONITORING"
RETRY_COUNT=0
LAST_FAILURE_TYPE=""
RECOVERY_STRATEGY="${RECOVERY_STRATEGY:-smart-retry}"
EXECUTION_MODE="${EXECUTION_MODE:-on-demand}"

# RE-VALIDATE EXECUTION_MODE (defense in depth - don't trust environment)
case "$EXECUTION_MODE" in
    continuous|on-demand) ;;
    *)
        log_message "ERROR: Invalid EXECUTION_MODE from environment: $EXECUTION_MODE"
        log_message "Defaulting to on-demand mode"
        EXECUTION_MODE="on-demand"
        ;;
esac

# Ensure logs directory exists
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null

# ============================================================
# Utility functions
# ============================================================

log_message() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" | tee -a "$LOG_FILE"
}

cleanup() {
    log_message "Daemon shutting down..."
    rm -f "$PID_FILE"
    rm -f "${START_TIME_FILE}.activated"
    exit 0
}

trap cleanup SIGTERM SIGINT

# ============================================================
# Time / scheduling helpers
# ============================================================

is_start_time_reached() {
    if [ ! -f "$START_TIME_FILE" ]; then
        return 0
    fi

    local start_epoch current_epoch
    start_epoch=$(cat "$START_TIME_FILE")
    current_epoch=$(date +%s)

    [ "$current_epoch" -ge "$start_epoch" ]
}

get_time_until_start() {
    if [ ! -f "$START_TIME_FILE" ]; then
        echo "0"
        return
    fi

    local start_epoch current_epoch diff
    start_epoch=$(cat "$START_TIME_FILE")
    current_epoch=$(date +%s)
    diff=$((start_epoch - current_epoch))

    if [ "$diff" -le 0 ]; then
        echo "0"
    else
        echo "$diff"
    fi
}

get_ccusage_cmd() {
    if command -v ccusage &> /dev/null; then
        echo "ccusage"
    elif command -v bunx &> /dev/null; then
        echo "bunx ccusage"
    elif command -v npx &> /dev/null; then
        echo "npx ccusage@latest"
    else
        return 1
    fi
}

get_minutes_until_reset() {
    local ccusage_cmd
    ccusage_cmd=$(get_ccusage_cmd)
    if [ $? -ne 0 ]; then
        return 1
    fi

    local json_output
    json_output=$($ccusage_cmd blocks --json --active 2>/dev/null)

    if [ -z "$json_output" ]; then
        echo "0"
        return 0
    fi

    local end_time
    end_time=$(printf '%s' "$json_output" | grep '"endTime"' | head -1 | sed 's/.*"endTime": *"\([^"]*\)".*/\1/')

    if [ -z "$end_time" ]; then
        echo "0"
        return 0
    fi

    local end_epoch
    if command -v date &> /dev/null; then
        if end_epoch=$(date -d "$end_time" +%s 2>/dev/null); then
            :
        elif end_epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%S.000Z" "$end_time" +%s 2>/dev/null); then
            :
        elif end_epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$end_time" +%s 2>/dev/null); then
            :
        elif stripped_time=$(printf '%s' "$end_time" | sed 's/\.000Z$/Z/') && end_epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$stripped_time" +%s 2>/dev/null); then
            :
        else
            log_message "Could not parse ccusage endTime format: $end_time" >&2
            echo "0"
            return 0
        fi
    else
        echo "0"
        return 0
    fi

    local current_epoch time_diff remaining_minutes
    current_epoch=$(date +%s)
    time_diff=$((end_epoch - current_epoch))
    remaining_minutes=$((time_diff / 60))

    if [ "$remaining_minutes" -gt 0 ]; then
        echo "$remaining_minutes"
    else
        echo "0"
        return 0
    fi
}

calculate_sleep_duration() {
    local minutes_remaining
    minutes_remaining=$(get_minutes_until_reset)

    if [ -n "$minutes_remaining" ] && [ "$minutes_remaining" -gt 0 ]; then
        log_message "Time remaining: $minutes_remaining minutes" >&2

        if [ "$minutes_remaining" -le 5 ]; then
            echo 30
        elif [ "$minutes_remaining" -le 30 ]; then
            echo 120
        else
            echo 600
        fi
    else
        if [ -f "$LAST_ACTIVITY_FILE" ]; then
            local last_activity current_time time_diff remaining
            last_activity=$(cat "$LAST_ACTIVITY_FILE")
            current_time=$(date +%s)
            time_diff=$((current_time - last_activity))
            remaining=$((18000 - time_diff))

            if [ "$remaining" -le 300 ]; then
                echo 30
            elif [ "$remaining" -le 1800 ]; then
                echo 120
            else
                echo 600
            fi
        else
            echo 300
        fi
    fi
}

# ============================================================
# Task preparation and execution
# ============================================================

prepare_task_prompt() {
    local prompt=""

    if [ -f "$TASK_DIR/$RULES_FILE" ]; then
        prompt="IMPORTANT RULES TO FOLLOW:"$'\n\n'
        prompt+="$(cat "$TASK_DIR/$RULES_FILE")"
        prompt+=$'\n\n'"---END OF RULES---"$'\n\n'
        log_message "Applied rules from $RULES_FILE"
    fi

    if [ -f "$TASK_DIR/$TASK_FILE" ]; then
        prompt+="TASK TO EXECUTE:"$'\n\n'
        prompt+="$(cat "$TASK_DIR/$TASK_FILE")"
        prompt+=$'\n\n'"---END OF TASK---"$'\n\n'
        prompt+="Please read the above task, create a todo list from it, and then execute it step by step."
    else
        log_message "ERROR: Task file not found at $TASK_DIR/$TASK_FILE"
        return 1
    fi

    printf '%s' "$prompt"
}

execute_task() {
    log_message "Starting task execution from $TASK_FILE..."

    if ! command -v claude &> /dev/null; then
        log_message "ERROR: claude command not found"
        return 1
    fi

    if [ ! -f "$TASK_DIR/$TASK_FILE" ]; then
        log_message "ERROR: Task file not found at $TASK_DIR/$TASK_FILE"
        return 1
    fi

    local full_prompt
    full_prompt=$(prepare_task_prompt)
    if [ $? -ne 0 ]; then
        return 1
    fi

    log_message "Executing task with Claude (autonomous mode)..."

    printf '\n' >> "$LOG_FILE"
    printf '=== PROMPT SENT TO CLAUDE ===\n' >> "$LOG_FILE"
    printf '%s\n' "$full_prompt" >> "$LOG_FILE"
    printf '=== END OF PROMPT ===\n' >> "$LOG_FILE"
    printf '\n' >> "$LOG_FILE"

    log_message "=== CLAUDE RESPONSE START ==="
    # Capture combined output to both log and output file for failure classification
    : > "$TASK_OUTPUT_FILE"
    (printf '%s' "$full_prompt" | claude --dangerously-skip-permissions 2>&1) | tee -a "$LOG_FILE" "$TASK_OUTPUT_FILE" &
    local pid=$!

    log_message "Task execution started (PID: $pid)"

    wait $pid
    local result=$?

    log_message "=== CLAUDE RESPONSE END ==="

    if [ $result -eq 0 ]; then
        log_message "Task execution completed successfully"
        date +%s > "$LAST_ACTIVITY_FILE"
        return 0
    else
        log_message "ERROR: Task execution failed with code $result"
        return 1
    fi
}

# ============================================================
# Recovery / resilience functions
# ============================================================

# Sleep with system-suspend detection. Returns 1 if a sleep gap > 60s is detected.
monitored_sleep() {
    local duration="$1"
    local before after elapsed gap
    before=$(date +%s 2>/dev/null) || { sleep "$duration"; return 0; }
    sleep "$duration" &
    wait $!  # Allows SIGTERM to interrupt immediately
    after=$(date +%s 2>/dev/null) || { return 0; }
    elapsed=$((after - before))
    # Clock-backward protection (NTP correction, VM snapshot)
    if [ "$elapsed" -lt 0 ]; then
        log_message "Clock jumped backward: before=$before after=$after. Ignoring."
        return 0
    fi
    gap=$((elapsed - duration))
    if [ "$gap" -gt 60 ]; then
        log_message "System sleep detected: expected ${duration}s, elapsed ${elapsed}s (gap: ${gap}s)"
        return 1
    fi
    return 0
}

send_notification() {
    local title="$1"
    local message="$2"

    log_message "NOTIFICATION: $title - $message"

    if command -v notify-send &>/dev/null; then
        notify-send -u normal "$title" "$message" 2>/dev/null || true
    elif command -v osascript &>/dev/null; then
        # Sanitize inputs to prevent osascript injection
        local safe_title safe_message
        safe_title=$(printf '%s' "$title" | sed 's/[\"\\]/\\&/g')
        safe_message=$(printf '%s' "$message" | sed 's/[\"\\]/\\&/g')
        osascript -e "display notification \"$safe_message\" with title \"$safe_title\"" 2>/dev/null || true
    fi
}

classify_failure() {
    local task_output="$1"
    if printf '%s' "$task_output" | grep -iqE 'rate.?limit|429|too many requests|throttl'; then
        echo "rate_limit"
    else
        echo "task_failure"
    fi
}

get_backoff_delay() {
    local attempt="$1"  # 0-indexed
    local delays=(60 120 240 480 480)
    local base="${delays[$attempt]:-480}"
    local jitter=$((RANDOM % 30))
    echo $((base + jitter))
}

# Returns epoch of the next clock-aligned 5h boundary (00:00, 05:00, 10:00, 15:00, 20:00).
# Uses date-string construction (NOT epoch arithmetic) to handle DST correctly.
calculate_next_window() {
    local now minutes_remaining end_epoch

    # PRIORITY 1: Use actual reset time from ccusage API
    # This respects the user's actual 5-hour window (e.g., 2:00 → 7:00)
    # instead of using hardcoded clock boundaries
    minutes_remaining=$(get_minutes_until_reset 2>/dev/null)
    if [ -n "$minutes_remaining" ] && [ "$minutes_remaining" -gt 0 ]; then
        now=$(date +%s)
        end_epoch=$((now + minutes_remaining * 60))
        echo "$end_epoch"
        return
    fi

    # FALLBACK: Use hardcoded clock boundaries if ccusage unavailable
    # This happens when:
    # - ccusage is not installed
    # - No active Claude session
    # - API query fails
    local today boundary_hour boundary_epoch time_str

    # Single epoch capture, then derive date string from it (eliminates midnight race)
    now=$(date +%s)
    today=$(date -d "@$now" +%Y-%m-%d 2>/dev/null || date -r "$now" +%Y-%m-%d 2>/dev/null)
    if [ -z "$today" ]; then
        today=$(date +%Y-%m-%d)  # last resort
    fi

    local boundaries=(0 5 10 15 20)
    for boundary_hour in "${boundaries[@]}"; do
        time_str=$(printf '%s %02d:00:00' "$today" "$boundary_hour")
        boundary_epoch=$(date -d "$time_str" +%s 2>/dev/null)
        if [ $? -ne 0 ] || [ -z "$boundary_epoch" ]; then
            boundary_epoch=$(date -j -f "%Y-%m-%d %H:%M:%S" "$time_str" +%s 2>/dev/null)
        fi
        if [ -n "$boundary_epoch" ] && [ "$boundary_epoch" -gt "$now" ]; then
            echo "$boundary_epoch"
            return
        fi
    done

    # All today's boundaries passed — compute tomorrow 00:00
    # Use date arithmetic (NOT epoch + 86400) to handle 23/25-hour DST days
    local tomorrow tomorrow_midnight
    tomorrow=$(date -d "$today + 1 day" +%Y-%m-%d 2>/dev/null)
    if [ $? -ne 0 ] || [ -z "$tomorrow" ]; then
        tomorrow=$(date -j -v+1d -f "%Y-%m-%d" "$today" +%Y-%m-%d 2>/dev/null)
    fi
    if [ -n "$tomorrow" ]; then
        tomorrow_midnight=$(date -d "$tomorrow 00:00:00" +%s 2>/dev/null)
        if [ $? -ne 0 ] || [ -z "$tomorrow_midnight" ]; then
            tomorrow_midnight=$(date -j -f "%Y-%m-%d %H:%M:%S" "$tomorrow 00:00:00" +%s 2>/dev/null)
        fi
        echo "$tomorrow_midnight"
    else
        log_message "WARNING: Could not compute tomorrow; falling back to epoch arithmetic (UTC midnight, not local)"
        echo $((now + 86400 - (now % 86400)))
    fi
}

# Sanitize values before writing to state file (prevent newline injection)
sanitize_for_state() {
    printf '%s' "$1" | tr -d '\n\r'
}

# Atomic state file write (temp + mv)
write_state() {
    local tmp_file="${STATE_FILE}.tmp.$$"
    cat > "$tmp_file" << EOF
state=$DAEMON_STATE
recovery_strategy=$RECOVERY_STRATEGY
retry_count=$RETRY_COUNT
last_failure_type=$LAST_FAILURE_TYPE
last_state_change=$(date +%s)
execution_mode=$(sanitize_for_state "$EXECUTION_MODE")
EOF
    mv -f "$tmp_file" "$STATE_FILE"
}

rotate_log_if_needed() {
    local max_size=$((10 * 1024 * 1024))  # 10MB
    if [ -f "$LOG_FILE" ]; then
        local size
        size=$(stat -f%z "$LOG_FILE" 2>/dev/null || stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)
        if [ "$size" -gt "$max_size" ]; then
            mv -f "$LOG_FILE" "${LOG_FILE}.1"
            log_message "Log rotated (previous log: ${LOG_FILE}.1)"
        fi
    fi
}

# ============================================================
# State handlers
# ============================================================

handle_monitoring() {
    # --- Start time gate ---
    if ! is_start_time_reached; then
        local time_until_start hours minutes seconds
        time_until_start=$(get_time_until_start)
        hours=$((time_until_start / 3600))
        minutes=$(((time_until_start % 3600) / 60))
        seconds=$((time_until_start % 60))

        if [ "$hours" -gt 0 ]; then
            log_message "Waiting for start time (${hours}h ${minutes}m remaining)..."
            monitored_sleep 300
        elif [ "$minutes" -gt 2 ]; then
            log_message "Waiting for start time (${minutes}m ${seconds}s remaining)..."
            monitored_sleep 60
        elif [ "$time_until_start" -gt 10 ]; then
            log_message "Waiting for start time (${minutes}m ${seconds}s remaining)..."
            monitored_sleep 10
        else
            log_message "Waiting for start time (${seconds}s remaining)..."
            monitored_sleep 2
        fi
        return  # Stay in MONITORING
    fi

    # --- First-active marker ---
    if [ -f "$START_TIME_FILE" ] && [ ! -f "${START_TIME_FILE}.activated" ]; then
        log_message "Start time reached! Beginning task execution monitoring..."
        touch "${START_TIME_FILE}.activated"
    fi

    # --- Continuous mode: transition immediately to EXECUTING ---
    if [ "$EXECUTION_MODE" = "continuous" ]; then
        log_message "Continuous mode: transitioning immediately to EXECUTING"
        DAEMON_STATE="EXECUTING"
        write_state
        return
    fi

    # --- Check if execution is needed ---
    local minutes_remaining
    minutes_remaining=$(get_minutes_until_reset)

    local should_execute=false

    if [ -n "$minutes_remaining" ] && [ "$minutes_remaining" -gt 0 ]; then
        if [ "$minutes_remaining" -le 2 ]; then
            should_execute=true
            log_message "Reset imminent ($minutes_remaining minutes), preparing to execute task..."
        fi
    else
        if [ -f "$LAST_ACTIVITY_FILE" ]; then
            local last_activity current_time time_diff
            last_activity=$(cat "$LAST_ACTIVITY_FILE")
            current_time=$(date +%s)
            time_diff=$((current_time - last_activity))

            if [ "$time_diff" -ge 18000 ]; then
                should_execute=true
                log_message "5 hours elapsed since last activity, executing task..."
            fi
        else
            should_execute=true
            log_message "No previous activity recorded, starting initial task execution..."
        fi
    fi

    if [ "$should_execute" = true ]; then
        # Pre-execution buffer to ensure we're in the renewal window
        monitored_sleep 60
        DAEMON_STATE="EXECUTING"
        write_state
        return
    fi

    # --- Adaptive sleep ---
    local sleep_duration
    sleep_duration=$(calculate_sleep_duration)
    log_message "Next check in $((sleep_duration / 60)) minutes"

    if ! monitored_sleep "$sleep_duration"; then
        handle_failure "sleep_detected" ""
    fi
}

handle_executing() {
    if [ ! -f "$TASK_DIR/$TASK_FILE" ]; then
        log_message "ERROR: Cannot execute - task file not found at $TASK_DIR/$TASK_FILE"
        DAEMON_STATE="MONITORING"
        return
    fi

    # Clear output file before execution
    : > "$TASK_OUTPUT_FILE" 2>/dev/null

    if execute_task; then
        log_message "Task execution completed!"
        RETRY_COUNT=0
        LAST_FAILURE_TYPE=""

        # Handle continuous mode: exit after successful completion
        if [ "$EXECUTION_MODE" = "continuous" ]; then
            log_message "Task completed successfully. Exiting (continuous mode)"
            cleanup  # CRITICAL: Call cleanup before exit to remove PID file
            exit 0
        fi

        # Default on-demand behavior
        DAEMON_STATE="MONITORING"
        write_state
        monitored_sleep 300
    else
        local task_output=""
        if [ -f "$TASK_OUTPUT_FILE" ] && [ -s "$TASK_OUTPUT_FILE" ]; then
            task_output=$(cat "$TASK_OUTPUT_FILE")
        fi
        handle_failure "" "$task_output"
    fi
}

handle_waiting() {
    local target_epoch
    target_epoch=$(calculate_next_window)

    log_message "WAITING: sleeping until next window boundary at $(date -d "@$target_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -r "$target_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$target_epoch")"

    while true; do
        local now
        now=$(date +%s)

        if [ "$now" -ge "$target_epoch" ]; then
            log_message "WAITING: window boundary reached, transitioning to MONITORING"
            RETRY_COUNT=0
            DAEMON_STATE="MONITORING"
            write_state
            send_notification "Nights Watch: Resuming" "Window boundary reached, resuming monitoring"
            return
        fi

        if ! monitored_sleep 60; then
            # System sleep detected during WAITING — recalculate boundary (don't trigger recovery)
            log_message "WAITING: system sleep detected, recalculating boundary"
            target_epoch=$(calculate_next_window)
            log_message "WAITING: new boundary at $(date -d "@$target_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -r "$target_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$target_epoch")"
        fi
    done
}

# Recovery function — classifies failure, notifies, applies strategy, transitions state.
# Called from handle_executing (on task failure) and handle_monitoring (on sleep gap detection).
handle_failure() {
    local failure_type="$1"
    local task_output="$2"

    # Classify if not pre-classified (e.g. sleep_detected is passed directly)
    if [ -z "$failure_type" ]; then
        failure_type=$(classify_failure "$task_output")
    fi
    LAST_FAILURE_TYPE="$failure_type"
    log_message "RECOVERY: failure_type=$failure_type strategy=$RECOVERY_STRATEGY retry=$RETRY_COUNT"

    # Max retries depend on failure type
    local max_retries
    case "$failure_type" in
        rate_limit|sleep_detected) max_retries=5 ;;
        task_failure)              max_retries=1 ;;
        *)                         max_retries=1 ;;
    esac

    send_notification "Nights Watch: Recovery" \
        "$failure_type detected (attempt $((RETRY_COUNT + 1))/$max_retries, strategy: $RECOVERY_STRATEGY)"

    case "$RECOVERY_STRATEGY" in
        next-window)
            log_message "RECOVERY: next-window -> WAITING"
            RETRY_COUNT=0
            DAEMON_STATE="WAITING"
            ;;
        immediate)
            if [ "$RETRY_COUNT" -lt "$max_retries" ]; then
                RETRY_COUNT=$((RETRY_COUNT + 1))
                log_message "RECOVERY: immediate retry $RETRY_COUNT/$max_retries -> EXECUTING"
                DAEMON_STATE="EXECUTING"
            else
                log_message "RECOVERY: retries exhausted ($failure_type) -> MONITORING (skip)"
                send_notification "Nights Watch: Retries exhausted" \
                    "$failure_type after $RETRY_COUNT attempts. Resuming normal monitoring."
                RETRY_COUNT=0
                DAEMON_STATE="MONITORING"
            fi
            ;;
        smart-retry|*)
            if [ "$RETRY_COUNT" -lt "$max_retries" ]; then
                local delay
                delay=$(get_backoff_delay "$RETRY_COUNT")
                RETRY_COUNT=$((RETRY_COUNT + 1))
                log_message "RECOVERY: smart-retry $RETRY_COUNT/$max_retries, backoff ${delay}s -> EXECUTING"
                monitored_sleep "$delay"
                DAEMON_STATE="EXECUTING"
            else
                log_message "RECOVERY: smart-retry exhausted ($RETRY_COUNT/$max_retries) -> WAITING"
                send_notification "Nights Watch: Retries exhausted" \
                    "$failure_type after $RETRY_COUNT attempts. Waiting for next window."
                RETRY_COUNT=0
                DAEMON_STATE="WAITING"
            fi
            ;;
    esac

    write_state
}

# ============================================================
# Main
# ============================================================

main() {
    # Owner-only permissions for log and state files
    umask 077

    # Check if already running
    if [ -f "$PID_FILE" ]; then
        local OLD_PID
        OLD_PID=$(cat "$PID_FILE")
        if kill -0 "$OLD_PID" 2>/dev/null; then
            printf 'Daemon already running with PID %s\n' "$OLD_PID"
            exit 1
        else
            log_message "Removing stale PID file"
            rm -f "$PID_FILE"
        fi
    fi

    # Save PID
    printf '%s' "$$" > "$PID_FILE"

    log_message "=== Claude Nights Watch Daemon Started ==="
    log_message "PID: $$"
    log_message "Recovery strategy: $RECOVERY_STRATEGY"
    log_message "Logs: $LOG_FILE"
    log_message "Task directory: $TASK_DIR"

    if [ ! -f "$TASK_DIR/$TASK_FILE" ]; then
        log_message "WARNING: Task file not found at $TASK_DIR/$TASK_FILE"
        log_message "Please create a task.md file with your tasks"
    fi

    if [ -f "$TASK_DIR/$RULES_FILE" ]; then
        log_message "Rules file found at $TASK_DIR/$RULES_FILE"
    else
        log_message "No rules file found. Consider creating $RULES_FILE for safety constraints"
    fi

    if [ -f "$START_TIME_FILE" ]; then
        local start_epoch
        start_epoch=$(cat "$START_TIME_FILE")
        log_message "Start time configured: $(date -d "@$start_epoch" 2>/dev/null || date -r "$start_epoch")"
    else
        log_message "No start time set - will begin monitoring immediately"
    fi

    if ! get_ccusage_cmd &> /dev/null; then
        log_message "WARNING: ccusage not found. Using time-based checking."
        log_message "Install ccusage for more accurate timing: npm install -g ccusage"
    fi

    log_message "Configuration: mode=$EXECUTION_MODE, recovery=$RECOVERY_STRATEGY"

    write_state

    # Main loop — dispatch to state handler
    while true; do
        rotate_log_if_needed

        case "$DAEMON_STATE" in
            MONITORING)
                handle_monitoring
                ;;
            EXECUTING)
                handle_executing
                ;;
            WAITING)
                handle_waiting
                ;;
        esac
    done
}

# Main guard — allows tests to source without launching
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main
fi
