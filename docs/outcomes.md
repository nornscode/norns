# Outcomes on runs

An outcome says how a run turned out, recorded after it: a person marks a
reply good or bad, a worker reports that a suggested post performed, a Slack
user puts a thumbs-down on the agent's message. Outcomes often arrive days
after the run, and they are the base for evals and learning later.

## Recording

```
POST /api/v2/runs/:id/outcomes
{"label": "performed", "score": 4.5, "text": "120 likes in a day", "key": "post-881"}
```

- `label` (required): a short word the app chooses (`good`, `bad`, `performed`).
- `score`: a number, higher is better. Norns sets no scale.
- `text`: a note. The history tools search it.
- `key`: an outcome with a key the run already has is not recorded twice.

`GET /api/v2/runs/:id/outcomes` lists them, and every run in the API carries
`outcomes`. The run page shows them and has a form to record one.
Connections record reactions and edits as outcomes (`docs/connections.md`).

Each is an `outcome` event appended to the run's log, with `by` saying who
recorded it (`api` with the key's name, `dashboard`, or `connection` with the
sender). Replay, fork and the failure inspector skip them.

## Finding runs by outcome

A run can have several outcomes; the newest is the run's outcome.
`GET /api/v2/runs?outcome=good` lists runs whose newest outcome is `good`;
`outcome=any` and `outcome=none` list runs with and without one. The runs
page has the same filter and shows each run's outcome.

The history tools see outcomes too (`docs/history.md`).
