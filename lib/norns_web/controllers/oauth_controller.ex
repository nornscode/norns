defmodule NornsWeb.OAuthController do
  @moduledoc """
  The browser half of personal sign-ins (`Norns.OAuth`). Public: the short
  link's code is the credential.

    * `GET /s/:code` — says whose account this connects, to which Agent,
      with a button on to the provider. Chat apps fetch it for previews,
      so it does not use the link up.
    * `GET /s/:code/go` — uses the link up and redirects to the provider's
      consent page.
    * `GET /oauth/callback` — the provider's redirect: keeps the tokens and
      answers the run parked waiting for them.
  """

  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  require Logger

  alias Norns.OAuth

  plug(:put_view, html: NornsWeb.OAuthHTML)
  plug(:put_layout, false)

  def start(conn, %{"code" => code}) do
    case OAuth.verify_link(code) do
      {:ok, link, provider, agent} ->
        render(conn, :start,
          page_title: "Connect #{OAuth.label(provider)}",
          provider: OAuth.label(provider),
          person: link["n"] || link["i"],
          person_id: link["i"],
          agent: agent.name,
          scopes: provider.scopes || [],
          go: "/s/#{code}/go"
        )

      {:error, reason} ->
        failed(conn, link_error(reason))
    end
  end

  def go(conn, %{"code" => code}) do
    case OAuth.claim_link(code) do
      {:ok, link, provider, _agent} ->
        redirect(conn, external: OAuth.authorize_url(link, provider))

      {:error, reason} ->
        failed(conn, link_error(reason))
    end
  end

  def callback(conn, %{"state" => state, "code" => code}) do
    case OAuth.complete(state, code) do
      {:ok, grant, link} ->
        label = OAuth.label(grant.provider)
        who = grant.person_name || grant.person_id
        as = if grant.identity, do: " as #{grant.identity}", else: ""

        resume(
          link,
          grant.provider.name,
          "#{who} connected #{label}#{as}. Call the tool again to continue."
        )

        render(conn, :done,
          page_title: "#{label} connected",
          provider: label,
          person: who,
          identity: grant.identity,
          agent: grant.agent.name
        )

      {:error, reason} when reason in [:invalid, :expired] ->
        failed(conn, link_error(reason))

      {:error, reason} ->
        Logger.warning("OAuth callback failed: #{inspect(reason)}")

        failed(
          conn,
          "The sign-in didn't complete: #{reason}. Ask the agent for a new link and try again."
        )
    end
  end

  # The person said no at the provider, or the provider failed.
  def callback(conn, %{"state" => state, "error" => error}) do
    with {:ok, link} <-
           Phoenix.Token.verify(NornsWeb.Endpoint, "oauth state", state, max_age: 15 * 60),
         %{} = provider <- Norns.Repo.get(Norns.OAuth.Provider, link["p"]) do
      resume(
        link,
        provider.name,
        "#{link["n"] || link["i"]} didn't connect #{OAuth.label(provider)} (#{error})."
      )
    end

    failed(conn, "The sign-in was cancelled (#{error}). Nothing was connected.")
  end

  def callback(conn, _params), do: failed(conn, "This sign-in link is not valid.")

  defp resume(%{"r" => run_id, "a" => account_id}, provider_name, text) when is_integer(run_id) do
    case Norns.Runs.get_run(run_id) do
      %{account_id: ^account_id, status: "waiting"} = run ->
        Norns.Subagents.Registry.credential_connected(account_id, run, provider_name, text)

      _ ->
        :ok
    end
  end

  defp resume(_link, _provider, _text), do: :ok

  defp failed(conn, message) do
    conn
    |> put_status(400)
    |> render(:failed, page_title: "Sign-in", message: message)
  end

  defp link_error(:expired), do: "This sign-in link has expired. Ask the agent for a new one."
  defp link_error(:used), do: "This sign-in link was already used. Ask the agent for a new one."
  defp link_error(_), do: "This sign-in link is not valid. Ask the agent for a new one."
end
