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

set -euo pipefail

AWS_REGION="${AWS_REGION:?AWS_REGION is required}"
export AWS_REGION
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-$AWS_REGION}"
export AWS_PAGER=''

TG_ARN="${TG_ARN:?TG_ARN is required}"
ALB_NAME="${ALB_NAME:?ALB_NAME is required}"
APP_VERSION="${APP_VERSION:?APP_VERSION is required}"
BUILD_NUMBER="${BUILD_NUMBER:?BUILD_NUMBER is required}"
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
    aws elbv2 describe-target-health \
        --target-group-arn "$TG_ARN" \
        --targets "Id=$1,Port=8080" \
        --query 'TargetHealthDescriptions[0].TargetHealth.State' \
        --output text \
        --region "$AWS_REGION"
}

wait_target_healthy() {
    local instance="$1" state='' i
    for i in $(seq 1 40); do
        state="$(target_health "$instance")"
        if [ "$state" = 'healthy' ]; then
            log "target ${instance} reports healthy"
            return 0
        fi
        sleep 10
    done
    die "target ${instance} did not become healthy (last state ${state:-unknown})"
}

alb_dns() {
    aws elbv2 describe-load-balancers \
        --names "$ALB_NAME" \
        --query 'LoadBalancers[0].DNSName' \
        --output text \
        --region "$AWS_REGION"
}

# assert_json <python-expression over payload in variable `p`> <body> <label>
assert_json() {
    local expr="$1" body="$2" label="$3"
    if ! PY_EXPR="$expr" BODY="$body" python3 - <<'PY'
import json
import os
import sys

payload = json.loads(os.environ['BODY'])
result = eval(os.environ['PY_EXPR'], {'p': payload})
sys.exit(0 if result else 1)
PY
    then
        die "ALB response failed check: ${label}; body: ${body}"
    fi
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

    log 'checking ALB health endpoint'
    body="$(curl -sf "${BASE_URL}/health")" || die 'ALB /health request failed'
    log "ALB /health payload: ${body}"
    assert_json 'p.get("status") == "healthy" and p.get("app_name") == "RollDeploy"' \
        "$body" '/health reports healthy RollDeploy'

    log 'checking deployed version through the ALB'
    body="$(curl -sf "${BASE_URL}/version")" || die 'ALB /version request failed'
    log "ALB /version payload: ${body}"
    assert_json "p.get('version') == '${APP_VERSION}' and p.get('build_number') == '${BUILD_NUMBER}'" \
        "$body" "/version reports version ${APP_VERSION} and build ${BUILD_NUMBER}"

    log 'checking application metadata through the ALB'
    body="$(curl -sf "${BASE_URL}/api/info")" || die 'ALB /api/info request failed'
    log "ALB /api/info payload: ${body}"
    assert_json "p.get('app_name') == 'RollDeploy' and p.get('deployment_strategy') == 'Rolling Deployment' and p.get('cloud_provider') == 'Amazon Web Services'" \
        "$body" '/api/info reports RollDeploy rolling-deployment metadata'

    log 'VERIFICATION PASSED: both targets healthy and serving the new release through the ALB'
}

main "$@"
