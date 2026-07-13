# syntax=docker/dockerfile:1.7

ARG ALPINE_VERSION=3.23
ARG DEPS_IMAGE=ghcr.io/gcca/u-board-deps:latest
ARG DBMATE_IMAGE=ghcr.io/amacneil/dbmate:2.33.0

FROM ${DBMATE_IMAGE} AS dbmate

FROM ${DEPS_IMAGE} AS deps

FROM deps AS build

WORKDIR /src

COPY build.zig build.zig.zon ./
COPY src ./src
COPY cmd ./cmd
COPY db ./db

RUN zig build -Doptimize=ReleaseFast -Dduckdb-prefix=/usr/local

RUN mkdir -p zig-out/lib \
    && find .zig-cache -name 'libfacil.io.so' -exec cp '{}' zig-out/lib/ \; \
    && test -f zig-out/lib/libfacil.io.so

FROM alpine:${ALPINE_VERSION} AS execute

RUN apk add --no-cache \
    ca-certificates \
    libstdc++ \
    sqlite-libs

WORKDIR /app

COPY --from=build /src/zig-out/bin/ /usr/local/bin/
COPY --from=build /src/zig-out/lib/libfacil.io.so /usr/local/lib/libfacil.io.so
COPY --from=build /usr/local/lib/libduckdb.so /usr/local/lib/libduckdb.so
COPY --from=dbmate /usr/local/bin/dbmate /usr/local/bin/dbmate
COPY db/migrations/*.sql /app/migrations/
COPY docker-entrypoint.sh /usr/local/bin/u-board-entrypoint

RUN chmod +x /usr/local/bin/u-board-entrypoint \
    && mkdir -p /app/data

ENV LD_LIBRARY_PATH=/usr/local/lib \
    TZ=UTC \
    DB_URL=/app/data/u-board.db

EXPOSE 5561

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD wget -qO- http://127.0.0.1:5561/u-board/healthcheck >/dev/null || exit 1

ENTRYPOINT ["u-board-entrypoint"]
