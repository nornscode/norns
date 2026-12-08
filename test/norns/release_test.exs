defmodule Norns.ReleaseTest do
  use Norns.DataCase, async: false

  import ExUnit.CaptureIO

  test "create_tenant creates a tenant whose printed key authenticates" do
    out =
      capture_io(fn ->
        send(self(), {:result, Norns.Release.create_tenant("Good Hype")})
      end)

    assert_received {:result, {:ok, tenant, key}}
    assert tenant.slug == "good-hype"
    assert out =~ key
    assert {:ok, %{id: id}} = Norns.Tenants.get_tenant_by_api_key(key)
    assert id == tenant.id
  end
end
