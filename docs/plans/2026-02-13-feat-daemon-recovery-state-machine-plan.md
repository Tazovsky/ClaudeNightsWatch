---
title: "feat: Add state machine recovery for missed 5-hour windows"
type: feat
date: 2026-02-13
deepened: 2026-02-13
brainstorm: docs/brainstorms/2026-02-13-recovery-logic-brainstorm.md
---

# feat: Add State Machine Recovery for Missed 5-Hour Windows

## Enhancement Summary

**Deepened on:** 2026-02-13 (2 rounds, 14 research agents)

### Key Improvements
1. **Simplification:** 3 states + `handle_failure()` function (not 4 states), single retry counter with failure-type-aware max, ~200 new lines instead of ~600
2. **DST fix (CRITICAL):** `calculate_next_window()` uses date-string construction instead of epoch arithmetic — fixes 1-hour boundary drift on DST days, wrong tomorrow calculation on 23/25-hour days, macOS fallback not producing midnight
3. **Security:** Fix `echo -e` injection, `eval` in MCP, path traversal, world-readable logs; add portable canonicalization, JSON-RPC error handling, request size limits
4. **Concrete `handle_failure()`:** 38-line implementation with design rationale (sleeps internally, sets globals, sleep_detected skips classify, "stop" = MONITORING not WAITING)
5. **CLI parsing:** `while/shift` loop replaces brittle `$2/$3` positional parsing; supports both `--key=value` and `--key value`
6. **Robustness:** Atomic state writes, clock-backward detection, log rotation, 9 sleep calls wrapped with `monitored_sleep`
7. **Observability:** MCP agent-native parity (`recovery_strategy` param, state fields in status), `write_state` on transitions

### Simplification Decision

The code-simplicity review argued convincingly that a formal 4-state machine is over-engineering for what is essentially a retry loop with backoff. **The plan retains the state variable approach** (MONITORING, EXECUTING, WAITING) for status observability, but **flattens RECOVERING into a `handle_failure()` function** called at the end of execution, and uses a single retry counter with failure-type-aware max values. This cuts the implementation from ~600 new lines to ~200.

## Overview

Add a state machine recovery system to the Nights Watch daemon that detects missed 5-hour windows (system sleep, rate limiting, task failure) and applies a user-configurable recovery strategy. Replaces the current "retry in 60 seconds" logic with a 3-state machine (MONITORING, EXECUTING, WAITING) plus a `handle_failure()` recovery function, supporting three strategies: `immediate`, `next-window`, and `smart-retry`.

## Problem Statement

The daemon currently has no explicit recovery when a 5-hour window is missed. If the system sleeps through the 2-minute execution window, or if Claude CLI is rate-limited, the daemon just keeps looping with no awareness that something went wrong. Failed task executions get a single 60-second retry with no backoff, no failure-type detection, and no user notification.

## Proposed Solution

Refactor the daemon's main loop into an explicit state machine with 3 observable states, a `handle_failure()` recovery function, and 3 configurable recovery strategies, selectable via `--recovery` CLI flag. Also fix existing security vulnerabilities (`echo -e` injection, `eval` in MCP, path traversal) and add robustness improvements (atomic writes, log rotation, signal handling).

## Technical Approach

### Architecture

**State Machine (3 observable states + recovery function):**

| State | Description | Duration |
|-------|-------------|----------|
| MONITORING | Normal polling loop, checking remaining time | Persistent |
| EXECUTING | Claude CLI task is running | Duration of task |
| WAITING | Sleeping until next clock-aligned 5h boundary | Persistent |

Recovery is handled by a `handle_failure()` function called at the end of EXECUTING on failure, not a separate state. This keeps the state machine simple while still providing full recovery logic. The function evaluates the failure, sends a notification, and either retries (transitioning back to EXECUTING after a delay) or transitions to WAITING.

**Recovery Strategies (via `--recovery` flag):**

| Strategy | Rate Limit | Task Failure | Sleep Detected |
|----------|-----------|--------------|----------------|
| `immediate` | Execute immediately (no backoff) | Retry once, then stop | Execute immediately |
| `next-window` | Wait for boundary | Wait for boundary | Wait for boundary |
| `smart-retry` (default) | Backoff + retry (max 5) | Retry once, then WAITING | Backoff + retry |

**Single retry counter with failure-type-aware max:**
- `RETRY_COUNT` — incremented on each failed recovery attempt
- Max retries depend on failure type: rate-limit → 5, task-failure → 1
- Resets to 0 on: successful execution, entering WAITING, or daemon restart
- `LAST_FAILURE_TYPE` — tracks whether last failure was `rate_limit` or `task_failure`

