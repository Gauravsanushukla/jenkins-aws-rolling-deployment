#!/usr/bin/env bash
# RollDeploy — rolling deployment orchestrator (Phase 2).
#
# Runs on the Jenkins EC2 instance (i-0b354aad283b914f7) as part of the
# pipeline's "Execute deployment" stage. It drives the two application
# servers through AWS Systems Manager, coordinates ALB target registration
# and performs automatic rollback when a server or health check fails.
#
# Required environment (all exported by the Jenkinsfile):
#   AWS_REGION, AWS_DEFAULT_REGION, AWS_PAGER
#   TG_ARN                 Target group ARN (resolved by the pipeline)
#   ECR_REGISTRY, IMAGE, IMAGE_TAG
#   APP_VERSION, BUILD_NUMBER, GIT_COMMIT
#   APP_SERVER_1, APP_SERVER_2
#   DEPLOY_FORCE_FAILURE   "true" when FORCE_DEPLOYMENT_FAILURE was checked
#
# Deployment logic:
#   * If neither application server currently runs the RollDeploy container
#     (initial deployment), deploy to both servers, register both targets
#     and wait for both to be healthy.
#   * Otherwise update one server at a time: confirm the OTHER server is a
#     healthy target, deregister the current server, drain connections,
#     deploy the new image, verify local health, re-register and wait for
#     healthy — then move to the next server. Both servers are never removed
#     from the load balancer at the same time.
#
# Rollback contract:
#   * If a server's deployment or health gate fails, restore that server's
#     previous release (deploy-container.sh RD_MODE=restore), register the
#     target and verify health before continuing.
#   * The orchestrator tracks every server already moved to the new release.
#     If a later server fails, each already-updated server is restored to
#     its previous release, one server at a time, with health verification.
#   * If rollback cannot restore a healthy target, the script stops and
#     reports failure clearly. The remaining healthy target is never
#     deregistered.

set -euo pipefail

AWS_REGION="${AWS_REGION:?AWS_REGION is required}"
AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-$AWS_REGION}"
export AWS_REGION AWS_DEFAULT_REGION
export AWS_PAGER=''

TG_ARN="${TG_ARN:?TG_ARN is required}"
ECR_REGISTRY="${ECR_REGISTRY:?ECR_REGISTRY is required}"
IMAGE="${IMAGE:?IMAGE is required}"
IMAGE_TAG="${IMAGE_TAG:?IMAGE_TAG is required}"
APP_VERSION="${APP_VERSION:?APP_VERSION is required}"
BUILD_NUMBER="${BUILD_NUMBER:?BUILD_NUMBER is required}"
GIT_COMMIT="${GIT_COMMIT:?GIT_COMMIT is required}"
APP_SERVER_1="${APP_SERVER_1:?APP_SERVER_1 is required}"
APP_SERVER_2="${APP_SERVER_2:?APP_SERVER_2 is required}"
DEPLOY_FORCE_FAILURE="${DEPLOY_FORCE_FAILURE:-false}"

SSM_DOCUMENT='AWS-RunShellScript'
SSM_TIMEOUT=600

UPDATED_SERVERS=()   # servers successfully moved to the new release this run

log() { printf '[rolling-deploy] %s\n' "$*"; }
die() { printf '[rolling-deploy] FATAL: %s\n' "$*" >&2; exit 1; }

require_tool() {
    command -v "$1" >/dev/null 2>&1 || die "required tool '$1' not found on Jenkins host"
}

require_tool aws
require_tool python3
require_tool curl

# ---------------------------------------------------------------------------
# SSM helpers
# ---------------------------------------------------------------------------

