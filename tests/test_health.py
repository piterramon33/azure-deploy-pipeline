from app import __version__
from app.config import Settings
from app.database import build_url


def test_liveness_reports_ok(client):
    response = client.get("/health")

    assert response.status_code == 200
    assert response.json() == {
        "status": "ok",
        "version": __version__,
        "revision": "local",
        "environment": "local",
    }


def test_readiness_checks_database(client):
    response = client.get("/health/ready")

    assert response.status_code == 200
    assert response.json() == {"status": "ready"}


def test_entra_mode_builds_url_without_password():
    settings = Settings(
        _env_file=None,
        db_host="example.postgres.database.azure.com",
        db_user="id-app",
        db_auth_mode="entra",
        db_sslmode="require",
    )

    url = build_url(settings)

    assert url.password is None
    assert url.query["sslmode"] == "require"
    assert url.drivername == "postgresql+psycopg"
