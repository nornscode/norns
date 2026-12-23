---
title: Self-hosting
description: Run Norns yourself with one server and Postgres.
---

You need one server and a Postgres database. Build the image from the [Dockerfile](https://github.com/nornscode/norns/blob/main/Dockerfile):

```bash
git clone https://github.com/nornscode/norns.git
cd norns
docker build -t norns .
docker run -p 4000:4000 \
  -e DATABASE_URL=ecto://user:password@host/norns \
  -e SECRET_KEY_BASE="$(openssl rand -hex 64)" \
  -e NORNS_DEFAULT_ACCOUNT_KEY="nrn_$(openssl rand -hex 24)" \
  norns
```

Save both generated values and use the same ones each time. The database is migrated when the server starts.

For Fly.io, start from [fly.example.toml](https://github.com/nornscode/norns/blob/main/fly.example.toml).

:::caution
Run one instance. Two servers on the same database don't share workers or tasks.
:::

## Accounts and keys

`NORNS_DEFAULT_ACCOUNT_KEY` creates an account with that key on first start. To add an account later:

```bash
bin/norns eval 'Norns.Release.create_account("Acme")'
```

It prints the account's API key once. Sign in to the dashboard with it, then make narrower keys for your apps and workers.

## Settings

| Variable | |
| --- | --- |
| `DATABASE_URL` | Required. The Postgres URL. |
| `SECRET_KEY_BASE` | Required. A long random string. |
| `PHX_HOST` | The host people reach the server at. |
| `PORT` | Default `4000`. |
| `POOL_SIZE` | Database connections. Default `10`. |
| `ECTO_IPV6` | `true` if the database is on IPv6. |
| `NORNS_DEFAULT_ACCOUNT_KEY` | The first account's API key. |
| `NORNS_VAULT_KEY` | Encrypts stored secrets. If unset, a key is made from `SECRET_KEY_BASE`. Changing it makes stored secrets unreadable. |
| `NORNS_PUBLIC_URL` | The server's public URL, used in sign-in links. |
| `NORNS_PRIVATE_URL_HOSTS` | Private hosts that webhooks may call, separated by commas. |

## Back up

Everything is in Postgres. Back that up, and keep `SECRET_KEY_BASE` and `NORNS_VAULT_KEY` somewhere safe.
