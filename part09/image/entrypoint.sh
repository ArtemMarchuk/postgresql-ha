#!/bin/sh
set -eu

# The mounted PVC may be owned by root initially.
install -d -o postgres -g postgres -m 0750 /var/lib/postgresql/18
chown postgres:postgres /var/lib/postgresql
install -d -o postgres -g postgres -m 0700 "$PGDATA"
install -d -o postgres -g postgres -m 2775 /var/run/postgresql

# Patroni, not the original postgres image entrypoint, starts PostgreSQL.
export HOME=/var/lib/postgresql
exec gosu postgres "$@"
