# RollDeploy — Jenkins-Driven CI/CD with Rolling Deployment on AWS

A production-oriented DevOps demonstration project. Phase 1 delivers the
stateless Flask application, its Docker container image and an automated
pytest suite that all run locally with no cloud access.

Jenkins builds an immutable ECR image and deploys it to two EC2 application
servers using Systems Manager. The deployment runbook covers the existing
infrastructure, initial deployment, rolling updates, rollback and troubleshooting.
[Jenkins and AWS deployment runbook](docs/phase-2-jenkins.md)

---

## Project objective

Show, end to end and reproducibly, how a modern DevOps release flow looks:

1. A small stateless Python service exposes health, version and metadata
   endpoints so deployment tooling can verify every stage.
2. The service is packaged into a slim, non-root Docker image with an
   in-image health check.
3. Automated pytest tests gate every change before container build.
4. Jenkins drives rolling deployments across Amazon EC2
   instances from Jenkins, using the endpoints built here as the
   success/failure signal for promotion and automatic rollback.

Phase 1 intentionally makes no AWS API calls, creates no cloud resources
and stores no credentials. Deployment metadata reaches the application
through environment variables only.

---

## Application architecture

```
Browser / Jenkins probes
        |
        v
+---------------------------------------------+
| Docker container (python:3.12-slim)         |
|  user: rolldeploy (non-root)                |
|                                             |
|  Gunicorn (0.0.0.0:8080, 2 workers)         |
|        |                                    |
|        v                                    |
|  Flask app (app/app.py)                     |
|   - /            dashboard (Jinja2)         |
|   - /health      health JSON (200/503)      |
|   - /version     build info JSON            |
|   - /api/info    full metadata JSON         |
|                                             |
|  Metadata source: environment variables     |
|  Hostname source: Python socket module      |
+---------------------------------------------+
```

Static assets (`app/static/style.css`) and the Jinja2 template
(`app/templates/index.html`) are served by Flask directly.

---

## Project structure

```
jenkins-aws-rolling-deployment/
├── app/
│   ├── __init__.py
│   ├── app.py              Flask application factory and routes
│   ├── requirements.txt     Runtime dependencies (Flask, Gunicorn)
│   ├── templates/
│   │   └── index.html       Dark DevOps dashboard template
│   └── static/
│       └── style.css        Dashboard styling
├── tests/
│   └── test_app.py          pytest suite for every endpoint
├── Jenkinsfile              Manual CI/CD pipeline
├── scripts/                 SSM deployment, rollback and ALB verification
├── infrastructure/iam/      Placeholder for later IAM policy files
├── docs/
│   └── phase-1-application.md
├── Dockerfile               python:3.12-slim, non-root, Gunicorn
├── requirements-dev.txt     pytest plus runtime requirements
├── .dockerignore
├── .gitignore
└── README.md
```

---

## Local installation

Requires Python 3.12+ (3.13 works fine for local testing).

Windows (PowerShell):

```powershell
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements-dev.txt
```

macOS / Linux:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements-dev.txt
```

The dev requirements file pulls in the runtime requirements
(`app/requirements.txt`) automatically.

---

## Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `APP_VERSION` | `1.0.0` | Version shown on the dashboard and APIs |
| `BUILD_NUMBER` | `local` | Jenkins build number of this deployment |
| `GIT_COMMIT` | `local` | Git commit SHA of the deployed source |
| `INSTANCE_ID` | `local` | EC2 instance identifier (supplied by the deployment process) |
| `AVAILABILITY_ZONE` | `local` | EC2 availability zone (supplied by the deployment process) |
| `FORCE_UNHEALTHY` | `false` | Set to `true`/`1`/`yes`/`on` to make `/health` return 503 |

Blank or whitespace-only values fall back to the defaults. The hostname is
always read dynamically via Python's `socket` module, never from an
environment variable. No secrets or credentials are used.

---

## API endpoints

| Endpoint | Method | Success response |
|---|---|---|
| `/` | GET | HTML DevOps dashboard, HTTP 200 |
| `/health` | GET | `{"status": "healthy", "app_name": "RollDeploy", "version": "..."}` HTTP 200; HTTP 503 when `FORCE_UNHEALTHY` is enabled |
| `/version` | GET | Application version, Jenkins build number and Git commit SHA, HTTP 200 |
| `/api/info` | GET | Complete deployment metadata document, HTTP 200 |

Example `/api/info` response:

```json
{
  "app_name": "RollDeploy",
  "app_version": "1.0.0",
  "health_status": "healthy",
  "hostname": "ip-10-0-1-42.ec2.internal",
  "instance_id": "i-0abc123def4567890",
  "availability_zone": "ap-south-1b",
  "build_number": "17",
  "git_commit": "9f2c1a7b3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8",
  "deployment_strategy": "Rolling Deployment",
  "cloud_provider": "Amazon Web Services",
  "container_runtime": "Docker",
  "cicd_engine": "Jenkins"
}
```

---

## Automated testing

Run from the repository root:

```bash
pytest -v
```

The suite covers the homepage status code and rendered content, healthy and
forced-unhealthy `/health` responses (200 and 503), `/version` defaults and
environment overrides, `/api/info` metadata completeness, and blank
environment-value fallbacks. Tests use Flask's in-process test client, so
no server or Docker is required.

---

## Docker build and run

Build the image:

```bash
docker build -t rolldeploy:1.0.0 .
```

Run a healthy container on port 8080:

```bash
docker run -d --name rolldeploy -p 8080:8080 \
  -e APP_VERSION=1.0.0 \
  -e BUILD_NUMBER=17 \
  -e GIT_COMMIT=9f2c1a7 \
  -e INSTANCE_ID=i-0abc123def4567890 \
  -e AVAILABILITY_ZONE=ap-south-1b \
  rolldeploy:1.0.0
