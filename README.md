<p align="center">
  <a href="https://nornscode.com">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="images/readme/hero-dark.png" />
      <img src="images/readme/hero-light.png" alt="Norns is the platform for persistent agents." width="100%" />
    </picture>
  </a>
</p>

<p align="center">
  <a href="https://github.com/nornscode/norns/actions/workflows/ci.yml"><img src="https://github.com/nornscode/norns/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT" /></a>
  <a href="https://elixir-lang.org/"><img src="https://img.shields.io/badge/elixir-1.18-purple.svg" alt="Elixir" /></a>
</p>

<p align="center">
  <a href="https://nornscode.com">Website</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="site/src/content/docs">Docs</a> ·
  <a href="docs/architecture.md">Architecture</a> ·
  <a href="https://cloud.nornscode.com">Norns Cloud</a>
</p>

Norns is an open-source runtime for persistent agents. It works with any model provider, runs your tools on your own workers, and keeps each agent's history as a durable event log.

A run can last for months, wait for a timer or a reply without using compute, and resume after a restart or a crash. Norns is built on Elixir/BEAM and PostgreSQL, with client SDKs for Python, TypeScript and Elixir. A hosted version, [Norns Cloud](https://cloud.nornscode.com), is in early access.

My personal agent runs on Norns. It triages my email and message inboxes on a schedule, reminds me of commitments, and waits for my answer when a message needs a decision.

## Orchestrator and workers

Norns is an orchestrator. It never calls a model or runs a tool. Your workers run in your own infrastructure, connect to Norns over WebSocket, and hold the API keys.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/readme/architecture-dark.png" />
    <img src="images/readme/architecture-light.png" alt="Norns keeps the event log, timers, retries, schedules and crash recovery, and holds no API keys or tool code. It sends tasks to Python, TypeScript, Elixir and sandbox workers in your infrastructure, which hold the keys and return results. Workers connect outbound." width="100%" />
  </picture>
</p>

More in [docs/architecture.md](docs/architecture.md).

## What a run can do

- Wait for a timer or for a person's reply.
- Hand work to another agent and wait for the result.
- Start from a schedule, an event, a webhook or a [channel message](docs/connections.md).
- [Notify other systems](docs/run-webhooks.md) when it waits, completes or fails.
- Be retried, or forked from an earlier step.
- Stay on one worker with a [gard](docs/gards.md).
- Wake a [serverless worker](docs/serverless-workers.md) when a task arrives.

## Dashboard

The server includes a dashboard for runs, tools, workers, keys and costs.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/readme/run-dark.png" />
    <img src="images/readme/run-light.png" alt="A run in the dashboard: a scheduled assistant run that launched an inbox-triage subagent, waited two days for a person's reply, then launched a reminder subagent. The event log below lists each LLM response, tool call and checkpoint, with a fork button at each step." width="100%" />
  </picture>
</p>

## Managed or self-hosted

**Norns Cloud.** We run the server and database for you. It is in early access: [join the waitlist](https://cloud.nornscode.com).

**Self-hosted.** One node and Postgres. Start from the [Dockerfile](Dockerfile) or [fly.example.toml](fly.example.toml).

### Self-hosting: accounts and keys

Set `NORNS_DEFAULT_ACCOUNT_KEY` to create a `default` account on first boot, or create one on a running release:

```bash
bin/norns eval 'Norns.Release.create_account("Acme")'
```

It prints the account's API key once. Use it to sign in to the dashboard.

## Get started

You need [Docker](https://docs.docker.com/get-docker/) running, [Homebrew](https://brew.sh) and an [Anthropic API key](https://console.anthropic.com/settings/keys).

<!-- quickstart:start -->
Start a server and a worker:

```bash
brew install nornscode/tap/nornsctl uv
nornsctl dev up
nornsctl new my-agent
cd my-agent
export ANTHROPIC_API_KEY=sk-ant-...
uv run --env-file .env my-agent-worker
```

In a second terminal, send the agent a message:

```bash
cd my-agent
uv run --env-file .env my-agent-client
```
<!-- quickstart:end -->

The agent replies in the terminal. `nornsctl dev status` shows the dashboard's address and key, and the [hello agent](https://github.com/nornscode/norns-hello-agent) walks through the rest.

## SDKs and examples

- SDKs: [Python](https://github.com/nornscode/norns-sdk-python), [TypeScript](https://github.com/nornscode/norns-sdk-typescript), [Elixir](https://github.com/nornscode/norns-sdk-elixir)
- CLI: [nornsctl](https://github.com/nornscode/nornsctl)
- API: [openapi.yaml](openapi.yaml), which the [docs](site/) are built from
- Examples: [Hello agent](https://github.com/nornscode/norns-hello-agent), [Mimir](https://github.com/nornscode/norns-mimir-agent), [Fulla](https://github.com/nornscode/fulla), [Sleipnir](https://github.com/nornscode/sleipnir), [GoodHype](https://goodhype.ai)

## Status

Norns is v0.x and the APIs are still moving, so pin versions. Plans are in [docs/roadmap.md](docs/roadmap.md).

## License

[MIT](LICENSE)
