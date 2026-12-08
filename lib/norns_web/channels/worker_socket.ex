defmodule NornsWeb.WorkerSocket do
  use Phoenix.Socket

  channel "worker:*", NornsWeb.WorkerChannel

  # A worker key carries its `ApiKey` into the channel, where join checks
  # the gard and capabilities against it. A tenant key, or an api key over
  # all realms, carries nil and joins as it always has. An api key over
  # some realms is turned away: workers are tenant-wide, and one would
  # serve tools to agents of realms the key cannot see.
  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    alias Norns.Tenants.ApiKey

    case Norns.Tenants.authenticate(token) do
      {:ok, tenant, %ApiKey{scope: %{"kind" => "worker"}} = key} ->
        {:ok, socket |> assign(:tenant_id, tenant.id) |> assign(:api_key, key)}

      {:ok, tenant, key} ->
        if Norns.Tenants.realms_for(key) == :all,
          do: {:ok, socket |> assign(:tenant_id, tenant.id) |> assign(:api_key, nil)},
          else: :error

      _ ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "worker_socket:#{socket.assigns.tenant_id}"
end