```

Verify the endpoints against the running container:

```bash
curl http://localhost:8080/            # dashboard HTML
curl http://localhost:8080/health       # {"status": "healthy", ...}
curl http://localhost:8080/version      # build information
curl http://localhost:8080/api/info    # full metadata
```

Inspect the Docker health check status:

```bash
docker inspect --format='{{json .State.Health.Status}}' rolldeploy
```

Demonstrate the failure path used later for automatic rollback:

```bash
docker rm -f rolldeploy-failed
docker run -d --name rolldeploy-failed -p 8081:8080 -e FORCE_UNHEALTHY=true rolldeploy:1.0.0
curl -i http://localhost:8081/health    # expect HTTP 503
docker rm -f rolldeploy-failed
```

Stop and remove the healthy container when finished:

```bash
docker rm -f rolldeploy
```

---

## Expected outputs

- `pytest -v` — all tests pass with no failures.
- `docker build` — image builds on `python:3.12-slim`, finishing with the
  Gunicorn command as the image entrypoint.
- `curl http://localhost:8080/health` — HTTP 200 with
  `{"status":"healthy","app_name":"RollDeploy","version":"1.0.0"}`.
- `curl http://localhost:8080/api/info` — the metadata document shown above
  with environment-supplied values.
- `docker inspect ... .State.Health.Status` — reports `healthy` shortly
  after startup (initial `starting`, then `healthy`).
- With `FORCE_UNHEALTHY=true`, `/health` returns HTTP 503 and the Docker
  health check reports `unhealthy` after its retry window.

---

## Troubleshooting

**`ModuleNotFoundError: No module named 'app'` when running pytest**
You are not in the repository root. Run `pytest -v` from
`jenkins-aws-rolling-deployment/`; the test suite inserts the root into
`sys.path` itself, so an activated virtualenv with the dev requirements
installed is otherwise enough.

**`ModuleNotFoundError: No module named 'flask'`**
The virtual environment is not activated, or you installed only
`app/requirements.txt`. Install `requirements-dev.txt`.

**Port 8080 already in use**
Stop the previous container (`docker rm -f rolldeploy`) or map a different
host port, e.g. `-p 8090:8080`, and curl the host port you chose.

**Health check stays `starting` for a long time**
The check begins after a 10-second start period and probes every 30
seconds; wait for the first interval to elapse, then re-run the inspect
command.

**`curl` returns connection refused**
Confirm the container is running (`docker ps`) and that you mapped the port
(`-p 8080:8080`). On Windows, `curl http://127.0.0.1:8080/health` avoids
any localhost IPv6 resolution quirks.

**Health endpoint returns 503 unexpectedly**
`FORCE_UNHEALTHY` is set to a truthy value (`true`, `1`, `yes`, `on`) in
the container environment. Unset it or pass `false`.

**Docker build fails to install requirements**
Check network access to PyPI from the Docker daemon; the base image is
`python:3.12-slim`, which needs to download Flask and Gunicorn.

---

## Deployment tests

Run `python -m pytest -v tests/test_rollout.py` to exercise the controller
with mocked AWS CLI responses, the SSM payload, host commands and release
checks. The Jenkins pytest stage runs both the rollout and application suites.
