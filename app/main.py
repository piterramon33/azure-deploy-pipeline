import logging
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

from fastapi import FastAPI

from app import __version__
from app.config import get_settings
from app.database import Base, get_engine
from app.routes import health_router, items_router

logger = logging.getLogger("app")


def _configure_telemetry() -> None:
    """Send traces, metrics and logs to Application Insights when configured."""
    if not get_settings().applicationinsights_connection_string:
        return
    from azure.monitor.opentelemetry import configure_azure_monitor

    configure_azure_monitor()


@asynccontextmanager
async def lifespan(_: FastAPI) -> AsyncIterator[None]:
    # Good enough for a sample. A real service should run migrations (Alembic)
    # as a separate release step instead of creating tables at startup.
    Base.metadata.create_all(get_engine())
    logger.info("database schema ready")
    yield


def create_app() -> FastAPI:
    _configure_telemetry()
    application = FastAPI(
        title="azure-deploy-pipeline sample API",
        version=__version__,
        lifespan=lifespan,
    )
    application.include_router(health_router)
    application.include_router(items_router)
    return application


app = create_app()
