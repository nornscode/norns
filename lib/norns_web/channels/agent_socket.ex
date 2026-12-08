defmodule NornsWeb.AgentSocket do
  use Phoenix.Socket

  channel "agent:*", NornsWeb.AgentChannel

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    # A legacy tenant key or an api key; a worker key has no business here.
    case Norns.Tenants.authenticate(token) do
      {:ok, tenant, key} ->
        case Norns.Tenants.realms_for(key) do
          [] -> :error
          realms -> {:ok, socket |> assign(:tenant_id, tenant.id) |> assign(:realms, realms)}
        end

      _ ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "agent_socket:#{socket.assigns.tenant_id}"
end
