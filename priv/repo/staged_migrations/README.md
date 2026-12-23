Migrations written and tested but not yet released. `mix ecto.migrate` and
`Norns.Release.migrate/0` read only `priv/repo/migrations`, so nothing here
runs. A file moves there, with a fresh timestamp, when its prerequisites in
`docs/run-recovery.md` § Deployment order are met.
