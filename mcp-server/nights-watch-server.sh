#!/bin/bash

# Claude Nights Watch MCP Server
# Provides programmatic tools for Claude to control and query the daemon

PLUGIN_ROOT="${NIGHTS_WATCH_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
MANAGER_SCRIPT="$PLUGIN_ROOT/claude-nights-watch-manager.sh"
DAEMON_SCRIPT="$PLUGIN_ROOT/claude-nights-watch-daemon.sh"
# PID and log files are written to the project directory by the daemon/manager,
# not the plugin directory. Use CLAUDE_NIGHTS_WATCH_DIR (or CWD) to match.
TASK_DIR="${CLAUDE_NIGHTS_WATCH_DIR:-$(pwd)}"
PID_FILE="$TASK_DIR/logs/claude-nights-watch-daemon.pid"
LOG_FILE="$TASK_DIR/logs/claude-nights-watch-daemon.log"
STATE_FILE="$TASK_DIR/logs/claude-nights-watch-state"

# ============================================================
# MCP Protocol Implementation
# ============================================================

handle_initialize() {
    cat << 'EOF'
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": {
    "protocolVersion": "2024-11-05",
    "capabilities": {
      "tools": {}
    },
    "serverInfo": {
      "name": "nights-watch",
      "version": "1.0.0"
    }
  }
}
EOF
}

handle_list_tools() {
    cat << 'EOF'
{
  "jsonrpc": "2.0",
  "id": 2,
  "result": {
    "tools": [
      {
        "name": "get_daemon_status",
        "description": "Get the current status of the Nights Watch daemon including PID, running state, and configuration",
        "inputSchema": {
          "type": "object",
          "properties": {},
          "required": []
        }
      },
      {
        "name": "start_daemon",
        "description": "Start the Nights Watch daemon with optional execution mode",
        "inputSchema": {
          "type": "object",
          "properties": {
            "start_time": {
              "type": "string",
              "description": "Optional. Start time in format HH:MM or YYYY-MM-DD HH:MM",
              "pattern": "^([0-9]{4}-[0-9]{2}-[0-9]{2} )?[0-9]{2}:[0-9]{2}$"
            },
            "recovery_strategy": {
              "type": "string",
              "enum": ["smart-retry", "immediate", "next-window"],
              "default": "smart-retry",
              "description": "Optional. Recovery strategy (default: smart-retry)"
            },
            "execution_mode": {
              "type": "string",
              "enum": ["continuous", "on-demand"],
              "default": "on-demand",
              "description": "Optional. Execution mode: continuous (execute immediately, exit on completion) or on-demand (wait for reset, default)"
            }
          },
          "required": [],
          "additionalProperties": false
        }
      },
      {
        "name": "stop_daemon",
        "description": "Stop the running Nights Watch daemon",
        "inputSchema": {
          "type": "object",
          "properties": {},
          "required": []
        }
      },
      {
        "name": "get_logs",
        "description": "Retrieve recent log entries from the daemon",
        "inputSchema": {
          "type": "object",
          "properties": {
            "lines": {
              "type": "number",
              "description": "Number of recent lines to retrieve (default: 50)"
            }
          }
        }
      },
      {
        "name": "read_task",
        "description": "Read the current task.md file content",
        "inputSchema": {
          "type": "object",
          "properties": {
            "path": {
              "type": "string",
              "description": "Optional path to task.md (default: ./task.md)"
            }
          }
        }
      },
      {
        "name": "read_rules",
        "description": "Read the current rules.md file content",
        "inputSchema": {
          "type": "object",
          "properties": {
            "path": {
              "type": "string",
              "description": "Optional path to rules.md (default: ./rules.md)"
            }
          }
        }
      },
      {
        "name": "write_task",
        "description": "Write or update the task.md file",
        "inputSchema": {
          "type": "object",
          "properties": {
            "content": {
              "type": "string",
              "description": "The task content to write"
            },
            "path": {
              "type": "string",
              "description": "Optional path to task.md (default: ./task.md)"
            }
          },
          "required": ["content"]
        }
      },
      {
        "name": "write_rules",
        "description": "Write or update the rules.md file",
        "inputSchema": {
          "type": "object",
          "properties": {
            "content": {
              "type": "string",
              "description": "The rules content to write"
            },
            "path": {
              "type": "string",
              "description": "Optional path to rules.md (default: ./rules.md)"
            }
          },
          "required": ["content"]
        }
      }
    ]
  }
}
EOF
}

