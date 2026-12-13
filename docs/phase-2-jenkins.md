# Phase 2 — Jenkins Pipeline and Rolling Deployment

This document explains the Phase 2 deliverables end to end: what the
Jenkins pipeline does stage by stage, how each script works, every AWS CLI
command used, every health check and deployment decision, how to configure
the Jenkins job, and how to demonstrate an initial deployment, a version
update, and an automatic rollback. It is written for a viva: each claim maps
to a concrete file and command you can point to.

Phase 2 adds no AWS resources and runs no deployments from the development
machine. Every AWS interaction happens from the Jenkins EC2 instance
(`i-0b354aad283b914f7`) using its instance IAM role.

---

## 1. New files in Phase 2

| File | Runs where | Purpose |
|---|---|---|
| `Jenkinsfile` | Jenkins controller/agent | Declarative pipeline: tests, build, smoke test, push, deploy, verify |
| `VERSION` | repository | Single source of truth for the release version (read by the pipeline) |
| `scripts/deploy-container.sh` | Application servers, via SSM | Remote payload: ECR login, pull, stop, run, local health gate, rollback, state snapshot |
| `scripts/rolling-deploy.sh` | Jenkins host | Orchestrator: initial vs rolling deployment, SSM execution, ALB target handling, automatic rollback |
| `scripts/verify-deployment.sh` | Jenkins host | Final independent gate: target health, ALB endpoint content checks |
| `docs/phase-2-jenkins.md` | — | This document |
| `.gitattributes` | repository | Forces LF line endings for `*.sh`, `Jenkinsfile`, `VERSION`, `Dockerfile` |

The Phase 1 application, Dockerfile, tests and requirements files are
completely unchanged; Phase 2 only adds files. All script dependencies
(`bash`, `python3`, `curl`, AWS CLI v2, Docker, Git) are part of the stated
Jenkins-host baseline — JSON response parsing uses `python3`, so no extra
tooling such as `jq` is required anywhere.

---

## 2. Pipeline overview

```
Git push (VERSION + source)
        |
        v
Jenkins Pipeline (script from SCM, non-concurrent)
        |
        +-- Checkout
        +-- Prepare release metadata   (APP_VERSION, GIT_COMMIT, IMAGE_TAG)
        +-- Run pytest suite           (python:3.12-slim throwaway container)
        +-- Build Docker image         (tag: version-build-commit-timestamp)
        +-- Smoke test container       (port 18080; /health + /version checks)
        +-- Authenticate with ECR      (instance role -> get-login-password)
        +-- Push image to ECR          (immutable unique tag)
        +-- Discover ALB target group  (describe-target-groups -> TG_ARN)
        +-- Execute deployment         (rolling-deploy.sh via SSM)
        +-- Verify ALB target health   (verify-deployment.sh)
        +-- Deployment summary
```

### Environment variables set once, used everywhere

`AWS_REGION`, `AWS_DEFAULT_REGION` and `AWS_PAGER=''` are exported by the
pipeline environment block and re-exported by each script, so no AWS CLI
call anywhere depends on a user profile or interactive pager.

### Why unique image tags

The ECR repository uses immutable tags, meaning the same tag can never be
pushed twice. Every pipeline run therefore constructs
`<version>-b<build>-<commit>-<utc timestamp>`; for example
`2.0.0-b14-9f2c1a7-20260601T101530Z` style (the actual pattern is
`2.0.0-b14-9f2c1a7-20260601101530`). Collisions are impossible, and the
unique tag doubles as the deployment's identity in `/api/info` outputs and
rollback state files.

### Concurrency safety

`options { disableConcurrentBuilds() }` serializes pipeline runs. A build
triggered while another is running waits in the queue instead of racing the
running deployment for the same two application servers.

### FORCE_DEPLOYMENT_FAILURE parameter

A boolean pipeline parameter, default `false`. When checked, the pipeline
sets `DEPLOY_FORCE_FAILURE=true`, and only the remote deployment of the NEW
container receives `FORCE_UNHEALTHY=true`. Restores always run with
`FORCE_UNHEALTHY=false`. This lets an examiner watch a real rolling
deployment fail and roll back, after a known-good initial deployment,
without breaking anything permanently.

---

## 3. Stage-by-stage explanation

### Stage 1 — Checkout

