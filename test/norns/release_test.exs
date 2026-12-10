defmodule Norns.ReleaseTest do
  use Norns.DataCase, async: false

  import ExUnit.CaptureIO

  test "create_tenant creates a tenant whose printed key authenticates" do
    out =
      capture_io(fn ->
        send(self(), {:result, Norns.Release.create_account("Good Hype")})
      end)

    assert_received {:result, {:ok, account, key}}
    assert account.slug == "good-hype"
    assert out =~ key
    assert {:ok, %{id: id}} = Norns.Accounts.get_account_by_api_key(key)
    assert id == account.id
  end
end
