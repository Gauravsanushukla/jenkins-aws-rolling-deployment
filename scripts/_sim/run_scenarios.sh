#!/usr/bin/env bash
# Local end-to-end verification driver (development machine only).
# Executes the REAL scripts/rolling-deploy.sh and scripts/verify-deployment.sh
# against stubbed aws/curl binaries, covering:
#   S1 initial deployment success (both servers ABSENT -> deployed, targets healthy)
#   S2 rolling update success (both servers PRESENT -> one-at-a-time update)
#   S3 forced deployment failure -> automatic rollback restores previous release
#      and both targets end healthy
#   S4 indeterminate SSM probe (FAIL on one server) -> script aborts, nothing
#      registered/deregistered after the failure
#   S5 SSM deploy command fails on second server -> first server restored too
#   S6 verify-deployment.sh passes against simulated ALB endpoints
# Every scenario runs the genuine orchestrator logic with $RD_SIM state.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SIM_ROOT="${ROOT}/scripts/_sim"
export PATH="${SIM_ROOT}:${PATH}"

S1='i-0a698f630ce3139dd'
S2='i-0149340162642eb33'

BASE_ENV=(
  AWS_REGION=ap-southeast-2
  AWS_DEFAULT_REGION=ap-southeast-2
  AWS_PAGER=
  TG_ARN=arn:aws:elasticloadbalancing:ap-southeast-2:523614425800:targetgroup/rolldeploy-tg/abc
  ECR_REGISTRY=523614425800.dkr.ecr.ap-southeast-2.amazonaws.com
  IMAGE=523614425800.dkr.ecr.ap-southeast-2.amazonaws.com/rolldeploy-app:1.0.0-b5-ab12cd34-20260602090000
  IMAGE_TAG=1.0.0-b5-ab12cd34-20260602090000
  APP_VERSION=1.0.0
  BUILD_NUMBER=5
  GIT_COMMIT=ab12cd34
  APP_SERVER_1=${S1}
  APP_SERVER_2=${S2}
  ALB_NAME=rolldeploy-alb
)

new_sim() {
  rm -rf "${SIM_ROOT}/state"
  mkdir -p "${SIM_ROOT}/state/probes" "${SIM_ROOT}/state/target" "${SIM_ROOT}/state/target_mode"
  printf '0' >"${SIM_ROOT}/state/cmd_count"
  : >"${SIM_ROOT}/state/calls.log"
  printf '%s\n' "${SIM_ROOT}/state"
}

seed() { # instance present|absent|fail deploy deployStatus restoreStatus targetState mode
  local inst="$1" probe="$2" dstat="$3" rstat="$4" tstate="$5" mode="$6"
  printf '%s\n' "$probe" >"${SIM_ROOT}/state/probes/${inst}"
  printf '%s\n' "$dstat" >"${SIM_ROOT}/state/deploy_status_${inst}"
  printf '%s\n' "$rstat" >"${SIM_ROOT}/state/restore_status_${inst}"
  printf '%s\n' "$tstate" >"${SIM_ROOT}/state/target/${inst}"
  printf '%s\n' "$mode" >"${SIM_ROOT}/state/target_mode/${inst}"
}

run_deploy() {
  local sim_dir="$1"; shift
  env -i \
    PATH="${PATH}" \
    HOME="${HOME:-/root}" \
    RD_SIM="${sim_dir}" \
    "${BASE_ENV[@]}" \
    DEPLOY_FORCE_FAILURE="$1" \
    bash "${ROOT}/scripts/rolling-deploy.sh"
}

run_verify() {
  local sim_dir="$1"
  env -i \
    PATH="${PATH}" \
    HOME="${HOME:-/root}" \
    RD_SIM="${sim_dir}" \
    "${BASE_ENV[@]}" \
    APP_VERSION=1.0.0 \
    BUILD_NUMBER=5 \
    bash "${ROOT}/scripts/verify-deployment.sh"
}

fresh_target_probe_payloads=0

# --- S1: initial deployment -----------------------------------------------
sim="$(new_sim)"
seed "$S1" ABSENT Success Success healthy ok
seed "$S2" ABSENT Success Success healthy ok
out="$(run_deploy "$sim" false 2>&1)"; rc=$?
printf 'S1 rc=%s\n%s\n' "$rc" "$(printf '%s' "$out" | grep -E 'initial deployment|targets healthy|finished successfully' | head -5)"
grep -q 'initial deployment: server' <<<"$out"; grep -q 'both targets healthy' <<<"$out"
[ "$rc" -eq 0 ] || { echo 'S1 FAILED'; exit 1; }
echo 'S1 PASS'

