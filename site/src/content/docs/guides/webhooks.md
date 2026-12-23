---
title: Run webhooks
description: Get a request when a run waits, completes or fails.
---

Norns can send a signed request to your URL when a run changes, so you don't need to poll.

```bash
curl $NORNS_URL/api/v2/run_webhooks \
  -H "Authorization: Bearer $NORNS_API_KEY" -H "Content-Type: application/json" \
  -d '{"url": "https://example.com/norns", "events": ["run.waiting", "run.failed"]}'
```

The response has a `secret`. Save it, because it is shown once.

| Event | Sent when | Extra fields |
| --- | --- | --- |
| `run.waiting` | A run asks a person something. | `question` |
| `run.completed` | A run finishes. | `output` |
| `run.failed` | A run fails or is cancelled. | `error` |
| `run.superseded` | A newer message took over. | `superseded_by_run_id` |

Without `events`, you get all four. `POST /api/v2/run_webhooks/:id/test` sends a test and tells you what your server answered.

## Check the signature

Each request has a header like `X-Norns-Signature: t=1760572800,v1=<hex>`. The signature is an HMAC-SHA256 of `<t>.<raw body>` with your secret.

```python
import hashlib, hmac, time

def verify(header: str, body: bytes, secret: str) -> bool:
    parts = dict(p.split("=", 1) for p in header.split(","))
    signed = parts["t"].encode() + b"." + body
    expected = hmac.new(secret.encode(), signed, hashlib.sha256).hexdigest()
    fresh = abs(time.time() - int(parts["t"])) < 300
    return fresh and hmac.compare_digest(expected, parts["v1"])
```

## Delivery

Connection errors and `502`, `503` and `504` are retried a few times. There is no replay, so if your server was down, catch up with `GET /api/v2/runs`.

The URL must be public. A self-hosted server can allow private hosts with [`NORNS_PRIVATE_URL_HOSTS`](/self-hosting/#settings).
