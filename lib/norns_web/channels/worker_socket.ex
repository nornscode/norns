defmodule NornsWeb.WorkerSocket do
  use Phoenix.Socket

  channel "worker:*", NornsWeb.WorkerChannel

  # A worker key carries its `ApiKey` into the channel, where join checks
  # the gard and capabilities against it; its agents are its gard's. An api
  # key (or an account key) carries nil and its agent scope: a worker joining
  # on it serves only agents that key covers.
  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    alias Norns.Accounts.ApiKey

    case Norns.Accounts.authenticate(token) do
      {:ok, account, %ApiKey{scope: %{"kind" => "worker"}} = key} ->
        {:ok, socket |> assign(:account_id, account.id) |> assign(:api_key, key) |> assign(:agents, :all)}

      # A creator key's Agents run on the account's shared workers; it
      # serves none itself.
      {:ok, _account, %ApiKey{scope: %{"agents" => "created"}}} ->
        :error

      {:ok, account, key} ->
        {:ok,
         socket
         |> assign(:account_id, account.id)
         |> assign(:api_key, nil)
         |> assign(:watch_key, key)
         |> assign(:agents, Norns.Accounts.agents_for(key))}

      _ ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "worker_socket:#{socket.assigns.account_id}"
end
