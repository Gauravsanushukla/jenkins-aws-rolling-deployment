# Phase 1 — Application, Containerization and Local Testing

This document explains every file delivered in Phase 1, how the Flask
request flow works, what Gunicorn and the Dockerfile do, how health
checks and environment variables interact, and how the tests are
organized. It is written to be readable during a viva without prior
knowledge of the repository.

---

## 1. Scope and boundaries

Phase 1 produces a working, containerized, tested application. It
deliberately does not:

- call any AWS API (no IMDS, no SDK),
- create or reference AWS resources,
- store credentials or secrets,
- include a Jenkinsfile,
- include rolling-deployment scripts,
- add a database or any stateful component.

All AWS-related values shown on the dashboard arrive as environment
variables supplied by the deployment process in later phases. This keeps
the application stateless and portable between a laptop and an EC2 host.

---

## 2. File-by-file explanation

### `app/__init__.py`

Marks the `app` directory as a Python package. Gunicorn imports the
application through this package (`app.app:app`), and the pytest suite
imports it the same way. Keeping the package small and free of import-time
side effects means importing it for tests never starts a server.

### `app/app.py`

The entire application. Key design points:

- **Application factory pattern.** `create_app()` builds and returns a
  Flask instance. Tests construct their own app per test for isolation,
  while Gunicorn uses the module-level `app = create_app()` object.
- **Metadata helper.** `_env(name, default)` reads environment variables
  and treats missing, empty or whitespace-only values as "use the
  default". This is why a blank `APP_VERSION=` cannot break the dashboard.
- **Hostname helper.** `_hostname()` calls `socket.gethostname()` at
  request time, so the value always reflects the container or EC2 host
  currently serving the request — including after a rolling update moves
  traffic to a new instance.
- **Failure switch.** `_force_unhealthy()` parses `FORCE_UNHEALTHY` and
  accepts only `1`, `true`, `yes` or `on` (case-insensitive) as truthy.
  Everything else, including an unset variable, leaves the app healthy.
- **Routes.**
  - `GET /` renders `templates/index.html` through Jinja2 with the
    metadata dictionary as context.
  - `GET /health` returns JSON with HTTP 200, or HTTP 503 when the
    failure switch is enabled. This status code is what Docker and later
    Jenkins will poll.
  - `GET /version` returns version, Jenkins build number and Git commit
    SHA, which lets any stage of a pipeline confirm which artifact is
    live.
  - `GET /api/info` returns the complete metadata document used by the
    dashboard and by future deployment verification steps.
- The `if __name__ == "__main__"` block exists only for local development
  (`python -m app.app`); production runs Gunicorn.

### `app/requirements.txt`

Pins the two runtime dependencies: Flask (web framework) and Gunicorn
(WSGI server). Nothing else is installed into the production image — no
test tools, no AWS SDKs — which keeps the image small and the attack
surface minimal.

### `app/templates/index.html`

A single Jinja2 template for the dashboard. It receives a `meta`
dictionary from the view and renders:

- header with the application name and a live health chip,
- a hero section with the version tag,
- six primary status cards: health status, server hostname, instance
  identifier, availability zone, Jenkins build number, Git commit SHA,
- four secondary cards for deployment strategy, cloud provider, container
  runtime and CI/CD engine,
- an endpoint reference list and a footer.

Template conditionals switch the health chip and card between green
(healthy) and red (unhealthy) styling, so forcing the failure path also
changes what a human sees in the browser.

### `app/static/style.css`

The dark theme. Details relevant to a reviewer:

- CSS custom properties define the palette once (background `#0b1020`,
  green `#2ee6a8`, red `#ff6b6b`, accent `#5b8cff`).
- Typography uses Inter for text and JetBrains Mono for identifiers such
  as instance IDs and commit SHAs, with system-font fallbacks so the page
  renders even without network access to Google Fonts.
- Cards use a subtle gradient, border and hover lift; the health chip
  carries a pulsing dot animation for a live-ops feel.
