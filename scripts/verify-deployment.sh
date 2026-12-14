#!/usr/bin/env bash
# RollDeploy — post-deployment verification gate (Phase 2).
#
# Runs on the Jenkins EC2 instance after rolling-deploy.sh succeeds. It is
# the pipeline's independent final check that the release actually serves
# traffic through the load balancer with the expected version and build.
#
# Checks performed, all through existing AWS resources and the ALB DNS name:
#   1. Both application targets are registered and healthy in rolldeploy-tg.
#   2. The ALB responds on the health endpoint via its DNS name.
#   3. The ALB serves the deployed version and Jenkins build number,
#      proving the new release (not a stale target) answers traffic.
#   4. /api/info served through the ALB reports RollDeploy metadata.
#
# JSON responses are parsed with python3 (already baseline tooling on the
# Jenkins host) instead of jq, so no extra dependency is required.
#
# Required environment (exported by the Jenkinsfile):
#   AWS_REGION, TG_ARN, ALB_NAME, APP_VERSION, BUILD_NUMBER,
#   APP_SERVER_1, APP_SERVER_2

set -Eeuo pipefail

AWS_REGION="${AWS_REGION:?AWS_REGION is required}"
export AWS_REGION
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-$AWS_REGION}"
export AWS_PAGER=''

TG_ARN="${TG_ARN:?TG_ARN is required}"
ALB_NAME="${ALB_NAME:?ALB_NAME is required}"
APP_VERSION="${APP_VERSION:?APP_VERSION is required}"
BUILD_NUMBER="${BUILD_NUMBER:?BUILD_NUMBER is required}"
GIT_COMMIT="${GIT_COMMIT:?GIT_COMMIT is required}"
APP_SERVER_1="${APP_SERVER_1:?APP_SERVER_1 is required}"
APP_SERVER_2="${APP_SERVER_2:?APP_SERVER_2 is required}"

log() { printf '[verify-deployment] %s\n' "$*"; }
die() { printf '[verify-deployment] FATAL: %s\n' "$*" >&2; exit 1; }

require_tool() {
    command -v "$1" >/dev/null 2>&1 || die "required tool '$1' not found"
}

require_tool aws
require_tool curl
require_tool python3

target_health() {
    local out
    if ! out="$(aws elbv2 describe-target-health \
        --target-group-arn "$TG_ARN" \
        --targets "Id=$1,Port=8080" \
        --query 'TargetHealthDescriptions[0].TargetHealth.State' \
        --output text \
        --region "$AWS_REGION")"; then
        printf 'ERROR\n'
        return 0
    fi
    out="${out##*$'\n'}"
    printf '%s\n' "$out"
}

wait_target_healthy() {
    # AWS CLI errors are retried; only a stable non-healthy state fails.
    local instance="$1" state='' i last_error=''
    for i in $(seq 1 40); do
        state="$(target_health "$instance")"
        if [ "$state" = 'healthy' ]; then
            log "target ${instance} reports healthy"
            return 0
        fi
        if [ "$state" != 'ERROR' ] && [ -n "$state" ]; then
            last_error="$state"
        fi
        sleep 10
    done
    die "target ${instance} did not become healthy (last observed state ${last_error:-unknown})"
}

alb_dns() {
    aws elbv2 describe-load-balancers \
        --names "$ALB_NAME" \
        --query 'LoadBalancers[0].DNSName' \
        --output text \
        --region "$AWS_REGION"
}

check_endpoint() {
    local path="$1" body
    body=$(curl -fsS --max-time 8 "${BASE_URL}/${path}") || die "ALB /${path} request failed"
    log "ALB /${path} payload: ${body}"
    BODY="$body" python3 - "$path" <<'PY'
import json
import os
import sys

env = os.environ
expected = {"app_name": "RollDeploy"}
path = sys.argv[1]
if path == "health":
    expected.update(status="healthy", version=env["APP_VERSION"])
elif path == "version":
    expected.update(version=env["APP_VERSION"], build_number=env["BUILD_NUMBER"], git_commit=env["GIT_COMMIT"])
elif path == "api/info":
    expected.update(app_version=env["APP_VERSION"], build_number=env["BUILD_NUMBER"],
                    git_commit=env["GIT_COMMIT"], health_status="healthy",
                    deployment_strategy="Rolling Deployment", cloud_provider="Amazon Web Services")
p = json.loads(env["BODY"])
if not isinstance(p, dict) or not expected.items() <= p.items():
    sys.exit(f"ALB /{path} did not match expected fields {expected}")
if path == "api/info" and p.get("instance_id") not in (env["APP_SERVER_1"], env["APP_SERVER_2"]):
    sys.exit("ALB /api/info returned an unexpected instance ID")
PY
}

main() {
    log 'verifying both application targets in the target group'
    wait_target_healthy "$APP_SERVER_1"
    wait_target_healthy "$APP_SERVER_2"

    log 'resolving load balancer DNS name'
    DNS="$(alb_dns)"
    [ -n "$DNS" ] && [ "$DNS" != 'None' ] || die "could not resolve DNS name for ALB ${ALB_NAME}"
    log "ALB DNS: ${DNS}"

    BASE_URL="http://${DNS}:80"

    check_endpoint health
    check_endpoint version
    check_endpoint api/info

    log 'VERIFICATION PASSED: both targets healthy and serving the new release through the ALB'
}

main "$@"
