# Build context: this directory (Render root directory services/reception).
FROM elixir:1.19.5-otp-28@sha256:d170fadffd75b36146ff40b6e8d5cc881c59d136ae5a2c34a1b394ec33b6cffa AS build
ENV MIX_ENV=prod
WORKDIR /app/services/reception
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
COPY config ./config
RUN mix deps.get --only prod && mix deps.compile
COPY lib ./lib
COPY erlang ./erlang
RUN mix compile --warnings-as-errors && mix release --path /release
RUN mkdir -p /release/licenses && for dep in /app/builds/Reception/deps/*; do \
    for file in "$dep"/LICENSE*; do if [ -f "$file" ]; then \
    cp "$file" "/release/licenses/$(basename "$dep")-$(basename "$file")"; fi; done; done

FROM elixir:1.19.5-otp-28@sha256:d170fadffd75b36146ff40b6e8d5cc881c59d136ae5a2c34a1b394ec33b6cffa
# coturn: the TURN relay for Devices whose networks allow no direct path.
RUN apt-get update && apt-get install -y --no-install-recommends coturn && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build --chown=1000:1000 /release ./
COPY start.sh /app/start.sh
RUN chmod 755 /app/start.sh && mkdir -p /app/tmp && chown 1000:1000 /app /app/tmp
USER 1000:1000
ENV HOME=/app BA_RECEPTION_BIND=0.0.0.0 PORT=10000 RELEASE_DISTRIBUTION=none RELEASE_TMP=/app/tmp
# Reception (WebSocket), TURN and its relay ports.
EXPOSE 10000 3478/udp 49160-49200/udp
CMD ["/app/start.sh"]
