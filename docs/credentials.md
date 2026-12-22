# Credentials and the gateway

## Status: prototype 2026-12. Design: [Credential gateway for tools](https://claude.ai/artifact/DfRnpG1kDXYKYbfFuL5P8S).

Workers used to hold every API secret their tools needed, in env vars. A
leaked worker, a prompt-injected tool or a coding agent in a sandbox could
read them, and revoking one meant a redeploy.

A **credential** is a secret Norns keeps. A tool call gets a **stand-in**
for it, sends its request through the **gateway**, and Norns swaps the real
secret in on the way out. The worker never sees the secret.

## Creating one

Dashboard: Infrastructure → Credentials. API:

```
POST /api/v2/credentials
{"name": "github", "agent": "pls", "hosts": ["api.github.com"], "secret": "ghp_..."}
```

The secret is encrypted at rest with the Connections vault (`NORNS_VAULT_KEY`)
and never returned. `hosts` are the only hosts it is ever sent to.
`PATCH` with `secret` rotates it, with `hosts` or `agents` changes who gets
it; `DELETE` removes it. Each takes effect on the next request.

Only the Agents a credential is for can use it. Naming one in a definition
gets nothing by itself, since whoever writes a definition may not be who
holds the secret. `agent` makes it one Agent's. To share it, a key over every
agent sends `agents`: a list (`["pls", "steward"]`), or `"all"` for every
Agent, later ones included. One of the two is required. A person's own
credential (`person`) can be shared with named Agents, never with `"all"`.

`{"name": "google", "oauth_provider": "google", "hosts": [...]}` stores no
secret: the gateway uses the run's caller's own OAuth token from that
provider (`Norns.OAuth.token_for/4`). A run that acts for no person is
refused; a person who has not connected gets a 401 with `connect_url`.

### A GitHub App

`{"name": "github-app", "kind": "github_app", "app_id": "123456", "agent": "pls", "secret": "<the App's .pem>"}`
keeps a GitHub App's private key. Its hosts are `api.github.com` only. The
gateway never sends the key: for each request it mints an installation token
for just the repositories that request is about, read from the path
(`/repos/<owner>/<name>/...`) or from the `repo:` qualifiers of a
`/search/...` query, and swaps that in (`Norns.Credentials.GitHubApp`).

Those repositories must be in the tool's pack settings (`settings.repos`,
set by the subagent's definition), which ride in the stand-in. A request
for any other repository, or one with no repository in it, is refused; with
no `repos` in settings, every request is. Tokens are cached until five
minutes before GitHub expires them. `PATCH` with a new `secret` rotates the
key and keeps the `app_id`.

## Using one

Name it on the subagent: `model_config.tools.credentials: ["github"]`
(Python SDK: `Agent(credentials=["github"])`). Every tool task the subagent
dispatches then carries `credentials: {"github": "nst_..."}`.

The tool sends its request to `<NORNS_URL>/gateway/<host>/<path>` with the
stand-in where the secret would go: any header (Basic auth included) or a
query parameter. The gateway:

1. Refuses a request with no stand-in. It is not an open proxy.
2. Checks each stand-in: issued here, not expired, its credential still
   exists, and `<host>` is in its hosts.
3. Replaces each stand-in with its secret and forwards to
   `https://<host>/<path>`. Cookies and hop-by-hop headers are dropped;
   redirects are not followed.
4. Returns the upstream response as it came and appends `credential_used`
   to the run (credential, method, host, path, status, duration, task).

A refusal is JSON `{"error": {"code", "message"}}` with an
`x-norns-gateway-error` header; refusals for a known run are logged too,
with `denied`.

A stand-in is an encrypted token naming the credential, Account, Agent,
run, tool call and caller. It lasts 330 seconds, a little longer than a
tool task's timeout. It is useless outside the gateway and against any
other host.

## Outside a run

Some of an Agent's work happens with no run: an owner's Send on a card
the worker posted, a mail watch, a webhook from the provider. The worker
asks for stand-ins itself:

    POST /api/v2/credentials/stand-ins
    {"agent": "pls", "credentials": ["google"], "person": "owner-id"}

    {"data": {"person": "owner-id", "stand_ins": {"google": "nst_..."}, "expires_in": 300}}

Each credential must be named by a live subagent of the Agent, and the
person must be a `person:` owner of that subagent (left out: the first
such owner). So a worker reaches only the sign-ins its own definition
already uses, and only its owners'. The key must cover the Agent. With no
run to record on, uses are logged by the server instead.

## Not yet

- Stand-ins in request bodies (some token-exchange APIs) are not swapped.
- `HTTPS_PROXY`-style interception for tools that can't change base URL.
- Daytona sandboxes can't reach Norns through their egress allowlist yet;
  Bubbo uses the gateway from outside the sandbox.
- TypeScript and Elixir SDK helpers.

## An Agent's own model key (bring your own key)

An Agent can hold its own model API key, so its model calls bill the Agent's
provider account instead of the operator's (`Norns.Agents.ModelKeys`).

- `agents.model_keys` maps a provider (`anthropic`, `openai`, `openrouter`,
  `xai`, `deepseek`, `mistral`) to a credential name. Paste a key on the
  Agent's dashboard page (it becomes `<slug>-<provider>-key`, scoped to the
  Agent, sent only to the provider's host), or name an existing credential
  with `PATCH /api/v2/agents/:agent {"model_keys": {"anthropic": "name"}}`.
- When a subagent's model belongs to one of those providers, its LLM tasks
  carry `model_key: {provider, key, host}`, where `key` is a stand-in. The
  worker calls the model through `/gateway/<host>` with the stand-in as its
  API key. Workers never see the key. These calls touch the credential's
  `last_used_at` but add no `credential_used` event (the run already logs
  every model call).
- A worker that used it puts `"model_key": "agent"` on its result. The
  `llm_response` event then carries `own_key: true` and never
  `shared_worker`, and `Norns.Limits` hears `own_key: true` in both
  `check_llm` and `record_usage`, so a hosted operator charges no usage for
  it. A worker that ignores `model_key` is billed as before.
