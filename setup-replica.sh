#!/bin/bash
set -e

PRIMARY_HOST="${PRIMARY_HOST:-db-primary}"
PRIMARY_PORT="${PRIMARY_PORT:-5432}"
DATA_DIR="/var/lib/postgresql/data"

# Wait for primary to be ready
until pg_isready -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U "${PGUSER:-replication_user}"; do
  echo "Waiting for primary database..."
  sleep 2
done

if [ -z "$(ls -A "$DATA_DIR")" ]; then
    echo "Data directory is empty, performing pg_basebackup..."

    # Use the assigned replication slot so WAL is preserved for this replica
    SLOT_ARG=""
    if [ -n "$REPLICA_SLOT_NAME" ]; then
        SLOT_ARG="--slot=$REPLICA_SLOT_NAME"
    fi

    until pg_basebackup \
        -h "$PRIMARY_HOST" \
        -D "$DATA_DIR" \
        -U "${PGUSER:-replication_user}" \
        -v -P -X stream -Fp -R \
        $SLOT_ARG; do
        echo "pg_basebackup failed, retrying in 3 seconds..."
        rm -rf "${DATA_DIR:?}"/*
        sleep 3
    done

    # Allow the replica to follow a timeline switch (needed after failover)
    echo "recovery_target_timeline = 'latest'" >> "$DATA_DIR/postgresql.auto.conf"
fi

# Ensure the postgres user owns the data directory
chown -R postgres:postgres "$DATA_DIR"
chmod 700 "$DATA_DIR"

echo "Starting Postgres..."
# postgres:alpine uses su-exec instead of gosu
exec su-exec postgres postgres -c hot_standby=on
