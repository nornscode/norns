---
title: Command line
description: nornsctl runs a local server and inspects agents and runs.
---

```bash
brew install nornscode/tap/nornsctl
```

It reads `NORNS_URL` and `NORNS_API_KEY`.

## Local server

```bash
nornsctl dev up        # start Norns and Postgres in Docker
nornsctl dev status    # the URL and API key
nornsctl dev logs
nornsctl dev down      # stop
nornsctl dev reset     # stop and delete all data
```

Use `--port` if something else has port 4000.

## New project

```bash
nornsctl new my-agent
nornsctl new my-bot --template slack-bot
```

## Runs

```bash
nornsctl runs list
nornsctl runs show 42      # details, and why it failed
nornsctl runs events 42    # the event log
nornsctl runs tail 42      # follow it live
nornsctl runs reply 42 "7pm"
nornsctl runs retry 42
```

## The rest

```bash
nornsctl subagents list
nornsctl subagents message 7 --content "Hello" --wait
nornsctl triggers list
nornsctl triggers fire 3
nornsctl hooks list
nornsctl workers list
nornsctl conversations list 7
```

Run `nornsctl help` for every command.
