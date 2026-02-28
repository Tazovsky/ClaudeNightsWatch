---
description: Check the status of Claude Nights Watch daemon and view current configuration
usage: /nights-watch status
examples:
  - /nights-watch status
---

# Nights Watch Status

Displays comprehensive status information about the Claude Nights Watch daemon, including running state, configuration, and recent activity.

## Usage

```bash
/nights-watch status
```

## Information Displayed

### Daemon State
- **Running/Stopped**: Current daemon status
- **PID**: Process ID if running
- **State Machine**: Current state (MONITORING, EXECUTING, or WAITING)
- **Execution Mode**: Mode (`on-demand` or `continuous`)
- **Recovery Strategy**: Active strategy (`smart-retry`, `immediate`, or `next-window`)
- **Retry Count**: Number of recovery attempts since last success
- **Last Failure**: Type of last failure (`rate_limit`, `task_failure`, or `none`)
- **Last State Change**: Timestamp of most recent state transition

### Configuration
- **Task File**: Location and line count of `task.md`
- **Rules File**: Location and line count of `rules.md` (if present)
- **Start Time**: Scheduled start time (if configured)
- **Time Until Start**: Countdown if waiting for scheduled time

### Execution Info
- **Recent Activity**: Last 5 log entries
- **Next Execution**: Estimated time until next task execution
- **Time Since Last Activity**: Hours/minutes since last Claude usage

## Status Indicators

- `MONITORING` - Daemon is actively watching usage windows
- `EXECUTING` - Daemon is currently running a task
- `WAITING` - Daemon is waiting for next 5-hour boundary (after recovery exhaustion)
- `❌ STOPPED` - Daemon is not running

## Examples

**Check daemon status:**
```bash
/nights-watch status
```

**Sample Output:**
```
[INFO] Daemon is running with PID 12345
[INFO] State:             MONITORING
[INFO] Execution Mode:    on-demand
[INFO] Recovery Strategy: smart-retry
[INFO] Retry Count:       0
[INFO] Last Failure:      none

[TASK] Task file: /path/to/task.md (42 lines)
[TASK] Rules file: /path/to/rules.md (106 lines)

[INFO] Recent activity:
  [2026-02-13 14:30:00] Daemon started (state=MONITORING, strategy=smart-retry)
  [2026-02-13 14:30:05] Task file loaded
  [2026-02-13 14:30:10] Monitoring began
  [2026-02-13 14:35:00] Next check in 10 minutes
  [2026-02-13 14:45:00] Time remaining: 234 minutes

[INFO] Estimated time until next task execution: 3h 54m
```

## Implementation

```bash
${CLAUDE_PLUGIN_ROOT}/claude-nights-watch-manager.sh status
```

## See Also

- `/nights-watch start` - Start the daemon
- `/nights-watch logs` - View detailed logs
- `/nights-watch task` - View current task configuration

