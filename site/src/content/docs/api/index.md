---
title: API overview
description: Authentication, responses and errors.
sidebar: { label: Overview, order: 0 }
---

The API is at `/api/v2` on your server. These pages are made from the [OpenAPI file](https://github.com/nornscode/norns/blob/main/openapi.yaml), which you can also use to generate a client.

## Authentication

Send an API key with every request:

```bash
curl $NORNS_URL/api/v2/runs -H "Authorization: Bearer $NORNS_API_KEY"
```

Make keys on the dashboard. Give each app a key for only the Agents it needs.

| Key | Can do |
| --- | --- |
| Every Agent | Everything, including managing keys and Agents. |
| Some Agents | Work with those Agents, and run their workers. |
| Worker (`nrnw_`) | Connect as a worker. It can't use this API. |

## Responses

Most responses put the result in `data`:

```json
{"data": {"id": 42, "status": "completed", "output": "..."}}
```

Sending a message returns `202` with a `run_id`, because the work happens afterwards. Read the run to get its result, or use a [webhook](/guides/webhooks/).

## Errors

An error response has an `error` field.

| Status | Meaning |
| --- | --- |
| `401` | The key is missing, wrong or revoked. |
| `403` | The key doesn't cover this. |
| `404` | It doesn't exist, or your key can't see it. |
| `409` | It is busy or in the wrong state, such as a run already under way. |
| `422` | A field is missing or invalid. |

## SDK methods

Each endpoint lists the method for it in the latest release of each SDK. If an SDK doesn't have one yet, call the endpoint directly.
