---
description: Start the Claude Nights Watch daemon to begin autonomous task execution monitoring
usage: /nights-watch start [--mode=MODE] [--at TIME] [--recovery=STRATEGY]
examples:
  - /nights-watch start
  - /nights-watch start --mode=continuous
  - /nights-watch start --at "09:00"
  - /nights-watch start --at "2025-10-12 14:30"
  - /nights-watch start --recovery=immediate
  - /nights-watch start --mode=continuous --at "09:00"
  - /nights-watch start --at "09:00" --recovery=next-window
---

# Start Nights Watch Daemon

Starts the Claude Nights Watch daemon to monitor your Claude usage windows and execute tasks from `task.md` automatically.

## Usage

```bash
/nights-watch start [OPTIONS]
```

## Options

- `--mode=MODE` - Set execution mode (determines when task execution begins)
  - `on-demand` (default) - Wait until approaching 5-hour reset before executing
  - `continuous` - Execute task immediately on startup, exit when task completes
- `--at TIME` - Schedule daemon to start monitoring at a specific time
  - Format: `HH:MM` (today) or `YYYY-MM-DD HH:MM` (specific date/time)
  - Daemon will wait until scheduled time before beginning task execution
- `--recovery=STRATEGY` - Set recovery strategy for missed windows or failures
  - `smart-retry` (default) - Exponential backoff, max 5 retries for rate limits, 1 for task failures
  - `immediate` - Retry immediately on failure, no backoff
  - `next-window` - Wait for your actual 5-hour capacity reset (queries `ccusage` for exact reset time)

## What It Does

1. Checks for required files (`task.md` in current directory)
2. Validates execution mode and recovery strategy if provided
3. Starts background daemon process in MONITORING state
4. Begins monitoring Claude usage windows
5. In `on-demand` mode (default): Executes tasks when approaching the 5-hour limit
6. In `continuous` mode: Executes task immediately, exits when task completes
7. On failure, applies configured recovery strategy
8. Logs all activity to `logs/claude-nights-watch-daemon.log`

## Prerequisites

- `task.md` file must exist in current directory (create one if not present)
- `rules.md` file is recommended for safety constraints (optional)
- Claude CLI must be installed and configured

## Examples

**Start immediately with default settings:**
```bash
/nights-watch start
```
Uses `smart-retry` recovery by default. Good for most workflows.

**Start at 9 AM today:**
```bash
/nights-watch start --at "09:00"
```

**Start at specific date and time:**
```bash
/nights-watch start --at "2025-10-12 14:30"
```

### Execution Mode Examples

**On-demand mode (default) — maximize capacity before expiration:**
```bash
/nights-watch start --mode=on-demand
# or just:
/nights-watch start
```
Daemon waits in MONITORING state until approaching the 5-hour reset (2 minutes remaining), then executes tasks to use capacity before it expires. Best for: maximizing usage of capacity that's about to expire.

**Continuous mode — immediate execution and exit:**
```bash
/nights-watch start --mode=continuous
```
Daemon executes task immediately on startup and exits when task completes successfully. Use when you have high remaining capacity (e.g., 98% at 4 hours until reset) and want the task to start right away rather than waiting. Best for: long-running tasks that should start now, autonomous one-shot execution.

### Recovery Strategy Examples

**Smart retry (default) — best for most users:**
```bash
/nights-watch start --recovery=smart-retry
```
On failure, retries with exponential backoff (60s → 120s → 240s → 480s). Rate limit failures get up to 5 retries; task failures get 1 retry. After exhausting retries, waits for your actual capacity reset time.

**Immediate retry — for time-sensitive tasks:**
```bash
/nights-watch start --recovery=immediate
```
Retries immediately on failure with no backoff delay. Use when your task must complete in the current window (e.g., a deployment gate or a report due before a meeting). Be aware this can hit rate limits faster.

**Next window — conservative, hands-off approach:**
```bash
/nights-watch start --recovery=next-window
```
On any failure, waits for your actual capacity reset time (queries `ccusage` for exact timing). Use when the task is not urgent and you prefer to avoid retries entirely (e.g., nightly code quality scans).

### Combined Examples

**Schedule a nightly scan with conservative recovery:**
```bash
/nights-watch start --at "22:00" --recovery=next-window
```
Starts monitoring at 10 PM. If the task fails, it waits until your actual capacity reset instead of retrying.

**Run a time-sensitive CI task with aggressive retry:**
```bash
/nights-watch start --at "09:00" --recovery=immediate
```
Starts at 9 AM and retries immediately on failure to maximize the chance of completing before the window closes.

**Execute immediately at scheduled time, exit when done:**
```bash
/nights-watch start --mode=continuous --at "09:00"
```
Waits until 9 AM, then immediately begins task execution. When task completes successfully, daemon exits cleanly.

**Continuous execution with smart retry recovery:**
```bash
/nights-watch start --mode=continuous --recovery=smart-retry
```
Executes task immediately. If task fails, applies smart-retry recovery strategy. After successful retry, daemon exits.

## Implementation

```bash
${CLAUDE_PLUGIN_ROOT}/claude-nights-watch-manager.sh start "$@"
```

## Safety Notice

⚠️ The daemon uses `--dangerously-skip-permissions` for autonomous execution. Always:
- Test tasks manually first
- Use comprehensive `rules.md` for safety constraints
- Monitor logs regularly
- Start with simple, non-destructive tasks

## See Also

- `/nights-watch stop` - Stop the daemon
- `/nights-watch status` - Check daemon status
- `/nights-watch task` - View/edit current task
- `/nights-watch logs` - View execution logs

