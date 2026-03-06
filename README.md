# PostgreSQL High Availability with Patroni

A production-like PostgreSQL HA cluster with **automatic failover** using [Patroni](https://patroni.readthedocs.io/) and a FastAPI application that automatically routes reads/writes and self-heals after a failover — zero manual intervention required.

## Architecture

```
┌──────────────────────────────────────────────────────────────┐
│                        FastAPI App                           │
│   Writes → Primary   |   Reads → Any Replica (round-robin)  │
│   Auto-discovers new primary via pg_is_in_recovery()         │
└────────────────────┬─────────────────────────────────────────┘
                     │
      ┌──────────────┼──────────────┐
      ▼              ▼              ▼
   ┌──────┐       ┌──────┐       ┌──────┐
   │ pg-1 │       │ pg-2 │       │ pg-3 │
   │Patroni│◄────►│Patroni│◄────►│Patroni│
   └──────┘ Raft  └──────┘ Raft  └──────┘
     :2380          :2380          :2380
  PostgreSQL     PostgreSQL     PostgreSQL
     :5432          :5433          :5434
  Patroni API    Patroni API    Patroni API
     :8008          :8009          :8010
```

**Patroni** manages every node. It uses **Raft consensus** (built-in, no external etcd/ZooKeeper needed) to elect a leader. When the primary dies, the remaining two nodes vote and promote a new primary in ~30 seconds, automatically.

## Features

| Feature | Detail |
|---|---|
| **Automatic failover** | Raft quorum elects new primary in ~30s — no commands needed |
| **Automatic replica rejoin** | Old primary restarts and re-syncs as a replica automatically |
| **Read/write splitting** | FastAPI routes writes to primary, reads to replicas |
| **Leader auto-discovery** | App re-discovers new primary via `pg_is_in_recovery()` after failover |
| **Patroni REST API** | Each node exposes `/health`, `/leader`, `/replica` on port 8008 |
| **Cluster topology endpoint** | `GET /patroni-status` aggregates all node states |
| **Replica lag monitoring** | `GET /replica-lag` shows streaming replication lag per replica |
| **Docker healthchecks** | Each node healthcheck via `curl http://localhost:8008/health` |

## Stack

- **PostgreSQL 15** (Debian Bookworm)
- **Patroni 4.1.0** with `patroni[raft]` — built-in Raft DCS via [pysyncobj](https://github.com/bakwc/PySyncObj)
- **FastAPI** + **SQLAlchemy** + **psycopg2**
- **Docker Compose** (single-machine multi-node cluster)

## Project Layout

```
.
├── Dockerfile.patroni          # Patroni image (postgres:15-bookworm + patroni[raft])
├── patroni.yml.template        # Patroni config template (NODE_NAME substituted at runtime)
├── patroni-entrypoint.sh       # Container entrypoint: permission fix → envsubst → patroni
├── post_init.sh                # One-time bootstrap: creates app user + database
├── docker-compose.yml          # 3 Patroni nodes + FastAPI app
├── requirements.txt            # Python deps for the FastAPI app
├── app/
│   ├── main.py                 # FastAPI routes (items CRUD + /patroni-status + /replica-lag)
│   ├── database.py             # DatabaseManager: connection pools, leader discovery, read LB
│   ├── models.py               # SQLAlchemy ORM model
│   └── schemas.py              # Pydantic schemas
└── scripts/
    ├── manage.sh               # Helper: logs, lag, slots, promote
    └── failover_demo.sh        # Automated failover demo script
```

## Getting Started

### Prerequisites

- [Docker](https://docs.docker.com/get-docker/) and Docker Compose v2

### Start the Cluster

```bash
docker compose up --build -d
```

This will:
1. Build the Patroni image
2. Start 3 Patroni-managed PostgreSQL nodes (`pg-1`, `pg-2`, `pg-3`)
3. Patroni elects a primary via Raft (~30s)
4. The bootstrap leader runs `post_init.sh` to create the app user and database
5. Start the FastAPI app once `pg-1` passes its healthcheck

Watch the cluster form:
```bash
docker compose logs -f pg-1 pg-2 pg-3 | grep -E "leader|replica|primary|promote"
```

### Verify the Cluster

```bash
# Which node is primary?
curl -s http://localhost:8000/patroni-status | python3 -m json.tool
```

Example output:
```json
[
  { "node": "pg-1", "role": "replica", "state": "running", "timeline": 1 },
  { "node": "pg-2", "role": "replica", "state": "running", "timeline": 1 },
  { "node": "pg-3", "role": "primary", "state": "running", "timeline": 1 }
]
```

## API Reference

| Method | Endpoint | Description |
|---|---|---|
| `POST` | `/items/` | Create item (routed to primary) |
| `GET` | `/items/` | List items (routed to a replica) |
| `GET` | `/db-status` | PostgreSQL replication status from primary |
| `GET` | `/patroni-status` | Patroni role/state for all 3 nodes |
| `GET` | `/replica-lag` | Streaming replication lag per replica |
| `GET` | `/health` | App health check |

### Write an item

```bash
curl -s -X POST http://localhost:8000/items/ \
  -H "Content-Type: application/json" \
  -d '{"title": "Hello", "description": "Written to primary"}'
```

### Read items (served by a replica)

```bash
curl -s http://localhost:8000/items/
# "server_id" in response shows which replica IP served the request
```

## Automatic Failover Demo

Kill the current primary — **no commands needed after this**:

```bash
# Find and kill the primary
docker stop pg-3   # (or whichever node is primary)

# Watch Patroni elect a new leader (~30 seconds)
watch -n 5 "curl -s http://localhost:8000/patroni-status | python3 -m json.tool"
```

Or run the automated demo script:

```bash
bash scripts/failover_demo.sh
```

**Observed behaviour (live demo results):**

```
T+0s:  pg-3 stopped (was primary, timeline 1)
T+5s:  no primary yet  (Raft election in progress)
T+30s: PRIMARY=pg-2    (automatic promotion, timeline 2)
T+35s: writes succeed, pg-1 already replicating from pg-2
```

Bring the old primary back — it rejoins as a replica automatically:

```bash
docker start pg-3
# ~30s later: pg-3 appears as replica on timeline 2
```

## How It Works

### Raft Consensus
Each node runs a Patroni agent that participates in a Raft cluster on port `2380`. When the current leader stops sending heartbeats, the remaining two nodes form a quorum (2 of 3) and elect a new leader within the configured TTL (30s).

### Automatic Promotion
Patroni calls `pg_ctl promote` on the elected node. The other replicas detect the new leader and reconfigure their `primary_conninfo` to point to it — no `pg_rewind` or manual slot recreation needed.

### App-Side Self-Healing
`DatabaseManager` caches the current primary URL for 30 seconds. On cache expiry (or connection failure), it iterates all nodes and calls `pg_is_in_recovery()` — the node that returns `false` is the new primary. No app restart or config change needed.

### Split-Brain Prevention
Patroni uses a **fencing** approach via Raft: a node will not accept writes unless it holds a valid Raft lease. A restarted old primary detects it is no longer the leader and re-syncs via `pg_basebackup` before joining as a replica.

## Configuration

Key Patroni settings in `patroni.yml.template`:

| Setting | Value | Description |
|---|---|---|
| `ttl` | 30s | Time before a leader is considered dead |
| `loop_wait` | 10s | How often Patroni checks cluster state |
| `retry_timeout` | 10s | Timeout for DCS operations |
| `use_slots` | true | Replication slots prevent WAL removal |
| `raft.data_dir` | `/var/lib/postgresql/raft-state` | Raft state outside PG data dir |

## Teardown

```bash
docker compose down -v   # stops containers and removes volumes
```

## Distributed Systems Concepts

- **Raft consensus** — leader election with majority quorum
- **WAL streaming replication** — physical replication via write-ahead log
- **Hot standby** — replicas remain readable during replication
- **Fencing / split-brain prevention** — only the Raft lease holder accepts writes
- **Read/write splitting** — application-layer routing to reduce primary load
- **Self-healing topology** — app re-discovers the primary without restart

## License

MIT — see [LICENSE](LICENSE).
