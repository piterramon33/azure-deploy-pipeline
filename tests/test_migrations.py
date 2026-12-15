"""Checks that only make sense against a real PostgreSQL server."""

import pytest
from alembic import command
from sqlalchemy import text
from sqlalchemy.exc import ProgrammingError

from app.migrate import alembic_config, upgrade
from tests.conftest import requires_postgres

pytestmark = requires_postgres


def test_models_match_migrations(admin_engine):
    """Fails when a model changes without a matching migration."""
    with admin_engine.connect() as connection:
        command.check(alembic_config(connection))


def test_migrations_downgrade_and_upgrade_again(admin_engine):
    # Rolled back at the end: PostgreSQL DDL is transactional.
    with admin_engine.connect() as connection:
        transaction = connection.begin()
        try:
            command.downgrade(alembic_config(connection), "base")
            assert not connection.execute(text("SELECT to_regclass('public.items')")).scalar()
            upgrade(connection)
            assert connection.execute(text("SELECT to_regclass('public.items')")).scalar()
        finally:
            transaction.rollback()


def test_application_role_cannot_change_the_schema(app_engine):
    with app_engine.connect() as connection, pytest.raises(ProgrammingError) as error:
        connection.execute(text("CREATE TABLE intruder (id int)"))

    assert "permission denied" in str(error.value)


def test_application_role_cannot_drop_tables(app_engine):
    with app_engine.connect() as connection, pytest.raises(ProgrammingError) as error:
        connection.execute(text("DROP TABLE items"))

    assert "must be owner" in str(error.value)


def test_application_role_cannot_read_migration_history(app_engine):
    with app_engine.connect() as connection, pytest.raises(ProgrammingError) as error:
        connection.execute(text("SELECT * FROM alembic_version"))

    assert "permission denied" in str(error.value)
