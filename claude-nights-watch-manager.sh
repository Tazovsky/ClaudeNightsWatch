#!/bin/bash

# Claude Nights Watch Manager - Start, stop, and manage the task execution daemon

DAEMON_SCRIPT="$(cd "$(dirname "$0")" && pwd)/claude-nights-watch-daemon.sh"
TASK_DIR="${CLAUDE_NIGHTS_WATCH_DIR:-$(pwd)}"
PID_FILE="$TASK_DIR/logs/claude-nights-watch-daemon.pid"
LOG_FILE="$TASK_DIR/logs/claude-nights-watch-daemon.log"
START_TIME_FILE="$TASK_DIR/logs/claude-nights-watch-start-time"
TASK_FILE="task.md"
RULES_FILE="rules.md"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

print_status() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

print_task() {
    echo -e "${BLUE}[TASK]${NC} $1"
}

start_daemon() {
    shift  # drop subcommand ("start" or "restart")

    local start_time=""
    local recovery_strategy="smart-retry"
    local mode=""

    while [ $# -gt 0 ]; do
        case "$1" in
            --at=*)       start_time="${1#--at=}";             shift ;;
            --at)         start_time="$2";                     shift 2 ;;
            --recovery=*) recovery_strategy="${1#--recovery=}"; shift ;;
            --recovery)   recovery_strategy="$2";              shift 2 ;;
            --mode=*)     mode="${1#--mode=}";                 shift ;;
            --mode)       mode="$2";                           shift 2 ;;
            *)
                print_error "Unknown flag: $1"
                echo "Usage: $0 start [--mode=MODE] [--at TIME] [--recovery=STRATEGY]"
                return 1
                ;;
        esac
    done

    # Validate recovery strategy
    case "$recovery_strategy" in
        immediate|next-window|smart-retry) ;;
        *)
            print_error "Invalid recovery strategy: $recovery_strategy"
            print_error "Valid options: immediate, next-window, smart-retry"
            return 1
            ;;
    esac

    # Validate execution mode (CRITICAL: character allowlist BEFORE case statement)
    if [ -n "$mode" ]; then
        # Character allowlist validation FIRST (prevents command injection)
        if [[ ! "$mode" =~ ^[a-z-]+$ ]]; then
            print_error "Invalid mode: contains illegal characters"
            return 1
        fi
        # Then validate against allowed values
        case "$mode" in
            continuous|on-demand) ;;
            *)
                print_error "Invalid mode: $mode"
                print_error "Valid options: continuous, on-demand"
                return 1
                ;;
        esac
    fi

    # Parse --at parameter if provided
    if [ -n "$start_time" ]; then
        # Validate and convert start time to epoch
        if [[ "$start_time" =~ ^[0-9]{2}:[0-9]{2}$ ]]; then
            start_time="$(date '+%Y-%m-%d') $start_time:00"
        fi

        local start_epoch
        start_epoch=$(date -d "$start_time" +%s 2>/dev/null || date -j -f "%Y-%m-%d %H:%M:%S" "$start_time" +%s 2>/dev/null)

        if [ $? -ne 0 ]; then
            print_error "Invalid time format. Use 'HH:MM' or 'YYYY-MM-DD HH:MM'"
            return 1
        fi

        echo "$start_epoch" > "$START_TIME_FILE"
        print_status "Daemon will start monitoring at: $(date -d "@$start_epoch" 2>/dev/null || date -r "$start_epoch")"
    else
        rm -f "$START_TIME_FILE" 2>/dev/null
    fi

    # Check if task file exists
    if [ ! -f "$TASK_DIR/$TASK_FILE" ]; then
        print_warning "Task file not found at $TASK_DIR/$TASK_FILE"
        print_warning "Please create a task.md file with your tasks before starting the daemon"
        read -p "Do you want to continue anyway? (y/n) " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            return 1
        fi
    fi

    if [ -f "$PID_FILE" ]; then
        PID=$(cat "$PID_FILE")
        if kill -0 "$PID" 2>/dev/null; then
            print_error "Daemon is already running with PID $PID"
            return 1
        fi
    fi

    print_status "Starting Claude Nights Watch daemon..."
    print_status "Task directory: $TASK_DIR"
    print_status "Recovery strategy: $recovery_strategy"
    if [ -n "$mode" ]; then
        print_status "Execution mode: $mode"
    else
        print_status "Execution mode: on-demand (default)"
    fi

    # Export task directory, recovery strategy, and execution mode for daemon
    export CLAUDE_NIGHTS_WATCH_DIR="$TASK_DIR"
    export RECOVERY_STRATEGY="$recovery_strategy"
    export EXECUTION_MODE="$mode"
    nohup "$DAEMON_SCRIPT" > /dev/null 2>&1 &

    # Wait for daemon to start with retry logic
    for i in {1..5}; do
        sleep 1
        if [ -f "$PID_FILE" ]; then
            PID=$(cat "$PID_FILE")
            if kill -0 "$PID" 2>/dev/null; then
                print_status "Daemon started successfully with PID $PID"

                if [ -f "$START_TIME_FILE" ]; then
                    local sched_epoch
                    sched_epoch=$(cat "$START_TIME_FILE")
                    print_status "Will begin task execution at: $(date -d "@$sched_epoch" 2>/dev/null || date -r "$sched_epoch")"
                fi
                print_status "Logs: $LOG_FILE"

                # Show task preview
                if [ -f "$TASK_DIR/$TASK_FILE" ]; then
                    echo ""
                    print_task "Task preview (first 5 lines):"
                    head -5 "$TASK_DIR/$TASK_FILE" | sed 's/^/  /'
                    echo "  ..."
                fi

                return 0
            fi
        fi

        # In continuous mode, daemon may have already completed
        # Check logs for successful completion
        if [ "$mode" = "continuous" ] && [ -f "$LOG_FILE" ]; then
            if grep -q "Exiting (continuous mode)" "$LOG_FILE" 2>/dev/null; then
                print_status "Daemon completed successfully (continuous mode)"
                print_status "Logs: $LOG_FILE"

                # Show task preview
                if [ -f "$TASK_DIR/$TASK_FILE" ]; then
                    echo ""
                    print_task "Task completed:"
                    head -5 "$TASK_DIR/$TASK_FILE" | sed 's/^/  /'
                    echo "  ..."
                fi

                return 0
            fi
        fi

        if [ $i -eq 5 ]; then
            print_error "Failed to start daemon"
            return 1
        fi
    done
}

