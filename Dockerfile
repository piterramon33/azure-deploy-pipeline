# syntax=docker/dockerfile:1

# ---- Stage 1: build dependencies into an isolated virtual environment ----
FROM python:3.13-slim AS builder

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

# The virtual environment is created without pip: the builder's own pip installs
# into it, so no package manager (and none of the libraries pip bundles) ends
# up in the runtime image.
RUN python -m venv --without-pip /opt/venv

COPY requirements.txt .
RUN pip --python /opt/venv/bin/python install -r requirements.txt

# ---- Stage 2: minimal runtime image, no build tooling, non-root user ----
FROM python:3.13-slim AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PATH="/opt/venv/bin:$PATH"

# Apply the security updates published since the base image was built, and
# remove the package managers the application never uses at runtime.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/* \
    && /usr/local/bin/python -m pip uninstall -y pip setuptools wheel

RUN groupadd --system --gid 10001 app \
    && useradd --system --uid 10001 --gid app --no-create-home app

WORKDIR /srv
COPY --from=builder /opt/venv /opt/venv
COPY app ./app

USER 10001
EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2)"]

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
