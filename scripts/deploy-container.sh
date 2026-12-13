#!/usr/bin/env bash
# RollDeploy — remote deployment payload (Phase 2).
#
# This script NEVER runs on the Jenkins controller. rolling-deploy.sh ships it
# to an application server through AWS Systems Manager (AWS-RunShellScript)
# and executes it with the RD_* environment variables already exported by
# the SSM command document (see the Python JSON serializer in
# rolling-deploy.sh).
#
# Modes
#   RD_MODE=deploy    Deploy RD_IMAGE as the new release.
#   RD_MODE=restore   Redeploy the stored previous release (rollback).
#
# Required RD_* variables
#   RD_REGION          AWS region (also used for ECR login).
#   RD_REGISTRY        ECR registry host, e.g. 523614425800.dkr.ecr.ap-southeast-2.amazonaws.com
#   RD_IMAGE           Full image reference to deploy (deploy mode only).
#   RD_APP_VERSION     Application version label for the new container (deploy mode only).
#   RD_BUILD_NUMBER    Jenkins build number (deploy mode only).
#   RD_GIT_COMMIT      Source revision (deploy mode only).
#   RD_FORCE_UNHEALTHY "true" only when rehearsing rollback via the
#                      FORCE_DEPLOYMENT_FAILURE pipeline parameter; every
#                      other value keeps the container healthy.
#
# State directory: /var/lib/rolldeploy
#   previous.image / previous.env   Release running before the last change.
#   current.image  / current.env   Release running right now.
# These files make container-level rollback possible without Jenkins
# keeping any per-server release inventory.

set -euo pipefail

RD_REGION="${RD_REGION:?RD_REGION is required}"
RD_REGISTRY="${RD_REGISTRY:?RD_REGISTRY is required}"
RD_MODE="${RD_MODE:-deploy}"
RD_FORCE_UNHEALTHY="${RD_FORCE_UNHEALTHY:-false}"

CONTAINER_NAME="rolldeploy"
APP_PORT="8080"
STATE_DIR="/var/lib/rolldeploy"

log() { printf '[rolldeploy][%s] %s\n' "$(hostname -s)" "$*"; }

die() { printf '[rolldeploy][%s] FATAL: %s\n' "$(hostname -s)" "$*" >&2; exit 1; }

require_tool() {
    command -v "$1" >/dev/null 2>&1 || die "required tool '$1' is not installed on this server"
}

require_tool docker
require_tool aws
require_tool curl

mkdir -p "$STATE_DIR"

# ---------------------------------------------------------------------------
# IMDSv2: fetch real instance metadata from the host. The deployment layer
# supplies nothing AWS-related through environment variables; the container
# receives the values the host itself reports.
# ---------------------------------------------------------------------------
imds() {
    # Print the requested metadata value; return non-zero on failure so
    # callers can decide between deploy-path recovery and fatal exit.
    local path="$1"
    local token
    token="$(curl -s -f -X PUT \
        -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
        'http://169.254.169.254/latest/api/token')" || return 1
    curl -s -f -H "X-aws-ec2-metadata-token: ${token}" \
        "http://169.254.169.254/latest/meta-data/${path}" || return 1
}

fetch_host_metadata() {
    INSTANCE_ID="$(imds instance-id)" || {
        printf '[rolldeploy][%s] FATAL: unable to read instance-id via IMDSv2\n' "$(hostname -s)" >&2
        return 1
    }
    AVAILABILITY_ZONE="$(imds placement/availability-zone)" || {
        printf '[rolldeploy][%s] FATAL: unable to read availability zone via IMDSv2\n' "$(hostname -s)" >&2
        return 1
    }
    log "host metadata: instance=${INSTANCE_ID} az=${AVAILABILITY_ZONE}"
}

