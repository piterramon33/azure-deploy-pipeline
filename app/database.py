"""Database engine and session handling.

Two authentication modes are supported:

* ``password`` - plain credentials, meant for docker-compose on a laptop.
* ``entra``    - no password at all. A short-lived Microsoft Entra access token,
  obtained with the container's managed identity, is injected as the password
  every time the pool opens a new connection.
"""

from collections.abc import Iterator
from functools import lru_cache

from sqlalchemy import URL, Engine, create_engine, event
from sqlalchemy.orm import DeclarativeBase, Session, sessionmaker

from app.config import Settings, get_settings

# Token audience for Azure Database for PostgreSQL (a public URL, not a secret).
POSTGRES_TOKEN_SCOPE = "https://ossrdbms-aad.database.windows.net/.default"  # noqa: S105


class Base(DeclarativeBase):
    pass


def build_url(settings: Settings, database: str | None = None) -> URL:
    return URL.create(
        "postgresql+psycopg",
        username=settings.db_user,
        password=settings.db_password or None,
        host=settings.db_host,
        port=settings.db_port,
        database=database or settings.db_name,
        query={"sslmode": settings.db_sslmode},
    )


def _attach_entra_token_provider(engine: Engine, settings: Settings) -> None:
    # Imported lazily so local runs and tests do not need the Azure SDK loaded.
    from azure.identity import ManagedIdentityCredential

    # The credential caches tokens and refreshes them shortly before expiry.
    credential = ManagedIdentityCredential(client_id=settings.azure_client_id)

    @event.listens_for(engine, "do_connect")
    def provide_token(dialect, conn_rec, cargs, cparams):  # noqa: ANN001, ARG001
        cparams["password"] = credential.get_token(POSTGRES_TOKEN_SCOPE).token


def make_engine(settings: Settings, database: str | None = None, **kwargs) -> Engine:
    """Create an engine for ``database`` (default: the application database)."""
    engine = create_engine(build_url(settings, database), pool_pre_ping=True, **kwargs)
    if settings.db_auth_mode == "entra":
        _attach_entra_token_provider(engine, settings)
    return engine


@lru_cache
def get_engine() -> Engine:
    return make_engine(
        get_settings(),
        pool_size=5,
        max_overflow=5,
        # Entra tokens live for about an hour; recycle connections well before.
        pool_recycle=1800,
    )


@lru_cache
def _session_factory() -> sessionmaker[Session]:
    return sessionmaker(bind=get_engine(), expire_on_commit=False)


def get_session() -> Iterator[Session]:
    """FastAPI dependency that yields one session per request."""
    with _session_factory()() as session:
        yield session
