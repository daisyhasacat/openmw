#!/usr/bin/env python3
"""MCP server (stdio) for OpenMW test instances. See docs/agent-testing.md."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from openmw_agent.mcp import main  # noqa: E402

if __name__ == "__main__":
    sys.exit(main())