# ---------------------------------------------------------------------------
# ECR authentication using this instance's IAM role. No static credentials
# exist anywhere in this project.
# ---------------------------------------------------------------------------
ecr_login() {
    log "authenticating to ECR registry ${RD_REGISTRY}"
    aws ecr get-login-password --region "$RD_REGION" \
        | docker login --username AWS --password-stdin "$RD_REGISTRY" \
        >/dev/null || return 1
}

# ---------------------------------------------------------------------------
# Container primitives
# ---------------------------------------------------------------------------
container_running_image() {
    # Print the image reference of the running rolldeploy container, or nothing.
    docker inspect --format '{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || true
}

container_env_of() {
    # Print the deployment-relevant environment of a container as KEY=VALUE lines.
    docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER_NAME" 2>/dev/null \
        | grep -E '^(APP_VERSION|BUILD_NUMBER|GIT_COMMIT|INSTANCE_ID|AVAILABILITY_ZONE)=' \
        || true
}

stop_existing_container() {
    if docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
        log "stopping existing container ${CONTAINER_NAME}"
        docker rm -f "$CONTAINER_NAME" >/dev/null
    fi
}

start_container() {
    # $1 image, $2 APP_VERSION, $3 BUILD_NUMBER, $4 GIT_COMMIT,
    # $5 FORCE_UNHEALTHY value
    local image="$1" version="$2" build="$3" commit="$4" unhealthy="$5"
    log "starting container ${CONTAINER_NAME} from ${image}"
    docker run -d \
        --name "$CONTAINER_NAME" \
        --restart unless-stopped \
        -p "${APP_PORT}:${APP_PORT}" \
        -e APP_VERSION="$version" \
        -e BUILD_NUMBER="$build" \
        -e GIT_COMMIT="$commit" \
        -e INSTANCE_ID="$INSTANCE_ID" \
        -e AVAILABILITY_ZONE="$AVAILABILITY_ZONE" \
        -e FORCE_UNHEALTHY="$unhealthy" \
        "$image" >/dev/null || return 1
}

wait_local_health() {
    local version="$1" build="$2"
    local i ok
    ok=0
    for i in $(seq 1 30); do
        if curl -sf "http://127.0.0.1:${APP_PORT}/health" >/dev/null 2>&1; then
            ok=1
            break
        fi
        sleep 2
    done
    [ "$ok" -eq 1 ] || { printf '[rolldeploy][%s] local /health endpoint did not become reachable\n' "$(hostname -s)" >&2; return 1; }

    curl -sf "http://127.0.0.1:${APP_PORT}/health" | grep -F '"status":"healthy"' >/dev/null \
        || { printf '[rolldeploy][%s] local /health endpoint is not reporting healthy status\n' "$(hostname -s)" >&2; return 1; }

    curl -sf "http://127.0.0.1:${APP_PORT}/version" | grep -F "\"${version}\"" >/dev/null \
        || { printf '[rolldeploy][%s] /version does not report expected version %s\n' "$(hostname -s)" "$version" >&2; return 1; }

    curl -sf "http://127.0.0.1:${APP_PORT}/version" | grep -F "\"${build}\"" >/dev/null \
        || { printf '[rolldeploy][%s] /version does not report expected build %s\n' "$(hostname -s)" "$build" >&2; return 1; }

    log "local health verified: healthy, version=${version}, build=${build}"
}

write_current_state() {
    # $1 image, $2 version, $3 build, $4 commit
    printf '%s\n' "$1" > "${STATE_DIR}/current.image"
    {
        printf 'APP_VERSION=%s\n' "$2"
        printf 'BUILD_NUMBER=%s\n' "$3"
        printf 'GIT_COMMIT=%s\n' "$4"
        printf 'INSTANCE_ID=%s\n' "${INSTANCE_ID:-}"
        printf 'AVAILABILITY_ZONE=%s\n' "${AVAILABILITY_ZONE:-}"
    } > "${STATE_DIR}/current.env"
}

