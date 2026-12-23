defmodule Norns.Encrypted do
  @moduledoc """
  Ecto type for a secret string that has to be read back, such as the key a
  webhook is signed with: plain in the struct, encrypted by
  `Norns.Connections.Vault` in its binary column. Declare it with
  `redact: true`. The encryption is salted, so a column can't be searched; keep a
  hash beside it for that (`Norns.Hooks.Hook`).

  A value the current vault key can't open loads as nil, so the row can
  still be listed, and given a new secret or deleted.
  """

  use Ecto.Type

  alias Norns.Connections.Vault

  @impl true
  def type, do: :binary

  @impl true
  def cast(value) when is_binary(value) or is_nil(value), do: {:ok, value}
  def cast(_), do: :error

  @impl true
  def dump(nil), do: {:ok, nil}
  def dump(value) when is_binary(value), do: {:ok, Vault.encrypt(%{"value" => value})}
  def dump(_), do: :error

  @impl true
  def load(nil), do: {:ok, nil}

  def load(blob) do
    case Vault.decrypt(blob) do
      {:ok, %{"value" => value}} -> {:ok, value}
      _ -> {:ok, nil}
    end
  end
end
