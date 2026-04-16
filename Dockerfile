FROM ubuntu:latest AS builder

# ninja + perl + Go: aws-lc-fips-sys (rustls `fips` feature) build prerequisites
RUN apt update && \
    apt install -y build-essential cmake clang curl pkg-config libssl-dev git mold ninja-build perl golang-go

# Install Rust.
RUN curl https://sh.rustup.rs -sSf | sh -s -- -y

COPY . /build
COPY .git /build/.git
WORKDIR /build

# Empty = default non-FIPS build; set to `fips` for rustls FIPS (see FIPS.md).
ARG PGDOG_FEATURES=

RUN rm /bin/sh && ln -s /bin/bash /bin/sh
RUN source ~/.cargo/env && \
    if [ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ]; then \
        export RUSTFLAGS="-Ctarget-feature=+lse"; \
    fi && \
    cd pgdog && \
    cargo build --release ${PGDOG_FEATURES:+--features ${PGDOG_FEATURES}} && \
    cd .. && \
    cargo build --release -p pgdog-primary-only-tables

FROM ubuntu:latest
ENV RUST_LOG=info
ARG PSQL_VERSION=18
ENV PSQL_VERSION=${PSQL_VERSION}
RUN apt update && \
    apt install -y curl ca-certificates ssl-cert && \
    update-ca-certificates

RUN install -d /usr/share/postgresql-common/pgdg && \
    curl -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc --fail https://www.postgresql.org/media/keys/ACCC4CF8.asc && \
    . /etc/os-release && \
    sh -c "echo 'deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt $VERSION_CODENAME-pgdg main' > /etc/apt/sources.list.d/pgdg.list"

RUN apt update && apt install -y postgresql-client-${PSQL_VERSION}

COPY --from=builder /build/target/release/pgdog /usr/local/bin/pgdog
COPY --from=builder /build/target/release/libpgdog_primary_only_tables.so /usr/lib/libpgdog_primary_only_tables.so

WORKDIR /pgdog
STOPSIGNAL SIGINT
CMD ["/usr/local/bin/pgdog"]
