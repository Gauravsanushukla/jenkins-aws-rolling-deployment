"""Automated tests for the RollDeploy Flask application (Phase 1).

Tests run from the repository root:
    pytest

The suite uses Flask's test client, so no server needs to be started.
"""

import importlib
import os
import sys

import pytest

# Make the repository root importable as package "app".
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))


@pytest.fixture()
def client(monkeypatch):
    """Return a Flask test client with a clean, healthy environment."""
    for var in (
        "APP_VERSION",
        "BUILD_NUMBER",
        "GIT_COMMIT",
        "INSTANCE_ID",
        "AVAILABILITY_ZONE",
        "FORCE_UNHEALTHY",
    ):
        monkeypatch.delenv(var, raising=False)

    from app.app import create_app

    application = create_app()
    application.config["TESTING"] = True
    return application.test_client()


def _reload_app_module(monkeypatch, **env):
    """Re-import app.app with a controlled environment applied."""
    for var in (
        "APP_VERSION",
        "BUILD_NUMBER",
        "GIT_COMMIT",
        "INSTANCE_ID",
        "AVAILABILITY_ZONE",
        "FORCE_UNHEALTHY",
    ):
        monkeypatch.delenv(var, raising=False)
    for key, value in env.items():
        monkeypatch.setenv(key, value)

    import app.app as app_module

    importlib.reload(app_module)
    return app_module


# --- Homepage -----------------------------------------------------------


def test_homepage_returns_ok(client):
    response = client.get("/")
    assert response.status_code == 200


def test_homepage_renders_dashboard_content(client):
    html = client.get("/").get_data(as_text=True)
    assert "RollDeploy" in html
    assert "Rolling Deployment" in html
    assert "Amazon Web Services" in html
    assert "Jenkins" in html
    assert "Docker" in html
    assert "HEALTHY" in html


def test_homepage_contains_hostname(client):
    import socket

    html = client.get("/").get_data(as_text=True)
    assert socket.gethostname() in html


# --- Health endpoint ----------------------------------------------------


def test_health_healthy_returns_200(client):
    response = client.get("/health")
    assert response.status_code == 200
    assert response.get_json()["status"] == "healthy"


def test_health_returns_application_details(client):
    payload = client.get("/health").get_json()
    assert payload["app_name"] == "RollDeploy"
    assert "version" in payload


def test_health_unhealthy_returns_503(client, monkeypatch):
    monkeypatch.setenv("FORCE_UNHEALTHY", "true")
    response = client.get("/health")
    assert response.status_code == 503
    assert response.get_json()["status"] == "unhealthy"


def test_health_unhealthy_accepts_one(client, monkeypatch):
    monkeypatch.setenv("FORCE_UNHEALTHY", "1")
    assert client.get("/health").status_code == 503


def test_health_falsey_value_stays_healthy(client, monkeypatch):
    monkeypatch.setenv("FORCE_UNHEALTHY", "false")
    response = client.get("/health")
    assert response.status_code == 200
    assert response.get_json()["status"] == "healthy"


# --- Version endpoint --------------------------------------------------


def test_version_returns_defaults(client):
    payload = client.get("/version").get_json()
    assert payload["version"] == "1.0.0"
    assert payload["build_number"] == "local"
    assert payload["git_commit"] == "local"
    assert payload["app_name"] == "RollDeploy"


def test_version_reflects_environment(client, monkeypatch):
    monkeypatch.setenv("APP_VERSION", "2.4.1")
    monkeypatch.setenv("BUILD_NUMBER", "42")
    monkeypatch.setenv("GIT_COMMIT", "abc123def456")
    payload = client.get("/version").get_json()
    assert payload["version"] == "2.4.1"
    assert payload["build_number"] == "42"
    assert payload["git_commit"] == "abc123def456"


# --- Metadata endpoint --------------------------------------------------


def test_api_info_returns_metadata_defaults(client):
    payload = client.get("/api/info").get_json()
    assert payload["app_name"] == "RollDeploy"
    assert payload["app_version"] == "1.0.0"
    assert payload["deployment_strategy"] == "Rolling Deployment"
    assert payload["cloud_provider"] == "Amazon Web Services"
    assert payload["container_runtime"] == "Docker"
    assert payload["cicd_engine"] == "Jenkins"
    assert payload["instance_id"] == "local"
    assert payload["availability_zone"] == "local"
    assert payload["build_number"] == "local"
    assert payload["git_commit"] == "local"
    assert payload["health_status"] == "healthy"
    assert payload["hostname"]


def test_api_info_reflects_environment(client, monkeypatch):
    monkeypatch.setenv("APP_VERSION", "3.1.0")
    monkeypatch.setenv("INSTANCE_ID", "i-0abc123def456789")
    monkeypatch.setenv("AVAILABILITY_ZONE", "ap-south-1b")
    monkeypatch.setenv("BUILD_NUMBER", "17")
    monkeypatch.setenv("GIT_COMMIT", "deadbeef")
    payload = client.get("/api/info").get_json()
    assert payload["app_version"] == "3.1.0"
    assert payload["instance_id"] == "i-0abc123def456789"
    assert payload["availability_zone"] == "ap-south-1b"
    assert payload["build_number"] == "17"
    assert payload["git_commit"] == "deadbeef"


# --- Environment handling ----------------------------------------------


def test_blank_environment_values_fall_back_to_defaults(client, monkeypatch):
    monkeypatch.setenv("APP_VERSION", "   ")
    monkeypatch.setenv("BUILD_NUMBER", "")
    payload = client.get("/api/info").get_json()
    assert payload["app_version"] == "1.0.0"
    assert payload["build_number"] == "local"


def test_module_level_app_object_exists(monkeypatch):
    module = _reload_app_module(monkeypatch)
    assert module.app is not None
    assert module.APP_NAME == "RollDeploy"
