#!/usr/bin/env bash
# Prepare an isolated CLAUDE_CONFIG_DIR and workspace MCP config for the shared harness acceptance suite.
set -euo pipefail

home="${BCN_E2E_HOME:?}"
workspace="${BCN_E2E_WORKSPACE:?}"
mkdir -p "$home" "$workspace"

cat > "$home/settings.json" <<'JSON'
{
  "enableAllProjectMcpServers": true,
  "env": {
    "ENABLE_TOOL_SEARCH": "false",
    "MCP_CONNECTION_NONBLOCKING": "0"
  },
  "permissions": {
    "ask": ["Bash(bcc *)"]
  }
}
JSON

cat > "$workspace/.mcp.json" <<JSON
{
  "mcpServers": {
    "test": {
      "command": "${BCN_E2E_MCP_BIN:?}",
      "env": {
        "BCN_MCP_LOG": "${BCN_E2E_MCP_LOG:?}"
      }
    }
  }
}
JSON

{
  printf 'CLAUDE_CONFIG_DIR=%s\n' "$home"
  printf 'ANTHROPIC_BASE_URL=%s\n' "${AI_GATEWAY_BASE_URL:?}"
  printf 'ANTHROPIC_API_KEY=%s\n' "${AI_API_KEY:?}"
} >> "${BCN_E2E_ENV_FILE:?}"