# Serialize the remote payload safely. The deploy-container.sh file and its
# RD_* inputs are transported as a single multi-line shell command built by
# Python and emitted as a JSON parameters document for AWS-RunShellScript:
#   1. the payload script is written to disk inside a quoted heredoc
#      delimited by RD_SCRIPT_EOF, so its own quoting is inert;
#   2. the inputs are written as plain KEY=VALUE lines inside a quoted
#      heredoc delimited by RD_ENV_EOF, then exported by sourcing that
#      file with `set -a` — no value is ever re-evaluated through nested
#      shell quoting on the orchestrator side.
build_ssm_payload() {
    # $1 = RD_MODE value ("deploy" or "restore")
    python3 - "$1" <<'PY'
import json
import os
import sys

mode = sys.argv[1]

with open('scripts/deploy-container.sh', 'r', encoding='utf-8') as fh:
    payload_script = fh.read().rstrip('\n')

env_lines = [
    "RD_REGION={}".format(os.environ['AWS_REGION']),
    "RD_REGISTRY={}".format(os.environ['ECR_REGISTRY']),
    "RD_MODE={}".format(mode),
    "RD_FORCE_UNHEALTHY={}".format(os.environ.get('DEPLOY_FORCE_FAILURE', 'false')),
]
if mode == 'deploy':
    env_lines += [
        "RD_IMAGE={}".format(os.environ['IMAGE']),
        "RD_APP_VERSION={}".format(os.environ['APP_VERSION']),
        "RD_BUILD_NUMBER={}".format(os.environ['BUILD_NUMBER']),
        "RD_GIT_COMMIT={}".format(os.environ['GIT_COMMIT']),
    ]

remote_script = "\n".join([
    "mkdir -p /var/lib/rolldeploy",
    'cat > /var/lib/rolldeploy/deploy-container.sh <<"RD_SCRIPT_EOF"',
    payload_script,
    "RD_SCRIPT_EOF",
    'cat > /var/lib/rolldeploy/deploy.env <<"RD_ENV_EOF"',
    "\n".join(env_lines),
    "RD_ENV_EOF",
    "set -a",
    ". /var/lib/rolldeploy/deploy.env",
    "set +a",
    "bash /var/lib/rolldeploy/deploy-container.sh",
])

document = {
    "commands": [remote_script],
    "executionTimeout": "600",
}

sys.stdout.write(json.dumps(document))
PY
}

build_probe_payload() {
    # JSON document that reports whether a rolldeploy container exists.
    python3 - <<'PY'
import json

remote_script = (
    'if docker inspect rolldeploy >/dev/null 2>&1; then echo RD_PRESENT; '
    'else echo RD_ABSENT; fi'
)

document = {
    "commands": [remote_script],
    "executionTimeout": "120",
}

sys.stdout.write(json.dumps(document))
PY
}

ssm_send() {
    # $1 = instance id, $2 = JSON payload text; prints the CommandId.
    local instance="$1"
    local payload="$2"
    aws ssm send-command \
        --document-name "$SSM_DOCUMENT" \
        --targets "Key=InstanceIds,Values=${instance}" \
        --parameters "$payload" \
        --timeout-seconds "$SSM_TIMEOUT" \
        --region "$AWS_REGION" \
        --query 'Command.CommandId' \
        --output text
}

ssm_invocation_id() {
    # $1 = instance id, $2 = command id; prints the invocation id or nothing.
    aws ssm list-command-invocations \
        --command-id "$2" \
        --instance-id "$1" \
        --query 'CommandInvocations[0].CommandInvocationId' \
        --output text \
        --region "$AWS_REGION" 2>/dev/null || true
}

ssm_invocation_field() {
    # $1 = invocation id, $2 = instance id, $3 = query field; prints value.
    aws ssm get-command-invocation \
        --command-invocation-id "$1" \
        --instance-id "$2" \
        --query "$3" \
        --output text \
        --region "$AWS_REGION" 2>/dev/null || true
}

ssm_wait() {
    # $1 = instance id, $2 = command id. Poll until the invocation reaches a
    # terminal status; tolerate the invocation not being listed yet.
    local instance="$1"
    local command_id="$2"
    local invocation_id='' status='' i
    for i in $(seq 1 90); do
        invocation_id="$(ssm_invocation_id "$instance" "$command_id")"
        if [ -n "$invocation_id" ] && [ "$invocation_id" != 'None' ]; then
            status="$(ssm_invocation_field "$invocation_id" "$instance" 'Status')"
            case "$status" in
                Success)
                    log "SSM command ${command_id} succeeded on ${instance}"
                    return 0
                    ;;
                Failed|Cancelled|TimedOut)
                    printf '[rolling-deploy] SSM command on %s ended with status %s\n' \
                        "$instance" "$status" >&2
                    return 1
                    ;;
            esac
        fi
        sleep 5
    done
    printf '[rolling-deploy] SSM command %s on %s never reached a terminal status\n' \
        "$command_id" "$instance" >&2
    return 1
}

ssm_print_output() {
    # $1 = instance id, $2 = command id — echo captured stdout/stderr for the log.
    local instance="$1"
    local command_id="$2"
    local invocation_id stdout stderr
    invocation_id="$(ssm_invocation_id "$instance" "$command_id")"
    stdout="$(ssm_invocation_field "$invocation_id" "$instance" 'StandardOutputContent')"
    stderr="$(ssm_invocation_field "$invocation_id" "$instance" 'StandardErrorContent')"
    printf '[rolling-deploy] --- SSM stdout (%s) ---\n%s\n' "$instance" "$stdout"
    printf '[rolling-deploy] --- SSM stderr (%s) ---\n%s\n' "$instance" "$stderr"
}

