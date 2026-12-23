---
title: Elixir
description: Install the Elixir SDK, run a worker, and send messages.
---

```elixir
{:norns_sdk, "~> 0.6"}
```

[Source](https://github.com/nornscode/norns-sdk-elixir) and [Hex](https://hex.pm/packages/norns_sdk).

## Worker

```elixir
defmodule MyApp.LookupOrder do
  use NornsSdk.Tool,
    name: "lookup_order",
    description: "Look up an order by its ID."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{"order_id" => %{"type" => "string"}},
      "required" => ["order_id"]
    }
  end

  @impl true
  def execute(%{"order_id" => id}), do: {:ok, "Order #{id} shipped yesterday"}
end
```

Add the worker to your supervision tree:

```elixir
agent =
  NornsSdk.Agent.new(
    name: "support-bot",
    model: "claude-sonnet-5",
    system_prompt: "You help customers with their orders.",
    tools: [MyApp.LookupOrder],
    mode: :conversation
  )

children = [
  {NornsSdk.Worker,
   url: System.fetch_env!("NORNS_URL"),
   api_key: System.fetch_env!("NORNS_API_KEY"),
   llm_api_key: System.fetch_env!("ANTHROPIC_API_KEY"),
   agent: agent}
]
```

Model calls go through [ReqLLM](https://hexdocs.pm/req_llm). For another provider, put its name in front: `"openai:gpt-4o"`.

## Client

```elixir
client =
  NornsSdk.Client.new(System.fetch_env!("NORNS_URL"),
    api_key: System.fetch_env!("NORNS_API_KEY")
  )

{:ok, result} =
  NornsSdk.Client.send_message(client, "support-bot", "Where is order 42?", wait: true)

IO.puts(result.output)
```

Without `wait: true`, it returns as soon as the run is accepted.

To follow a run live, use `stream/4`. Events arrive in your process's mailbox:

```elixir
{:ok, _pid} = NornsSdk.Client.stream(client, "support-bot", "And order 43?")

receive do
  {:norns_event, _pid, %NornsSdk.StreamEvent{type: "completed", data: data}} ->
    IO.puts(data["output"])
end
```

The [API reference](/api/) names the client function for each endpoint.
