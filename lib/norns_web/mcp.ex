defmodule NornsWeb.MCP do
  @moduledoc """
  A remote MCP server (Streamable HTTP, JSON responses, stateless) at
  `/mcp`, so an MCP client such as Claude Code or Claude Desktop can work a
  Norns account: read Agents, subagents, runs and costs, send messages,
  answer waiting runs, record outcomes, pause, cancel and archive.

  It is a thin adapter over the REST API. Every tool is a controller action
  (`NornsWeb.MCP.Tools`), run in-process with the caller's account and
  agent scope, so a tool can do no more than the same key can through
  `/api/v2`.

  ## Auth

  `Authorization: Bearer <api key>`, the same keys as the REST API (a worker
  key is refused). A host that issues its own tokens (OAuth, for clients
  such as claude.ai that need it) sets

      config :norns, NornsWeb.MCP,
        authenticate: {MyApp.MCPAuth, :authenticate},
        resource_metadata_url: "https://example.com/.well-known/oauth-protected-resource"

  `authenticate/1` takes the bearer token and answers
  `{:ok, %{account: account, agents: :all | [agent_id], key_name: name}}`
  or `:error`. `resource_metadata_url`, when set, goes in the 401's
  `WWW-Authenticate` header so a client can discover the authorization
  server.
  """

  import Plug.Conn

  alias NornsWeb.MCP.Tools

  @behaviour Plug

  @protocol_versions ["2025-11-25", "2025-06-18", "2025-03-26"]
  @latest hd(@protocol_versions)

  @instructions """
  Norns runs persistent agents. An Agent (e.g. pls, GoodHype) is what a person talks to; it is made of \
  subagents (a prompt, a model, tools), and every piece of work is a run with a durable event log. \
  Start with list_agents, then get_agent. To see what happened, list_runs then get_run_summary. \
  send_message starts a run and returns at once; poll get_run for its result. \
  To build an Agent: create_agent, then push_agent_definition with its subagents (tools by name or pack from \
  list_tools), then wire it with create_connection + create_route, create_trigger or create_hook. \
  Secrets (bot tokens, credentials) are never passed here: give the person the dashboard link a result returns. \
  Tools marked destructive stop, delete or archive things: confirm with the user first.
  """

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "POST"} = conn, _opts) do
    case authenticate(conn) do
      {:ok, caller} -> handle_body(conn, caller)
      :error -> unauthorized(conn)
    end
  end

  # No server-initiated stream and no sessions to end.
  def call(conn, _opts) do
    conn
    |> put_resp_header("allow", "POST")
    |> send_json(405, %{error: "method not allowed: POST JSON-RPC messages to this URL"})
    |> halt()
  end

  ## Auth

  defp authenticate(conn) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization") do
      {mod, fun} = Keyword.get(config(), :authenticate, {__MODULE__, :authenticate_api_key})
      apply(mod, fun, [String.trim(token)])
    else
      _ -> :error
    end
  end

  @doc "The default authenticator: an api key of `Norns.Accounts` (a worker key is refused)."
  def authenticate_api_key(token) do
    case Norns.Accounts.authenticate(token) do
      {:ok, _account, %Norns.Accounts.ApiKey{scope: %{"kind" => "worker"}}} ->
        :error

      {:ok, account, key} ->
        {:ok,
         %{
           account: account,
           agents: Norns.Accounts.agents_for(key),
           key_name: key_name(key),
           creator: Norns.Accounts.creator_for(key)
         }}

      _ ->
        :error
    end
  end

  defp key_name(%Norns.Accounts.ApiKey{name: name}), do: name
  defp key_name(_legacy), do: "legacy"

  defp unauthorized(conn) do
    challenge =
      case Keyword.get(config(), :resource_metadata_url) do
        nil -> ~s(Bearer realm="norns")
        url -> ~s(Bearer realm="norns", resource_metadata="#{url}")
      end

    conn
    |> put_resp_header("www-authenticate", challenge)
    |> send_json(401, %{error: "unauthorized"})
    |> halt()
  end

  defp config, do: Application.get_env(:norns, __MODULE__, [])

  ## JSON-RPC

  defp handle_body(conn, caller) do
    case conn.body_params do
      # Plug.Parsers puts a top-level JSON array under "_json": a batch
      # (2025-03-26 clients).
      %{"_json" => batch} when is_list(batch) ->
        case batch |> Enum.map(&handle_message(&1, caller)) |> Enum.reject(&is_nil/1) do
          [] -> conn |> send_resp(202, "") |> halt()
          replies -> conn |> send_json(200, replies) |> halt()
        end

      %{"jsonrpc" => _} = message ->
        case handle_message(message, caller) do
          nil -> conn |> send_resp(202, "") |> halt()
          reply -> conn |> send_json(200, reply) |> halt()
        end

      _ ->
        conn |> send_json(400, error_reply(nil, -32_700, "expected a JSON-RPC message")) |> halt()
    end
  end

  @doc false
  # A notification or a response from the client: nothing to answer.
  def handle_message(%{"method" => _} = message, _caller) when not is_map_key(message, "id"), do: nil
  def handle_message(%{"result" => _}, _caller), do: nil
  def handle_message(%{"error" => _}, _caller), do: nil

  def handle_message(%{"id" => id, "method" => method} = message, caller) do
    params = Map.get(message, "params") || %{}

    case dispatch(method, params, caller) do
      {:ok, result} -> %{jsonrpc: "2.0", id: id, result: result}
      {:error, code, text} -> error_reply(id, code, text)
    end
  end

  def handle_message(message, _caller), do: error_reply(Map.get(message, "id"), -32_600, "invalid request")

  defp dispatch("initialize", params, _caller) do
    requested = Map.get(params, "protocolVersion")
    version = if requested in @protocol_versions, do: requested, else: @latest

    {:ok,
     %{
       protocolVersion: version,
       capabilities: %{tools: %{listChanged: false}},
       serverInfo: %{name: "norns", title: "Norns", version: version()},
       instructions: @instructions
     }}
  end

  defp dispatch("ping", _params, _caller), do: {:ok, %{}}

  defp dispatch("tools/list", _params, _caller) do
    {:ok, %{tools: Enum.map(Tools.all(), &Tools.describe/1)}}
  end

  defp dispatch("tools/call", %{"name" => name} = params, caller) do
    case Tools.get(name) do
      nil -> {:error, -32_602, "unknown tool: #{name}"}
      tool -> {:ok, call_tool(tool, Map.get(params, "arguments") || %{}, caller)}
    end
  end

  defp dispatch("tools/call", _params, _caller), do: {:error, -32_602, "tools/call needs a name"}
  defp dispatch(method, _params, _caller), do: {:error, -32_601, "method not found: #{method}"}

  defp error_reply(id, code, message), do: %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}

  defp version do
    case :application.get_key(:norns, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      _ -> "0.0.0"
    end
  end

  ## Tools

  @doc false
  def call_tool(%{admin: true} = tool, args, %{agents: agents} = caller) when agents != :all do
    # A creator key may make Agents and change its own (`creator: true`
    # tools); the controller holds it to those.
    if tool[:creator] == true and is_map(caller[:creator]) do
      call_tool(Map.delete(tool, :admin), args, caller)
    else
      tool_error("this needs a key over every Agent; this one is limited to some")
    end
  end

  def call_tool(tool, args, caller) when is_map(args) do
    {controller, action, path_keys} = tool.route

    args =
      tool
      |> Map.get(:defaults, %{})
      |> Map.merge(args)
      |> Map.merge(Map.get(tool, :force, %{}))
      |> shape(tool[:shape])

    # A path param is a URL segment: a string. `{arg, param}` renames.
    path_keys = Enum.map(path_keys, &path_key/1)
    path_params = Map.new(path_keys, fn {arg, param} -> {param, stringify(Map.get(args, arg))} end)
    rest = Map.drop(args, Enum.map(path_keys, &elem(&1, 0)))
    missing = for {arg, param} <- path_keys, path_params[param] in [nil, ""], do: arg

    if missing != [] do
      tool_error("missing argument: #{Enum.join(missing, ", ")}")
    else
      {slice, rest} = if tool[:slice], do: Map.split(rest, ["from_seq", "limit"]), else: {nil, rest}
      rest = if tool.method == :get, do: Map.new(rest, fn {k, v} -> {k, stringify(v)} end), else: rest

      conn = run_action(controller, action, tool.method, path_params, rest, caller)
      result(conn, slice, tool[:link])
    end
  end

  def call_tool(_tool, _args, _caller), do: tool_error("arguments must be an object")

  # create_api_key takes `agents`; the API takes a scope.
  defp shape(args, :api_key) do
    {agents, args} = Map.pop(args, "agents", [])
    Map.put(args, "scope", %{"kind" => "api", "agents" => agents})
  end

  defp shape(args, _), do: args

  defp path_key({arg, param}), do: {arg, param}
  defp path_key(key), do: {key, key}

  defp run_action(controller, action, method, path_params, params, caller) do
    method = method |> Atom.to_string() |> String.upcase()

    %Plug.Conn{}
    |> Plug.Adapters.Test.Conn.conn(method, "/mcp", nil)
    |> Map.merge(%{path_params: path_params, params: Map.merge(params, path_params), body_params: params, query_params: %{}})
    |> put_private(:phoenix_endpoint, NornsWeb.Endpoint)
    |> put_private(:phoenix_router, NornsWeb.Router)
    |> assign(:current_account, caller.account)
    |> assign(:agents, caller.agents)
    |> assign(:api_key_name, caller.key_name)
    |> assign(:creator, Map.get(caller, :creator))
    |> controller.call(controller.init(action))
  rescue
    error ->
      require Logger
      Logger.error("MCP tool #{inspect(controller)}.#{action} raised: " <> Exception.format(:error, error, __STACKTRACE__))
      {:raised, Exception.message(error)}
  end

  defp result({:raised, message}, _slice, _link), do: tool_error("the call failed: #{message}")

  defp result(%Plug.Conn{status: status, resp_body: body}, slice, link) do
    decoded =
      case body do
        empty when empty in [nil, ""] -> %{status: "ok"}
        body -> Jason.decode!(IO.iodata_to_binary(body))
      end

    decoded = decoded |> apply_slice(slice) |> add_links(link, status)
    structured = if is_map(decoded), do: decoded, else: %{data: decoded}

    %{
      content: [%{type: "text", text: Jason.encode!(structured)}],
      structuredContent: structured,
      isError: status >= 400
    }
  end

  # Where on the dashboard the person finishes what MCP won't carry
  # (secrets), and full URLs for webhooks.
  defp add_links(decoded, _link, status) when status >= 400, do: decoded

  defp add_links(%{"data" => %{"id" => id} = data} = decoded, :connection, _status) do
    missing = if data["secrets_set"] == [], do: " Paste its secrets there: none are set yet.", else: ""

    Map.merge(decoded, %{
      "set_secrets_at" => dashboard_url("/connections/#{id}"),
      "next" => "Ask the person to open set_secrets_at and paste the connector's secrets." <> missing
    })
  end

  defp add_links(decoded, :credentials, _status), do: Map.put(decoded, "add_credentials_at", dashboard_url("/credentials"))

  defp add_links(%{"data" => hooks} = decoded, :hooks, _status) when is_list(hooks),
    do: Map.put(decoded, "data", Enum.map(hooks, &hook_url/1))

  defp add_links(%{"data" => %{} = hook} = decoded, :hooks, _status), do: Map.put(decoded, "data", hook_url(hook))
  defp add_links(decoded, _link, _status), do: decoded

  defp hook_url(%{"path" => path} = hook), do: Map.put(hook, "url", dashboard_url(path))
  defp hook_url(hook), do: hook

  defp dashboard_url(path), do: NornsWeb.Endpoint.url() <> path

  # get_run_events: a window of the log, and where the next one starts.
  defp apply_slice(%{"data" => events} = decoded, %{} = slice) when is_list(events), do: slice_events(decoded, events, slice)

  defp apply_slice(decoded, _slice), do: decoded

  defp slice_events(decoded, events, slice) do
    from = to_int(Map.get(slice, "from_seq"), 0)
    limit = slice |> Map.get("limit") |> to_int(50) |> min(200) |> max(1)
    {page, more} = events |> Enum.filter(&((&1["sequence"] || 0) >= from)) |> Enum.split(limit)

    decoded
    |> Map.put("data", page)
    |> Map.put("total", length(events))
    |> Map.put("next_from_seq", next_sequence(more))
  end

  defp next_sequence([next | _]), do: next["sequence"]
  defp next_sequence([]), do: nil

  defp to_int(n, _default) when is_integer(n), do: n

  defp to_int(n, default) when is_binary(n) do
    case Integer.parse(n) do
      {i, ""} -> i
      _ -> default
    end
  end

  defp to_int(_, default), do: default

  defp tool_error(message) do
    %{content: [%{type: "text", text: message}], isError: true}
  end

  defp stringify(nil), do: nil
  defp stringify(v) when is_binary(v), do: v
  defp stringify(v) when is_integer(v) or is_float(v) or is_boolean(v), do: to_string(v)
  defp stringify(v), do: v

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
