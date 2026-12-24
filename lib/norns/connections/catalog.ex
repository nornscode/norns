defmodule Norns.Connections.Catalog do
  @moduledoc """
  The connectors the Connections page offers. The first-party ones are
  listed here, so the directory reads the same whether or not a gateway is
  connected; a gateway can also declare connectors of its own at join
  (`Norns.Connections.Gateways`), which appear beside these.

  Each entry says what a person needs before they can connect it, and the
  fields the gateway will be handed: `secrets` are encrypted and write-only,
  `config` is plain, and `hints` may say what a config field takes.

  An entry may also carry `style`: how an answer on that service should
  read, where a chat message is the wrong shape (an email, a text). A
  subagent is told it with each message (`style/1`).
  """

  @entries [
    %{
      "name" => "slack",
      "title" => "Slack",
      "summary" => "Channels, mentions and DMs.",
      "needs" =>
        "A Slack app. Hosted: made from a manifest we give you. Own gateway: Socket Mode, a bot token (xoxb-) and an app token (xapp-).",
      "secrets" => ["bot_token", "app_token"],
      "config" => [],
      "listens" => "socket"
    },
    %{
      "name" => "email",
      "title" => "Email",
      "summary" => "An address of its own. Each email thread is a conversation.",
      "needs" => "Hosted: nothing, the address is made for you. Own gateway: a worker that sends and receives mail.",
      "secrets" => [],
      "config" => ["address", "allow", "style"],
      "hints" => %{
        "address" => "The part before the @. Left empty, it is made from the name.",
        "allow" => "Who may write to it: addresses, @domains, or * for anyone, separated by commas. Left empty, only the account's members.",
        "style" => "How its emails should read, in a sentence. Left empty: a greeting, short paragraphs and a brief closing."
      },
      "style" =>
        "Write your answer as an email: a greeting, the whole answer in short paragraphs, and a brief closing, signed with your name if you have one. Keep it as short as the matter allows, and don't end by offering more help.",
      "listens" => "webhook"
    },
    %{
      "name" => "telegram",
      "title" => "Telegram",
      "summary" => "Chats and groups with a bot.",
      "needs" => "A bot token from @BotFather.",
      "secrets" => ["bot_token"],
      "config" => [],
      "listens" => "webhook"
    },
    %{
      "name" => "sms",
      "title" => "SMS",
      "summary" => "Texts to a phone number.",
      "needs" => "A Twilio account and a number on it.",
      "secrets" => ["account_sid", "auth_token"],
      "config" => ["number"],
      "style" => "Write your answer as a text message: a sentence or two of plain text, with no formatting.",
      "listens" => "webhook"
    },
    %{
      "name" => "x-dm",
      "title" => "X DMs",
      "summary" => "Direct messages to an account.",
      "needs" => "An X developer app and the account's sign-in.",
      "secrets" => ["bearer_token", "access_token", "access_secret"],
      "config" => [],
      "listens" => "poll"
    },
    %{
      "name" => "signal",
      "title" => "Signal",
      "summary" => "Messages to a Signal number.",
      "needs" => "A number registered on a signal-cli REST host.",
      "secrets" => [],
      "config" => ["api_url", "number"],
      "listens" => "socket"
    }
  ]

  def first_party, do: @entries

  def get(name), do: Enum.find(@entries, &(&1["name"] == name))

  @doc """
  How an answer on `connection` should read, on one line, or nil when the
  service needs no telling (a chat). The connection's own `style` config
  comes before its connector's.
  """
  def style(%{connector: connector, config: config}) do
    own = with %{"style" => style} when is_binary(style) <- config, do: one_line(style), else: (_ -> "")
    if own == "", do: (get(connector) || %{})["style"], else: own
  end

  # A person types this one, and it is shown to the model inside brackets.
  defp one_line(text), do: text |> String.replace(~r/[\s\[\]]+/u, " ") |> String.trim()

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
