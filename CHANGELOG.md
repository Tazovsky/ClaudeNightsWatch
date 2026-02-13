# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] - 2025-01-15

### Added
- Initial release of Claude Nights Watch
- Autonomous task execution from task.md files
- Safety rules enforcement from rules.md files
- Comprehensive logging system with full prompt/response capture
- Interactive setup wizard (`setup-nights-watch.sh`)
- Daemon management system (`claude-nights-watch-manager.sh`)
- Interactive log viewer (`view-logs.sh`)
- Test suite with immediate execution testing
- Scheduled start time support
- Integration with ccusage for accurate timing
- Fallback to time-based checking without ccusage
- Adaptive monitoring intervals based on remaining time

### Features
- **Core Daemon**: Monitors Claude usage windows and executes tasks
- **Task Management**: Reads and executes tasks from markdown files
- **Safety System**: Enforces rules and constraints for autonomous execution
- **Logging**: Complete audit trail of all executions and responses
- **Scheduling**: Start monitoring at specific times
- **Testing**: Comprehensive test suite for validation

### Documentation
- Complete README with installation and usage instructions
- Example task and rules files
- Testing documentation
- Contributing guidelines
- MIT License

### Safety
- Uses `--dangerously-skip-permissions` with safety rule enforcement
- Comprehensive example rules for common safety scenarios
- Logging of all prompts and responses for audit purposes
- Test scripts for validation before production use

## [Unreleased]

### Added
- **Recovery State Machine**: Daemon now operates as a 3-state machine (MONITORING, EXECUTING, WAITING) with configurable recovery strategies
- **`--recovery=STRATEGY` flag**: Choose between `smart-retry` (default), `immediate`, or `next-window` recovery behavior
- **Failure classification**: Automatically distinguishes rate limits from task failures and adjusts retry behavior
- **Sleep detection**: Detects system suspend/resume via wall clock gap analysis
- **Exponential backoff**: Smart-retry uses increasing delays (60s, 120s, 240s, 480s) with jitter
- **Desktop notifications**: Sends `notify-send` (Linux) or `osascript` (macOS) alerts on recovery events
- **State persistence**: Atomic state file writes (temp+mv) readable by status command and MCP server
- **Log rotation**: Automatic rotation at 10MB to prevent unbounded disk growth
- **MCP `recovery_strategy` parameter**: `start_daemon` tool now accepts recovery strategy
- **MCP state machine status**: `get_daemon_status` returns state, strategy, retry count, and last failure type

### Security
- Replaced all `eval` usage in MCP server with bash array-based argument passing
- Replaced `echo -e`/`echo "$var"` with `printf '%s'` throughout to prevent backslash injection
- Added path traversal protection (`canonicalize_path` + prefix validation) on all MCP file operations
- Added `osascript` argument sanitization to prevent AppleScript injection on macOS
- Set `umask 077` in daemon for owner-only file permissions on logs and state files
- Added 1MB request size limit in MCP server
- Added JSON-RPC error responses for unknown methods/tools (no silent fallthrough)
- DST-safe boundary calculation using date-string construction instead of epoch arithmetic

### Fixed
- Fixed plugin manifest to comply with Claude Code plugin system requirements
  - Removed `commands` and `agents` fields from manifest (auto-discovered from root directories)
  - Moved `hooks.json` and `.mcp.json` into `.claude-plugin/` directory
  - Updated manifest paths to use `./` prefix as required (paths cannot escape plugin directory with `../`)
  - Both config files use `${CLAUDE_PLUGIN_ROOT}` variable to correctly reference root-level directories
  - Changed plugin name from `claude-nights-watch` to `nights-watch` for cleaner slash command syntax

### Planned
- Web dashboard for monitoring and management
- Multiple task file support
- Task scheduling and queuing
- Integration with more timing tools