### State Transition Diagram

```
                    ┌──────────────────────────────────────┐
                    │             (success)                 │
                    ▼                                       │
 daemon start → MONITORING                                 │
                    │                                       │
          ┌────────┴─────────┐                              │
          │                  │                              │
    (≤ 2 min left)    (sleep gap detected)                  │
          │                  │                              │
          ▼                  │                              │
     EXECUTING ──────────────┘                              │
     (run task)                                             │
          │                                                 │
    ┌─────┴──────┐                                          │
    │            │                                          │
 (success)   (failure)                                      │
    │            │                                          │
    │      handle_failure() ─── immediate → retry ──────────┤
    │            │               smart-retry → backoff+retry─┤
    │            │               next-window ────┐          │
    │            │               retries exhausted┘         │
    │            ▼                                          │
    │        WAITING ─────── (boundary reached) ───────────┘
    │            │
    │       (sleep gap in WAITING → recalculate boundary)
    └────────────┘
```

### Implementation Phases

#### Phase 1: State Machine Core

Refactor `claude-nights-watch-daemon.sh` main loop from conditional flags to explicit `case` statement.

**Files to modify:**
- `claude-nights-watch-daemon.sh` — core state machine

**Changes:**

1. Add state variable and counters at top of `main()`:
```bash
DAEMON_STATE="MONITORING"
RETRY_COUNT=0
LAST_FAILURE_TYPE=""
RECOVERY_STRATEGY="${RECOVERY_STRATEGY:-smart-retry}"
```

2. Replace the `while true` loop body (lines 313-405) with:
```bash
while true; do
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
```

3. Extract existing monitoring logic into `handle_monitoring()`:
   - Keep all existing ccusage/fallback time checking
   - Keep adaptive sleep calculation
   - Add sleep detection wrapper (see Phase 2)
   - Transition: set `DAEMON_STATE="EXECUTING"` when `minutes_remaining <= 2`
   - On sleep gap detected: call `handle_failure "sleep_detected" ""` directly

4. Extract execution into `handle_executing()`:
   - Call existing `execute_task()` function
   - On success: reset counters (`RETRY_COUNT=0`), set `DAEMON_STATE="MONITORING"`, sleep 300s
   - On failure: call `handle_failure "$failure_type" "$task_output"`

5. Create `handle_failure()` (function, not a state):

> **Design decisions (from round 2 research):**
> - **Sleeps internally** — keeps retry logic self-contained. The caller is a simple `case` dispatch with no delay logic. `monitored_sleep` inside allows SIGTERM to interrupt via `wait`.
> - **Sets globals directly** — idiomatic bash. Returning multiple values in bash requires subshell capture (loses side effects), eval (forbidden), or nameref (bash 4.3+ only, macOS ships 3.2).
> - **`sleep_detected` skips classify** — it's a missed-window failure, not an execution failure. Passed pre-classified by caller.
> - **"Stop" for immediate = MONITORING, not WAITING** — a broken task.md won't fix itself by waiting 5 hours. Return to normal monitoring; the task runs again at the next natural window (by when the user may have fixed it).
> - **Not idempotent** — each call increments `RETRY_COUNT` and notifies. Enforced structurally: `handle_executing()` calls it exactly once on the failure path.
> - **Logs every decision point** — three inputs (failure_type, strategy, retry_count) make post-mortem debugging impossible without per-decision logging.

```bash
handle_failure() {
    local failure_type="$1"
    local task_output="$2"

    # Classify (skip if pre-classified, e.g. sleep_detected)
    if [ -z "$failure_type" ]; then
        failure_type=$(classify_failure "$task_output")
    fi
    LAST_FAILURE_TYPE="$failure_type"
    log_message "RECOVERY: failure_type=$failure_type strategy=$RECOVERY_STRATEGY retry=$RETRY_COUNT"

    # Determine max retries for this failure type
    local max_retries
    case "$failure_type" in
        rate_limit|sleep_detected) max_retries=5 ;;
        task_failure)              max_retries=1 ;;
        *)                         max_retries=1 ;;
    esac

    # Notify (once per failure, not per retry)
    send_notification "Nights Watch: Recovery" \
        "$failure_type detected (attempt $((RETRY_COUNT + 1))/$max_retries, strategy: $RECOVERY_STRATEGY)"

    # Route based on strategy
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

    write_state  # Atomic temp+mv
}
```

