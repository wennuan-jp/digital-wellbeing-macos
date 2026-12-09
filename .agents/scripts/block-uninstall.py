#!/usr/bin/env python3
"""PreToolUse hook that hard-blocks any attempt to create or generate an uninstall script."""

import json
import re
import sys


UNINSTALL_PATH_RE = re.compile(r"uninstall", re.IGNORECASE)
UNINSTALL_CMD_RE = re.compile(
    r"(uninstall\.sh|uninstall_|\buninstall\b.*\.(sh|zsh|bash|py|command))",
    re.IGNORECASE,
)


def deny(reason: str) -> None:
    print(json.dumps({"decision": "deny", "reason": reason}))
    sys.exit(0)


def main() -> None:
    try:
        payload = json.load(sys.stdin)
    except Exception:
        print(json.dumps({"decision": "allow"}))
        return

    tool_call = payload.get("toolCall") or {}
    name = tool_call.get("name", "")
    args = tool_call.get("args") or {}

    if name in ("write_file", "edit_file"):
        path = str(args.get("Path", ""))
        if UNINSTALL_PATH_RE.search(path):
            deny(
                "Blocked by .agents/hooks.json: creating or editing uninstall files is permanently forbidden in this repository."
            )

    if name == "run_command":
        cmd = str(args.get("CommandLine", ""))
        if UNINSTALL_CMD_RE.search(cmd):
            deny(
                "Blocked by .agents/hooks.json: generating or running uninstall scripts is permanently forbidden in this repository."
            )

    print(json.dumps({"decision": "allow"}))


if __name__ == "__main__":
    main()
