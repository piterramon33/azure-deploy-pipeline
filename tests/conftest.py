"""Test fixtures.

The suite never talks to PostgreSQL: the session dependency is overridden with
an in-memory SQLite database, so tests run anywhere with no services started.
"""

from collections.abc import Iterator

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import Session, sessionmaker
from sqlalchemy.pool import StaticPool

from app.database import Base, get_session
from app.main import app


@pytest.fixture
def client() -> Iterator[TestClient]:
    engine = create_engine(
        "sqlite://",
        connect_args={"check_same_thread": False},
        poolclass=StaticPool,
    )
    Base.metadata.create_all(engine)
    factory = sessionmaker(bind=engine, expire_on_commit=False)

    def override_session() -> Iterator[Session]:
        with factory() as session:
            yield session

    app.dependency_overrides[get_session] = override_session
    # No "with" block on purpose: the lifespan (which needs PostgreSQL) is skipped.
    yield TestClient(app)
    app.dependency_overrides.clear()
    engine.dispose()
