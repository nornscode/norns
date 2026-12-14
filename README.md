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
  <a href="docs/architecture.md">Architecture</a> ·
  <a href="https://cloud.nornscode.com">Norns Cloud</a>
</p>

Norns is an open source runtime for persistent agents, built on Elixir/BEAM and PostgreSQL. It has client SDKs for Python, TypeScript and Elixir. A hosted version, [Norns Cloud](https://cloud.nornscode.com), is in early access.

Every run is backed by a durable event log. A run can last for months, wait for a timer or a reply without using compute, and resume after a restart or a crash.

My personal agent runs on Norns. It triages my email and message inboxes on a schedule, keeps track of what I have committed to, and reminds me before something is due. When a message needs a decision, it asks me in chat and the run parks on that question for as long as I take to answer. When something needs more work, such as reading a long attachment, it hands that to another subagent and waits for the result.

That is the kind of work Norns is for: a run that waits for a person or a date, hands work to another agent, and keeps going whatever happens to the processes underneath it.

https://github.com/user-attachments/assets/b300b164-dc0c-44ea-a794-1de00b4f01a7

<p align="center"><sub>An agent calls <code>wait</code> (10s), then <code>say_hello</code>. I kill the worker twice mid-run. Each time a new worker connects and carries the run on from the event log. It resumes rather than restarting: steps that already finished are not run again.</sub></p>

## Get started

```bash
brew install nornscode/tap/nornsctl
nornsctl dev
nornsctl new my-agent
cd my-agent
uv sync
uv run my-agent-worker
```

That gives you a Norns server and a worker connected to it. The [hello agent](https://github.com/nornscode/norns-hello-agent) walks through the rest.

## Orchestrator and workers

Norns is an orchestrator. It never calls a model or runs a tool. Your workers run in your own infrastructure, connect to Norns over WebSocket, and hold the API keys.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/readme/architecture-dark.png" />
    <img src="images/readme/architecture-light.png" alt="Norns keeps the event log, timers, retries, schedules and crash recovery, and holds no API keys or tool code. It sends tasks to Python, TypeScript, Elixir and sandbox workers in your infrastructure, which hold the keys and return results. Workers connect outbound." width="100%" />
  </picture>
</p>

Every LLM call, tool call and result is written to the event log in Postgres before the next task goes out. After a restart Norns rebuilds each run from its log. A task lost with its worker is sent again with the same idempotency key. Details are in [docs/architecture.md](docs/architecture.md).

## What a run can do

- Wait for a timer or for a person's reply.
- Hand work to another agent and wait for the result.
- Start from a schedule, an event, a webhook or a [channel message](docs/connections.md).
- [Notify other systems](docs/run-webhooks.md) when it waits, completes or fails.
- Be retried, or forked from an earlier step.
- Stay on one worker with a [gard](docs/gards.md).
- Wake a [serverless worker](docs/serverless-workers.md) when a task arrives.

## Accounts, Agents and Subagents

- **Account**: one tenant.
- **Agent**: a product you run, made of subagents.
- **Subagent**: one model with a prompt and tools.
- **Run**: one piece of work by a subagent.

API keys can be scoped to an Agent. The HTTP API is under `/api/v2`: see [openapi.yaml](openapi.yaml).

## Dashboard

The server includes a dashboard. Sign in with an Account key.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/readme/run-dark.png" />
    <img src="images/readme/run-light.png" alt="A run in the dashboard: a scheduled assistant run that launched an inbox-triage subagent, waited two days for a person's reply, then launched a reminder subagent. The event log below lists each LLM response, tool call and checkpoint, with a fork button at each step." width="100%" />
  </picture>
</p>

<p align="center"><sub>A scheduled run that launched one subagent, waited two days for a reply, then launched another. Sample data.</sub></p>

- **Agents**: a graph of each Agent's subagents.
- **Runs**: the event log and cost of each run.
- **Tools**: every tool your workers serve.
- **Workers**: what is connected.
- **Keys**: scoped API keys.
- **Costs**: spend by Agent and model.

## Managed or self-hosted

**Norns Cloud.** We run the server and database for you. It is in early access: [join the waitlist](https://cloud.nornscode.com).

**Self-hosted.** One node and Postgres. Start from the [Dockerfile](Dockerfile) or [fly.example.toml](fly.example.toml).

### Self-hosting: accounts and keys

There is no sign-up page. Set `NORNS_DEFAULT_ACCOUNT_KEY` to have the server create a `default` account with that key on first boot, or create accounts from an operator shell on a running release:

```bash
bin/norns eval 'Norns.Release.create_account("Acme")'
```

It prints the new account's API key once. Sign in to the dashboard with that key.

## SDKs and examples

| | Repository | Install |
| --- | --- | --- |
| Python | [norns-sdk-python](https://github.com/nornscode/norns-sdk-python) | `pip install norns-sdk` |
| TypeScript | [norns-sdk-typescript](https://github.com/nornscode/norns-sdk-typescript) | `npm install norns-sdk` |
| Elixir | [norns-sdk-elixir](https://github.com/nornscode/norns-sdk-elixir) | `{:norns_sdk, "~> 0.5"}` |
| CLI | [nornsctl](https://github.com/nornscode/nornsctl) | `brew install nornscode/tap/nornsctl` |

Workers in other languages can speak the [worker protocol](docs/architecture.md#worker-protocol) directly.

Running on Norns:

- [Hello agent](https://github.com/nornscode/norns-hello-agent): a minimal worker.
- [Mimir](https://github.com/nornscode/norns-mimir-agent): answers project questions in Slack.
- [Fulla](https://github.com/nornscode/fulla): a personal agent in chat.
- [Sleipnir](https://github.com/nornscode/sleipnir): a coding agent.
- [GoodHype](https://goodhype.ai): coaches people on X.

## Status

Norns is v0.x and the APIs are still moving, so pin versions. Report bugs in [issues](https://github.com/nornscode/norns/issues).

Plans are in [docs/roadmap.md](docs/roadmap.md) and [docs/decision-log.md](docs/decision-log.md).

## License

[MIT](LICENSE)