stop_daemon() {
    if [ ! -f "$PID_FILE" ]; then
        print_warning "Daemon is not running (no PID file found)"
        return 1
    fi
    
    PID=$(cat "$PID_FILE")
    
    if ! kill -0 "$PID" 2>/dev/null; then
        print_warning "Daemon is not running (process $PID not found)"
        rm -f "$PID_FILE"
        return 1
    fi
    
    print_status "Stopping daemon with PID $PID..."
    kill "$PID"
    
    # Wait for graceful shutdown
    for i in {1..10}; do
        if ! kill -0 "$PID" 2>/dev/null; then
            print_status "Daemon stopped successfully"
            rm -f "$PID_FILE"
            return 0
        fi
        sleep 1
    done
    
    # Force kill if still running
    print_warning "Daemon did not stop gracefully, forcing..."
    kill -9 "$PID" 2>/dev/null
    rm -f "$PID_FILE"
    print_status "Daemon stopped"
}

status_daemon() {
    local STATE_FILE="$TASK_DIR/logs/claude-nights-watch-state"

    if [ ! -f "$PID_FILE" ]; then
        print_status "Daemon is not running"
        return 1
    fi

    PID=$(cat "$PID_FILE")

    if kill -0 "$PID" 2>/dev/null; then
        print_status "Daemon is running with PID $PID"

        # Read state file if available
        local daemon_state="UNKNOWN" recovery_strategy="unknown" retry_count="0" last_failure_type="none" last_state_change=""
        if [ -f "$STATE_FILE" ]; then
            while IFS='=' read -r key value; do
                case "$key" in
                    state)              daemon_state="$value" ;;
                    recovery_strategy)  recovery_strategy="$value" ;;
                    retry_count)        retry_count="$value" ;;
                    last_failure_type)  last_failure_type="$value" ;;
                    last_state_change)  last_state_change="$value" ;;
                esac
            done < "$STATE_FILE"
        fi

        print_status "State:             $daemon_state"
        print_status "Recovery Strategy: $recovery_strategy"
        print_status "Retry Count:       $retry_count"
        print_status "Last Failure:      ${last_failure_type:-none}"
        if [ -n "$last_state_change" ]; then
            print_status "Last State Change: $(date -d "@$last_state_change" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -r "$last_state_change" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$last_state_change")"
        fi

        # Check start time status
        if [ -f "$START_TIME_FILE" ]; then
            local start_epoch current_epoch
            start_epoch=$(cat "$START_TIME_FILE")
            current_epoch=$(date +%s)

            if [ "$current_epoch" -lt "$start_epoch" ]; then
                local time_until_start hours minutes
                time_until_start=$((start_epoch - current_epoch))
                hours=$((time_until_start / 3600))
                minutes=$(((time_until_start % 3600) / 60))
                print_status "Start time: $(date -d "@$start_epoch" 2>/dev/null || date -r "$start_epoch") (in ${hours}h ${minutes}m)"
            fi
        fi

        # Show task status
        echo ""
        if [ -f "$TASK_DIR/$TASK_FILE" ]; then
            print_task "Task file: $TASK_DIR/$TASK_FILE ($(wc -l < "$TASK_DIR/$TASK_FILE") lines)"
        else
            print_warning "Task file not found at $TASK_DIR/$TASK_FILE"
        fi

        if [ -f "$TASK_DIR/$RULES_FILE" ]; then
            print_task "Rules file: $TASK_DIR/$RULES_FILE ($(wc -l < "$TASK_DIR/$RULES_FILE") lines)"
        else
            print_status "No rules file (consider creating $RULES_FILE for safety)"
        fi

        # Show recent activity
        if [ -f "$LOG_FILE" ]; then
            echo ""
            print_status "Recent activity:"
            tail -5 "$LOG_FILE" | sed 's/^/  /'
        fi

        # Show next execution estimate
        local current_epoch
        current_epoch=$(date +%s)
        if [ ! -f "$START_TIME_FILE" ] || [ "$current_epoch" -ge "$(cat "$START_TIME_FILE" 2>/dev/null || echo 0)" ]; then
            if [ -f "$HOME/.claude-last-activity" ]; then
                local last_activity current_time time_diff remaining hours minutes
                last_activity=$(cat "$HOME/.claude-last-activity")
                current_time=$(date +%s)
                time_diff=$((current_time - last_activity))
                remaining=$((18000 - time_diff))

                if [ $remaining -gt 0 ]; then
                    hours=$((remaining / 3600))
                    minutes=$(((remaining % 3600) / 60))
                    echo ""
                    print_status "Estimated time until next task execution: ${hours}h ${minutes}m"
                fi
            fi
        fi

        return 0
    else
        print_warning "Daemon is not running (process $PID not found)"
        rm -f "$PID_FILE"
        return 1
    fi
}

