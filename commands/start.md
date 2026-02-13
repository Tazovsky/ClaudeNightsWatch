---
description: Start the Claude Nights Watch daemon to begin autonomous task execution monitoring
usage: /nights-watch start [--at TIME] [--recovery=STRATEGY]
examples:
  - /nights-watch start
  - /nights-watch start --at "09:00"
  - /nights-watch start --at "2025-10-12 14:30"
  - /nights-watch start --recovery=immediate
  - /nights-watch start --at "09:00" --recovery=next-window
---

# Start Nights Watch Daemon

Starts the Claude Nights Watch daemon to monitor your Claude usage windows and execute tasks from `task.md` automatically.

## Usage

```bash
/nights-watch start [OPTIONS]
```

## Options

- `--at TIME` - Schedule daemon to start monitoring at a specific time
  - Format: `HH:MM` (today) or `YYYY-MM-DD HH:MM` (specific date/time)
  - Daemon will wait until scheduled time before beginning task execution
- `--recovery=STRATEGY` - Set recovery strategy for missed windows or failures
  - `smart-retry` (default) - Exponential backoff, max 5 retries for rate limits, 1 for task failures
  - `immediate` - Retry immediately on failure, no backoff
  - `next-window` - Wait for next 5-hour boundary (00:00, 05:00, 10:00, 15:00, 20:00)

## What It Does

1. Checks for required files (`task.md` in current directory)
2. Validates recovery strategy if provided
3. Starts background daemon process in MONITORING state
4. Begins monitoring Claude usage windows
5. Executes tasks when approaching the 5-hour limit
6. On failure, applies configured recovery strategy
7. Logs all activity to `logs/claude-nights-watch-daemon.log`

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

### Recovery Strategy Examples

**Smart retry (default) — best for most users:**
```bash
/nights-watch start --recovery=smart-retry
```
On failure, retries with exponential backoff (60s → 120s → 240s → 480s). Rate limit failures get up to 5 retries; task failures get 1 retry. After exhausting retries, waits for the next 5-hour boundary.

**Immediate retry — for time-sensitive tasks:**
```bash
/nights-watch start --recovery=immediate
```
Retries immediately on failure with no backoff delay. Use when your task must complete in the current window (e.g., a deployment gate or a report due before a meeting). Be aware this can hit rate limits faster.

**Next window — conservative, hands-off approach:**
```bash
/nights-watch start --recovery=next-window
```
On any failure, waits for the next clock-aligned 5-hour boundary (00:00, 05:00, 10:00, 15:00, 20:00). Use when the task is not urgent and you prefer to avoid retries entirely (e.g., nightly code quality scans).

### Combined Examples

**Schedule a nightly scan with conservative recovery:**
```bash
/nights-watch start --at "22:00" --recovery=next-window
```
Starts monitoring at 10 PM. If the task fails, it waits until the next 5-hour boundary (00:00) instead of retrying.

**Run a time-sensitive CI task with aggressive retry:**
```bash
/nights-watch start --at "09:00" --recovery=immediate
```
Starts at 9 AM and retries immediately on failure to maximize the chance of completing before the window closes.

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

