"""Runtime configuration, read exclusively from environment variables."""

from functools import lru_cache
from typing import Literal

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    environment: str = "local"
    # Build identifier (the git commit of the image). /health reports it so the
    # pipeline can tell which revision is actually answering.
    app_revision: str = "local"

    db_host: str = "localhost"
    db_port: int = 5432
    db_name: str = "appdb"
    db_user: str = "app"
    # Only used when db_auth_mode == "password" (local development).
    db_password: str = ""
    # "password": classic credentials, for docker-compose only.
    # "entra": passwordless, a managed identity token is used as the password.
    db_auth_mode: Literal["password", "entra"] = "password"
    db_sslmode: str = "prefer"

    # Client ID of the user-assigned managed identity (set by the platform).
    azure_client_id: str | None = None

    # Used only by the migration job (python -m app.migrate) in Azure: the
    # PostgreSQL role of the application identity and its Entra object ID.
    # When set, the job creates that role and grants it data access only.
    app_db_role: str | None = None
    app_db_role_object_id: str | None = None
    applicationinsights_connection_string: str | None = None


@lru_cache
def get_settings() -> Settings:
    return Settings()
