#!/usr/bin/env bash
# Debug driver: reproduce scenario S1 alone with full orchestrator output.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SIM_ROOT="${ROOT}/scripts/_sim"
export PATH="${SIM_ROOT}:${PATH}"

S1='i-0a698f630ce3139dd'
S2='i-0149340162642eb33'

rm -rf "${SIM_ROOT}/state"
mkdir -p "${SIM_ROOT}/state/probes" "${SIM_ROOT}/state/target" "${SIM_ROOT}/state/target_mode"
printf '0' >"${SIM_ROOT}/state/cmd_count"
: >"${SIM_ROOT}/state/calls.log"
for pair in "${S1}:ABSENT" "${S2}:ABSENT"; do
  inst="${pair%%:*}"
  printf 'ABSENT\n' >"${SIM_ROOT}/state/probes/${inst}"
  printf 'Success\n' >"${SIM_ROOT}/state/deploy_status_${inst}"
  printf 'Success\n' >"${SIM_ROOT}/state/restore_status_${inst}"
  printf 'healthy\n' >"${SIM_ROOT}/state/target/${inst}"
  printf 'ok\n' >"${SIM_ROOT}/state/target_mode/${inst}"
done

env -i PATH="${PATH}" HOME="${HOME:-/root}" \
  RD_SIM="${SIM_ROOT}/state" \
  AWS_REGION=ap-southeast-2 AWS_DEFAULT_REGION=ap-southeast-2 AWS_PAGER= \
  TG_ARN=arn:aws:elasticloadbalancing:ap-southeast-2:523614425800:targetgroup/rolldeploy-tg/abc \
  ECR_REGISTRY=523614425800.dkr.ecr.ap-southeast-2.amazonaws.com \
  IMAGE=523614425800.dkr.ecr.ap-southeast-2.amazonaws.com/rolldeploy-app:1.0.0-b5-ab12cd34-20260602090000 \
  IMAGE_TAG=1.0.0-b5-ab12cd34-20260602090000 \
  APP_VERSION=1.0.0 BUILD_NUMBER=5 GIT_COMMIT=ab12cd34 \
  APP_SERVER_1="$S1" APP_SERVER_2="$S2" \
  DEPLOY_FORCE_FAILURE=false \
  bash "${ROOT}/scripts/rolling-deploy.sh"
printf 'exit=%s\n' "$?"
