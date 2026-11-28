#!/usr/bin/env bash
set -euo pipefail

mkdir -p "$BCN_E2E_HOME" "$BCN_E2E_WORKSPACE"

python3 - "$BCN_E2E_HOME/settings.json" "$BCN_E2E_WORKSPACE/.mcp.json" "$BCN_E2E_MCP_BIN" "$BCN_E2E_MCP_LOG" <<'PY'
import json, sys

settings_path, mcp_path, mcp_bin, mcp_log = sys.argv[1:5]
settings = {
    "enableAllProjectMcpServers": True,
    "env": {
        "ENABLE_TOOL_SEARCH": "false",
        "MCP_CONNECTION_NONBLOCKING": "0",
    },
    "permissions": {
        "ask": ["Bash(bcc *)"],
    },
}
with open(settings_path, "w", encoding="utf-8") as fh:
    json.dump(settings, fh, indent=2)
    fh.write("\n")

mcp_cfg = {
    "mcpServers": {
        "test": {
            "command": mcp_bin,
            "args": [],
            "env": {
                "BCN_MCP_LOG": mcp_log,
            },
        }
    }
}
with open(mcp_path, "w", encoding="utf-8") as fh:
    json.dump(mcp_cfg, fh, indent=2)
    fh.write("\n")
PY
chmod 600 "$BCN_E2E_HOME/settings.json"

cat > "$BCN_E2E_ENV_FILE" <<EOF
CLAUDE_CONFIG_DIR=$BCN_E2E_HOME
ANTHROPIC_BASE_URL=$AI_GATEWAY_BASE_URL
ANTHROPIC_API_KEY=$AI_API_KEY
EOF