restart_daemon() {
    print_status "Restarting daemon..."
    stop_daemon
    sleep 2
    start_daemon "$@"
}

show_logs() {
    if [ ! -f "$LOG_FILE" ]; then
        print_error "No log file found"
        return 1
    fi
    
    if [ "$1" = "-f" ]; then
        tail -f "$LOG_FILE"
    else
        tail -50 "$LOG_FILE"
    fi
}

show_task() {
    if [ ! -f "$TASK_DIR/$TASK_FILE" ]; then
        print_error "No task file found at $TASK_DIR/$TASK_FILE"
        return 1
    fi
    
    echo ""
    print_task "Current task ($TASK_DIR/$TASK_FILE):"
    echo "============================================"
    cat "$TASK_DIR/$TASK_FILE"
    echo "============================================"
    
    if [ -f "$TASK_DIR/$RULES_FILE" ]; then
        echo ""
        print_task "Current rules ($TASK_DIR/$RULES_FILE):"
        echo "============================================"
        cat "$TASK_DIR/$RULES_FILE"
        echo "============================================"
    fi
}

# Main command handling
case "$1" in
    start)
        start_daemon "$@"
        ;;
    stop)
        stop_daemon
        ;;
    restart)
        stop_daemon
        sleep 2
        start_daemon "$@"
        ;;
    status)
        status_daemon
        ;;
    logs)
        show_logs "$2"
        ;;
    task)
        show_task
        ;;
    *)
        echo "Claude Nights Watch - Autonomous Task Execution Daemon"
        echo ""
        echo "Usage: $0 {start|stop|restart|status|logs|task} [options]"
        echo ""
        echo "Commands:"
        echo "  start                      - Start the daemon"
        echo "  start --mode=MODE          - Set execution mode (continuous or on-demand)"
        echo "                               Options: continuous, on-demand (default)"
        echo "  start --at TIME            - Start daemon at specified time"
        echo "                               Examples: --at '09:00' or --at '2025-01-28 14:30'"
        echo "  start --recovery=STRATEGY  - Set recovery strategy for missed windows"
        echo "                               Options: immediate, next-window, smart-retry (default)"
        echo "  stop                       - Stop the daemon"
        echo "  restart                    - Restart the daemon (accepts same flags as start)"
        echo "  status                     - Show daemon status and state machine info"
        echo "  logs                       - Show recent logs (use 'logs -f' to follow)"
        echo "  task                       - Display current task and rules"
        echo ""
        echo "Execution Modes:"
        echo "  on-demand   - Wait until approaching 5-hour reset before executing (default)"
        echo "  continuous  - Execute task immediately on startup, exit when done"
        echo ""
        echo "Recovery Strategies:"
        echo "  smart-retry  - Exponential backoff, max 5 retries for rate limits (default)"
        echo "  immediate    - Retry immediately on failure, no backoff"
        echo "  next-window  - Wait for next 5-hour boundary (00:00, 05:00, 10:00, 15:00, 20:00)"
        echo ""
        echo "Environment:"
        echo "  CLAUDE_NIGHTS_WATCH_DIR - Set task directory (default: current dir)"
        ;;
esac