`checkout scm` pulls the committed source. A defensive `sed -i 's/\r$//'`
normalizes CRLF to LF for the Jenkinsfile, VERSION file and all scripts, so
a repository accidentally touched by a Windows editor cannot break Linux
execution later.

### Stage 2 — Prepare release metadata

- `APP_VERSION` = trimmed contents of `VERSION`.
- `GIT_COMMIT` = `git rev-parse --short=8 HEAD`.
- `IMAGE_TAG` and full `IMAGE` URI composed from version, build number,
  commit and UTC timestamp.
- `DEPLOY_FORCE_FAILURE` derived from the pipeline parameter.

These values are echoed as a block for the console log, which is what an
examiner reads during the run.

### Stage 4 — Run pytest suite

The suite runs inside a throwaway `python:3.12-slim` container with the
workspace bind-mounted at `/workspace`:

```bash
docker run --rm -v "$PWD":/workspace -w /workspace \
    python:3.12-slim \
    bash -lc 'pip install --no-cache-dir --quiet -r requirements-dev.txt && python -m pytest -v'
```

This keeps the Jenkins host's Python untouched, guarantees a Python 3.12
interpreter regardless of host Python, and reproduces exactly the 14-test
Phase 1 suite (`tests/test_app.py`). A failing test aborts the pipeline
before any image is built, which is the quality gate.

### Stage 5 — Build Docker image

```bash
docker build -t rolldeploy:"${IMAGE_TAG}" .
```

Same Dockerfile validated in Phase 1: `python:3.12-slim`, non-root user,
Gunicorn on 0.0.0.0:8080, stdlib HEALTHCHECK.

### Stage 6 — Smoke test container

A temporary container maps host port **18080** (deliberately different from
the Jenkins UI port 8080 and the application port used on servers) and is
polled for up to 60 seconds:

- `GET /health` returns 200 with `"status":"healthy"`.
- `GET /version` contains the release's `APP_VERSION`.
- `GET /version` contains the Jenkins `BUILD_NUMBER`.

The container is removed in every outcome, including failure, where its logs
are dumped first. Only a passing smoke test allows a push.

### Stage 7 — Authenticate with Amazon ECR

```bash
aws ecr get-login-password --region ap-southeast-2 \
    | docker login --username AWS --password-stdin \
        523614425800.dkr.ecr.ap-southeast-2.amazonaws.com
```

The Jenkins instance IAM role authorizes this call. No permanent AWS
credentials exist in Jenkins, in files, or in the repository.

### Stage 8 — Push image to ECR

```bash
docker tag rolldeploy:"$IMAGE_TAG" "$IMAGE"
docker push "$IMAGE"
```

Because the tag embeds build number, commit and timestamp, the immutable
repository never rejects a push due to tag reuse.

### Stage 9 — Discover ALB target group

```bash
aws elbv2 describe-target-groups --names rolldeploy-tg \
    --query 'TargetGroups[0].TargetGroupArn' --output text
```

The resulting `TG_ARN` is exported for the deployment and verification
scripts. A missing or `None` ARN fails the stage explicitly.

### Stage 10 — Execute deployment

```bash
bash scripts/rolling-deploy.sh
```

Detailed in section 4.

### Stage 11 — Verify ALB target health

```bash
bash scripts/verify-deployment.sh
```

Detailed in section 6.

### Stage 12 — Deployment summary

Prints version, build, commit, image, target group ARN, both server IDs and
whether a forced failure rehearsal was requested, giving the console log a
single place to point at for the release record.

### Post actions

- `always`: removes the local `rolldeploy:<tag>` and full ECR reference from
  the Jenkins Docker cache so disks do not fill across builds.
- `failure`: prints guidance that rollback was attempted in stage 9.
- `success`: states both targets verified healthy.

---

## 4. scripts/rolling-deploy.sh — orchestrator

### Initial vs rolling detection

Before changing anything, the orchestrator asks each application server over
SSM whether a `rolldeploy` Docker container exists there:

```
docker inspect --format "{{.Name}}" rolldeploy >/dev/null 2>&1 && echo RD_PRESENT || echo RD_ABSENT
```

- **Neither server has the container:** initial deployment path — deploy to
  both servers sequentially via SSM, register both targets, then wait for
  both to be healthy.
- **At least one server has the container:** rolling update path.

### Safe SSM payload serialization

