#!/usr/bin/env bash
# Direct stub invocation probe: verifies PATH resolution and send-command
# behavior under the same RD_SIM layout the scenarios use.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SIM_ROOT="${ROOT}/scripts/_sim"
SIM="${SIM_ROOT}/state"

mkdir -p "${SIM}/probes" "${SIM}/target" "${SIM}/target_mode" "${SIM}/probe_cmds"
printf '0' >"${SIM}/cmd_count"
: >"${SIM}/calls.log"
inst='i-0a698f630ce3139dd'
printf 'ABSENT\n' >"${SIM}/probes/${inst}"
printf 'Success\n' >"${SIM}/deploy_status_${inst}"
printf 'Success\n' >"${SIM}/restore_status_${inst}"
printf 'healthy\n' >"${SIM}/target/${inst}"
printf 'ok\n' >"${SIM}/target_mode/${inst}"

export RD_SIM="${SIM}"
export PATH="${SIM_ROOT}:${PATH}"

command -v aws
aws ssm send-command \
  --document-name AWS-RunShellScript \
  --targets "Key=InstanceIds,Values=${inst}" \
  --parameters '{"commands":["echo hi"],"executionTimeout":["600"]}' \
  --timeout-seconds 600 \
  --region ap-southeast-2
printf 'send_rc=%s\n' "$?"

cid="$(cat "${SIM}/cmd_count")"
aws ssm list-command-invocations --command-id "cmd-${cid}" --instance-id "${inst}" \
  --query 'CommandInvocations[0].CommandInvocationId' --output text --region ap-southeast-2
printf 'list_rc=%s\n' "$?"

inv="inv-cmd-${cid}"
aws ssm get-command-invocation \
  --command-invocation-id "${inv}" \
  --instance-id "${inst}" \
  --query 'Status' --output text --region ap-southeast-2
printf 'get_rc=%s\n' "$?"

aws ssm get-command-invocation \
  --command-invocation-id "${inv}" \
  --instance-id "${inst}" \
  --query 'StandardOutputContent' --output text --region ap-southeast-2
printf 'get2_rc=%s\n' "$?"
