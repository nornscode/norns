Migrations written and tested but not yet released. `mix ecto.migrate` and
`Norns.Release.migrate/0` read only `priv/repo/migrations`, so nothing here
runs. When its prerequisites in `docs/run-recovery.md` § Deployment order
are met, generate a migration with `mix ecto.gen.migration` and copy the
staged body into it.
