defmodule Norns.Connections.Catalog do
  @moduledoc """
  The connectors the Connections page offers. The first-party ones are
  listed here, so the directory reads the same whether or not a gateway is
  connected; a gateway can also declare connectors of its own at join
  (`Norns.Connections.Gateways`), which appear beside these.

  Each entry says what a person needs before they can connect it, and the
  fields the gateway will be handed: `secrets` are encrypted and write-only,
  `config` is plain.
  """

  @entries [
    %{
      "name" => "slack",
      "title" => "Slack",
      "summary" => "Messages in channels the bot is in, mentions, and DMs to the bot.",
      "needs" =>
        "A Slack app. Hosted: create it from the manifest Norns gives you. On your own gateway: Socket Mode on, its bot token (xoxb-) and an app-level token (xapp-).",
      "secrets" => ["bot_token", "app_token"],
      "config" => [],
      "listens" => "socket"
    },
    %{
      "name" => "telegram",
      "title" => "Telegram",
      "summary" => "Messages to a Telegram bot, one to one or in groups.",
      "needs" => "A bot token from @BotFather (free, about a minute).",
      "secrets" => ["bot_token"],
      "config" => [],
      "listens" => "webhook"
    },
    %{
      "name" => "sms",
      "title" => "SMS",
      "summary" => "Text messages to a phone number.",
      "needs" => "A Twilio account and a number on it.",
      "secrets" => ["account_sid", "auth_token"],
      "config" => ["number"],
      "listens" => "webhook"
    },
    %{
      "name" => "x-dm",
      "title" => "X DMs",
      "summary" => "Direct messages to an X account.",
      "needs" => "An X developer app (pay-per-use credits) and the bot account's sign-in.",
      "secrets" => ["bearer_token", "access_token", "access_secret"],
      "config" => [],
      "listens" => "poll"
    },
    %{
      "name" => "signal",
      "title" => "Signal",
      "summary" => "Signal messages to a number registered with signal-cli.",
      "needs" => "A phone number and a signal-cli REST host registered on it.",
      "secrets" => [],
      "config" => ["api_url", "number"],
      "listens" => "socket"
    }
  ]

  def first_party, do: @entries

  def get(name), do: Enum.find(@entries, &(&1["name"] == name))

  @doc """
  The first-party entries with any declared by live gateways merged in
  (a gateway's declaration of a first-party name adds nothing), each with
  `served` (a gateway serving it is connected) and `first_party`.
  """
  def directory(declared) when is_list(declared) do
    served = MapSet.new(declared, & &1["name"])

    first =
      Enum.map(
        @entries,
        &Map.merge(&1, %{
          "served" => MapSet.member?(served, &1["name"]),
          "hosted" => Norns.Connections.Host.hosts?(&1["name"]),
          "first_party" => true
        })
      )

    own =
      declared
      |> Enum.reject(&get(&1["name"]))
      |> Enum.uniq_by(& &1["name"])
      |> Enum.map(
        &Map.merge(%{"secrets" => [], "config" => [], "summary" => "", "needs" => ""}, &1)
      )
      |> Enum.map(
        &Map.merge(&1, %{
          "served" => true,
          "hosted" => false,
          "first_party" => false,
          "title" => &1["title"] || &1["name"]
        })
      )

    first ++ own
  end
end
