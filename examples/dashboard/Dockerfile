# Build from the root of the repository, because the dashboard uses the library next to it:
#
#   docker build -f examples/dashboard/Dockerfile -t k6ex-dashboard .
FROM elixir:1.18.4-otp-27 AS build
ENV MIX_ENV=prod
WORKDIR /src
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs README.md CHANGELOG.md LICENSE NOTICE .formatter.exs ./
COPY lib lib
COPY examples/dashboard examples/dashboard
WORKDIR /src/examples/dashboard
RUN mix deps.get --only prod && mix release --path /app

FROM elixir:1.18.4-otp-27-slim
RUN useradd --create-home dashboard && mkdir /runs /cache && chown dashboard /cache
COPY --from=build /app /app
USER dashboard
# Inside of the container every address is reachable only through a published port.
ENV K6EX_RESULTS=/runs K6EX_CACHE=/cache DASHBOARD_BIND=0.0.0.0 LANG=C.UTF-8
EXPOSE 4040
CMD ["/app/bin/dashboard", "start"]