The orchestrator never builds the remote command through nested shell
quoting. Instead, a Python helper reads `scripts/deploy-container.sh`,
assembles the RD_* inputs as plain `KEY=VALUE` lines, and emits a JSON
document for the `AWS-RunShellScript` parameters. The single remote command
it produces does the following, in order:

1. `mkdir -p /var/lib/rolldeploy`
2. write the payload script to `/var/lib/rolldeploy/deploy-container.sh`
   inside a quoted heredoc delimited by `RD_SCRIPT_EOF`, so the payload's
   own quotes, `$` and backslashes are inert;
3. write the inputs to `/var/lib/rolldeploy/deploy.env` inside a quoted
   heredoc delimited by `RD_ENV_EOF`;
4. `set -a; . /var/lib/rolldeploy/deploy.env; set +a` — sourcing exports
   each `KEY=VALUE` without any value being re-evaluated by a shell;
5. `bash /var/lib/rolldeploy/deploy-container.sh`.

`json.dumps` produces the parameters document handed to
`aws ssm send-command`, so no fragile string surgery occurs anywhere on
the orchestrator side. This is the pattern the requirements call for:
Python serializes the remote shell script safely into JSON rather than
using nested shell quoting.

### SSM command lifecycle

1. `aws ssm send-command --document-name AWS-RunShellScript --targets Key=InstanceIds,Values=<id> --parameters <json> --timeout-seconds 600`
2. Poll `aws ssm list-command-invocations --command-id ... --instance-id ...`
   until the invocation exists, then `aws ssm get-command-invocation` for
   its `Status`.
3. `Success` proceeds; `Failed`, `Cancelled` or `TimedOut` fails that
   server's step.
4. In both outcomes the invocation's `StandardOutputContent` and
   `StandardErrorContent` are printed into the Jenkins console, so the
   remote log (including `[rolldeploy][...]` lines) is visible centrally.

### Target group operations

- Health: `aws elbv2 describe-target-health --target-group-arn $TG_ARN --targets Id=<id>,Port=8080`
- Register: `aws elbv2 register-targets ... Id=<id>,Port=8080`
- Deregister: `aws elbv2 deregister-targets ... Id=<id>,Port=8080`
- After deregistration the script waits (up to ~7 minutes, polling every
  10s) for the target's state to become `unused`, which is how connection
  draining and full deregistration are awaited before the container swap.

### Rolling update sequence, per server

For `APP_SERVER_1` with peer `APP_SERVER_2`, then the reverse:

1. Confirm the peer target is registered and healthy. If not, abort before
   deregistering anything: never leave both servers out of the target group.
2. Deregister the current server, wait for `unused` state (draining done).
3. Run the deploy payload via SSM (section 5).
4. Register the target again and wait for state `healthy` (up to ~7
   minutes, 10s polling).
5. Record the server in `UPDATED_SERVERS` and proceed to the next server.

### Rollback behavior

- If the deploy payload or the healthy-wait fails on a server, the
  orchestrator immediately runs the same payload in `restore` mode on that
  server, registers the target, and waits for healthy. Only a verified
  healthy restored target counts as rollback success; the script then exits
  non-zero so Jenkins marks the build failed.
- `UPDATED_SERVERS` tracks every server already moved to the new release.
  If the second server fails after the first succeeded, the orchestrator
  restores the FIRST server's previous release too, one server at a time,
  each with registration and healthy verification, before failing.
- If any restore cannot produce a healthy target, the script stops and
  reports the failure explicitly. It never deregisters the remaining
  healthy target, and it never prints a success message for an
  unverified rollback.

### Important guarantee

At every moment of a rolling update, at least one application server is
registered and healthy in the target group. Deregistration of the second
server happens only after the first is confirmed healthy on the new image.

---

## 5. scripts/deploy-container.sh — remote payload

Executed on each application server by SSM. Two modes:

- `RD_MODE=deploy`: deploy the new release.
- `RD_MODE=restore`: redeploy the stored previous release.

### State files

`/var/lib/rolldeploy/previous.image`, `previous.env`, `current.image`,
`current.env`. The previous release's image reference and deployment
environment (APP_VERSION, BUILD_NUMBER, GIT_COMMIT, INSTANCE_ID,
AVAILABILITY_ZONE) are captured before any change, which is what makes
container-level rollback deterministic.

### Host metadata via IMDSv2

The payload fetches the real instance ID and availability zone from the
host itself, using token-based IMDSv2 calls:

