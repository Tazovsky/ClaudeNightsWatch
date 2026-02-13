---
date: 2026-02-13
topic: recovery-logic
---

# Retry/Recovery Logic for Missed 5-Hour Windows

## What We're Building

A state machine recovery system for the Nights Watch daemon that detects and recovers from three failure modes:

1. **System sleep/hibernation** — daemon misses the 2-minute execution window because the machine was suspended
2. **Claude CLI rate limiting** — the 5-hour window expires and the next `claude` invocation is throttled or rejected
3. **Task execution failure** — the Claude session starts but errors out, crashes, or produces incomplete work

Users select a recovery strategy via CLI flag (`--recovery=immediate|next-window|smart-retry`), and the daemon sends desktop notifications when recovery activates.

## Why This Approach

**Considered:**
- **A: State Machine Recovery** (chosen) — 4 clean states (MONITORING, EXECUTING, RECOVERING, WAITING), each strategy is a self-contained function, loggable transitions
- **B: Guard Wrapper** — minimal diff but recovery logic tangles with monitoring over time
- **C: Separate Watchdog** — clean separation but two-process complexity and "who watches the watchdog?" problem

State machine wins because it's robust enough for comprehensive recovery while keeping everything in one daemon process. Each recovery strategy is an isolated function, making it easy to test and extend.

## Key Decisions

- **Three configurable strategies:**
  - `immediate` — execute the task as soon as a missed window is detected, no delay
  - `next-window` — wait for the next clock-aligned 5-hour boundary (00:00, 05:00, 10:00, 15:00, 20:00 local time) before executing
  - `smart-retry` — try immediately, exponential backoff on repeated failures (default)
- **Configuration via CLI flag:** `--recovery=<strategy>` passed to the daemon start command
- **Notifications:** Log + desktop notification (`notify-send` on Linux, `osascript` on macOS)
- **State machine with 4 states:** MONITORING, RECOVERING, EXECUTING, WAITING
- **Sleep detection:** Record wall clock (`date +%s`) before each `sleep` call; after waking, compare elapsed wall time vs. intended sleep duration. If difference > 60 seconds, system was suspended.
- **Retry limits for smart-retry:** Exponential backoff (60s, 120s, 240s, 480s) with max 5 attempts before falling back to `next-window` behavior
- **Failure-type-aware recovery:**
  - *Rate limited* (stderr contains rate/limit keywords) → always use backoff, counts toward smart-retry attempts
  - *Task failure* (non-zero exit, no rate keywords) → retry once, then stop and notify user. Don't burn retries on a broken task.
- **Retry count resets on daemon restart** — clean slate on restart; no file persistence needed

## Detection Mechanisms

How the daemon knows something went wrong:

| Failure Mode | Detection Method |
|---|---|
| System sleep | Wall clock jumped > expected sleep duration (e.g., slept 30s but 2h passed) |
| Missed window | `~/.claude-last-activity` shows > 5h elapsed AND no task was executed |
| Rate limiting | Claude CLI exits with non-zero and stderr contains rate/limit keywords |
| Task failure | Claude CLI exits with non-zero (general) |
| ccusage unavailable | ccusage command returns error; already handled via fallback |

## State Transitions

Four states: **MONITORING**, **EXECUTING**, **RECOVERING**, **WAITING**

```
                    ┌─────────────────────────────────────┐
                    │                                     │
                    ▼                                     │
               MONITORING                                 │
                    │                                     │
          ┌────────┴────────┐                             │
          │                 │                             │
    (window ≤ 2 min)  (missed window                     │
          │            or sleep gap)                      │
          ▼                 ▼                             │
      EXECUTING ──────→ RECOVERING ──(notify user)        │
      (normal)     on     │                               │
                 failure  ├── immediate → EXECUTING ──────┤
                          │                          on   │
                          ├── smart-retry → EXECUTING  success
                          │   (with backoff, max 5x)      │
                          │   on 5x fail → next-window    │
                          │                               │
                          └── next-window → WAITING ──────┘
                              (until next 5h boundary:
                               00/05/10/15/20:00)
```

**Two entry points to RECOVERING:**
1. From MONITORING — when a missed window or system sleep gap is detected
2. From EXECUTING — when task execution fails (non-zero exit, rate limit error)

## Resolved Questions

1. **Default strategy** → `smart-retry` — safer default, retries with backoff, falls back to `next-window` on repeated failures
2. **Max retry persistence** → Reset on restart — restarting the daemon is a clean slate; keeps implementation simple
3. **Notification customization** → Sensible defaults only — YAGNI; hardcoded messages like "Nights Watch: Recovery activated (smart-retry)"
4. **"Next window" definition** → Clock-aligned 5-hour boundaries (00:00, 05:00, 10:00, 15:00, 20:00 local time). Avoids ccusage dependency and chicken-and-egg invocation problem.
5. **Failure type distinction** → Rate limits use backoff (counts toward retry cap). Task failures retry once then stop — avoids wasting retries on broken task.md content.

## Next Steps

> `/workflows:plan` for implementation details
