---
title: Use Norns from Claude
description: Connect Claude, or another MCP client, to your Norns server.
---

Norns has an MCP server at `/mcp`. Through it, Claude can build agents, send messages, read runs and find out why one failed.

For Claude Code:

```bash
claude mcp add --transport http norns http://localhost:4000/mcp \
  --header "Authorization: Bearer $NORNS_API_KEY"
```

Any client that speaks Streamable HTTP and can send that header works too. It sees only the Agents the key covers.

Tools that stop, archive or delete things are marked as destructive, so clients can ask you first. Secrets don't pass through MCP: when one is needed, you get a link to the dashboard page where you paste it.

## These docs

The docs are available as plain text for agents: [llms.txt](https://docs.nornscode.com/llms.txt) and [llms-full.txt](https://docs.nornscode.com/llms-full.txt).