```
PUT http://169.254.169.254/latest/api/token   (token, TTL 60s)
GET .../latest/meta-data/instance-id
GET .../latest/meta-data/placement/availability-zone
```

These values are supplied to the container as INSTANCE_ID and
AVAILABILITY_ZONE, so the dashboard shows genuine host metadata even though
the Flask application itself still makes no AWS calls.

### Deploy sequence

1. Snapshot previous release (image + env) to state files.
2. ECR login with the instance role (`aws ecr get-login-password`).
3. `docker pull` the new image BEFORE stopping anything, so a pull failure
   leaves the running release untouched.
4. `docker rm -f rolldeploy` (only after the pull succeeded).
5. `docker run -d --name rolldeploy --restart unless-stopped -p 8080:8080`
   with `APP_VERSION`, `BUILD_NUMBER`, `GIT_COMMIT`, `INSTANCE_ID`,
   `AVAILABILITY_ZONE` and the controlled `FORCE_UNHEALTHY` value.
6. Write `current.*` state files.
7. Local verification (skipped only for the forced-failure rehearsal):
   - `curl /health` until it answers (60s window), requiring
     `"status":"healthy"`;
   - `curl /version` containing the expected `APP_VERSION`;
   - `curl /version` containing the expected `BUILD_NUMBER`.
8. If anything in the deploy path fails (except the deliberately forced
   container), the payload restores the previous release itself and exits
   non-zero, so even a network drop between orchestrator and server leaves
   a healthy previous container running.

### FORCE_UNHEALTHY handling

`RD_FORCE_UNHEALTHY` is `true` only when the pipeline parameter was
checked. In that case the local health gate for the NEW container is
skipped and the forced-unhealthy container is left running so the ALB
health check fails downstream; every restore path runs with `false`, so the
rollback container is always healthy.

---

## 6. scripts/verify-deployment.sh — final gate

Runs only after rolling-deploy.sh succeeds, and is deliberately
independent of the deployment script's own bookkeeping:

1. Both targets (`i-0a698f630ce3139dd`, `i-0149340162642eb33`) must report
   `healthy` in `rolldeploy-tg` via `describe-target-health`, each with its
   own wait loop.
2. Resolve the ALB DNS name:

   ```
   aws elbv2 describe-load-balancers --names rolldeploy-alb \
       --query 'LoadBalancers[0].DNSName' --output text
   ```

3. Through `http://<dns>:80`:
   - `/health` must return `"status": "healthy"` (parsed with `python3`);
   - `/version` must report exactly the release `APP_VERSION` and Jenkins
     `BUILD_NUMBER`, proving the new release (not a stale target) is
     serving;
   - `/api/info` must report RollDeploy, Rolling Deployment and Amazon Web
     Services metadata.

Any mismatch fails the pipeline, even though rolling-deploy.sh already
succeeded — the release must be provably live end to end.

---

## 7. Jenkins job configuration

1. On the Jenkins EC2 instance, confirm the host has Docker, Git, the AWS
   CLI v2, `python3`, `bash` and `curl` available on `PATH` for the
   `jenkins` user — all of these are part of the stated baseline tooling;
   no additional packages are needed by any Phase 2 script.
2. Jenkins → New Item → **Pipeline**:
   - Discard old builds: keep 20 (matches `buildDiscarder`).
   - Do not allow concurrent builds (the Jenkinsfile also enforces this
     with `disableConcurrentBuilds()`).
   - Build triggers: poll SCM (`H/5 * * * *`) or a GitHub/Jenkins webhook.
   - Pipeline → Definition: **Pipeline script from SCM**:
     - SCM: Git
     - Repository URL: this repository's remote (the exam environment's
       Git host URL)
     - Credentials: the same credential used for checkout if the repo is
       private; none if public
     - Branch: `*/main`
     - Script Path: `Jenkinsfile`
3. Run the job once so Jenkins reads parameters; the
   `FORCE_DEPLOYMENT_FAILURE` checkbox appears on subsequent builds
   (default unchecked).

Because the Jenkins EC2 instance carries an IAM role with ECR push, SSM
send-command and ELB describe/register/deregister permissions, no AWS
credentials are configured anywhere in Jenkins.

---

## 8. Demonstrating the project

### 8.1 Initial deployment of version 1.0.0

1. `VERSION` contains `1.0.0` (it already does).
2. Commit and push the repository (including `VERSION`, `Jenkinsfile`,
   `scripts/`, `docs/`, `.gitattributes`).
