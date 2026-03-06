import os
import random
import time
import threading
from sqlalchemy import create_engine, text
from sqlalchemy.ext.declarative import declarative_base
from sqlalchemy.orm import sessionmaker
from sqlalchemy.exc import OperationalError

ALL_DB_URLS = os.getenv(
    "ALL_DB_URLS",
    "postgresql://user:password@pg-1:5432/mydb,"
    "postgresql://user:password@pg-2:5432/mydb,"
    "postgresql://user:password@pg-3:5432/mydb"
).split(",")


class DatabaseManager:
    def __init__(self, urls):
        self.urls = [url.strip() for url in urls if url.strip()]
        # pool_pre_ping validates connections before use; pool_size limits idle connections
        self.engines = {
            url: create_engine(url, pool_pre_ping=True, pool_size=5, max_overflow=10)
            for url in self.urls
        }
        # Pre-build session factories once — creating sessionmaker on every request is wasteful
        self._session_factories = {
            url: sessionmaker(autocommit=False, autoflush=False, bind=engine)
            for url, engine in self.engines.items()
        }
        self._primary_url = None
        self._read_urls: list[str] = []
        self._last_primary_discovery = 0.0
        self._last_read_discovery = 0.0
        self.discovery_interval = 30  # seconds between re-probes
        self._lock = threading.Lock()  # guards all mutable state above

    def _probe_primary(self) -> str | None:
        """Probe all nodes and return the URL of the one not in recovery."""
        print("Discovering primary...")
        for url, engine in self.engines.items():
            try:
                with engine.connect() as conn:
                    is_recovery = conn.execute(text("SELECT pg_is_in_recovery()")).scalar()
                    if not is_recovery:
                        print(f"Primary found: {url}")
                        return url
            except Exception as e:
                print(f"Node {url} unreachable: {e}")
        return None

    def _probe_readable(self) -> list[str]:
        """Return URLs of all reachable nodes."""
        reachable = []
        for url, engine in self.engines.items():
            try:
                with engine.connect() as conn:
                    conn.execute(text("SELECT 1"))
                    reachable.append(url)
            except Exception:
                pass
        return reachable or list(self.urls)

    def get_primary_engine(self):
        now = time.time()
        with self._lock:
            if not self._primary_url or (now - self._last_primary_discovery > self.discovery_interval):
                self._primary_url = self._probe_primary()
                self._last_primary_discovery = now
            if not self._primary_url:
                raise Exception("No primary node found in cluster")
            return self.engines[self._primary_url]

    def _get_read_urls(self) -> list[str]:
        """Return cached list of healthy read nodes, refreshing on TTL expiry."""
        now = time.time()
        with self._lock:
            if not self._read_urls or (now - self._last_read_discovery > self.discovery_interval):
                self._read_urls = self._probe_readable()
                self._last_read_discovery = now
            return list(self._read_urls)

    def get_write_session(self):
        engine = self.get_primary_engine()
        url = next(u for u, e in self.engines.items() if e is engine)
        return self._session_factories[url]()

    def get_read_session(self):
        urls = self._get_read_urls()
        url = random.choice(urls)
        return self._session_factories[url]()


db_manager = DatabaseManager(ALL_DB_URLS)
Base = declarative_base()


def get_write_db():
    db = db_manager.get_write_session()
    try:
        yield db
    finally:
        db.close()


def get_read_db():
    db = db_manager.get_read_session()
    try:
        yield db
    finally:
        db.close()