# ---------------------------------------------------------------------------
# Target group helpers
# ---------------------------------------------------------------------------

target_health() {
    # Print the ALB health of a target: healthy|unhealthy|unused|initial|
    # draining|not-registered
    aws elbv2 describe-target-health \
        --target-group-arn "$TG_ARN" \
        --targets "Id=$1,Port=8080" \
        --query 'TargetHealthDescriptions[0].TargetHealth.State' \
        --output text \
        --region "$AWS_REGION"
}

wait_target_state() {
    # $1 = instance, $2 = desired state, $3 = label for log messages
    local instance="$1" desired="$2" label="$3"
    local state='' i
    for i in $(seq 1 40); do
        state="$(target_health "$instance")"
        if [ "$state" = "$desired" ]; then
            log "target ${instance} is ${label} (${state})"
            return 0
        fi
        sleep 10
    done
    printf '[rolling-deploy] target %s never reached state %s (last state %s)\n' \
        "$instance" "$desired" "${state:-unknown}" >&2
    return 1
}

register_target() {
    aws elbv2 register-targets \
        --target-group-arn "$TG_ARN" \
        --targets "Id=$1,Port=8080" \
        --region "$AWS_REGION"
    log "registered target $1"
}

deregister_target() {
    aws elbv2 deregister-targets \
        --target-group-arn "$TG_ARN" \
        --targets "Id=$1,Port=8080" \
        --region "$AWS_REGION"
    log "deregistered target $1"
}

wait_deregistered() {
    # Wait for connection draining and full deregistration.
    wait_target_state "$1" 'unused' 'fully deregistered'
}

target_registered() {
    local state
    state="$(target_health "$1")"
    case "$state" in
        not-registered|unused) return 1 ;;
        *) return 0 ;;
    esac
}

# ---------------------------------------------------------------------------
# Deployment primitives
# ---------------------------------------------------------------------------

ssm_run_and_wait() {
    # $1 = instance, $2 = mode ("deploy" or "restore")
    local instance="$1" mode="$2"
    local payload command_id
    payload="$(build_ssm_payload "$mode")"
    command_id="$(ssm_send "$instance" "$payload")"
    if [ -z "$command_id" ] || [ "$command_id" = 'None' ]; then
        printf '[rolling-deploy] SSM send-command returned no CommandId for %s\n' \
            "$instance" >&2
        return 1
    fi
    log "SSM command ${command_id} dispatched to ${instance} (mode=${mode})"
    if ! ssm_wait "$instance" "$command_id"; then
        ssm_print_output "$instance" "$command_id"
        return 1
    fi
    ssm_print_output "$instance" "$command_id"
    return 0
}

ssm_probe_stdout() {
    # $1 = instance; prints RD_PRESENT or RD_ABSENT, or nothing on failure.
    local instance="$1"
    local payload command_id invocation_id
    payload="$(build_probe_payload)"
    command_id="$(ssm_send "$instance" "$payload")"
    if [ -z "$command_id" ] || [ "$command_id" = 'None' ]; then
        return 1
    fi
    if ! ssm_wait "$instance" "$command_id"; then
        ssm_print_output "$instance" "$command_id"
        return 1
    fi
    ssm_print_output "$instance" "$command_id"
    invocation_id="$(ssm_invocation_id "$instance" "$command_id")"
    ssm_invocation_field "$invocation_id" "$instance" 'StandardOutputContent'
}

has_rolldeploy_container() {
    # True when the server reports a running rolldeploy container through SSM.
    local stdout
    stdout="$(ssm_probe_stdout "$1")"
    grep -q 'RD_PRESENT' <<<"$stdout"
}

restore_updated_servers() {
    # Restore every server already moved to the new release, one at a time.
    local server
    for server in "${UPDATED_SERVERS[@]:-}"; do
        [ -n "$server" ] || continue
        log "=== rollback: restoring previous release on ${server} ==="
        if ssm_run_and_wait "$server" 'restore'; then
            register_target "$server" || die "register-targets failed for ${server} during rollback"
            if wait_target_state "$server" 'healthy' 'healthy after rollback'; then
                log "rollback verified healthy on ${server}"
            else
                printf '[rolling-deploy] CRITICAL: rollback could not restore a healthy target on %s; stopping\n' "$server" >&2
                printf '[rolling-deploy] the remaining healthy target is left registered and serving traffic\n' >&2
                die "rollback failed on ${server}"
            fi
        else
            register_target "$server" || die "register-targets failed for ${server} during rollback"
            wait_target_state "$server" 'healthy' 'healthy after rollback attempt' \
                || die "rollback attempt on ${server} did not produce a healthy target"
            die "rollback command failed on ${server}"
        fi
    done
}

