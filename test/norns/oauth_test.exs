defmodule Norns.OAuthTest do
  use Norns.DataCase, async: false

  alias Norns.OAuth
  alias Norns.OAuth.Grant

  setup do
    Norns.OAuthStub.install()
    account = create_account()
    agent = Norns.Agents.default_agent!(account.id)

    {:ok, provider} =
      OAuth.create_provider(
        %{
          account_id: account.id,
          name: "google",
          preset: "google",
          client_id: "cid",
          token_url: "http://localhost/token",
          userinfo_url: "http://localhost/userinfo"
        },
        "shh"
      )

    %{account: account, agent: agent, provider: provider}
  end

  defp sign_in(ctx, person \\ %{"id" => "slack-acme:U1", "name" => "Dana"}) do
    "https://norns.test/s/" <> token =
      OAuth.sign_in_link(ctx.account.id, ctx.agent.id, ctx.provider, person, nil)

    {:ok, link, provider, _agent} = OAuth.verify_link(token)
    url = OAuth.authorize_url(link, provider)
    state = url |> URI.parse() |> Map.get(:query) |> URI.decode_query() |> Map.fetch!("state")
    {url, state}
  end

  test "a preset fills the endpoints; the client secret is stored encrypted", ctx do
    assert ctx.provider.authorize_url == "https://accounts.google.com/o/oauth2/v2/auth"
    assert ctx.provider.token_url == "http://localhost/token"
    assert "email" in ctx.provider.scopes
    refute ctx.provider.client_secret =~ "shh"

    assert {:error, changeset} =
             OAuth.create_provider(%{
               account_id: ctx.account.id,
               name: "x",
               authorize_url: "ftp://x",
               token_url: "https://t",
               client_id: "c"
             })

    assert {"must be an https URL", _} = changeset.errors[:authorize_url]
  end

  test "signing in: consent URL, code exchange with PKCE, grant tied to the person", ctx do
    {url, state} = sign_in(ctx)
    query = url |> URI.parse() |> Map.get(:query) |> URI.decode_query()

    assert query["client_id"] == ctx.provider.client_id
    assert query["redirect_uri"] == "https://norns.test/oauth/callback"
    assert query["code_challenge_method"] == "S256"
    assert query["access_type"] == "offline"

    assert {:ok, grant, _link} = OAuth.complete(state, "good")

    assert_received {:oauth_request, "/token",
                     %{"code" => "good", "client_secret" => "shh", "code_verifier" => verifier}}

    assert Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) ==
             query["code_challenge"]

    assert grant.person_id == "slack-acme:U1"
    assert grant.identity == "dana@example.com"
    refute grant.tokens =~ "access-1"

    assert {:ok, "access-1"} =
             OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1")

    assert {:error, :not_connected, "https://norns.test/s/" <> _} =
             OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U2")

    assert {:error, :no_provider} =
             OAuth.token_for(ctx.account.id, ctx.agent.id, "github", "slack-acme:U1")
  end

  test "a second account at the same app is added beside the first, and picked by email", ctx do
    {url, state} = sign_in(ctx)
    assert url |> URI.parse() |> Map.get(:query) |> URI.decode_query() |> Map.get("prompt") ==
             "consent select_account"

    {:ok, _first, _} = OAuth.complete(state, "good")

    Norns.OAuthStub.install(email: "dana@work.example", access: "access-work")
    {_url, state} = sign_in(ctx)
    {:ok, second, _} = OAuth.complete(state, "good")
    assert second.identity == "dana@work.example"
    assert Repo.aggregate(Grant, :count) == 2

    # The default is the first account signed in.
    assert {:ok, "access-1"} = OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1")

    assert {:ok, "access-work"} =
             OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1", "Dana@Work.example")

    assert {:error, :no_such_account} =
             OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1", "x@y.z")

    assert {:ok, [%{"identity" => "dana@example.com", "default" => true},
                  %{"identity" => "dana@work.example", "default" => false}]} =
             OAuth.accounts(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1")

    # The same account signing in again refreshes its own grant.
    Norns.OAuthStub.install(email: "dana@work.example", access: "access-work-2")
    {_url, state} = sign_in(ctx)
    {:ok, _again, _} = OAuth.complete(state, "good")
    assert Repo.aggregate(Grant, :count) == 2

    assert {:ok, "access-work-2"} =
             OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1", "dana@work.example")
  end

  test "a bad code or a forged state connects nothing", ctx do
    {_url, state} = sign_in(ctx)
    assert {:error, "invalid_grant"} = OAuth.complete(state, "bad")
    assert {:error, :invalid} = OAuth.complete("forged", "good")
    assert Repo.aggregate(Grant, :count) == 0
  end

  test "a token close to expiry is refreshed; a failed refresh asks for a new sign-in", ctx do
    Norns.OAuthStub.install(expires_in: 30)
    {_url, state} = sign_in(ctx)
    {:ok, _grant, _} = OAuth.complete(state, "good")

    assert {:ok, token} = OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1")
    assert token =~ "access-"
    refute token == "access-1"

    assert_received {:oauth_request, "/token",
                     %{"grant_type" => "refresh_token", "refresh_token" => "refresh-1"}}

    Norns.OAuthStub.install(expires_in: 30, refresh_fails: true)

    assert {:error, :sign_in_expired, link} =
             OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1")

    assert link =~ "/s/"
    assert %Grant{status: "error"} = Repo.one(Grant)

    # Later calls say the same, without trying the refresh again.
    assert {:error, :sign_in_expired, _} =
             OAuth.token_for(ctx.account.id, ctx.agent.id, "google", "slack-acme:U1")
  end

  test "an expired or tampered link is refused", ctx do
    "https://norns.test/s/" <> token =
      OAuth.sign_in_link(ctx.account.id, ctx.agent.id, ctx.provider, %{"id" => "p"}, nil)

    assert String.length(token) == 10
    assert {:error, :invalid} = OAuth.verify_link(token <> "x")

    # Only a hash of the code is stored.
    refute inspect(Repo.all(Norns.OAuth.Link)) =~ token

    Repo.update_all(Norns.OAuth.Link, set: [expires_at: DateTime.add(DateTime.utc_now(), -1)])
    assert {:error, :expired} = OAuth.verify_link(token)
  end

  test "a link works once: viewing it does not use it up, going on to the provider does", ctx do
    "https://norns.test/s/" <> token =
      OAuth.sign_in_link(ctx.account.id, ctx.agent.id, ctx.provider, %{"id" => "p"}, nil)

    assert {:ok, %{"i" => "p"}, _, _} = OAuth.verify_link(token)
    assert {:ok, %{"i" => "p"}, _, _} = OAuth.verify_link(token)
    assert {:ok, _, _, _} = OAuth.claim_link(token)
    assert {:error, :used} = OAuth.verify_link(token)
    assert {:error, :used} = OAuth.claim_link(token)
  end

  test "who a run's calls act as" do
    person = %{"kind" => "person", "id" => "slack-acme:U1", "name" => "Dana"}
    assert %{"id" => "slack-acme:U1"} = OAuth.person_for(person)

    assert %{"id" => "slack-acme:U1"} =
             OAuth.person_for(%{"kind" => "agent", "id" => "subagent:1", "for" => person})

    assert %{"id" => "slack-acme:U9", "owner" => true} =
             OAuth.person_for(%{"kind" => "trigger", "id" => "trigger:1"}, [
               "api:x",
               "person:slack-acme:U9"
             ])

    assert OAuth.person_for(%{"kind" => "api", "id" => "k"}) == nil
  end

  test "Dropbox: refresh tokens asked for, and its userinfo is a POST", ctx do
    {:ok, dropbox} =
      OAuth.create_provider(
        %{
          account_id: ctx.account.id,
          name: "dropbox",
          preset: "dropbox",
          client_id: "cid",
          token_url: "http://localhost/token",
          userinfo_url: "http://localhost/userinfo"
        },
        "shh"
      )

    assert dropbox.authorize_url == "https://www.dropbox.com/oauth2/authorize"
    {url, state} = sign_in(%{ctx | provider: dropbox})
    assert URI.decode_query(URI.parse(url).query)["token_access_type"] == "offline"

    {:ok, grant, _} = OAuth.complete(state, "good")
    assert grant.identity == "dana@example.com"
    assert_received {:oauth_method, "/userinfo", "POST"}
  end
end
