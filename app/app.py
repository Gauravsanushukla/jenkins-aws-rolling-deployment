"""RollDeploy — Jenkins-Driven CI/CD with Rolling Deployment on AWS.

Phase 1: application development, containerization and local testing.

This module defines a small, stateless Flask application that renders a
dark-themed DevOps dashboard and exposes JSON endpoints describing the
running deployment. All deployment metadata is supplied through
environment variables; the application never calls AWS APIs.

Environment variables read at request time (defaults in parentheses):
    APP_VERSION          (1.0.0)     Application version string.
    BUILD_NUMBER         (local)     Jenkins build number.
    GIT_COMMIT           (local)     Git commit SHA of the deployed build.
    INSTANCE_ID          (local)     EC2 instance identifier.
    AVAILABILITY_ZONE    (local)     EC2 availability zone.
    FORCE_UNHEALTHY      (false)     When explicitly enabled, /health
                                     returns HTTP 503 so a failed
                                     rolling deployment can be reverted
                                     automatically in a later phase.
"""

import os
import socket

from flask import Flask, jsonify, render_template

APP_NAME = "RollDeploy"


def _env(name: str, default: str) -> str:
    """Read an environment variable, falling back to a default value."""
    value = os.environ.get(name)
    if value is None or not value.strip():
        return default
    return value.strip()


def _hostname() -> str:
    """Return the hostname of the machine running the application."""
    return socket.gethostname()


def _force_unhealthy() -> bool:
    """Return True only when FORCE_UNHEALTHY is explicitly enabled.

    Recognised truthy spellings: 1, true, yes, on (case-insensitive).
    Any other value, including unset, keeps the application healthy.
    """
    return _env("FORCE_UNHEALTHY", "false").lower() in {"1", "true", "yes", "on"}


def create_app() -> Flask:
    """Application factory used both by Gunicorn and by the test suite."""
    app = Flask(__name__)

    def metadata() -> dict:
        """Collect deployment metadata shown on the dashboard and APIs."""
        return {
            "app_name": APP_NAME,
            "app_version": _env("APP_VERSION", "1.0.0"),
            "health_status": "unhealthy" if _force_unhealthy() else "healthy",
            "hostname": _hostname(),
            "instance_id": _env("INSTANCE_ID", "local"),
            "availability_zone": _env("AVAILABILITY_ZONE", "local"),
            "build_number": _env("BUILD_NUMBER", "local"),
            "git_commit": _env("GIT_COMMIT", "local"),
            "deployment_strategy": "Rolling Deployment",
            "cloud_provider": "Amazon Web Services",
            "container_runtime": "Docker",
            "cicd_engine": "Jenkins",
        }

    @app.get("/")
    def index():
        """Render the DevOps dashboard."""
        return render_template("index.html", meta=metadata())

    @app.get("/health")
    def health():
        """Liveness/readiness probe used by Docker and, later, by Jenkins."""
        payload = {
            "status": "unhealthy" if _force_unhealthy() else "healthy",
            "app_name": APP_NAME,
            "version": _env("APP_VERSION", "1.0.0"),
        }
        status_code = 503 if _force_unhealthy() else 200
        return jsonify(payload), status_code

    @app.get("/version")
    def version():
        """Return application version and build information."""
        return (
            jsonify(
                {
                    "app_name": APP_NAME,
                    "version": _env("APP_VERSION", "1.0.0"),
                    "build_number": _env("BUILD_NUMBER", "local"),
                    "git_commit": _env("GIT_COMMIT", "local"),
                }
            ),
            200,
        )

    @app.get("/api/info")
    def api_info():
        """Return full deployment metadata as JSON."""
        return jsonify(metadata()), 200

    return app


app = create_app()


if __name__ == "__main__":
    # Development entry point only; production uses Gunicorn.
    app.run(host="0.0.0.0", port=8080)
