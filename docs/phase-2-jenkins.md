# Phase 2 — Jenkins Pipeline and Rolling Deployment

This document explains the Phase 2 deliverables end to end: what the
Jenkins pipeline does stage by stage, how each script works, every AWS CLI
command used, every health check and deployment decision, how to configure
the Jenkins job, and how to demonstrate an initial deployment, a version
update, and an automatic rollback. It is written for a viva: each claim maps
to a concrete file and command you can point to.

Phase 2 adds no AWS resources and runs no deployments from the development
machine. Jenkins uses its EC2 role for ECR publishing, SSM and ALB APIs. Each application server uses its own role to pull from ECR.

---

## 1. New files in Phase 2

| File | Runs where | Purpose |
|---|---|---|
| `Jenkinsfile` | Jenkins controller/agent | Declarative pipeline: tests, build, smoke test, push, deploy, verify |
| `VERSION` | repository | Single source of truth for the release version (read by the pipeline) |
| `scripts/deploy-container.sh` | Application servers, via SSM | Remote payload: ECR login, pull, stop, run, local health gate, per-node verification and original-container restore |
| `scripts/rolling-deploy.sh` | Jenkins host | Orchestrator: initial vs rolling deployment, SSM execution, ALB target handling, automatic rollback |
| `scripts/rollout.py` | Jenkins host | SSM payload generation, polling, deployment decisions and rollback |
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
`2.0.0-b14-9f2c1a7-20260601101530`). The Docker image reference identifies the artifact. The application exposes version, build and commit through HTTP.

### Concurrency safety

`options { disableConcurrentBuilds() }` serializes pipeline runs. A build
triggered while another is running waits in the queue instead of racing the
running deployment for the same two application servers.

### FORCE_DEPLOYMENT_FAILURE parameter

A boolean pipeline parameter, default `false`. When checked, the pipeline
sets `DEPLOY_FORCE_FAILURE=true`, and only the remote deployment of the NEW
container receives `FORCE_UNHEALTHY=true`. Preflight rejects an unhealthy baseline. Rollback restarts the original healthy container with its original environment. This lets an examiner watch a real rolling
deployment fail and roll back, after a known-good initial deployment,
with SSM command output visible in the build log.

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

### Stage 3 — Run pytest suite

The suite runs inside a throwaway `python:3.12-slim` container with the
workspace bind-mounted at `/workspace`:

```bash
docker run --rm -v "$PWD":/workspace -w /workspace \
    python:3.12-slim \
    bash -lc 'pip install --no-cache-dir --quiet -r requirements-dev.txt && python -m pytest -v'
```

This keeps the Jenkins host's Python untouched, guarantees a Python 3.12
interpreter regardless of host Python, and runs the 14 application tests plus the offline deployment regression suite. A failing test aborts the pipeline
before any image is built, which is the quality gate.

### Stage 4 — Build Docker image

```bash
docker build -t rolldeploy:"${IMAGE_TAG}" .
```

Same Dockerfile validated in Phase 1: `python:3.12-slim`, non-root user,
Gunicorn on 0.0.0.0:8080, stdlib HEALTHCHECK.

### Stage 5 — Smoke test container

A temporary container maps host port **18080** (deliberately different from
the Jenkins UI port 8080 and the application port used on servers) and is
polled for up to 60 seconds:

- `GET /health` returns 200 with `"status":"healthy"`.
- `GET /version` contains the release's `APP_VERSION`.
- `GET /version` contains the Jenkins `BUILD_NUMBER`.

The container is removed in every outcome, including failure, where its logs
are dumped first. Only a passing smoke test allows a push.

### Stage 6 — Authenticate with Amazon ECR

```bash
aws ecr get-login-password --region ap-southeast-2 \
    | docker login --username AWS --password-stdin \
        523614425800.dkr.ecr.ap-southeast-2.amazonaws.com
```

The Jenkins instance IAM role authorizes this call. No permanent AWS
credentials exist in Jenkins, in files, or in the repository.

### Stage 7 — Push image to ECR

```bash
docker tag rolldeploy:"$IMAGE_TAG" "$IMAGE"
docker push "$IMAGE"
```

Because the tag embeds build number, commit and timestamp, the immutable
repository never rejects a push due to tag reuse.

### Stage 8 — Discover ALB target group

```bash
aws elbv2 describe-target-groups --names rolldeploy-tg \
    --query 'TargetGroups[0].TargetGroupArn' --output text
```

