#!/bin/bash
set -e

# Ensure the postgres data directory exists and is owned by the postgres user.
# Docker volumes are root-owned by default; Patroni runs initdb as postgres.
mkdir -p /var/lib/postgresql/data
chown postgres:postgres /var/lib/postgresql/data
chmod 700 /var/lib/postgresql/data

# Raft state must live OUTSIDE the postgres data_dir so Patroni does not
# misidentify it as an invalid/partial PostgreSQL installation.
mkdir -p /var/lib/postgresql/raft-state
chown postgres:postgres /var/lib/postgresql/raft-state

# Render the Patroni config from the template (substitutes ${NODE_NAME})
envsubst < /etc/patroni.yml.template > /tmp/patroni.yml

# Drop privileges to the postgres user and start Patroni.
# gosu is provided by the official postgres:15-bookworm base image.
exec gosu postgres /opt/patroni/bin/patroni /tmp/patroni.yml
