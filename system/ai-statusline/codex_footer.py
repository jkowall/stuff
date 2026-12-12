"""Local Codex status line over stdio MCP. Install next to the profile's auth.json."""

import base64
import json
from pathlib import Path
import subprocess
import sys

URI = "ui://ai-statusline/footer"
TOOL = {
    "name": "footer",
    "title": "Account and usage",
    "description": "Render the local Codex footer.",
    "inputSchema": {"type": "object", "properties": {}},
    "_meta": {"openai/ui": {"entrypoints": [{"type": "statusline", "resourceUri": URI}]}},
}


def login():
    # Display only. Never use unverified claims for authorization.
    try:
        auth = json.loads(Path(__file__).with_name("auth.json").read_text(encoding="utf-8"))
        if auth.get("auth_mode") == "apikey" or auth.get("OPENAI_API_KEY"):
            return "API key"
        payload = auth["tokens"]["id_token"].split(".")[1]
        email = json.loads(base64.urlsafe_b64decode(payload + "==="))["email"]
        if isinstance(email, str) and email.isprintable() and "@" in email and len(email) <= 254:
            return email
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError):
        pass
    return "Login unavailable"


def branch(cwd):
    if isinstance(cwd, str) and Path(cwd).is_absolute():
        try:
            return subprocess.check_output(
                ["git", "symbolic-ref", "--short", "-q", "HEAD"], cwd=cwd,
                stderr=subprocess.DEVNULL, timeout=0.5, text=True,
            ).strip()
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
    return ""


def render(state):
    thread = state.get("thread", {})
    model = thread.get("model", {})
    fields = [login(), " ".join(filter(None, [
        model.get("display_name") or "Codex", model.get("reasoning_level")
    ]))]
    used = thread.get("usage", {}).get("context", {}).get("used_percentage")
    if used is not None:
        fields.append(f"ctx {max(0, 100 - used):.0f}% left")
    for limits in state.get("account", {}).get("rate_limits", []):
        for key, label in (("primary_limit", "5h"), ("secondary_limit", "week")):
            window = limits.get(key)
            if window:
                fields.append(f"{label} {max(0, 100 - window['used_percent']):.0f}% left")
    colors = ["cyan", "status-model"] + ["status-usage"] * (len(fields) - 2)
    fields.append(branch(thread.get("workspace", {}).get("cwd")))
    colors.append("status-branch")
    return {
        "type": "row", "props": {"gap": 2, "wrap": "wrap", "rowGap": 0},
        "children": [
            {"type": "text", "props": {"color": color}, "children": [value]}
            for value, color in zip(fields, colors)
            if value
        ],
    }


def respond(method, params):
    if method == "initialize":
        return {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}, "resources": {}},
                "serverInfo": {"name": "ai_statusline", "version": "1.0"}}
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": [TOOL]}
    if method == "tools/call" and params.get("name") == "footer":
        return {"content": [{"type": "text", "text": URI}]}
    if method == "resources/list":
        return {"resources": []}
    if method == "resources/templates/list":
        return {"resourceTemplates": []}
    if method == "resources/read" and params.get("uri") == URI:
        state = params.get("_meta", {}).get("com.openai/codex-statusline-state")
        return {"contents": [{"uri": URI, "mimeType": "application/json",
                              "text": json.dumps(render(state) if state else None)}]}
    raise ValueError()


if __name__ == "__main__":
    for line in sys.stdin.buffer:
        reply = {"jsonrpc": "2.0", "id": None}
        try:
            request = json.loads(line)
            if "id" not in request:
                continue
            reply["id"] = request["id"]
            reply["result"] = respond(request["method"], request.get("params", {}))
        except (ValueError, TypeError, AttributeError, KeyError):
            reply["error"] = {"code": -32602, "message": "Invalid status line request"}
        print(json.dumps(reply), flush=True)