The resulting `TG_ARN` is exported for the deployment and verification
scripts. A missing or `None` ARN fails the stage explicitly.

### Stage 9 — Execute deployment

```bash
bash scripts/rolling-deploy.sh deploy
```

Detailed in section 4.

### Stage 10 — Verify ALB target health

```bash
bash scripts/rolling-deploy.sh verify
```

Detailed in section 6.

### Stage 11 — Deployment summary

Prints version, build, commit, image, target group ARN, both server IDs and
whether a forced failure rehearsal was requested, giving the console log a
single place to point at for the release record.

### Post actions

- `always`: removes the local `rolldeploy:<tag>` and full ECR reference from
  the Jenkins Docker cache so disks do not fill across builds.
- `failure`: points to the failing stage and its recovery evidence.
- `success`: states both targets verified healthy.

---

## 4. Deployment decisions and SSM

Jenkins runs the two application nodes through Systems Manager. The SSM agents initiate outbound connections. This uses the existing managed-node registration, IAM and command history without opening an application-server SSH port or distributing keys. The ALB accepts HTTP on port 80 and checks `/health` on target port 8080. The application servers are in public subnets for outbound access, with inbound application traffic restricted to the ALB security group.

`rolling-deploy.sh` calls the Python standard-library controller in `rollout.py`. It serializes the remote Bash script and shell-quoted environment values with `json.dumps`. It validates the resulting document before calling AWS. Both `commands` and `executionTimeout` contain lists of strings. A malformed document stops that operation locally.

The controller requests one instance per command, logs the returned CommandId and polls `get-command-invocation --command-id ... --instance-id ...`. A newly submitted command can temporarily return `InvocationDoesNotExist`. Polling has a deadline, and terminal output includes status details, exit code, stdout and stderr. Each invocation uses a host lock. An unconfirmed mutating invocation stops further action until its outcome can be reconciled.

Each probe lists all matching Docker containers, including stopped ones. Only a successful empty lookup with no stranded backup yields `ABSENT`. A present container must serve healthy, consistent metadata and match its local image ID. Unreachable SSM, Docker failures, stopped containers, malformed evidence, mixed presence and differing baseline releases block the rollout.

## 5. First release, rolling update and recovery

1. Jenkins probes both nodes and records each active container ID, image, version, build and commit. For a rolling update both targets must be healthy. Each application node logs into ECR with its own role and pulls the immutable candidate before the first drain.
2. For initial deployment, two confirmed absences authorize starting server 01, verifying it locally, registering it and waiting for ALB health. The same sequence then runs on server 02. Initial failure leaves any healthy first node available and reports the missing rollback baseline.
3. For subsequent releases the peer must be healthy before deregistration and after draining. The controller waits for both ALB state `unused` and reason `Target.NotRegistered`. It processes one node at a time.
4. The remote script checks the active container ID against preflight, reads instance ID and AZ with IMDSv2, and checks the candidate image locally. It stops and renames the original container to `rolldeploy-previous-<candidate build number>`. This retains all its Docker configuration, environment and image layers. The candidate runs as `rolldeploy` with `--restart unless-stopped -p 8080:8080`.
5. Each candidate must return HTTP 200 at `/health` and serve the expected version, build, commit and host identity. Jenkins checks the reported image reference, registers the node and waits for healthy before continuing.
6. A confirmed failed rollout restores affected nodes one at a time with a healthy peer. A restored container must match the original ID and release record and pass local and ALB health gates. A successful restore still fails the candidate build. Failure to confirm a restore stops further replacements.

## 6. Final release gate

The deploy stage saves the baseline in a build-specific checkpoint under Jenkins’ temporary workspace. The next stage checks its release identity, verifies the running image and release directly on each node through SSM, then runs `verify-deployment.sh`. That script checks each ALB target and the listener responses from `/health`, `/version` and `/api/info`. Sampling the listener alone cannot establish which image both nodes run.

A final verification failure enters the same recovery path. After all mandatory checks pass, the controller removes only the matching stopped backup containers. Cleanup warnings identify retained backups. The Jenkins post-action removes build image references only from the Jenkins host.

## 7. Jenkins job configuration

1. On the Jenkins EC2 instance, confirm the host has Docker, Git, the AWS
   CLI v2, `python3`, `bash` and `curl` available on `PATH` for the
   `jenkins` user — all of these are part of the stated baseline tooling;
   no additional packages are needed by any Phase 2 script.
