import logging

from fastapi import FastAPI

from app import __version__
from app.config import get_settings
from app.routes import health_router, items_router

logger = logging.getLogger("app")


def _configure_telemetry() -> None:
    """Send traces, metrics and logs to Application Insights when configured."""
    if not get_settings().applicationinsights_connection_string:
        return
    from azure.monitor.opentelemetry import configure_azure_monitor

    configure_azure_monitor()


def create_app() -> FastAPI:
    # The schema is not created here: migrations run beforehand, as a separate
    # step (python -m app.migrate), and the application's database role is not
    # allowed to create or alter tables anyway.
    _configure_telemetry()
    application = FastAPI(title="azure-deploy-pipeline sample API", version=__version__)
    application.include_router(health_router)
    application.include_router(items_router)
    return application


app = create_app()
