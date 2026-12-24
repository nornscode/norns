---
title: TypeScript
description: Install the TypeScript SDK, run a worker, and send messages.
---

```bash
npm install norns-sdk zod @ai-sdk/anthropic
```

Needs Node 22 or later. [Source](https://github.com/nornscode/norns-sdk-typescript) and [npm](https://www.npmjs.com/package/norns-sdk).

## Worker

```ts
import { defineAgent, NornsWorker, tool } from "norns-sdk";
import { z } from "zod";

const lookupOrder = tool({
  name: "lookup_order",
  description: "Look up an order by its ID.",
  input: z.object({ orderId: z.string() }),
  execute: async ({ orderId }) => `Order ${orderId} shipped yesterday`,
});

const agent = defineAgent({
  name: "support-bot",
  model: "claude-sonnet-5",
  systemPrompt: "You help customers with their orders.",
  tools: [lookupOrder],
});

await new NornsWorker({ agents: [agent] }).start();
```

It reads `NORNS_URL` and `NORNS_API_KEY`. Model calls go through the [AI SDK](https://ai-sdk.dev). Install the `@ai-sdk/*` package for your provider and set its key, such as `ANTHROPIC_API_KEY`.

## Client

```ts
import { NornsClient } from "norns-sdk";

const client = new NornsClient();

const result = await client.sendMessage("support-bot", "Where is order 42?", { wait: true });
console.log(result.output);

for await (const event of client.stream("support-bot", "And order 43?")) {
  if (event.type === "completed") console.log(event.data.output);
}
```

Without `wait`, `sendMessage` returns as soon as the run is accepted.

## Agent options

| Option | |
| --- | --- |
| `maxSteps` | How many model calls a run may make. |
| `contextWindow` | How many recent messages the model sees. |
| `maxTokens` | The most one answer may use. |
| `onFailure` | `"stop"` or `"retry_last_step"`. |
| `inputPolicy` | What a [second message](/concepts/conversations/#messages-that-overlap) does. |
| `allowedTools`, `packs`, `builtins` | [Which tools](/concepts/tools/#which-tools-an-agent-gets) it gets. |
| `subagents` | [Which subagents](/guides/subagents/) it may launch. |

The [API reference](/api/) names the client method for each endpoint.
