# RollDeploy — Phase 1 container image
# Python 3.12 slim base, Gunicorn WSGI server, non-root runtime user.

FROM python:3.12-slim

# Fail fast and keep pip output compact inside CI logs.
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8080

# Create an unprivileged user and its home directory up front.
RUN useradd --create-home --uid 10001 rolldeploy

WORKDIR /srv

# Install only runtime dependencies first so this layer caches well.
COPY app/requirements.txt .
RUN pip install --no-cache-dir --requirement requirements.txt

# Copy the application package so its import path inside the container
# matches the repository layout used by the test suite: app.app:app.
COPY app/ ./app/

# Metadata defaults; the deployment process overrides these at run time.
ENV APP_VERSION="1.0.0" \
    BUILD_NUMBER="local" \
    GIT_COMMIT="local" \
    INSTANCE_ID="local" \
    AVAILABILITY_ZONE="local" \
    FORCE_UNHEALTHY="false"

EXPOSE 8080

# Container-level health check using only the Python standard library.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=4).status == 200 else 1)"]

USER rolldeploy

CMD ["gunicorn", "--bind", "0.0.0.0:8080", "--workers", "2", "--threads", "4", "--chdir", "/srv", "--access-logfile", "-", "app.app:app"]
