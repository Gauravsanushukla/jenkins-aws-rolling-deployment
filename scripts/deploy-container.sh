#!/usr/bin/env bash
# Executed by AWS-RunShellScript under a per-host lock. The original container
# pins its image layers and retains the complete environment and Docker config.
set -Eeuo pipefail
name=rolldeploy
backup="rolldeploy-previous-${RD_BUILD_NUMBER:?}"
die() { printf '[rolldeploy] %s\n' "$*" >&2; exit 1; }

container_id() {
    docker ps -aq --no-trunc --filter "name=^/${1}$"
}

inspect_release() {
    # Emit only release fields, never the complete Docker environment.
    python3 - "$name" "$RD_INSTANCE" <<'PY'
import json
import subprocess
import sys
from urllib.request import urlopen

name, instance = sys.argv[1:]
container, = json.loads(subprocess.check_output(["docker", "container", "inspect", name]))
config = container["Config"]
image_id = subprocess.check_output(["docker", "image", "inspect", "--format", "{{.Id}}",
                                    config["Image"]], text=True).strip()
if container["Image"] != image_id:
    sys.exit("running image ID differs from the local release reference")
env = dict(item.split("=", 1) for item in config["Env"])
def endpoint(path):
    with urlopen("http://127.0.0.1:8080/" + path, timeout=4) as response:
        if response.status != 200:
            raise ValueError("unexpected HTTP status on " + path)
        return json.load(response)

if env.get("FORCE_UNHEALTHY", "false").strip().lower() in {"true", "on", "yes", "1"}:
    sys.exit("container configured to force unhealthy responses")
expected = {"version": env["APP_VERSION"], "build_number": env["BUILD_NUMBER"],
            "git_commit": env["GIT_COMMIT"]}
health, version, info = endpoint("health"), endpoint("version"), endpoint("api/info")
if not (container["State"]["Running"] and health["status"] == "healthy"
        and health["app_name"] == "RollDeploy" and expected.items() <= version.items()
        and all(expected.values()) and info["instance_id"] == env["INSTANCE_ID"] == instance
        and info["availability_zone"] == env["AVAILABILITY_ZONE"] and env["AVAILABILITY_ZONE"]):
    sys.exit("local health, release identity or instance metadata mismatch")
print(json.dumps(dict(expected, id=container["Id"], image=config["Image"])))
PY
}

metadata() {
    curl -fsS --max-time 5 --noproxy '*' -H "X-aws-ec2-metadata-token: $token" \
        "http://169.254.169.254/latest/meta-data/$1"
}

wait_local_health() {
    local code
    for ((attempt=1; attempt<=30; attempt++)); do
        if code=$(curl -s --max-time 3 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/health) && [[ $code == 200 ]]; then
            inspect_release
            return
        fi
        sleep 2
    done
    die "local /health did not return HTTP 200 (last HTTP status $code)"
}

active=$(container_id "$name")
case "${RD_MODE:?}" in
    probe)
        for tool in docker python3 aws curl flock; do
            command -v "$tool" >/dev/null || die "required host tool missing: $tool"
        done
        if [[ -n $active ]]; then
            inspect_release
        else
            backups=$(docker ps -aq --filter 'name=^/rolldeploy-previous-')
            [[ -z $backups ]] || die 'active container missing with a retained rollback container; inspect interrupted rollout'
            echo ABSENT
        fi
        ;;
    prepare)
        # Isolate the short-lived Docker credential file on each app server.
        config=$(mktemp -d)
        export DOCKER_CONFIG="$config"
        trap 'rm -f -- "$config/config.json"; rmdir -- "$config"' EXIT
        aws ecr get-login-password --region "$RD_REGION" |
            docker login --username AWS --password-stdin "$RD_REGISTRY" >/dev/null
        docker pull "$RD_IMAGE" >/dev/null
        ;;
    deploy)
        [[ ${active:-ABSENT} == "$RD_ORIGINAL" ]] || die 'active container changed since inspection'
        old=$(container_id "$backup")
        [[ -z $old ]] || die "backup name already occupied: $backup"
        token=$(curl -fsS --noproxy '*' --max-time 5 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
            http://169.254.169.254/latest/api/token)
        instance=$(metadata instance-id)
        az=$(metadata placement/availability-zone)
        [[ $instance == "$RD_INSTANCE" && -n $az ]] || die 'unexpected IMDSv2 identity'
        docker image inspect "$RD_IMAGE" >/dev/null
        if [[ -n $active ]]; then
            docker stop "$active" >/dev/null
            docker rename "$active" "$backup"
        fi
        docker run -d --pull=never --name "$name" --restart unless-stopped -p 8080:8080 \
            -e APP_VERSION="$RD_APP_VERSION" -e BUILD_NUMBER="$RD_BUILD_NUMBER" \
            -e GIT_COMMIT="$RD_GIT_COMMIT" -e INSTANCE_ID="$instance" \
            -e AVAILABILITY_ZONE="$az" -e FORCE_UNHEALTHY="$RD_FORCE_UNHEALTHY" \
            "$RD_IMAGE" >/dev/null
        wait_local_health
        ;;
    restore)
        [[ $RD_ORIGINAL != ABSENT ]] || die 'initial deployment has no rollback container'
        if [[ $active != "$RD_ORIGINAL" ]]; then
            old=$(container_id "$backup")
            [[ -n $old && $old == "$RD_ORIGINAL" ]] || die 'original rollback container missing or changed'
            if [[ -n $active ]]; then
                image=$(docker inspect --format '{{.Config.Image}}' "$active")
                [[ $image == "$RD_IMAGE" ]] || die 'unexpected active image; refusing replacement'
                docker rm -f "$active" >/dev/null
            fi
            docker rename "$old" "$name"
        fi
        docker start "$RD_ORIGINAL" >/dev/null
        wait_local_health
        ;;
    cleanup)
        old=$(container_id "$backup")
        [[ $old == "$RD_ORIGINAL" && -n $active && $active != "$old" ]] || die 'backup identity changed'
        docker rm "$old" >/dev/null
        ;;
    *) die "unknown deployment action: $RD_MODE" ;;
esac
