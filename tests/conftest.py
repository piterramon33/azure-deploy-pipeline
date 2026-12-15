"""Test fixtures.

By default the suite runs on in-memory SQLite, so it needs no services.

With TEST_DATABASE_URL pointing at a PostgreSQL database (CI does this), the
schema is built by the real Alembic migrations, and every API request runs as
a role that only received the grants of app.migrate.grant_data_access: the
same least-privilege setup the application identity gets in Azure.
"""

import os
from collections.abc import Iterator

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import Engine, create_engine, delete, event, text
from sqlalchemy.orm import Session, sessionmaker
from sqlalchemy.pool import StaticPool

from app.database import get_session
from app.main import app
from app.migrate import grant_data_access, upgrade
from app.models import Item

DATABASE_URL = os.environ.get("TEST_DATABASE_URL")
LIMITED_ROLE = "app_tests_limited"

requires_postgres = pytest.mark.skipif(
    not DATABASE_URL, reason="needs TEST_DATABASE_URL pointing at PostgreSQL"
)


@pytest.fixture(scope="session")
def admin_engine() -> Iterator[Engine]:
    """Owner of the schema: runs the migrations, like the migrator identity."""
    if DATABASE_URL:
        engine = create_engine(DATABASE_URL)
    else:
        engine = create_engine(
            "sqlite://",
            connect_args={"check_same_thread": False},
            poolclass=StaticPool,
        )
    with engine.begin() as connection:
        upgrade(connection)
        if DATABASE_URL:
            connection.execute(
                text(
                    "DO $$ BEGIN "
                    "IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_tests_limited') "
                    "THEN CREATE ROLE app_tests_limited NOLOGIN; END IF; END $$"
                )
            )
            grant_data_access(connection, LIMITED_ROLE, engine.url.database)
    yield engine
    engine.dispose()


@pytest.fixture(scope="session")
def app_engine(admin_engine: Engine) -> Iterator[Engine]:
    """What the API connects as: the limited role on PostgreSQL."""
    if not DATABASE_URL:
        yield admin_engine
        return
    engine = create_engine(DATABASE_URL)

    @event.listens_for(engine, "connect")
    def limit_privileges(dbapi_connection, _):  # noqa: ANN001
        with dbapi_connection.cursor() as cursor:
            cursor.execute("SET ROLE app_tests_limited")
        dbapi_connection.commit()

    yield engine
    engine.dispose()


@pytest.fixture
def client(admin_engine: Engine, app_engine: Engine) -> Iterator[TestClient]:
    factory = sessionmaker(bind=app_engine, expire_on_commit=False)

    def override_session() -> Iterator[Session]:
        with factory() as session:
            yield session

    app.dependency_overrides[get_session] = override_session
    yield TestClient(app)
    app.dependency_overrides.clear()
    with admin_engine.begin() as connection:
        connection.execute(delete(Item))
