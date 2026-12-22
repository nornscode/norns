defmodule Norns.CredentialsTest do
  use Norns.DataCase, async: true

  alias Norns.{Agents, Credentials}
  alias Norns.Subagents.ToolPolicy

  setup do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    {:ok, other} = Agents.create_agent(account.id, %{name: "other", slug: "other"})
    %{account: account, pls: pls, other: other}
  end

  defp create(account, attrs, secret \\ "s3cret") do
    Credentials.create_credential(Map.merge(%{"account_id" => account.id, "hosts" => ["api.example.com"]}, attrs), secret)
  end

  defp errors_on(changeset), do: Ecto.Changeset.traverse_errors(changeset, fn {msg, _} -> msg end)

  test "a credential needs hosts and a secret (or an OAuth provider), not both", %{account: a} do
    assert {:error, cs} = create(a, %{"name" => "x", "hosts" => []})
    assert %{hosts: [_]} = errors_on(cs)
    assert {:error, cs} = create(a, %{"name" => "x"}, nil)
    assert %{secret: [_]} = errors_on(cs)
    assert {:error, cs} = create(a, %{"name" => "x", "oauth_provider" => "google"})
    assert %{secret: [_]} = errors_on(cs)
    assert {:error, cs} = create(a, %{"name" => "x", "hosts" => ["https://api.example.com/v1"]})
    assert %{hosts: [_]} = errors_on(cs)
    assert {:ok, c} = create(a, %{"name" => "x", "hosts" => ["API.Example.com "]})
    assert c.hosts == ["api.example.com"]
    refute c.secret =~ "s3cret"
  end

  test "stand-ins only for the credentials the task's Agent may use", ctx do
    {:ok, _} = create(ctx.account, %{"name" => "mine", "agent_id" => ctx.pls.id})
    {:ok, _} = create(ctx.account, %{"name" => "theirs", "agent_id" => ctx.other.id})
    {:ok, _} = create(ctx.account, %{"name" => "shared", "shared_with" => [ctx.pls.id]})
    {:ok, _} = create(ctx.account, %{"name" => "everyone", "every_agent" => true})
    {:ok, _} = create(ctx.account, %{"name" => "nobody"})

    stand_ins =
      Credentials.stand_ins(ctx.account.id, ctx.pls.id, ["mine", "theirs", "shared", "everyone", "nobody", "missing"], %{
        run_id: 1,
        task_id: "t"
      })

    assert Map.keys(stand_ins) |> Enum.sort() == ["everyone", "mine", "shared"]
    assert Enum.all?(Map.values(stand_ins), &String.starts_with?(&1, "nst_"))
    refute Enum.any?(Map.values(stand_ins), &(&1 =~ "s3cret"))
  end

  test "resolve checks the host on every call", ctx do
    {:ok, _} = create(ctx.account, %{"name" => "gh", "agent_id" => ctx.pls.id, "hosts" => ["api.github.com"]})
    %{"gh" => token} = Credentials.stand_ins(ctx.account.id, ctx.pls.id, ["gh"], %{run_id: 1, task_id: "t"})

    assert {:ok, "s3cret", _, %{"t" => "t"}} = Credentials.resolve(token, "api.github.com")
    assert {:error, :host_not_allowed, _} = Credentials.resolve(token, "github.com")
    assert {:error, :invalid, _} = Credentials.resolve("nst_nope", "api.github.com")
  end

  test "find_stand_ins picks every stand-in out of a value" do
    assert Credentials.find_stand_ins("Bearer nst_abc.def-_1 and nst_x") == ["nst_abc.def-_1", "nst_x"]
    assert Credentials.find_stand_ins("Bearer ghp_real") == []
  end

  test "the tool policy reads credentials from model_config" do
    assert ToolPolicy.from_config(%{"tools" => %{"credentials" => ["github"]}}).credentials == ["github"]
    assert ToolPolicy.from_config(%{}).credentials == []
  end

  test "users lists the live subagents that name each credential", ctx do
    create_subagent(ctx.account, %{name: "coder", model_config: %{"tools" => %{"credentials" => ["github"]}}})
    create_subagent(ctx.account, %{name: "plain"})
    assert %{"github" => [{"coder", _agent_id}]} = Credentials.users(ctx.account.id)
  end
end
