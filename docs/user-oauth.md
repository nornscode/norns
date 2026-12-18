# Personal sign-ins (user-owned OAuth)

Status: prototype (norns PR for this doc). Builds on verified callers
(`runs.caller`, `Norns.Runs.Caller`).

## The problem

An Agent that several people talk to (pls, a family assistant, a coworker's
agent) needs to read *each person's own* Gmail or Calendar. A connection
the Agent owns (one API key in a worker's env) is the wrong shape: it is one
account for everyone. The token has to belong to the person, be granted by
them, and only be used when a run is acting for them.

## The shape

Two tables, one sign-in link, one tool flag.

* **OAuth app** (`oauth_providers`): an Account registers a client id and
  secret once per service (`google`, `microsoft`, `dropbox`, `github`, or a custom one
  with its own URLs and scopes). Optionally kept to one Agent. The secret is
  encrypted with `Norns.Connections.Vault`.
* **Grant** (`oauth_grants`): one per (Agent, app, person). `person_id` is
  the run's verified principal: `Caller.principal(run.caller)["id"]`, for
  example `slack-acme:U123`. Access and refresh tokens are encrypted; the
  grant keeps the signed-in account (`dana@gmail.com`), scopes, expiry and
  status. Revoking deletes the tokens.
* **Credential** (`docs/credentials.md`): an Agent's OAuth credential is a
  `credentials` row with `oauth_provider: "google"` and its hosts. The
  subagent names it (`model_config.tools.credentials`) like any other, and
  each tool task gets a stand-in. At request time the gateway calls
  `Norns.OAuth.token_for/4` for the run's person and swaps in their access
  token (refreshed when close to expiry). Refresh and access tokens never
  reach a worker.
* **Tool flag** (optional): a worker tool that declares the credentials it
  uses (`credentials: ["gmail"]`) lets core check the sign-in *before*
  sending the call, and ask for it, rather than the gateway refusing the
  request mid-tool.

## Several accounts

A person may connect more than one account at the same app (a personal and a
work Gmail). Each sign-in for a new account adds a grant beside the others,
keyed by its `identity`; signing in again with the same account refreshes that
grant. Google's consent screen is shown with `select_account` so the person
can pick which one. The oldest active grant is the default.

A tool picks an account by sending `X-Norns-Account: work@acme.com` with its
gateway request; without it the default is used, and an account the person
hasn't connected gets `404 no_such_account`. `GET /gateway/_accounts` with the
stand-in lists the person's connected accounts and a `connect_url` for adding
another.

## Signing in from the conversation

When a run calls a flagged tool and the person has no grant:

1. For a tool that declared the credential, core does not dispatch the call. It parks the run on it, the way
   `ask_human` parks, with the question "To do that I need access to your
   Google account. Connect Google: <link>". Channel runs send that to the
   person through the connection, like any `ask_human` question.
2. The link is short (`/s/<code>`, 10 characters) and stands for a stored
   record bound to the Account, Agent, app, person and parked run (only a
   hash of the code is kept). It lasts 15 minutes and works once: opening
   the page doesn't use it (chat apps fetch links for previews), going on
   to the provider does. The page says who it connects
   ("Connect Google for Dana (slack-acme:U123) on pls") before sending the
   browser to the provider, with PKCE.
3. `/oauth/callback` exchanges the code, stores the grant and answers the
   parked call: "Dana connected Google as dana@gmail.com; call the tool
   again." The model retries and the call goes through with the token.
4. If the person types a reply instead, it answers the call as with
   `ask_human`. A crash while parked replays the call, which checks again.

A run with no person behind it (API, a cron trigger with no `for`) uses the
first `person:` entry in the subagent's `owners`, so the owner's morning
digest can read the owner's mail. Otherwise the call fails with
"needs a person".

## Without the tool flag

A tool that doesn't declare its credentials still works: the gateway answers
a request for someone who hasn't signed in with `not_connected` and a sign-in
link (`connect_url`), which the tool can hand back to the model to pass on.
The run isn't parked, so the person asks again after signing in.

A sign-in that stops working (the refresh is refused, the person revoked
access, or a provider in testing mode expired it) answers `sign_in_expired`
with the same kind of link. The grant is marked `error`, so the next tool
call that declares the credential parks the run on a sign-in link, as for
someone who never signed in.

## Not in the prototype

* Identity across connections: Dana on Slack and Dana on Telegram are two
  people. A later "people" table can link ids.
* Checking the clicker is the person. A link posted in a shared channel can
  be clicked by someone else, who would connect *their* account under
  Dana's id. Mitigations: the confirm page names the person; next, send the
  link only in a DM and, where the connection knows the person's email,
  require the signed-in account to match.
* Per-tool scopes (incremental consent). The app's scopes are asked for at
  once.
* Provider revocation (calling the provider's revoke endpoint) on delete.
