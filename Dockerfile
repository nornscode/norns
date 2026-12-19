# Build stage. Debian, not Alpine: the Alpine (musl) BEAM aborts with
# "Failed to set alternate signal stack" on some runner CPUs.
FROM hexpm/elixir:1.18.5-erlang-27.3.4.19-debian-trixie-20261027-slim AS build

RUN apt-get update && apt-get install -y --no-install-recommends git build-essential ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

ENV MIX_ENV=prod

# Install hex + rebar
RUN mix local.hex --force && mix local.rebar --force

# Cache deps
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod
RUN mix deps.compile

# Copy app source
COPY config config
COPY lib lib
COPY priv priv
COPY assets assets

# Compile and build assets
RUN mix compile
RUN mix tailwind.install
RUN mix assets.deploy
RUN mix release

# Runtime stage
FROM hexpm/elixir:1.18.5-erlang-27.3.4.19-debian-trixie-20261027-slim AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends postgresql-client ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

ENV MIX_ENV=prod
ENV PORT=4000

COPY --from=build /app/_build/prod/rel/norns ./

# Migration script
COPY --from=build /app/priv/repo/migrations ./priv/repo/migrations

# Entrypoint: run migrations then start
COPY docker-entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

EXPOSE 4000

CMD ["/app/entrypoint.sh"]
