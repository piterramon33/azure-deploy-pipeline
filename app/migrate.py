"""Database migrations and access grants: ``python -m app.migrate``.

Runs as a one-off step before the API is deployed (an Azure Container Apps
job in the cloud, a one-shot service in docker-compose). In Azure it runs
with the *migrator* managed identity, which is the server's Microsoft Entra
administrator. It:

1. creates the PostgreSQL role of the application identity, if missing;
2. applies the Alembic migrations;
3. grants that role data access only: read and write rows, nothing else.

The application identity therefore cannot create, alter or drop tables.
"""

import logging
from pathlib import Path

from alembic import command
from alembic.config import Config
from sqlalchemy import Connection, text

from app.config import Settings, get_settings
from app.database import make_engine

logger = logging.getLogger("app.migrate")

MIGRATIONS_DIR = Path(__file__).resolve().parent / "migrations"


def alembic_config(connection: Connection | None = None) -> Config:
    config = Config()
    config.set_main_option("script_location", str(MIGRATIONS_DIR))
    if connection is not None:
        config.attributes["connection"] = connection
    return config


def upgrade(connection: Connection | None = None) -> None:
    command.upgrade(alembic_config(connection), "head")


def grant_data_access(connection: Connection, role: str, database: str) -> None:
    """Allow ``role`` to read and write rows, now and in future tables."""
    quote = connection.dialect.identifier_preparer.quote
    role_id, database_id = quote(role), quote(database)
    # Identifiers are quoted by the dialect; they cannot be bind parameters.
    statements = [
        f"GRANT CONNECT ON DATABASE {database_id} TO {role_id}",
        f"GRANT USAGE ON SCHEMA public TO {role_id}",
        f"GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO {role_id}",
        f"GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO {role_id}",
        # Tables created by later migrations (owned by the migrator) too.
        "ALTER DEFAULT PRIVILEGES IN SCHEMA public "
        f"GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO {role_id}",
        f"ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO {role_id}",
        # The migration history is not the application's business.
        f"REVOKE ALL ON TABLE public.alembic_version FROM {role_id}",
    ]
    for statement in statements:
        connection.execute(text(statement))


def ensure_entra_role(settings: Settings) -> None:
    """Create the PostgreSQL role mapped to the application's managed identity.

    Uses the Azure-only function pgaadauth_create_principal_with_oid, run by
    the Microsoft Entra administrator in the ``postgres`` database.
    """
    if not settings.app_db_role_object_id:
        raise RuntimeError("APP_DB_ROLE_OBJECT_ID is required to create an Entra role")
    engine = make_engine(settings, database="postgres")
    try:
        with engine.begin() as connection:
            exists = connection.execute(
                text("SELECT 1 FROM pg_roles WHERE rolname = :role"),
                {"role": settings.app_db_role},
            ).scalar()
            if exists:
                logger.info("role %s already exists", settings.app_db_role)
                return
            connection.execute(
                text(
                    "SELECT * FROM pgaadauth_create_principal_with_oid("
                    ":role, :object_id, 'service', false, false)"
                ),
                {"role": settings.app_db_role, "object_id": settings.app_db_role_object_id},
            )
            logger.info("created role %s", settings.app_db_role)
    finally:
        engine.dispose()


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    settings = get_settings()

    if settings.app_db_role and settings.db_auth_mode == "entra":
        ensure_entra_role(settings)

    engine = make_engine(settings)
    try:
        # One transaction: PostgreSQL DDL is transactional, so a failed
        # migration leaves the schema and the grants exactly as they were.
        with engine.begin() as connection:
            upgrade(connection)
            if settings.app_db_role:
                grant_data_access(connection, settings.app_db_role, settings.db_name)
                logger.info("granted data access to %s", settings.app_db_role)
    finally:
        engine.dispose()
    logger.info("database is at the latest migration")


if __name__ == "__main__":
    main()
