defmodule Norns.Subagents.CallerPolicyTest do
  use ExUnit.Case, async: true

  alias Norns.Subagents.CallerPolicy

  @owner %{"kind" => "person", "id" => "slack-acme:U1", "shared" => false}
  @owner_in_channel %{@owner | "shared" => true}
  @colleague %{"kind" => "person", "id" => "slack-acme:U2", "shared" => false}
  @trigger %{"kind" => "trigger", "id" => "trigger:4"}

  defp policy(rules, owners \\ ["person:slack-acme:U1"]) do
    CallerPolicy.from_config(%{"tools" => %{"owners" => owners, "caller_rules" => rules}})
  end

  @personal [
    %{
      "tools" => ["gmail_*", "calendar_read"],
      "callers" => ["owner", "trigger"],
      "shared" => false
    }
  ]

  test "personal tools: the owner in a DM and the owner's triggers only" do
    p = policy(@personal)

    assert CallerPolicy.authorize(p, @owner, "gmail_send") == :ok
    assert CallerPolicy.authorize(p, @trigger, "calendar_read") == :ok
    assert CallerPolicy.authorize(p, @colleague, "gmail_send") == {:error, "caller_not_allowed"}

    assert CallerPolicy.authorize(p, @owner_in_channel, "gmail_read") ==
             {:error, "shared_channel"}

    # Tools no rule names are untouched.
    assert CallerPolicy.authorize(p, @colleague, "web_search") == :ok
    assert CallerPolicy.authorize(p, @owner_in_channel, "calendar_write") == :ok
  end

  test "a sub-agent working for a colleague is held to the colleague's rules" do
    p = policy(@personal)
    launched = %{"kind" => "agent", "id" => "subagent:9", "for" => @colleague}
    assert CallerPolicy.authorize(p, launched, "gmail_send") == {:error, "caller_not_allowed"}
    assert CallerPolicy.authorize(p, %{launched | "for" => @owner}, "gmail_send") == :ok
  end

  test "exact callers and kinds" do
    p = policy([%{"tools" => ["*"], "callers" => ["api:pls-web", "agent"]}], [])
    assert CallerPolicy.authorize(p, %{"kind" => "api", "id" => "pls-web"}, "x") == :ok

    assert CallerPolicy.authorize(p, %{"kind" => "api", "id" => "other"}, "x") ==
             {:error, "caller_not_allowed"}

    assert CallerPolicy.authorize(p, %{"kind" => "agent", "id" => "subagent:1"}, "x") == :ok
  end

  test "a run with no caller gets no tool a callers rule guards" do
    p = policy(@personal)
    assert CallerPolicy.authorize(p, %{}, "gmail_send") == {:error, "caller_not_allowed"}
    assert CallerPolicy.authorize(p, nil, "web_search") == :ok
  end

  test "malformed rules never widen" do
    p =
      policy([
        %{"tools" => ["gmail_*"], "callers" => "owner"},
        %{"tools" => ["cal"], "shared" => "no"},
        %{"nope" => 1}
      ])

    assert CallerPolicy.authorize(p, @owner, "gmail_send") == {:error, "caller_not_allowed"}
    assert CallerPolicy.authorize(p, @owner_in_channel, "cal") == {:error, "shared_channel"}
    assert length(p.rules) == 2
  end

  test "filter drops what authorize refuses" do
    tools = [%{name: "gmail_send"}, %{"name" => "web_search"}]

    assert CallerPolicy.filter(policy(@personal), @colleague, tools) == [
             %{"name" => "web_search"}
           ]

    assert CallerPolicy.filter(policy(@personal), @owner, tools) == tools
  end

  test "no config, no rules" do
    assert CallerPolicy.from_config(%{}) == %CallerPolicy{}
    refute CallerPolicy.active?(CallerPolicy.from_config(nil))
  end
end