- The grid uses `repeat(auto-fit, minmax(...))`, so the layout is
  responsive from phone to desktop widths without media-query churn.
  One media query tightens spacing on very small screens.

### `app/requirements-dev.txt` → `requirements-dev.txt` (repository root)

`requirements-dev.txt` includes `app/requirements.txt` via `-r` and adds
pytest. Installing this one file gives a contributor everything needed to
run both the app and the test suite, while the Docker image continues to
install only the runtime file.

### `tests/test_app.py`

The pytest suite (detailed in section 6). It runs from the repository
root without extra configuration because it inserts the repository root
into `sys.path` before importing the application package.

### `Dockerfile`

Explained in section 4.

### `.dockerignore`

Keeps the build context minimal and the image free of development
artifacts: VCS data, tests, docs, placeholder directories, virtualenvs,
bytecode caches and the Dockerfile itself are all excluded. This shrinks
the context upload and guarantees the image cannot accidentally contain
local tooling.

### `.gitignore`

Standard Python exclusions (`__pycache__`, `*.pyc`, `.venv`,
`.pytest_cache`) plus editor and OS noise files.

### `scripts/.gitkeep`, `infrastructure/iam/.gitkeep`

Git cannot track empty directories, so these placeholders preserve the
folder layout for later phases (deployment scripts and IAM policy
documents respectively). They contain no code and no credentials.

### `docs/phase-1-application.md`

This document.

### `README.md`

Operator-facing instructions: installation, environment variables,
endpoints, test/build/run commands, expected outputs and troubleshooting.

---

## 3. Flask application flow

1. A request arrives at Gunicorn on port 8080.
2. Gunicorn's worker passes the WSGI environ to the Flask `app` object.
3. Flask matches the URL rule (`/`, `/health`, `/version`, `/api/info`).
4. The view calls `metadata()` (or one of the lighter helpers), which
   reads environment variables through `_env()` and the hostname through
   `socket.gethostname()` at that moment — never cached at import time.
   Reading at request time matters for rolling deployments: a container
   restarted with new `BUILD_NUMBER` or `INSTANCE_ID` values reflects
   them on its very next response.
5. For `/`, the metadata dictionary is handed to Jinja2, which renders
   `index.html` and links `static/style.css` via Flask's `url_for`.
   For the JSON routes, `jsonify` serializes the dictionary and sets the
   `Content-Type: application/json` header.
6. `/health` additionally consults `_force_unhealthy()` to choose between
   HTTP 200 and HTTP 503 — the single decision point a deployment system
   needs.

---

## 4. Gunicorn and the Dockerfile

**Why Gunicorn.** Flask's built-in server is single-threaded and intended
for development only. Gunicorn is a production WSGI server that pre-forks
worker processes, isolating requests so a crash in one worker does not
take the service down. The image runs it with 2 workers and 4 threads —
enough concurrency for a dashboard service on a small EC2 instance while
staying lightweight.

**Dockerfile walkthrough.**

1. `FROM python:3.12-slim` — the requested slim Python 3.12 base,
   roughly one quarter the size of the full image, with no toolchain
   baggage.
2. `ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1` — no `.pyc`
   files littering the image and logs emitted immediately, both valuable
   when reading Jenkins console output.
3. `RUN useradd --create-home --uid 10001 rolldeploy` — creates the
   unprivileged runtime user before any application files exist.
4. `WORKDIR /srv` and copying `requirements.txt` **before** the source —
   dependency installation becomes its own cacheable layer, so a source
   change does not trigger a pip reinstall.
5. `pip install --no-cache-dir` — installs only Flask and Gunicorn,
   keeping the image small.
6. `COPY app/ ./app/` — places the package under `/srv/app`, mirroring
   the repository layout so the import path `app.app:app` is identical
   inside the container and inside the pytest suite. Templates and
   static assets travel with the package in the same layer.
7. The `ENV` block sets metadata defaults (`APP_VERSION`, `BUILD_NUMBER`,
   `GIT_COMMIT`, `INSTANCE_ID`, `AVAILABILITY_ZONE`, `FORCE_UNHEALTHY`).
   These are defaults only; every one of them can be overridden with
   `-e` at `docker run` time, which is exactly how Jenkins will inject
   build identifiers and how AWS instance data will be attached in later
   phases. No secrets appear anywhere in this file.
