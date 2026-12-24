---
title: Quickstart
description: Run a Norns server and your first agent.
---

You need [Docker](https://docs.docker.com/get-docker/) running, [Homebrew](https://brew.sh), and an [Anthropic API key](https://platform.claude.com).

## Start a server and a worker

```bash
brew install nornscode/tap/nornsctl uv
nornsctl dev up
nornsctl new my-agent
cd my-agent
export ANTHROPIC_API_KEY=sk-ant-...
uv run --env-file .env my-agent-worker
```

`nornsctl dev up` runs Norns and Postgres in Docker. `nornsctl new` creates a Python project, with the server's URL and API key already in its `.env`.

## Send it a message

In a second terminal:

```bash
cd my-agent
uv run --env-file .env my-agent-client
```

## See what happened

Open [localhost:4000](http://localhost:4000) and sign in with the API key that `nornsctl dev status` prints. The run's page lists every model call and tool call.

## Try a crash

Stop the worker with Ctrl+C, send another message, then start the worker again. The run waits for the worker and then finishes.

## Next

- Change the agent's prompt and tools in `my-agent`. See [Tools](/concepts/tools/).
- Use [TypeScript](/sdks/typescript/) or [Elixir](/sdks/elixir/) instead.
- Read [how it works](/how-it-works/).
