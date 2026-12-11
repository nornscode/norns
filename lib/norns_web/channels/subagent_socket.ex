defmodule NornsWeb.SubagentSocket do
  use Phoenix.Socket

  channel "agent:*", NornsWeb.SubagentChannel

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    # A legacy account key or an api key; a worker key has no business here.
    case Norns.Accounts.authenticate(token) do
      {:ok, account, key} ->
        case Norns.Accounts.agents_for(key) do
          [] -> :error
          agents -> {:ok, socket |> assign(:account_id, account.id) |> assign(:agents, agents)}
        end

      _ ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "agent_socket:#{socket.assigns.account_id}"
end