8. `EXPOSE 8080` documents the listening port.
9. `HEALTHCHECK` (section 5).
10. `USER rolldeploy` — after all root-requiring steps are complete, the
    process drops to the non-root user; the application never runs as
    root.
11. `CMD ["gunicorn", "--bind", "0.0.0.0:8080", ...]` — binds on all
    interfaces so the container port mapping reaches it, runs with the
    working directory `/srv` (via `--chdir`) where the `app` package
    resides, and names the WSGI callable as `app.app:app` (package
    `app`, module `app.py`, attribute `app`).

---

## 5. Health checks

Two layers cooperate:

- **Application level.** `/health` answers JSON describing status, name
  and version, with HTTP 200 normally and HTTP 503 when
  `FORCE_UNHEALTHY` is truthy. The 503 path is the rehearsal for
  automated rollback: a later-phase deployment script will poll this
  endpoint after updating each instance and revert that instance if it
  reports failure.
- **Container level.** The Dockerfile `HEALTHCHECK` runs a pure
  standard-library Python one-liner every 30 seconds (5-second timeout,
  10-second start period, 3 retries) that performs a GET against
  `http://127.0.0.1:8080/health` and exits non-zero unless the status is
  exactly 200. Using `urllib.request` avoids curl/wget, which slim
  images do not contain. When the probe keeps failing, Docker marks the
  container `unhealthy`, visible through
  `docker inspect --format='{{json .State.Health.Status}}' <container>`.

Because both layers read the same endpoint and the same environment
switch, forcing `FORCE_UNHEALTHY=true` produces a browser-visible red
dashboard, a 503 API response and an `unhealthy` container from one
single change.

---

## 6. Environment variables and testing strategy

**Variables.** `APP_VERSION`, `BUILD_NUMBER`, `GIT_COMMIT`,
`INSTANCE_ID` and `AVAILABILITY_ZONE` carry deployment metadata and
default to release/version-like values (`local`, `1.0.0`) so the
application runs standalone. `FORCE_UNHEALTHY` defaults to `false` and
accepts `1`/`true`/`yes`/`on` as truthy. Values are read per request,
and whitespace-only values fall back to defaults.

**Test approach.** The suite uses Flask's `test_client`, so requests are
served in-process with no sockets, threads or Docker involved; it is
fast, deterministic and CI-friendly. A fixture deletes all six metadata
variables before each test and builds a fresh app instance, guaranteeing
tests cannot leak state into one another. Environment scenarios are
injected with pytest's `monkeypatch`, which automatically restores the
original process environment after each test.

**Coverage map.**

- Homepage: HTTP 200; rendered dashboard contains the application name,
  rolling-deployment, AWS, Jenkins and Docker labels; the real hostname
  appears in the HTML.
- Health: healthy payload and 200; `FORCE_UNHEALTHY=true` yields 503 and
  `"unhealthy"`; `1` also triggers 503; `false` keeps 200.
- Version: defaults (`1.0.0`, `local`, `local`) and injected
  `APP_VERSION`/`BUILD_NUMBER`/`GIT_COMMIT` round-trip correctly.
- Metadata: `/api/info` returns every expected field with defaults, and
  reflects all five injected variables.
- Environment handling: blank/whitespace-only values fall back to
  defaults; the module-level `app` object exists for Gunicorn.

Run everything from the repository root with `pytest -v`.

---

## 7. How the pieces will connect in later phases

The endpoints built here are the contract the rest of the project will
rely on: Jenkins will stamp `BUILD_NUMBER` and `GIT_COMMIT` into each
container it runs, the EC2 user-data script will attach `INSTANCE_ID`
and `AVAILABILITY_ZONE`, the rolling script will treat `/health` as the
gate between update batches, and `/api/info` will provide the audit
snapshot proving which exact build is live on which instance. Nothing in
Phase 1 needs to change for those phases to proceed.
