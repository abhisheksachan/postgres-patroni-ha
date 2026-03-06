#!/bin/bash
# Prepend md5 auth rules so they are evaluated first.
# Using md5 instead of trust so passwords are required for all connections.
sed -i '1ihost replication replication_user 0.0.0.0/0 md5' "$PGDATA/pg_hba.conf"
sed -i '1ihost all all 0.0.0.0/0 md5' "$PGDATA/pg_hba.conf"