deploy_to_server() {
    # Full single-server update sequence. Returns non-zero on failure AFTER
    # attempting rollback, so the caller can restore already-updated servers.
    local instance="$1"
    local other="$2"
    log "=== updating server ${instance} (peer ${other}) ==="

    if ! target_registered "$other" || [ "$(target_health "$other")" != 'healthy' ]; then
        log "peer target ${other} is not healthy; refusing to update ${instance} to avoid removing both targets"
        return 1
    fi
    log "peer target ${other} confirmed healthy before updating ${instance}"

    deregister_target "$instance"
    wait_deregistered "$instance" \
        || { log "deregistration/draining did not complete for ${instance}"; return 1; }

    if ! ssm_run_and_wait "$instance" 'deploy'; then
        log "deployment failed on ${instance}; attempting rollback to previous release"
        if ssm_run_and_wait "$instance" 'restore'; then
            register_target "$instance" || die "register-targets failed for ${instance} during rollback"
            wait_target_state "$instance" 'healthy' 'healthy after rollback' \
                || die "rollback on ${instance} did not produce a healthy target"
            log "rollback succeeded on ${instance}; previous release restored and verified healthy"
        else
            register_target "$instance" || die "register-targets failed for ${instance} during rollback"
            wait_target_state "$instance" 'healthy' 'healthy after rollback attempt' \
                || die "rollback on ${instance} did not produce a healthy target"
            die "rollback command failed on ${instance}"
        fi
        log "deployment failed on ${instance}; previous release restored and verified healthy"
        return 1
    fi

    register_target "$instance"
    if ! wait_target_state "$instance" 'healthy' 'healthy on new release'; then
        log "target ${instance} failed to become healthy on the new release; attempting rollback"
        if ssm_run_and_wait "$instance" 'restore'; then
            register_target "$instance" || die "register-targets failed for ${instance} during rollback"
            wait_target_state "$instance" 'healthy' 'healthy after rollback' \
                || die "rollback on ${instance} did not produce a healthy target"
            log "rollback succeeded on ${instance} after ALB health failure"
        else
            register_target "$instance" || die "register-targets failed for ${instance} during rollback"
            wait_target_state "$instance" 'healthy' 'healthy after rollback attempt' \
                || die "rollback on ${instance} did not produce a healthy target"
            die "rollback command failed on ${instance}"
        fi
        log "deployment failed on ${instance}; previous release restored and verified healthy"
        return 1
    fi

    UPDATED_SERVERS+=("$instance")
    log "server ${instance} now serves ${APP_VERSION} (${IMAGE_TAG})"
    return 0
}

initial_deployment() {
    local server
    for server in "$APP_SERVER_1" "$APP_SERVER_2"; do
        log "=== initial deployment: server ${server} ==="
        if ! ssm_run_and_wait "$server" 'deploy'; then
            log "initial deployment failed on ${server}"
            restore_updated_servers
            die "initial deployment failed on ${server}"
        fi
        register_target "$server"
        UPDATED_SERVERS+=("$server")
    done
    for server in "$APP_SERVER_1" "$APP_SERVER_2"; do
        if ! wait_target_state "$server" 'healthy' 'healthy after initial deployment'; then
            log "target ${server} did not become healthy after initial deployment"
            restore_updated_servers
            die "initial deployment incomplete: ${server} never became healthy"
        fi
    done
    log 'initial deployment complete: both targets healthy'
}

rolling_update() {
    if ! deploy_to_server "$APP_SERVER_1" "$APP_SERVER_2"; then
        restore_updated_servers
        die 'rolling update failed on the first server; no servers were left on the new release'
    fi
    if ! deploy_to_server "$APP_SERVER_2" "$APP_SERVER_1"; then
        # Second server failed: the first server is already on the new
        # release, so restore it to its previous release as well.
        restore_updated_servers
        die 'rolling update failed on the second server; updated servers were restored where possible'
    fi
    log 'rolling update complete: both servers verified healthy on the new release'
}

main() {
    log "release ${APP_VERSION} build ${BUILD_NUMBER} commit ${GIT_COMMIT}"
    log "image ${IMAGE}"

    if has_rolldeploy_container "$APP_SERVER_1" || has_rolldeploy_container "$APP_SERVER_2"; then
        log 'existing deployment detected; executing rolling update'
        rolling_update
    else
        log 'no existing deployment detected; executing initial deployment'
        initial_deployment
    fi

    log 'rolling-deploy.sh finished successfully'
}

main "$@"