3. Trigger the Jenkins job. Watch the stages in order; the pytest stage
   shows 14 passing tests; the smoke test shows healthy/version/build
   checks on port 18080; the push stage shows the unique immutable tag.
4. In "Execute deployment", the log shows the initial deployment path
   (both servers receive the container), followed by register/wait loops.
5. "Verify ALB target health" prints both targets healthy and the ALB
   payloads. The summary stage prints the release record.
6. Open the ALB DNS name from the verification log in a browser to see
   the dashboard serving version 1.0.0 with both servers' metadata.

### 8.2 Rolling update to version 2.0.0

1. Edit `VERSION` from `1.0.0` to `2.0.0`. Commit and push. Nothing else
   changes.
2. Trigger the pipeline again. This time the detection step sees existing
   containers, so the rolling path runs:
   - peer health confirmation, deregister server 1, drain, deploy, verify,
     re-register, wait healthy;
   - the same for server 2.
3. During the run, refreshing the ALB URL in a browser keeps answering
   without errors, and `/version` through the ALB transitions from 1.0.0
   to 2.0.0 as targets flip.
4. The final verification stage proves both targets healthy on 2.0.0 with
   the new build number.

### 8.3 Demonstrating automatic rollback

1. Run the pipeline with **FORCE_DEPLOYMENT_FAILURE** checked (build after
   the successful 2.0.0 deployment).
2. Server 1 is deregistered; the forced container starts with
   `FORCE_UNHEALTHY=true`, so its local gate is skipped and after
   re-registration the ALB health check fails.
3. The orchestrator marks the step failed, immediately runs the restore
   payload on server 1, registers the target and waits for healthy — the
   console shows the previous image and its version/build being restored
   and verified.
4. The build ends FAILED with clear messages; no success claim is made.
   Throughout, server 2 (the remaining healthy target) is never
   deregistered.
5. Uncheck the parameter and rerun to return to a normal successful
   deployment.

---

## 9. Validation performed locally

The following was executed on the development machine without contacting
AWS:

- Phase 1 pytest suite re-run after all Phase 2 edits: all tests still pass
  (14/14, ~0.7s).
- Shell syntax validation with `bash -n` for all three scripts
  (`rolling-deploy.sh`, `deploy-container.sh`, `verify-deployment.sh`):
  no syntax errors.
- The SSM payload builder embedded in rolling-deploy.sh was exercised
  end-to-end inside a Linux `python:3.12-slim` container: the produced
  JSON document parsed, the heredoc framing (`RD_SCRIPT_EOF` /
  `RD_ENV_EOF`) held, the transported payload file passed `bash -n` and
  was byte-identical (after the intentional state-dir path substitution
  used by the validator) to the repository original, and sourcing the
  transported env file exported every RD_* variable verbatim.
- During that validation a real defect was found and fixed in
  rolling-deploy.sh: the builder now strips trailing newlines from the
  payload before heredoc transport, so the payload lands on the servers
  byte-exact rather than with an extra blank line appended.
- File endings were checked/normalized to LF for `*.sh`, `Jenkinsfile`,
  `VERSION` and `Dockerfile` via `.gitattributes` plus explicit
  normalization, since Linux SSM execution cannot tolerate CRLF.

## 10. Limitations and unverified behavior

- No live AWS deployment was executed from this machine, by design. The
  pipeline's AWS-facing behavior (SSM dispatch, ELB register/deregister,
  ECR push, ALB responses) is validated only by construction and syntax
  review; it must be exercised on the real Jenkins host during the exam.
- Target state waits poll every 10 seconds for up to ~7 minutes. Extremely
  slow ALB health transitions would surface as timeouts; the durations
  were chosen generously for a two-target demo environment.
- The rollback of a SECOND-server failure restores the first server's
  previous release via its stored `/var/lib/rolldeploy/previous.*` state;
  this works when at least one prior release exists (any deployment after
  the initial one). During the very first rollout there is no previous
  release to restore, and the scripts report this explicitly.
- The pipeline pushes one unique image tag per build and never deletes
  ECR images; over an exam session this accumulates images in the
  repository (harmless for a demonstration).
- `verify-deployment.sh` assumes the ALB listens on HTTP port 80 with a
  listener forwarding to `rolldeploy-tg`; if the listener uses a different
  port, adjust `BASE_URL` accordingly.
