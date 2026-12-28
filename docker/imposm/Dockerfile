ARG GO_VERSION=1.22
FROM golang:${GO_VERSION}-bookworm AS build
ARG IMPOSM_VERSION=v0.14.2
RUN apt-get update \
 && apt-get install -y --no-install-recommends libleveldb-dev libgeos-dev git \
 && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 --branch "${IMPOSM_VERSION}" https://github.com/omniscale/imposm3.git /src
WORKDIR /src
RUN go build -trimpath -ldflags "-s -w" -o /out/imposm ./cmd/imposm

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      libleveldb1d libgeos-c1v5 osmium-tool curl ca-certificates postgresql-client \
 && rm -rf /var/lib/apt/lists/*
COPY --from=build /out/imposm /usr/local/bin/imposm
COPY mapping.yml /etc/imposm/mapping.yml
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh
VOLUME ["/data", "/cache"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