6. Create `handle_waiting()`:
   - Calculate next clock-aligned boundary: `calculate_next_window()`
   - Sleep until that time (with periodic wakeups every 60s to handle system sleep)
   - On sleep gap detected during WAITING: recalculate boundary (don't trigger recovery)
   - On boundary reached: reset counters, set `DAEMON_STATE="MONITORING"`

**Key function: `classify_failure()`**
```bash
classify_failure() {
    local task_output="$1"
    if printf '%s' "$task_output" | grep -iqE 'rate.?limit|429|too many requests|throttl'; then
        echo "rate_limit"
    else
        echo "task_failure"
    fi
}
```

### Research Insights — Phase 1

**Best practices (from best-practices-researcher):**
- Use `printf '%s'` instead of `echo` for variable output — avoids escape sequence injection (e.g., `echo -e "$user_input"` interprets backslashes)
- Add jitter to backoff delays to avoid thundering herd: `jitter=$((RANDOM % 30))` added to base delay
- Use `trap` with backgrounded `sleep` + `wait` for clean signal handling — allows SIGTERM to interrupt sleep immediately

**Robustness (from silent-failure-hunter):**
- `date +%s` can fail on broken systems — wrap with fallback: `date +%s 2>/dev/null || printf '%s' "$SECONDS"`
- Check for clock-backward after sleep (elapsed < 0) — NTP corrections or VM snapshots can cause this

**Key function: `calculate_next_window()` (DST-safe)**

> **CRITICAL (from round 2 research):** The original version used `today_epoch + hours * 3600`, which breaks on DST transition days. Spring forward: boundaries after the skip are 1 hour late. Fall back: boundaries are 1 hour early. The `today_epoch + 86400` fallback is also wrong (23-hour and 25-hour days). Fixed below by constructing each boundary as a date string and letting `date` handle DST.

```bash
calculate_next_window() {
    # Returns epoch of the next clock-aligned 5h boundary (00:00, 05:00, 10:00, 15:00, 20:00).
    # Uses date-string construction, NOT epoch arithmetic, to handle DST correctly.

    local now today boundary_hour boundary_epoch time_str

    # Single epoch capture, then derive date string from it (eliminates midnight race)
    now=$(date +%s)
    today=$(date -d "@$now" +%Y-%m-%d 2>/dev/null || date -r "$now" +%Y-%m-%d 2>/dev/null)
    if [ -z "$today" ]; then
        today=$(date +%Y-%m-%d)  # last resort (theoretical midnight race)
    fi

    local boundaries=(0 5 10 15 20)
    for boundary_hour in "${boundaries[@]}"; do
        time_str=$(printf '%s %02d:00:00' "$today" "$boundary_hour")
        # GNU date
        boundary_epoch=$(date -d "$time_str" +%s 2>/dev/null)
        if [ $? -ne 0 ] || [ -z "$boundary_epoch" ]; then
            # BSD/macOS date (include %H:%M:%S to guarantee midnight, not current time)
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
```

**Key function: `get_backoff_delay()`**
```bash
get_backoff_delay() {
    local attempt="$1"  # 0-indexed
    local delays=(60 120 240 480 480)  # 5th stays at 480 (capped)
    local base="${delays[$attempt]:-480}"
    local jitter=$((RANDOM % 30))  # 0-29s jitter to avoid thundering herd
    echo $((base + jitter))
}
```

#### Phase 2: Sleep Detection

Wrap every `sleep` call in the daemon with wall clock detection.

**Files to modify:**
- `claude-nights-watch-daemon.sh` — replace raw `sleep` calls

**Changes:**

1. Create `monitored_sleep()` function:
```bash
monitored_sleep() {
    local duration="$1"
    local before after elapsed gap
    before=$(date +%s 2>/dev/null) || { sleep "$duration"; return 0; }
    sleep "$duration" &
    wait $!  # Allows SIGTERM to interrupt sleep immediately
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
        return 1  # Signal sleep detected
    fi
    return 0
}
```

### Research Insights — Phase 2

**Signal handling (from best-practices-researcher):**
- Backgrounding `sleep` and using `wait $!` allows `trap` handlers to fire immediately on SIGTERM/SIGINT. Without this, `sleep` blocks signal delivery until it completes, making daemon stop unresponsive.
- Pattern: `trap 'cleanup; exit 0' SIGTERM SIGINT` at daemon startup, with `cleanup()` removing PID file.

**Sleep detection alternatives (from best-practices-researcher):**
- systemd `inhibit` / `PrepareForSleep` D-Bus signal is more reliable on Linux but adds a dependency. Wall clock comparison is good enough for this use case and keeps the zero-dependency guarantee.
- On macOS, `pmset -g log` can confirm sleep events but is overkill for detection — wall clock is sufficient.

2. Replace all 9 `sleep` calls in the daemon with `monitored_sleep`:
   - In `handle_monitoring()`: replace `sleep "$sleep_duration"` — if returns 1, call `handle_failure "sleep_detected" ""`
   - In `handle_executing()`: replace `sleep 60` (pre-execution wait) and `sleep 300` (post-success)
   - In `handle_waiting()`: replace periodic sleep — recalculate boundary on wake if sleep detected
   - In scheduled start waiting: replace all 4 sleep calls (lines 323-332)

3. **Sleep during EXECUTING**: The `claude` CLI process blocks with `wait $pid`. System sleep during this period is not directly detectable. After `wait` returns, check wall clock: if task took much longer than expected, log a warning but treat based on exit code (success = success, failure = recover).

#### Phase 3: CLI Flag Parsing

Add `--recovery` flag to daemon start command.

**Files to modify:**
- `claude-nights-watch-manager.sh` — parse new flag
- `claude-nights-watch-daemon.sh` — read strategy from environment or file

**Changes to manager.sh:**

1. Refactor `start_daemon()` argument parsing to use `while/shift` loop:

> **Why `while/shift` (from round 2 research):** The existing `$2`/`$3` positional parsing for `--at` breaks when a second flag is added in any position. A `for arg` loop can't consume the next argument for `--at TIME` (space-separated). `while/shift` handles both `--key=value` and `--key value` forms, arbitrary ordering, and unknown flags.

```bash
start_daemon() {
    shift  # drop "start" from $1

    local start_time=""
    local recovery_strategy="smart-retry"

    while [ $# -gt 0 ]; do
        case "$1" in
            --at=*)       start_time="${1#--at=}";           shift ;;
            --at)         start_time="$2";                   shift 2 ;;
            --recovery=*) recovery_strategy="${1#--recovery=}"; shift ;;
            --recovery)   recovery_strategy="$2";            shift 2 ;;
            *)
                print_error "Unknown flag: $1"
                echo "Usage: $0 start [--at TIME] [--recovery=STRATEGY]"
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

    # ... existing --at processing, task file check, PID check ...

    # Pass strategy to daemon via environment variable
    export RECOVERY_STRATEGY="$recovery_strategy"
    nohup "$DAEMON_SCRIPT" > /dev/null 2>&1 &
}
```

> **Backward compatible:** All existing callers (`--at TIME`, `--at=TIME`, no flags) still work. The MCP server caller should also be updated to pass args as an array instead of using `eval` (see Phase 6 security notes).

**Changes to daemon.sh:**
- Read `$RECOVERY_STRATEGY` at startup, default to `smart-retry`
- Log active strategy on startup

#### Phase 4: Stderr Capture for Failure Classification

Modify `execute_task()` to capture task output for rate-limit detection **without losing stderr from the log**.

**Files to modify:**
- `claude-nights-watch-daemon.sh` — modify execute_task()

**Changes:**

1. Create an output capture file:
```bash
TASK_OUTPUT_FILE="$LOG_DIR/claude-nights-watch-last-output"
```

2. **Critical fix:** Do NOT redirect stderr away from the log. The original plan's `2>"$STDERR_FILE"` approach loses stderr from the main log, breaking observability. Instead, capture both stdout+stderr to a file AND the log simultaneously:
```bash
# Current (line ~197):
(echo -e "$full_prompt" | claude --dangerously-skip-permissions 2>&1) | tee -a "$LOG_FILE" &

# New — capture combined output to both log and file:
(printf '%s' "$full_prompt" | claude --dangerously-skip-permissions 2>&1) | tee -a "$LOG_FILE" "$TASK_OUTPUT_FILE" &
```

> **Why `printf '%s'` instead of `echo -e`:** The `echo -e` flag interprets escape sequences in `$full_prompt`, which is a command injection vector if the task.md content contains backslash sequences. `printf '%s'` passes the string literally. This is a security fix from the security-sentinel review.

3. After `wait $pid`, classify from captured output:
```bash
local task_output=""
if [ -f "$TASK_OUTPUT_FILE" ]; then
    task_output=$(cat "$TASK_OUTPUT_FILE")
fi
LAST_FAILURE_TYPE=$(classify_failure "$task_output")
```

4. `classify_failure()` scans the combined output for rate-limit keywords. This works because rate-limit messages appear in stderr which is merged into the combined stream.

### Research Insights — Phase 4

**Why combined capture works (from architecture-strategist):**
Rate-limit errors from the Claude CLI appear on stderr with distinctive keywords (`429`, `rate limit`, `too many requests`). Since we merge stderr into stdout with `2>&1`, the combined output captured to `$TASK_OUTPUT_FILE` contains these keywords for `classify_failure()` to find. This avoids the complexity of separate stream capture while preserving full log output.

#### Phase 5: Desktop Notifications

Add cross-platform notification support.

**Files to modify:**
- `claude-nights-watch-daemon.sh` — add notification function

**Changes:**

1. Create `send_notification()`:
```bash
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
```

### Research Insights — Phase 5

**Security (from security-sentinel):**
- The original `osascript -e "display notification \"$message\""` is an injection vector — if `$message` contains unescaped quotes or backslashes, arbitrary AppleScript executes. The sanitization above escapes `"` and `\` characters.
- `notify-send` is safe against injection since arguments are passed as separate argv entries, not interpolated into a command string.

2. Notification trigger points (all in `handle_failure()`):
   - `"Nights Watch: Recovery activated"` — with strategy name and failure type
   - `"Nights Watch: Retries exhausted"` — when smart-retry falls back to next-window
   - `"Nights Watch: Task failure"` — when task failure retries exhausted (retry once then stop)

3. Notification on WAITING → MONITORING transition:
   - `"Nights Watch: Resuming"` — when window boundary reached

4. Silent failure: `2>/dev/null || true` ensures notification failure never crashes daemon.

#### Phase 6: Status & Observability Updates

Update status command to show recovery information.

**Files to modify:**
- `claude-nights-watch-manager.sh` — update status output
- `claude-nights-watch-daemon.sh` — write state to status file
- `mcp-server/nights-watch-server.sh` — update get_daemon_status tool

**Changes:**

1. Daemon writes state to `logs/claude-nights-watch-state` using **atomic writes** (temp file + mv):
```bash
write_state() {
    local tmp_file="${STATE_FILE}.tmp.$$"
    cat > "$tmp_file" << EOF
state=$DAEMON_STATE
recovery_strategy=$RECOVERY_STRATEGY
retry_count=$RETRY_COUNT
last_failure_type=$LAST_FAILURE_TYPE
last_state_change=$(date +%s)
EOF
    mv -f "$tmp_file" "$STATE_FILE"
}
```

> **Why atomic writes (from silent-failure-hunter):** Direct `cat > "$STATE_FILE"` truncates the file before writing. If the daemon crashes mid-write, or another process reads during the write, they get partial data. The temp+mv pattern is atomic on POSIX filesystems — readers always see either the old or new complete file.

2. Call `write_state` on every state transition. Write only on transitions, not on every loop iteration (performance-oracle: rate-limit state writes for long MONITORING periods).

3. Set `umask 077` at daemon startup so log and state files are owner-readable only (security-sentinel: prevents other users from reading task output which may contain sensitive data).

4. **Log rotation:** Add a simple log rotation check at the start of each main loop iteration:
```bash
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
```
> **Why (from performance-oracle):** Without rotation, the log grows unboundedly. On a daemon that runs 24/7, this is a CRITICAL issue — single biggest risk of disk space exhaustion.

5. Manager `status` command reads and displays:
```
Claude Nights Watch Status
  PID:              12345
  State:            MONITORING
  Recovery Strategy: smart-retry
  Retry Count:      0 (max: 5 for rate-limit, 1 for task-failure)
  Last Failure:     none
  Last State Change: 2026-02-13 10:05:00
```

6. **MCP server agent-native parity (from agent-native-reviewer):**

   Update `start_daemon` tool to accept `recovery_strategy` parameter:
   ```bash
   # In start_daemon handler, parse recovery_strategy from params
   local recovery_strategy
   recovery_strategy=$(printf '%s' "$params" | jq -r '.recovery_strategy // "smart-retry"')
   # Validate and pass to daemon
   ```

   Update `get_daemon_status` tool to include state machine fields:
   ```json
   {
     "running": true,
     "pid": 12345,
     "state": "MONITORING",
     "recovery_strategy": "smart-retry",
     "retry_count": 0,
     "last_failure_type": "",
     "last_state_change": "2026-02-13T10:05:00"
   }
   ```

   > **Why parity matters:** Any action a user can take (set recovery strategy, check state) an agent must also be able to take via MCP tools. Without this, AI agents using Nights Watch through the MCP server have degraded capabilities.

### Research Insights — Phase 6

**Security (from security-sentinel, CRITICAL):**
- The current MCP server uses `eval` to construct daemon start commands — this is a **command injection vulnerability**. Replace with direct variable substitution:
  ```bash
  # BAD (current):
  eval "$cmd"

  # GOOD:
  RECOVERY_STRATEGY="$recovery_strategy" nohup "$DAEMON_SCRIPT" "$@" > /dev/null 2>&1 &
  ```
- Add path validation for `read_task`/`write_task` tools — prevent path traversal (e.g., `../../etc/passwd`):
  ```bash
  # Portable canonicalization (realpath not available on older macOS)
  canonicalize_path() {
      local path="$1"
      realpath -m -- "$path" 2>/dev/null && return 0
      readlink -f -- "$path" 2>/dev/null && return 0
      python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$path" 2>/dev/null && return 0
      # Pure bash fallback (handles .. and . but not symlinks)
      local result="" IFS=/
      [[ "$path" != /* ]] && path="$(pwd)/$path"
      for c in $path; do
          case "$c" in ""|".") continue ;; "..") result="${result%/*}" ;; *) result="$result/$c" ;; esac
      done
      printf '%s' "${result:-/}"
  }

  # Validate path stays within project directory
  local resolved
  resolved=$(canonicalize_path "$path")
  case "$resolved" in
      "$PROJECT_DIR"|"$PROJECT_DIR"/*) ;; # OK (trailing slash prevents /project-evil matching /project)
      *) echo "error: path outside project directory"; return 1 ;;
  esac
  ```
- Add JSON-RPC error responses for unknown methods/tools (currently silent fallthrough):
  ```bash
  # Standard JSON-RPC error codes
  ERROR_PARSE=-32700; ERROR_INVALID_REQUEST=-32600
  ERROR_METHOD_NOT_FOUND=-32601; ERROR_INVALID_PARAMS=-32602

  send_error() {
      local id="$1" code="$2" message="$3"
      jq -nc --argjson id "${id:-null}" --argjson code "$code" --arg message "$message" \
          '{jsonrpc:"2.0",id:$id,error:{code:$code,message:$message}}'
  }
  ```
- Add input validation for `get_logs` lines parameter (positive int, max 10000)
- Add request size limit (`${#line} -gt 1048576` → reject) to prevent DoS
- Use `printf '%s'` instead of `echo "$line"` throughout (prevent escape sequence corruption in JSON pipe to jq)
- Update MCP server `start_daemon` to pass args as array (eliminates `eval`):
  ```bash
  local args=()
  [ -n "$start_time" ] && args+=(--at "$start_time")
  [ -n "$recovery_strategy" ] && args+=(--recovery="$recovery_strategy")
  "$MANAGER_SCRIPT" start "${args[@]}" 2>&1
  ```

## Acceptance Criteria

### Functional Requirements

- [x] Daemon starts in MONITORING state
- [x] `--recovery=immediate|next-window|smart-retry` flag accepted by start command
- [x] Invalid `--recovery` value shows error and exits
- [x] Default strategy is `smart-retry` when flag omitted
- [x] System sleep detection works (wall clock gap > 60s triggers `handle_failure`)
- [x] Clock-backward detection (NTP/VM) handled gracefully (ignored, not treated as sleep)
- [x] Rate limit detection works (output keyword matching, case-insensitive)
- [x] Task failure detection works (non-zero exit without rate limit keywords)
- [x] `immediate` strategy: executes immediately on any failure, no backoff
- [x] `next-window` strategy: always waits for next clock-aligned boundary
- [x] `smart-retry` strategy: exponential backoff with jitter, max 5 attempts for rate limits
- [x] `smart-retry` strategy: 1 retry for task failures, then WAITING
- [x] `smart-retry` exhaustion falls back to WAITING (next clock-aligned boundary)
- [x] Single `RETRY_COUNT` resets on: success, entering WAITING, daemon restart
- [x] Desktop notification sent on failure recovery activation
- [x] Desktop notification sent on retry exhaustion
- [x] Notification failure doesn't crash daemon
- [x] Status command shows current state, strategy, retry count, and last failure type
- [x] All state transitions logged with timestamps
- [x] Existing scheduled start (`--at`) functionality preserved
- [x] MCP `start_daemon` accepts `recovery_strategy` parameter
- [x] MCP `get_daemon_status` returns state machine fields

### Non-Functional Requirements

- [x] Cross-platform: works on Linux and macOS
- [x] No new dependencies (uses only bash builtins + date + notify-send/osascript)
- [x] Backward compatible: daemon without `--recovery` flag behaves like `smart-retry`
- [x] Log rotation at 10MB prevents unbounded disk growth
- [x] State file writes are atomic (temp+mv)
- [x] File permissions: `umask 077` — log and state files owner-readable only
- [x] No `echo -e` with user-controlled strings — use `printf '%s'`
- [x] No `eval` in MCP server — direct variable substitution
- [x] Path traversal protection on MCP read/write operations
- [x] osascript notification inputs sanitized against injection
- [x] SIGTERM/SIGINT handled cleanly (PID file removed, sleep interrupted)

## Scope

**Core (this feature):** State machine refactoring, recovery strategies, sleep detection, failure classification, CLI flag, notifications, status updates. Phases 1-6.

**Opportunistic (fix while touching the files):** `echo -e` → `printf '%s'`, `eval` removal in MCP, `umask 077`, atomic state writes, log rotation. Low additional effort since we're already modifying these files.

**Deferred (separate work items):**
- File path pattern normalization (A/B/C/D → consistent pattern)
- Moving `LAST_ACTIVITY_FILE` from `$HOME` to `logs/` (breaking change, needs migration)
- Full MCP security hardening (request size limits, environment sanitization, FD cleanup)
- bats-core test infrastructure setup and test suite

## Files Changed Summary

| File | Change Type | Description |
|------|------------|-------------|
| `claude-nights-watch-daemon.sh` | Major refactor | State machine, sleep detection, notifications, failure classification |
| `claude-nights-watch-manager.sh` | Moderate edit | `--recovery` flag parsing, status display updates |
| `mcp-server/nights-watch-server.sh` | Moderate edit | State info in status, `eval` removal, `recovery_strategy` param, path validation |
| `commands/start.md` | Minor edit | Document `--recovery` flag |
| `commands/status.md` | Minor edit | Document new status fields |
| `README.md` | Documentation | Recovery strategies section |

## Implementation Order

```
Phase 1 (Core)     → Phase 2 (Sleep)    → Phase 3 (CLI)
                                          → Phase 4 (Stderr)  [parallel with 3]
                    → Phase 5 (Notify)   [parallel with 2]
                                          → Phase 6 (Status)  [after 1-5]
```

Phase 1 is the foundation — everything depends on the state machine existing.
Phases 2-5 can be partially parallelized.
Phase 6 (observability) comes last as it reads from all other phases.

## Edge Cases Addressed

| Scenario | Behavior |
|----------|----------|
| DST spring forward (02:00 → 03:00) | Boundaries calculated via date-string construction (not epoch arithmetic); correct for all boundaries |
| DST fall back (02:00 → 01:00) | Same date-string approach handles 25-hour days correctly |
| Tomorrow on DST day (23h or 25h) | Uses `date -d "$today + 1 day"` instead of `+ 86400`; correct regardless of day length |
| Midnight race in calculate_next_window | `today` derived from `now` epoch (not independent `date` call); no race |
| macOS `date -j -f` without time | Format includes `%H:%M:%S` explicitly to guarantee midnight, not current time |
| System timezone change | Boundaries use current system timezone on each calculation |
| Daemon starts mid-window (12:00 in 10:00-15:00) | Starts in MONITORING, can execute immediately if window ≤ 2 min |
| Sleep during EXECUTING (task blocks on `wait`) | Detected after task completes via wall clock check; route based on exit code |
| Both rate limit + task failure in output | Rate limit takes priority (has more sophisticated retry) |
| WAITING state + system sleep | Periodic 60s wakeups detect sleep; recalculate boundary (don't trigger recovery) |
| notify-send unavailable (headless server) | Silent fallback to log-only, daemon continues |
| 5th smart-retry backoff | Stays at 480s (capped), plus 0-29s jitter |
| Task failure with `immediate` strategy | Retry once, then stay in MONITORING (skip task this cycle) |
| Clock jumps backward (NTP, VM snapshot) | Detected (elapsed < 0), logged, ignored — no false sleep detection |
| `date +%s` fails (broken system) | Falls back to `$SECONDS` builtin or skips sleep detection |
| Log file exceeds 10MB | Rotated to `${LOG_FILE}.1`, single backup kept |
| SIGTERM during sleep | Backgrounded `sleep` + `wait` allows immediate signal handling |
| MCP `start_daemon` with invalid strategy | Returns error before launching daemon |
| Path traversal in MCP read/write | Rejected if resolved path escapes project directory |

## Refactoring Risks (from round 2 codebase analysis)

> The daemon refactoring agent analyzed `claude-nights-watch-daemon.sh` in detail. Key findings that affect implementation:

**Sleep call count:** There are **9 sleep calls** (not 7 as originally estimated): lines 323, 326, 329, 332, 381, 386, 392, 395, 404. All need `monitored_sleep` wrapping.

**Ordering dependency:** `get_minutes_until_reset` is called **twice per loop iteration** — once at line 347 and again inside `calculate_sleep_duration` at line 400. Each call spawns a `ccusage` subprocess. After refactoring, cache the result in the handle function or pass it as a parameter to avoid redundant external calls.

**Marker file persistence:** The `${START_TIME_FILE}.activated` marker (line 342) is NOT removed by the cleanup trap. It persists across daemon restarts, preventing re-logging of the "monitoring activated" message. The state machine refactoring should either clean this in the trap handler or replace it with an in-memory flag.

**File path inconsistency:** The codebase uses 4 different path patterns:
- Pattern A: `${CLAUDE_NIGHTS_WATCH_DIR:-$(dirname "$0")}/logs/...` (daemon-owned files)
- Pattern B: `$HOME/.claude-last-activity` (user state)
- Pattern C: `${CLAUDE_NIGHTS_WATCH_DIR:-$(pwd)}` with `$TASK_DIR/$TASK_FILE` (task files)
- Pattern D: `${START_TIME_FILE}.activated` (appended suffix)

Normalize to Pattern A during refactoring. Consider moving `LAST_ACTIVITY_FILE` under `logs/` for consistency.

**Global variables:** All 7 globals (lines 6-12) are read-only during the main loop. Adding `DAEMON_STATE`, `RETRY_COUNT`, `LAST_FAILURE_TYPE`, `RECOVERY_STRATEGY` follows the existing pattern. No mutation conflicts.

**Main guard for testability:** Add `if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then main; fi` at the bottom of the daemon script so tests can `source` it without launching the daemon.

## Testing Strategy (from round 2 research)

**Framework:** Use [bats-core](https://github.com/bats-core/bats-core) with bats-assert and bats-support helpers. Install as git submodules (no npm dependency).

**Test organization:**
```
test/
  bats/                          # bats-core (git submodule)
  test_helper/
    bats-support/                # git submodule
    bats-assert/                 # git submodule
    common.bash                  # Shared setup/teardown, mock generators
  unit/
    daemon-functions.bats        # Pure function tests (calculate_next_window, get_backoff_delay, classify_failure)
    manager-functions.bats       # CLI parsing, start_daemon validation
    mcp-server.bats              # JSON-RPC protocol tests (pipe-based)
  integration/
    daemon-lifecycle.bats        # Start/stop/PID file/signal handling
    state-transitions.bats       # MONITORING → EXECUTING → WAITING transitions
    recovery.bats                # handle_failure, backoff, retry exhaustion
    sleep-detection.bats         # monitored_sleep, system suspend simulation
```

**Mocking approach:** PATH-based mocking for external commands (`claude`, `ccusage`, `notify-send`, `sleep`). Create mock executables in a temp directory prepended to `$PATH`. Function override for internal functions (`get_minutes_until_reset`). Mock `date` for time control in backoff tests.

**Key test cases:**
- `calculate_next_window()` with `TZ=US/Eastern` on DST transition dates (March 8, November 1 2026)
- `handle_failure()` with each strategy × each failure type × retry count at/below/above max
- `get_backoff_delay()` for all 5 attempt values plus boundary (verify jitter range, cap at 480)
- `monitored_sleep()` with simulated time gaps (mock `date` to return different epochs)
- MCP server: pipe JSON-RPC requests, validate response JSON structure, id matching, error codes for unknown tools
- Full daemon lifecycle: start, write PID, respond to SIGTERM, clean up PID file

## References

- Brainstorm: [docs/brainstorms/2026-02-13-recovery-logic-brainstorm.md](docs/brainstorms/2026-02-13-recovery-logic-brainstorm.md)
- Current daemon: [claude-nights-watch-daemon.sh](claude-nights-watch-daemon.sh) (lines 169-405 most relevant)
- Current manager: [claude-nights-watch-manager.sh](claude-nights-watch-manager.sh) (lines 36-62 for flag parsing pattern)
- MCP server: [mcp-server/nights-watch-server.sh](mcp-server/nights-watch-server.sh)
