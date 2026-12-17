defmodule Norns.Subagents.ToolPolicyTest do
  use ExUnit.Case, async: true

  alias Norns.Subagents.ToolPolicy
  alias Norns.Tools.Tool

  describe "from_config/1" do
    test "defaults to open" do
      policy = ToolPolicy.from_config(%{})

      assert policy.mode == :open
      assert policy.allowed_tools == []
    end

    test "shared_workers forces allowlist mode, keeping named tools, packs and built-ins" do
      assert ToolPolicy.from_config(%{}, shared_workers: true).mode == :allowlist
      assert ToolPolicy.from_config(%{"tools" => %{"mode" => "open"}}, shared_workers: true).mode == :allowlist

      policy =
        ToolPolicy.from_config(
          %{"tools" => %{"packs" => ["google"], "allowed_tools" => ["now"], "builtins" => ["wait"]}},
          shared_workers: true
        )

      assert policy.mode == :allowlist
      assert policy.packs == ["google"]
      assert policy.allowed_tools == ["now"]
      assert policy.builtins == ["wait"]
      assert ToolPolicy.authorize(policy, "gmail_search", "google") == :ok
      assert ToolPolicy.authorize(policy, "now") == :ok
      assert ToolPolicy.authorize(policy, "web_fetch", "web") == {:error, "not_allowlisted"}

      assert ToolPolicy.from_config(%{}, shared_workers: false).mode == :open
    end

    test "reads an allowlist when configured" do
      policy =
        ToolPolicy.from_config(%{
          "tools" => %{"mode" => "allowlist", "allowed_tools" => ["post_to_slack"]}
        })

      assert policy.mode == :allowlist
      assert policy.allowed_tools == ["post_to_slack"]
    end

    test "junk config falls back to the permissive default" do
      for junk <- [nil, "allowlist", 42, ["post_to_slack"]] do
        policy = ToolPolicy.from_config(%{"tools" => junk})
        assert policy.mode == :open
      end

      policy = ToolPolicy.from_config(%{"tools" => %{"mode" => "nonsense"}})
      assert policy.mode == :open
    end

    test "non-string entries are dropped from the allowlist" do
      policy =
        ToolPolicy.from_config(%{
          "tools" => %{"mode" => "allowlist", "allowed_tools" => ["ok", 7, nil, %{}]}
        })

      assert policy.allowed_tools == ["ok"]
    end
  end

  describe "from_config/1 builtins" do
    test "absent offers every built-in" do
      assert ToolPolicy.from_config(%{"tools" => %{}}).builtins == :all
      assert ToolPolicy.from_config(%{}).builtins == :all
    end

    test "a list names the built-ins offered, dropping unknown names" do
      policy = ToolPolicy.from_config(%{"tools" => %{"builtins" => ["inspect_run", "list_runs", "post_to_slack", 3]}})
      assert policy.builtins == ["inspect_run"]
    end

    test "an empty list withholds all of them" do
      assert ToolPolicy.from_config(%{"tools" => %{"builtins" => []}}).builtins == []
    end

    test "a non-list falls back to all" do
      assert ToolPolicy.from_config(%{"tools" => %{"builtins" => "none"}}).builtins == :all
    end
  end

  describe "authorize/2" do
    test "open mode allows anything" do
      assert ToolPolicy.authorize(%ToolPolicy{}, "anything") == :ok
    end

    test "allowlist mode allows only named tools" do
      policy = %ToolPolicy{mode: :allowlist, allowed_tools: ["post_to_slack"]}

      assert ToolPolicy.authorize(policy, "post_to_slack") == :ok
      assert ToolPolicy.authorize(policy, "delete_record") == {:error, "not_allowlisted"}
    end

    test "an empty allowlist denies every worker tool" do
      policy = %ToolPolicy{mode: :allowlist, allowed_tools: []}
      assert ToolPolicy.authorize(policy, "anything") == {:error, "not_allowlisted"}
    end

    test "built-ins answer to builtins, not the allowlist" do
      policy = %ToolPolicy{mode: :allowlist, allowed_tools: ["wait"], builtins: ["ask_human"]}

      assert ToolPolicy.authorize(policy, "ask_human") == :ok
      # Naming a built-in in allowed_tools does not grant it.
      assert ToolPolicy.authorize(policy, "wait") == {:error, "builtin_withheld"}
    end

    test "ask_agent is opt-in: leaving builtins out does not offer it" do
      open = %ToolPolicy{}
      assert ToolPolicy.authorize(open, "ask_agent") == {:error, "builtin_withheld"}
      assert ToolPolicy.authorize(open, "launch_agent") == :ok
      refute "ask_agent" in Enum.map(ToolPolicy.filter(open, Norns.Tools.Builtins.all()), & &1.name)

      named = %ToolPolicy{builtins: ["ask_agent"]}
      assert ToolPolicy.authorize(named, "ask_agent") == :ok
      assert ["ask_agent"] == Enum.map(ToolPolicy.filter(named, Norns.Tools.Builtins.all()), & &1.name)
    end

    test "every built-in can be withheld, inspect_run and history included" do
      policy = %ToolPolicy{builtins: []}

      for name <- Norns.Tools.Builtins.names() do
        assert ToolPolicy.authorize(policy, name) == {:error, "builtin_withheld"}
      end

      # Withholding built-ins leaves an open policy open for everything else.
      assert ToolPolicy.authorize(policy, "post_to_slack") == :ok
    end
  end

  describe "filter/2" do
    defp tool(name), do: %Tool{name: name, description: "", input_schema: %{}}

    test "open mode passes the list through untouched" do
      tools = [tool("a"), tool("b")]
      assert ToolPolicy.filter(%ToolPolicy{}, tools) == tools
    end

    test "allowlist mode keeps only allowed tools, for structs and map defs alike" do
      policy = %ToolPolicy{mode: :allowlist, allowed_tools: ["a"]}
      tools = [tool("a"), tool("b"), %{"name" => "a"}, %{"name" => "c"}]

      assert ToolPolicy.filter(policy, tools) == [tool("a"), %{"name" => "a"}]
    end

    test "builtins filters built-ins even in open mode" do
      policy = %ToolPolicy{builtins: ["wait"]}
      tools = Norns.Tools.Builtins.all() ++ [tool("a")]

      assert Enum.map(ToolPolicy.filter(policy, tools), & &1.name) == ["wait", "a"]
    end
  end

  describe "packs" do
    test "from_config reads packs, dropping non-strings" do
      policy = ToolPolicy.from_config(%{"tools" => %{"mode" => "allowlist", "packs" => ["coding", 3]}})
      assert policy.packs == ["coding"]
      assert ToolPolicy.from_config(%{}).packs == []
    end

    test "an allowlist allows a tool by its pack as well as by name" do
      policy = %ToolPolicy{mode: :allowlist, allowed_tools: ["send_signal"], packs: ["coding"]}

      assert ToolPolicy.authorize(policy, "provision_environment", "coding") == :ok
      assert ToolPolicy.authorize(policy, "send_signal") == :ok
      assert ToolPolicy.authorize(policy, "send_signal", "messaging") == :ok
      assert ToolPolicy.authorize(policy, "delete_record", "admin") == {:error, "not_allowlisted"}
      assert ToolPolicy.authorize(policy, "delete_record") == {:error, "not_allowlisted"}
    end

    test "filter keeps a pack's tools" do
      policy = %ToolPolicy{mode: :allowlist, packs: ["coding"]}

      tools = [
        %Tool{name: "provision_environment", description: "", input_schema: %{}, pack: "coding"},
        %Tool{name: "post_to_slack", description: "", input_schema: %{}, pack: "slack"},
        %Tool{name: "loose", description: "", input_schema: %{}},
        %{"name" => "map_shaped", "pack" => "coding"}
      ]

      kept = ToolPolicy.filter(policy, tools) |> Enum.map(&(Map.get(&1, :name) || &1["name"]))
      assert "provision_environment" in kept
      assert "map_shaped" in kept
      refute "post_to_slack" in kept
      refute "loose" in kept
    end

    test "uses_packs? only for an allowlist that names a pack" do
      assert ToolPolicy.uses_packs?(%ToolPolicy{mode: :allowlist, packs: ["coding"]})
      refute ToolPolicy.uses_packs?(%ToolPolicy{mode: :allowlist, packs: []})
      refute ToolPolicy.uses_packs?(%ToolPolicy{mode: :open, packs: ["coding"]})
    end
  end

  describe "on-demand loading" do
    test "load and always_loaded parse, defaulting to loading everything" do
      assert %ToolPolicy{load: :all, always_loaded: []} = ToolPolicy.from_config(%{})

      assert %ToolPolicy{load: :on_demand, always_loaded: ["now", "mail"]} =
               ToolPolicy.from_config(%{"tools" => %{"load" => "on_demand", "always_loaded" => ["now", "mail", 3]}})

      assert %ToolPolicy{load: :all} = ToolPolicy.from_config(%{"tools" => %{"load" => "lazy"}})
    end
  end

  describe "settings" do
    test "are kept per pack, and only object values count" do
      policy =
        ToolPolicy.from_config(%{
          "tools" => %{"settings" => %{"github" => %{"repos" => ["nornscode/*"]}, "linear" => "teams", "web" => []}}
        })

      assert policy.settings == %{"github" => %{"repos" => ["nornscode/*"]}}
      assert ToolPolicy.settings_for(policy, "github") == %{"repos" => ["nornscode/*"]}
      assert ToolPolicy.settings_for(policy, "linear") == %{}
      assert ToolPolicy.settings_for(policy, nil) == %{}
      assert ToolPolicy.from_config(%{}).settings == %{}
    end

    test "allow no tools by themselves" do
      policy = ToolPolicy.from_config(%{"tools" => %{"mode" => "allowlist", "settings" => %{"github" => %{}}}})
      assert {:error, "not_allowlisted"} = ToolPolicy.authorize(policy, "github_prs", "github")
    end
  end
end
