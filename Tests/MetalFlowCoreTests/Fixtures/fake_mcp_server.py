#!/usr/bin/env python3
"""A tiny stdio MCP server for tests. FAKE_MCP_MODE: normal | hang (never answers tools/call) | die (exits on tools/call).
FAKE_MCP_PIDFILE receives the process id; FAKE_MCP_GREETING is echoed by the `greet` tool."""
import json, os, sys

pidfile = os.environ.get("FAKE_MCP_PIDFILE")
if pidfile:
    open(pidfile, "w").write(str(os.getpid()))
mode = os.environ.get("FAKE_MCP_MODE", "normal")

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    method, mid = msg.get("method"), msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                                                       "serverInfo": {"name": "fake", "version": "1"}}})
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": mid, "result": {"tools": [
            {"name": "echo", "description": "Echo text", "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}},
            {"name": "fail", "inputSchema": {"type": "object"}}]}})
    elif method == "tools/call":
        if mode == "hang":
            continue
        if mode == "die":
            sys.stderr.write("boom: cannot continue\n")
            sys.stderr.flush()
            sys.exit(3)
        params = msg["params"]
        if params["name"] == "fail":
            send({"jsonrpc": "2.0", "id": mid, "result": {"isError": True, "content": [{"type": "text", "text": "it broke"}]}})
        else:
            text = params.get("arguments", {}).get("text", "")
            send({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": "echo: " + text}]}})
    elif mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found"}})
