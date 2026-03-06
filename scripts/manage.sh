#!/bin/bash

function show_status() {
    echo "--- Replication Status ---"
    docker exec db-primary psql -U user -d mydb -c "SELECT * FROM pg_stat_replication;"
}

function show_lag() {
    echo "--- Replication Lag (bytes) ---"
    docker exec db-primary psql -U user -d mydb -c "
        SELECT
            application_name,
            client_addr,
            pg_wal_lsn_diff(pg_current_wal_lsn(), sent_lsn)   AS sent_lag_bytes,
            pg_wal_lsn_diff(pg_current_wal_lsn(), flush_lsn)  AS flush_lag_bytes,
            pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes,
            write_lag, flush_lag, replay_lag
        FROM pg_stat_replication;
    "
}

function show_slots() {
    echo "--- Replication Slots ---"
    docker exec db-primary psql -U user -d mydb -c "
        SELECT slot_name, active, pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) AS retained_bytes
        FROM pg_replication_slots;
    "
}

function promote_replica() {
    NEW_PRIMARY=$1
    if [ -z "$NEW_PRIMARY" ]; then
        echo "Usage: $0 promote <replica_name>"
        exit 1
    fi

    echo "Promoting $NEW_PRIMARY to primary..."
    docker exec "$NEW_PRIMARY" su-exec postgres pg_ctl promote -D /var/lib/postgresql/data
    echo ""

    # Reconfigure all other running replicas to stream from the new primary
    for CONTAINER in $(docker ps --format "{{.Names}}" | grep "db-replica" | grep -v "$NEW_PRIMARY"); do
        echo "Reconfiguring $CONTAINER to follow $NEW_PRIMARY..."
        docker exec "$CONTAINER" su-exec postgres psql -U user -d mydb -c \
            "ALTER SYSTEM SET primary_conninfo = 'host=$NEW_PRIMARY port=5432 user=replication_user password=replication_password';"
        docker exec "$CONTAINER" su-exec postgres pg_ctl reload -D /var/lib/postgresql/data
        # Update PRIMARY_HOST env so restarts work correctly
        docker stop "$CONTAINER" > /dev/null
        docker run --rm -d \
            --name "$CONTAINER" \
            --network "$(docker inspect "$CONTAINER" --format '{{range .NetworkSettings.Networks}}{{.NetworkID}}{{end}}' 2>/dev/null || echo postgres-replication-demo_default)" \
            -e PRIMARY_HOST="$NEW_PRIMARY" \
            -e PGUSER=replication_user \
            -e PGPASSWORD=replication_password \
            postgres:15-alpine tail -f /dev/null > /dev/null 2>&1 || true
        echo "  Use 'docker compose up -d' with PRIMARY_HOST=$NEW_PRIMARY env override to restart $CONTAINER cleanly."
    done
    echo ""
    echo "Failover complete. New primary: $NEW_PRIMARY"
}

case "$1" in
    "status")
        show_status
        ;;
    "lag")
        show_lag
        ;;
    "slots")
        show_slots
        ;;
    "promote")
        promote_replica "$2"
        ;;
    *)
        echo "Usage: $0 {status|lag|slots|promote <replica_name>}"
        exit 1
esac
