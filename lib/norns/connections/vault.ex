defmodule Norns.Connections.Vault do
  @moduledoc """
  Encrypts secrets at rest: AES-256-GCM, with a key from
  `NORNS_VAULT_KEY` (any string; hashed to 32 bytes) or, when that is not
  set, derived from the endpoint's `secret_key_base`. The stored value is
  `v1 | iv | tag | ciphertext`. Changing the key makes stored secrets
  unreadable; a connection then reports an error until they are set again.
  `Norns.Encrypted` keeps a single string this way in any schema.
  """

  @aad "norns.connections.v1"

  def encrypt(secrets) when is_map(secrets) do
    iv = :crypto.strong_rand_bytes(12)
    plain = Jason.encode!(secrets)
    {cipher, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key(), iv, plain, @aad, true)
    <<1, iv::binary-12, tag::binary-16, cipher::binary>>
  end

  def decrypt(nil), do: {:ok, %{}}

  def decrypt(<<1, iv::binary-12, tag::binary-16, cipher::binary>>) do
    case :crypto.crypto_one_time_aead(:aes_256_gcm, key(), iv, cipher, @aad, tag, false) do
      plain when is_binary(plain) -> Jason.decode(plain)
      :error -> {:error, :undecryptable}
    end
  end

  def decrypt(_), do: {:error, :undecryptable}

  defp key do
    case Application.get_env(:norns, :vault_key) || System.get_env("NORNS_VAULT_KEY") do
      key when is_binary(key) and key != "" ->
        :crypto.hash(:sha256, key)

      _ ->
        base = Application.fetch_env!(:norns, NornsWeb.Endpoint)[:secret_key_base]
        :crypto.mac(:hmac, :sha256, base, "norns connections vault")
    end
  end
end