# ============================================================
# Helper functions
# ============================================================

# Portable path canonicalization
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
validate_path() {
    local path="$1"
    local resolved
    resolved=$(canonicalize_path "$path")
    case "$resolved" in
        "$TASK_DIR"|"$TASK_DIR"/*) printf '%s' "$resolved"; return 0 ;;
        *) return 1 ;;
    esac
}

# Send response as compact single-line JSON with correct request ID
# MCP stdio transport requires NDJSON (one JSON object per line).
send_response() {
    local id="$1"
    if [ "$id" != "null" ] && [ -n "$id" ]; then
        jq -c --argjson id "$id" '.id = $id'
    else
        jq -c .
    fi
}

# Send JSON-RPC error response
send_error() {
    local id="$1" code="$2" message="$3"
    jq -nc --argjson id "${id:-null}" --argjson code "$code" --arg message "$message" \
        '{jsonrpc:"2.0",id:$id,error:{code:$code,message:$message}}'
}

# ============================================================
# Tool implementations
# ============================================================

get_daemon_status() {
    local status="stopped"
    local pid=""
    local details=""

    if [ -f "$PID_FILE" ]; then
        pid=$(cat "$PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            status="running"
            details="Daemon is running with PID $pid"
        else
            details="PID file exists but process not running"
        fi
    else
        details="Daemon is not running (no PID file)"
    fi

    # Read state file for state machine info
    local daemon_state="" recovery_strategy="" retry_count="" last_failure_type="" last_state_change="" execution_mode=""
    if [ -f "$STATE_FILE" ]; then
        while IFS='=' read -r key value; do
            case "$key" in
                state)              daemon_state="$value" ;;
                recovery_strategy)  recovery_strategy="$value" ;;
                retry_count)        retry_count="$value" ;;
                last_failure_type)  last_failure_type="$value" ;;
                last_state_change)  last_state_change="$value" ;;
                execution_mode)     execution_mode="$value" ;;
            esac
        done < "$STATE_FILE"
    fi

    # Format last_state_change as ISO if available
    local formatted_change=""
    if [ -n "$last_state_change" ]; then
        formatted_change=$(date -d "@$last_state_change" '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || date -r "$last_state_change" '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || printf '%s' "$last_state_change")
    fi

    cat << EOF
{
  "jsonrpc": "2.0",
  "id": 3,
  "result": {
    "content": [
      {
        "type": "text",
        "text": $(jq -n \
            --arg s "$status" \
            --arg p "$pid" \
            --arg d "$details" \
            --arg state "$daemon_state" \
            --arg rs "$recovery_strategy" \
            --arg rc "$retry_count" \
            --arg lft "$last_failure_type" \
            --arg lsc "$formatted_change" \
            --arg em "$execution_mode" \
            '({status: $s, pid: $p, details: $d, state: $state, recovery_strategy: $rs, retry_count: ($rc | tonumber? // 0), last_failure_type: $lft, last_state_change: $lsc, execution_mode: ($em // "on-demand")} | tojson)')
      }
    ]
  }
}
EOF
}

start_daemon() {
    local start_time="$1"
    local recovery_strategy="$2"
    local execution_mode="$3"

    # Validate recovery strategy if provided
    if [ -n "$recovery_strategy" ]; then
        case "$recovery_strategy" in
            immediate|next-window|smart-retry) ;;
            *)
                cat << EOF
{
  "jsonrpc": "2.0",
  "id": 4,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Invalid recovery strategy: $recovery_strategy. Valid options: immediate, next-window, smart-retry"
      }
    ],
    "isError": true
  }
}
EOF
                return
                ;;
        esac
    fi

    # Validate execution_mode with character allowlist (CRITICAL - prevents command injection)
    if [ -n "$execution_mode" ]; then
        # Character allowlist validation FIRST
        if [[ ! "$execution_mode" =~ ^[a-z-]+$ ]]; then
            cat << EOF
{
  "jsonrpc": "2.0",
  "id": 4,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Invalid execution_mode: contains illegal characters"
      }
    ],
    "isError": true
  }
}
EOF
            return
        fi
        # Then validate against allowed values
        case "$execution_mode" in
            continuous|on-demand) ;;
            *)
                cat << EOF
{
  "jsonrpc": "2.0",
  "id": 4,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Invalid execution_mode: must be continuous or on-demand"
      }
    ],
    "isError": true
  }
}
EOF
                return
                ;;
        esac
    fi

    # Build args array (no eval)
    local args=("start")
    [ -n "$start_time" ] && args+=(--at "$start_time")
    [ -n "$recovery_strategy" ] && args+=(--recovery="$recovery_strategy")
    [ -n "$execution_mode" ] && args+=(--mode="$execution_mode")

    local output
    output=$("$MANAGER_SCRIPT" "${args[@]}" 2>&1)
    local exit_code=$?

    cat << EOF
{
  "jsonrpc": "2.0",
  "id": 4,
  "result": {
    "content": [
      {
        "type": "text",
        "text": $(printf '%s' "$output" | jq -Rs .)
      }
    ],
    "isError": $([ $exit_code -ne 0 ] && echo "true" || echo "false")
  }
}
EOF
}

stop_daemon() {
    local output
    output=$("$MANAGER_SCRIPT" stop 2>&1)
    local exit_code=$?

    cat << EOF
{
  "jsonrpc": "2.0",
  "id": 5,
  "result": {
    "content": [
      {
        "type": "text",
        "text": $(printf '%s' "$output" | jq -Rs .)
      }
    ],
    "isError": $([ $exit_code -ne 0 ] && echo "true" || echo "false")
  }
}
EOF
}

get_logs() {
    local lines="${1:-50}"

    # Validate lines is a positive integer, cap at 10000
    if ! [[ "$lines" =~ ^[0-9]+$ ]] || [ "$lines" -le 0 ]; then
        lines=50
    elif [ "$lines" -gt 10000 ]; then
        lines=10000
    fi

    if [ -f "$LOG_FILE" ]; then
        local logs
        logs=$(tail -n "$lines" "$LOG_FILE")
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 6,
  "result": {
    "content": [
      {
        "type": "text",
        "text": $(printf '%s' "$logs" | jq -Rs .)
      }
    ]
  }
}
EOF
    else
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 6,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "No log file found"
      }
    ]
  }
}
EOF
    fi
}

read_task() {
    local path="${1:-./task.md}"

    # Path traversal protection
    local resolved
    resolved=$(validate_path "$path")
    if [ $? -ne 0 ]; then
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 7,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Error: path outside project directory"
      }
    ],
    "isError": true
  }
}
EOF
        return
    fi

    if [ -f "$resolved" ]; then
        local content
        content=$(cat "$resolved")
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 7,
  "result": {
    "content": [
      {
        "type": "text",
        "text": $(printf '%s' "$content" | jq -Rs .)
      }
    ]
  }
}
EOF
    else
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 7,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Task file not found at $path"
      }
    ],
    "isError": true
  }
}
EOF
    fi
}

read_rules() {
    local path="${1:-./rules.md}"

    local resolved
    resolved=$(validate_path "$path")
    if [ $? -ne 0 ]; then
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 8,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Error: path outside project directory"
      }
    ],
    "isError": true
  }
}
EOF
        return
    fi

    if [ -f "$resolved" ]; then
        local content
        content=$(cat "$resolved")
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 8,
  "result": {
    "content": [
      {
        "type": "text",
        "text": $(printf '%s' "$content" | jq -Rs .)
      }
    ]
  }
}
EOF
    else
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 8,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Rules file not found at $path"
      }
    ],
    "isError": true
  }
}
EOF
    fi
}

write_task() {
    local content="$1"
    local path="${2:-./task.md}"

    local resolved
    resolved=$(validate_path "$path")
    if [ $? -ne 0 ]; then
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 9,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Error: path outside project directory"
      }
    ],
    "isError": true
  }
}
EOF
        return
    fi

    printf '%s\n' "$content" > "$resolved"

    cat << EOF
{
  "jsonrpc": "2.0",
  "id": 9,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Task file written to $path"
      }
    ]
  }
}
EOF
}

write_rules() {
    local content="$1"
    local path="${2:-./rules.md}"

    local resolved
    resolved=$(validate_path "$path")
    if [ $? -ne 0 ]; then
        cat << EOF
{
  "jsonrpc": "2.0",
  "id": 10,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Error: path outside project directory"
      }
    ],
    "isError": true
  }
}
EOF
        return
    fi

    printf '%s\n' "$content" > "$resolved"

    cat << EOF
{
  "jsonrpc": "2.0",
  "id": 10,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "Rules file written to $path"
      }
    ]
  }
}
EOF
}

# ============================================================
# Main MCP server loop
# ============================================================

# Read JSON-RPC requests from stdin and respond on stdout
while IFS= read -r line; do
    # Skip empty lines
    [ -z "$line" ] && continue

    # Request size limit (1MB)
    if [ "${#line}" -gt 1048576 ]; then
        send_error "null" -32600 "Request too large"
        continue
    fi

    method=$(printf '%s' "$line" | jq -r '.method // empty')
    id=$(printf '%s' "$line" | jq '.id // null')

    case "$method" in
        "initialize")
            handle_initialize | send_response "$id"
            ;;
        "notifications/initialized")
            # Notification — no response needed
            ;;
        "tools/list")
            handle_list_tools | send_response "$id"
            ;;
        "tools/call")
            tool_name=$(printf '%s' "$line" | jq -r '.params.name')
            case "$tool_name" in
                "get_daemon_status")
                    get_daemon_status | send_response "$id"
                    ;;
                "start_daemon")
                    start_time=$(printf '%s' "$line" | jq -r '.params.arguments.start_time // empty')
                    recovery_strategy=$(printf '%s' "$line" | jq -r '.params.arguments.recovery_strategy // empty')
                    execution_mode=$(printf '%s' "$line" | jq -r '.params.arguments.execution_mode // empty')
                    start_daemon "$start_time" "$recovery_strategy" "$execution_mode" | send_response "$id"
                    ;;
                "stop_daemon")
                    stop_daemon | send_response "$id"
                    ;;
                "get_logs")
                    lines=$(printf '%s' "$line" | jq -r '.params.arguments.lines // 50')
                    get_logs "$lines" | send_response "$id"
                    ;;
                "read_task")
                    path=$(printf '%s' "$line" | jq -r '.params.arguments.path // "./task.md"')
                    read_task "$path" | send_response "$id"
                    ;;
                "read_rules")
                    path=$(printf '%s' "$line" | jq -r '.params.arguments.path // "./rules.md"')
                    read_rules "$path" | send_response "$id"
                    ;;
                "write_task")
                    content=$(printf '%s' "$line" | jq -r '.params.arguments.content')
                    path=$(printf '%s' "$line" | jq -r '.params.arguments.path // "./task.md"')
                    write_task "$content" "$path" | send_response "$id"
                    ;;
                "write_rules")
                    content=$(printf '%s' "$line" | jq -r '.params.arguments.content')
                    path=$(printf '%s' "$line" | jq -r '.params.arguments.path // "./rules.md"')
                    write_rules "$content" "$path" | send_response "$id"
                    ;;
                *)
                    send_error "$id" -32601 "Unknown tool: $tool_name"
                    ;;
            esac
            ;;
        "")
            send_error "$id" -32600 "Missing method field"
            ;;
        *)
            # Unknown method — only respond if it has an id (not a notification)
            if [ "$id" != "null" ]; then
                send_error "$id" -32601 "Unknown method: $method"
            fi
            ;;
    esac
done
