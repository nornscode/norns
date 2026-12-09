defmodule NornsWeb.WorkerSocket do
  use Phoenix.Socket

  channel "worker:*", NornsWeb.WorkerChannel

  # A worker key carries its `ApiKey` into the channel, where join checks
  # the gard and capabilities against it; its realms are its gard's. An api
  # key (or a tenant key) carries nil and its realm scope: a worker joining
  # on it serves only realms that key covers.
  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    alias Norns.Tenants.ApiKey

    case Norns.Tenants.authenticate(token) do
      {:ok, tenant, %ApiKey{scope: %{"kind" => "worker"}} = key} ->
        {:ok, socket |> assign(:tenant_id, tenant.id) |> assign(:api_key, key) |> assign(:realms, :all)}

      {:ok, tenant, key} ->
        {:ok,
         socket
         |> assign(:tenant_id, tenant.id)
         |> assign(:api_key, nil)
         |> assign(:watch_key, key)
         |> assign(:realms, Norns.Tenants.realms_for(key))}

      _ ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "worker_socket:#{socket.assigns.tenant_id}"
end
