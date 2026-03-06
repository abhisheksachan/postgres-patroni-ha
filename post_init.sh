#!/bin/bash
# Called by Patroni once after the very first cluster bootstrap.
# $1 = superuser (postgres) connection URL.
# NOTE: bootstrap.users was removed in Patroni v4.0 — users must be created here.
set -e

CONN_URL="$1"
echo "post_init: setting up application user and database..."

# Step 1: Create the application user (Patroni v4 no longer supports bootstrap.users)
psql "${CONN_URL}" -c "CREATE USER \"user\" WITH SUPERUSER PASSWORD 'password';" 2>/dev/null \
    || echo "post_init: role 'user' already exists, skipping."

# Step 2: Create the application database owned by that user
psql "${CONN_URL}" -c 'CREATE DATABASE mydb WITH OWNER "user";' 2>/dev/null \
    || echo "post_init: mydb already exists, skipping."

echo "post_init: done."
