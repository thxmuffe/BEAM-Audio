# Build context: this directory (Render root directory services/reception).
FROM erlang:29.1.2@sha256:1e055077de302f01cf720f5b08e68a9c33276990071fc7f202c5ce981134e644 AS build
WORKDIR /app/services/reception
COPY rebar.config rebar.lock ./
RUN rebar3 compile --deps_only
COPY config ./config
COPY src ./src
RUN rebar3 release && cp -R /app/builds/Swarm/Reception/default/rel/reception /release
RUN mkdir -p /release/licenses && for dep in /app/builds/Swarm/Reception/default/lib/*; do \
    for file in "$dep"/LICENSE*; do if [ -f "$file" ]; then \
    cp "$file" "/release/licenses/$(basename "$dep")-$(basename "$file")"; fi; done; done

FROM erlang:29.1.2@sha256:1e055077de302f01cf720f5b08e68a9c33276990071fc7f202c5ce981134e644
# coturn: the TURN relay for Devices whose networks allow no direct path.
RUN apt-get update && apt-get install -y --no-install-recommends coturn && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build --chown=1000:1000 /release ./
COPY start.sh /app/start.sh
RUN chmod 755 /app/start.sh && mkdir -p /app/tmp && chown 1000:1000 /app /app/tmp
USER 1000:1000
ENV HOME=/app BA_RECEPTION_BIND=0.0.0.0 PORT=10000
# Reception (WebSocket), TURN and its relay ports.
EXPOSE 10000 3478/udp 49160-49200/udp
CMD ["/app/start.sh"]
