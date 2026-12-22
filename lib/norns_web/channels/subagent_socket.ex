defmodule NornsWeb.SubagentSocket do
  use Phoenix.Socket

  alias Norns.Accounts.ApiKey

  channel "agent:*", NornsWeb.SubagentChannel

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    # A legacy account key or an api key; a worker key has no business here.
    case Norns.Accounts.authenticate(token) do
      {:ok, account, key} ->
        socket =
          socket
          |> assign(:account_id, account.id)
          |> assign(:api_key, key)
          |> assign(:agents, Norns.Accounts.agents_for(key))
          |> assign(:creator, Norns.Accounts.creator_for(key))
          |> assign(:api_key_name, key_name(key))
          |> assign(:acts_for_people, ApiKey.acts_for_people?(key))

        # A creator key's Agents are counted again at each join, so a key
        # that has made none yet may connect, and one it makes later joins.
        cond do
          match?(%ApiKey{scope: %{"kind" => "worker"}}, key) -> :error
          socket.assigns.creator -> {:ok, socket}
          socket.assigns.agents == [] -> :error
          true -> {:ok, socket}
        end

      _ ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  defp key_name(%ApiKey{name: name}), do: name
  defp key_name(_legacy), do: "legacy"

  @impl true
  def id(socket), do: "agent_socket:#{socket.assigns.account_id}"
end
