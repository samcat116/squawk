FROM swift:6.4.0-noble AS build
WORKDIR /build
COPY Package.swift Package.resolved ./
RUN swift package resolve --force-resolved-versions
COPY . .
RUN swift build -c release --product squawk \
    && bin="$(swift build -c release --show-bin-path)" \
    && mkdir /out \
    && cp -R "$bin/squawk" "$bin/squawk_SquawkCore.bundle" /out/

# The runtime libraries must match the compiler above.
FROM swift:6.4.0-noble-slim
RUN apt-get -q update \
    && apt-get -q install -y --no-install-recommends ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --home-dir /data --create-home --uid 999 squawk
COPY --from=build /out /app
USER squawk
WORKDIR /data
VOLUME /data
# Inside a container, loopback would reach nobody.
ENV SQUAWK_HOST=0.0.0.0 SQUAWK_DATA=/data/squawk.json
EXPOSE 9400
ENTRYPOINT ["/app/squawk"]