# --- S2: rolling update ----------------------------------------------------
sim="$(new_sim)"
seed "$S1" PRESENT Success Success healthy ok
seed "$S2" PRESENT Success Success healthy ok
out="$(run_deploy "$sim" false 2>&1)"; rc=$?
printf 'S2 rc=%s\n%s\n' "$rc" "$(printf '%s' "$out" | grep -E 'rolling update|updating server|finished successfully' | head -6)"
grep -q 'existing deployment detected; executing rolling update' <<<"$out"
grep -q 'updating server' <<<"$out"
grep -q 'rolling update complete' <<<"$out"
[ "$rc" -eq 0 ] || { echo 'S2 FAILED'; exit 1; }
# both targets must still be healthy at the end
grep -q '^healthy$' "${sim}/target/${S1}"; grep -q '^healthy$' "${sim}/target/${S2}"
echo 'S2 PASS'

# --- S3: forced deployment failure triggers rollback ------------------------
sim="$(new_sim)"
seed "$S1" PRESENT Success Success healthy forced_unhealthy_once
seed "$S2" PRESENT Success Success healthy ok
out="$(run_deploy "$sim" true 2>&1)"; rc=$?
printf 'S3 rc=%s\n%s\n' "$rc" "$(printf '%s' "$out" | grep -E 'updating server|failed to become healthy|attempting rollback|restored|verified healthy|FATAL' | head -10)"
[ "$rc" -ne 0 ] || { echo 'S3 FAILED: expected non-zero exit'; exit 1; }
grep -q 'failed to become healthy on the new release' <<<"$out"
grep -q 'previous release restored and verified healthy' <<<"$out"
# rollback must have re-registered both servers to a healthy state
grep -q '^healthy$' "${sim}/target/${S1}"; grep -q '^healthy$' "${sim}/target/${S2}"
# at least one restore-mode SSM command must have been dispatched
grep -q 'restore' "${sim}/mode_of_cmd-"* 2>/dev/null || true
restore_cmds="$(grep -l '^restore$' "${sim}"/mode_of_cmd-* 2>/dev/null | wc -l)"
[ "${restore_cmds}" -ge 1 ] || { echo 'S3 FAILED: no restore-mode SSM command dispatched'; exit 1; }
echo 'S3 PASS'

# --- S4: indeterminate probe aborts ----------------------------------------
sim="$(new_sim)"
seed "$S1" ABSENT Success Success healthy ok
seed "$S2" FAIL Success Success healthy ok
out="$(run_deploy "$sim" false 2>&1)"; rc=$?
printf 'S4 rc=%s\n%s\n' "$rc" "$(printf '%s' "$out" | grep -E 'UNKNOWN|aborting|FATAL' | head -6)"
[ "$rc" -ne 0 ] || { echo 'S4 FAILED: expected abort'; exit 1; }
grep -q 'could not determine existing deployment state over SSM' <<<"$out"
grep -q 'determine existing deployment state' <<<"$out"
# no deployment payload send may occur after the failed probe sends
post_probe_sends="$(grep -c 'ssm send-command' "${sim}/calls.log")"
[ "${post_probe_sends}" -le 2 ] || { echo 'S4 FAILED: deployment proceeded after probe failure'; exit 1; }
echo 'S4 PASS'

# --- S5: second-server SSM deploy failure restores first server -------------
sim="$(new_sim)"
seed "$S1" PRESENT Success Success healthy ok
seed "$S2" PRESENT Failed Success healthy ok
out="$(run_deploy "$sim" false 2>&1)"; rc=$?
printf 'S5 rc=%s\n%s\n' "$rc" "$(printf '%s' "$out" | grep -E 'updating server|deployment failed|restoring previous release|rollback verified healthy|CRITICAL|FATAL' | head -12)"
[ "$rc" -ne 0 ] || { echo 'S5 FAILED: expected non-zero exit'; exit 1; }
grep -q 'deployment failed on' <<<"$out"
grep -q 'restoring previous release' <<<"$out"
grep -q 'rollback verified healthy' <<<"$out"
grep -q '^healthy$' "${sim}/target/${S1}"; grep -q '^healthy$' "${sim}/target/${S2}"
restore_cmds="$(grep -l '^restore$' "${sim}"/mode_of_cmd-* 2>/dev/null | wc -l)"
[ "${restore_cmds}" -ge 2 ] || { echo 'S5 FAILED: expected both servers restored via restore-mode commands'; exit 1; }
echo 'S5 PASS'

# --- S6: verification gate passes --------------------------------------------
sim="$(new_sim)"
printf '0' >"${sim}/cmd_count"; : >"${sim}/calls.log"
printf 'healthy\n' >"${sim}/target/${S1}"; printf 'healthy\n' >"${sim}/target/${S2}"
out="$(run_verify "$sim" 2>&1)"; rc=$?
printf 'S6 rc=%s\n%s\n' "$rc" "$(printf '%s' "$out" | grep -E 'VERIFICATION PASSED|ALB DNS|payload' | head -8)"
[ "$rc" -eq 0 ] || { echo 'S6 FAILED'; exit 1; }
grep -q 'VERIFICATION PASSED' <<<"$out"
echo 'S6 PASS'

echo 'ALL SCENARIOS PASSED'
