defmodule Norns.OAuth.Link do
  @moduledoc """
  A short sign-in link (`/s/<code>`): who it signs in (`person_id`), for
  which Agent and OAuth app, and the run parked waiting for it. Only a hash
  of the code is stored. Valid for 15 minutes and used once: the first trip
  on to the provider claims it.
  """

  use Ecto.Schema

  schema "oauth_links" do
    field(:code_hash, :binary, redact: true)
    field(:person_id, :string)
    field(:person_name, :string)
    field(:run_id, :integer)
    field(:nonce, :string, redact: true)
    field(:expires_at, :utc_datetime_usec)
    field(:used_at, :utc_datetime_usec)

    belongs_to(:account, Norns.Accounts.Account)
    belongs_to(:agent, Norns.Agents.Agent)
    belongs_to(:provider, Norns.OAuth.Provider)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  # No 0/O, 1/l/I: easy to read aloud or retype. 10 of 55 is ~58 bits.
  @alphabet ~c"23456789abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ"
  @length 10

  @doc "A fresh random code."
  def new_code do
    for _ <- 1..@length, into: "", do: <<Enum.random(@alphabet)>>
  end

  @doc "What is stored for `code`."
  def hash(code), do: :crypto.hash(:sha256, code)
end