2. Jenkins → New Item → **Pipeline**:
   - Discard old builds: keep 20 (matches `buildDiscarder`).
   - Do not allow concurrent builds (the Jenkinsfile also enforces this
     with `disableConcurrentBuilds()`).
   - Build triggers: manual for this project.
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

## 8. Manual demonstration

1. Review and push the deployment changes on `main`. Open the existing **RollDeploy-CICD** job, select **Build with Parameters**, leave **FORCE_DEPLOYMENT_FAILURE** unchecked and click **Build**. Keep `VERSION` at `1.0.0` for the first run.
2. In Console Output, confirm the checked-out commit and unique ECR image tag. Look for two successful SSM probes and `Initial deployment: both probes confirmed ABSENT`. Each node must report the intended release and a healthy ALB target before the next node starts.
3. Check **Verify ALB target health** for both instance IDs, healthy listener JSON and matching build/commit. The summary and green build follow these gates. Open the dashboard and compare its build with Jenkins.
4. After that success, a separately committed version change can demonstrate the rolling path. To measure availability, sample the ALB continuously from a client before, during and after that run. Retain timestamps, status codes, timeouts and release IDs. Target-health snapshots alone cannot establish uninterrupted availability.
5. After establishing a stable release, check **FORCE_DEPLOYMENT_FAILURE** on a later build. CI smoke still runs healthy. The candidate serves HTTP 503 on its host, the local gate fails, and rollback restores the original container before ALB registration. Verify the old image/build, both target states and the failed Jenkins result. Reset the parameter for subsequent builds.

## 9. Troubleshooting and limitations

| Console evidence | Operator action |
|---|---|
| AccessDenied, InvalidInstanceId, undeliverable or timed out | Use the logged instance and CommandId in Systems Manager Run Command history. Check managed-node online status, region, node egress and instance profiles. Jenkins needs SendCommand on the document and nodes, GetCommandInvocation, ECR publish and ALB describe/register/deregister. Nodes need SSM connectivity and ECR login/pull permissions. |
| Probe failed, mixed presence, mismatched baseline or stranded backup | Inspect both hosts through SSM with `docker ps -a --no-trunc`, inspect the named containers and compare each ALB target state. Reconcile to two known healthy containers on the same release, or explicitly establish a clean initial state before retrying. |
| Local health or version check failed | Check the remote stderr, `docker logs rolldeploy`, local `/health`, `/version` and `/api/info`. Verify port 8080, disk space, IMDSv2 access and the build's failure parameter. |
| Target remains draining or unhealthy | Inspect ALB target health reason codes, listener target group, enabled AZs, security groups, port and health-check path. Keep the serving peer registered. |
| Rollback stopped or Jenkins was interrupted | Inspect SSM command status first. Compare the active and backup IDs with the build log/checkpoint. Keep the healthy peer serving. Restore the recorded original container on the affected, drained host, verify its local endpoints, register it and wait for healthy before recovering its peer. Avoid pruning stopped containers or images during recovery. |
| Smoke test passes but listener returns the wrong release | Compare both direct SSM release records with the sampled listener JSON. Check DNS and listener forwarding. A healthy target can still serve a stale build. |

Run `python -m pytest -v` locally for application and mocked rollout tests. Mocked CLI results do not establish live IAM permissions, SSM delivery, ECR access, IMDS settings or ALB transitions. App hosts require Bash, Python 3, Docker, AWS CLI, curl and util-linux flock. Check the underlying resources during the manual Jenkins run. The existing two-node topology has one serving peer during each drain. Independent host failure or operator interruption can require manual recovery.

### Existing non-blocking warnings

- **Legacy Docker builder**. Evaluate BuildKit/buildx on the Jenkins host separately and validate the image and build cache before switching.
- **Docker credential-file warning**. Jenkins’ existing Docker login uses its role-issued ECR token. Restrict access to the Jenkins user’s Docker config and consider an ECR credential helper. Remote pulls use a temporary Docker config directory.
- **Jenkins Git tool warning**. Configure the installed Git binary under Manage Jenkins → Tools during maintenance. Check the commit printed by checkout.
- **Temporary filesystem threshold workaround**. Monitor actual free space and inodes in the Jenkins workspace and temporary filesystem. Size storage and restore appropriate monitoring thresholds before production.
- **Production follow-up**. Evaluate HTTPS on the ALB, storage retention for immutable images, and durable release audit records. The existing HTTP listener and public-subnet outbound design remain the demonstration architecture.
