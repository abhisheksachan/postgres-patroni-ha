from fastapi import FastAPI, Depends, HTTPException
from sqlalchemy.orm import Session
from sqlalchemy import text
from typing import List
import os
import httpx

from . import models, schemas
from .database import get_write_db, get_read_db, Base, db_manager

# Create tables in primary
# In a real app, you'd use Alembic
import time
from sqlalchemy.exc import OperationalError

def create_tables():
    retries = 10
    while retries > 0:
        try:
            primary_engine = db_manager.get_primary_engine()
            models.Base.metadata.create_all(bind=primary_engine)
            print("Successfully created tables")
            break
        except Exception as e:
            retries -= 1
            print(f"Waiting for primary DB... ({retries} retries left): {e}")
            time.sleep(5)
    if retries == 0:
        print("Could not connect to primary DB to create tables")

create_tables()

app = FastAPI(title="Postgres Replication Demo")

@app.get("/")
def read_root():
    return {"message": "Postgres Replication Demo", "status": "running"}

@app.post("/items/", response_model=schemas.Item)
def create_item(item: schemas.ItemCreate, db: Session = Depends(get_write_db)):
    db_item = models.Item(
        title=item.title, 
        description=item.description,
        server_id=os.getenv("HOSTNAME", "primary") # Identifying the app container
    )
    db.add(db_item)
    db.commit()
    db.refresh(db_item)
    return db_item

@app.get("/items/", response_model=List[schemas.Item])
def read_items(db: Session = Depends(get_read_db)):
    # To demonstrate which DB we are reading from, we can run a raw query
    db_name = db.execute(text("SELECT inet_server_addr(), current_setting('port')")).fetchone()
    print(f"Reading from: {db_name}")
    
    items = db.query(models.Item).all()
    # Add the DB info to the items for demo purposes
    for item in items:
        item.server_id = f"Served by: {db_name[0]}:{db_name[1]}"
    return items

@app.get("/health")
def health_check(db: Session = Depends(get_read_db)):
    try:
        db.execute(text("SELECT 1"))
        return {"status": "healthy"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

@app.get("/db-status")
def db_status(db: Session = Depends(get_write_db)):
    """Check replication status from primary perspective"""
    try:
        rows = db.execute(text("SELECT * FROM pg_stat_replication")).mappings().all()
        replicas = [
            {
                "application_name": row["application_name"],
                "client_addr": str(row["client_addr"]),
                "state": row["state"],
                "write_lag": str(row["write_lag"]),
                "flush_lag": str(row["flush_lag"]),
                "replay_lag": str(row["replay_lag"]),
                "sync_state": row["sync_state"],
            }
            for row in rows
        ]
        return {
            "primary_status": "online",
            "connected_replicas": replicas,
            "replica_count": len(replicas),
        }
    except Exception as e:
        return {"error": str(e)}


@app.get("/patroni-status")
async def patroni_status():
    """Query each Patroni node's REST API to show live cluster topology.
    Role 'master' = current leader. Patroni automatically promotes a replica
    when the leader is lost — no manual steps required."""
    patroni_urls = os.getenv(
        "PATRONI_URLS", "http://pg-1:8008,http://pg-2:8008,http://pg-3:8008"
    ).split(",")
    node_names = [u.split("//")[1].split(":")[0] for u in patroni_urls]

    results = []
    async with httpx.AsyncClient(timeout=3.0) as client:
        for name, url in zip(node_names, patroni_urls):
            try:
                r = await client.get(f"{url}/patroni")
                d = r.json()
                results.append({
                    "node": name,
                    "role": d.get("role"),          # 'master' or 'replica'
                    "state": d.get("state"),        # 'running', 'stopped', etc.
                    "timeline": d.get("timeline"),
                    "patroni_version": d.get("patroni", {}).get("version"),
                    "postgres_running": d.get("state") == "running",
                })
            except Exception as e:
                results.append({"node": name, "reachable": False, "error": str(e)})
    return results


@app.get("/replica-lag")
def replica_lag(db: Session = Depends(get_write_db)):
    """Show per-replica WAL lag in bytes — useful for spotting a falling-behind replica."""
    try:
        rows = db.execute(text("""
            SELECT
                application_name,
                client_addr,
                pg_wal_lsn_diff(pg_current_wal_lsn(), sent_lsn)  AS sent_lag_bytes,
                pg_wal_lsn_diff(pg_current_wal_lsn(), flush_lsn) AS flush_lag_bytes,
                pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes,
                write_lag, flush_lag, replay_lag
            FROM pg_stat_replication
        """)).mappings().all()
        return [dict(row) for row in rows]
    except Exception as e:
        return {"error": str(e)}
