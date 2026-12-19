defmodule NornsWeb.ChannelCase do
  @moduledoc "Test case template for channel tests."

  use ExUnit.CaseTemplate

  using do
    quote do
      import Phoenix.ChannelTest
      import Norns.DataCase, only: [create_account: 0, create_account: 1, create_subagent: 1, create_subagent: 2]

      @endpoint NornsWeb.Endpoint
    end
  end

  setup tags do
    Norns.TestSandbox.setup(tags)
  end
end