snapshot_previous() {
    # Snapshot the running release into previous.* before any change is made.
    local prev_image
    prev_image="$(container_running_image)"
    if [ -n "$prev_image" ]; then
        printf '%s\n' "$prev_image" > "${STATE_DIR}/previous.image"
        container_env_of > "${STATE_DIR}/previous.env"
        log "captured previous release image ${prev_image}"
    else
        log 'no previously running rolldeploy container detected (initial deployment)'
    fi
}

restore_previous_release() {
    # Roll back to the stored previous release, verifying health afterwards.
    local prev_image prev_version prev_build prev_commit
    if [ ! -s "${STATE_DIR}/previous.image" ]; then
        die 'no previous release recorded on this server; rollback impossible (initial deployment)'
    fi
    prev_image="$(cat "${STATE_DIR}/previous.image")"
    prev_version="$(grep '^APP_VERSION=' "${STATE_DIR}/previous.env" | cut -d= -f2-)"
    prev_build="$(grep '^BUILD_NUMBER=' "${STATE_DIR}/previous.env" | cut -d= -f2-)"
    prev_commit="$(grep '^GIT_COMMIT=' "${STATE_DIR}/previous.env" | cut -d= -f2-)"
    [ -n "$prev_version" ] || prev_version='restored'
    [ -n "$prev_build" ] || prev_build='restored'
    [ -n "$prev_commit" ] || prev_commit='restored'

    log "ROLLBACK: restoring previous release ${prev_image} (version=${prev_version} build=${prev_build})"
    ecr_login
    docker pull "$prev_image" >/dev/null || die "rollback pull failed for ${prev_image}"
    stop_existing_container
    start_container "$prev_image" "$prev_version" "$prev_build" "$prev_commit" 'false'
    write_current_state "$prev_image" "$prev_version" "$prev_build" "$prev_commit"
    wait_local_health "$prev_version" "$prev_build"
    log 'rollback container is healthy on the previous release'
}

deploy_new_release() {
    : "${RD_IMAGE:?RD_IMAGE is required in deploy mode}"
    : "${RD_APP_VERSION:?RD_APP_VERSION is required in deploy mode}"
    : "${RD_BUILD_NUMBER:?RD_BUILD_NUMBER is required in deploy mode}"
    : "${RD_GIT_COMMIT:?RD_GIT_COMMIT is required in deploy mode}"

    fetch_host_metadata || return 1
    snapshot_previous
    ecr_login || {
        printf '[rolldeploy][%s] ECR login failed (check instance IAM role and SSM managed instance role)\n' "$(hostname -s)" >&2
        return 1
    }

    # Pull the new image BEFORE touching the running container so a pull
    # failure leaves the current release untouched.
    docker pull "$RD_IMAGE" >/dev/null || {
        printf '[rolldeploy][%s] pull failed for %s; existing release untouched\n' "$(hostname -s)" "$RD_IMAGE" >&2
        return 1
    }

    stop_existing_container
    start_container "$RD_IMAGE" "$RD_APP_VERSION" "$RD_BUILD_NUMBER" "$RD_GIT_COMMIT" "$RD_FORCE_UNHEALTHY" \
        || return 1
    write_current_state "$RD_IMAGE" "$RD_APP_VERSION" "$RD_BUILD_NUMBER" "$RD_GIT_COMMIT"

    if [ "$RD_FORCE_UNHEALTHY" = 'true' ]; then
        log 'forced failure rehearsal requested: skipping local health gate for the new container'
        return 0
    fi

    # The pipeline parameter only ever marks the NEW container unhealthy.
    # Any other local-gate failure falls through to main(), which restores
    # the previous release before reporting failure to SSM.
    wait_local_health "$RD_APP_VERSION" "$RD_BUILD_NUMBER"
}

main() {
    case "$RD_MODE" in
        deploy)
            if ! deploy_new_release; then
                restore_previous_release
                exit 1
            fi
            ;;
        restore)
            fetch_host_metadata
            restore_previous_release
            ;;
        *)
            die "unknown RD_MODE '${RD_MODE}'"
            ;;
    esac
    log 'deploy-container.sh finished successfully'
}

main "$@"
