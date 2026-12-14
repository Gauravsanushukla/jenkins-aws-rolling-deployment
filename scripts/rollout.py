"""Two-node RollDeploy orchestration on the Jenkins host. Uses the AWS CLI and stdlib."""
import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path
from uuid import UUID

SCRIPTS = Path(__file__).resolve().parent


class Failure(RuntimeError):
    """A deployment gate failed."""


class Unconfirmed(Failure):
    """A submitted remote operation may still be executing."""


def aws(*args):
    try:
        result = subprocess.run(
            ["aws", *args, "--region", os.environ["AWS_REGION"], "--output", "json"],
            capture_output=True, text=True, timeout=35,
            # A lost submission response must not enqueue a second mutating command.
            env=dict(os.environ, AWS_MAX_ATTEMPTS="1") if args[:2] == ("ssm", "send-command") else None,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Failure(f"AWS {args[0]} {args[1]} unavailable ({type(exc).__name__})") from exc
    if result.returncode:
        raise Failure(f"AWS {args[0]} {args[1]}: {result.stderr.strip()}")
    try:
        return json.loads(result.stdout) if result.stdout.strip() else None
    except ValueError as exc:
        raise Failure(f"invalid JSON from AWS {args[0]} {args[1]}") from exc


def validate_parameters(payload):
    doc = json.loads(payload)
    if (not isinstance(doc, dict) or set(doc) != {"commands", "executionTimeout"}
            or not isinstance(doc["commands"], list) or not doc["commands"]
            or not all(isinstance(s, str) and s.strip() for s in doc["commands"])
            or doc["executionTimeout"] != ["600"]):
        raise ValueError("invalid AWS-RunShellScript parameter shape")


def parameters(env, script):
    if not script.strip() or "ROLLDEPLOY_SCRIPT" in script.splitlines():
        raise ValueError("empty script or heredoc delimiter collision")
    exports = " ".join(f"{key}={shlex.quote(value)}" for key, value in env.items())
    command = (f"exec env {exports} flock -n /run/lock/rolldeploy.lock "
               f"bash -s <<'ROLLDEPLOY_SCRIPT'\n{script}\nROLLDEPLOY_SCRIPT")
    return json.dumps({"commands": [command], "executionTimeout": ["600"]})


def invoke(node, mode, original="ABSENT"):
    env = os.environ
    remote = dict(RD_MODE=mode, RD_INSTANCE=node, RD_ORIGINAL=original,
                  RD_REGION=env["AWS_REGION"], RD_REGISTRY=env["ECR_REGISTRY"],
                  RD_IMAGE=env["IMAGE"], RD_APP_VERSION=env["APP_VERSION"],
                  RD_BUILD_NUMBER=env["BUILD_NUMBER"], RD_GIT_COMMIT=env["GIT_COMMIT"],
                  RD_FORCE_UNHEALTHY=env.get("DEPLOY_FORCE_FAILURE", "false"))
    try:
        payload = parameters(remote, (SCRIPTS / "deploy-container.sh").read_text(encoding="utf-8"))
        validate_parameters(payload)
    except (OSError, ValueError, TypeError) as exc:
        raise Failure(f"{node} {mode}: SSM payload generation or validation failed: {exc}") from exc
    try:
        sent = aws("ssm", "send-command", "--instance-ids", node, "--document-name",
                   "AWS-RunShellScript", "--parameters", payload, "--timeout-seconds", "60")
        cid = sent["Command"]["CommandId"]
        if not isinstance(cid, str) or str(UUID(cid)) != cid:
            raise ValueError("invalid CommandId")
        print(f"{node} {mode} SSM CommandId={cid}", flush=True)
        deadline = time.monotonic() + 690  # delivery + execution + propagation margin
        while time.monotonic() < deadline:
            try:
                result = aws("ssm", "get-command-invocation", "--command-id", cid,
                             "--instance-id", node)
            except Failure as exc:
                if "(InvocationDoesNotExist)" not in str(exc):
                    raise
            else:
                if result["CommandId"] != cid or result["InstanceId"] != node:
                    raise ValueError("invocation identity mismatch")
                status = result["Status"]
                if status not in ("Pending", "InProgress", "Delayed", "Cancelling"):
                    stdout, stderr = result["StandardOutputContent"], result["StandardErrorContent"]
                    if (not isinstance(stdout, str) or not isinstance(stderr, str)
                            or type(result["ResponseCode"]) is not int):
                        raise ValueError("invalid invocation output")
                    print(f"{node} {mode}: {status} ({result.get('StatusDetails')}); "
                          f"exit={result['ResponseCode']}\n{stdout}\n{stderr}", flush=True)
                    break
            time.sleep(4)
        else:
            raise Failure(f"timed out waiting for {cid}")
    except (Failure, ValueError, TypeError, KeyError) as exc:
        raise Unconfirmed(f"{node} {mode}: unconfirmed SSM outcome: {exc}") from exc
    if status in ("Failed", "TimedOut", "Cancelled", "Undeliverable", "Terminated") or (
            status == "Success" and result["ResponseCode"] != 0):
        raise Failure(f"{node} {mode}: remote command failed ({status})")
    if status != "Success":
        raise Unconfirmed(f"{node} {mode}: {status}; inspect command {cid} before recovery")
    return stdout.strip()


def release(output):
    if output == "ABSENT":
        return None
    try:
        record = json.loads(output)
        fields = {"id", "image", "version", "build_number", "git_commit"}
        if (not isinstance(record, dict) or set(record) != fields
                or not all(isinstance(v, str) and v.strip() for v in record.values())
                or not re.fullmatch("[0-9a-f]{64}", record["id"])):
            raise ValueError("incomplete container identity")
        return record
    except (ValueError, TypeError) as exc:
        raise Failure("invalid remote inspection response") from exc


def require_new(output):
    record = release(output)
    expected = {"image": os.environ["IMAGE"], "version": os.environ["APP_VERSION"],
                "build_number": os.environ["BUILD_NUMBER"], "git_commit": os.environ["GIT_COMMIT"]}
    if record is None or not expected.items() <= record.items():
        raise Failure(f"release mismatch; expected {expected}, observed {record}")


def target(action, node):
    return aws("elbv2", action, "--target-group-arn", os.environ["TG_ARN"],
               "--targets", f"Id={node},Port=8080")


def health(node):
    try:
        row, = target("describe-target-health", node)["TargetHealthDescriptions"]
        if row["Target"]["Id"] != node or row["Target"]["Port"] != 8080:
            raise ValueError("wrong target")
        h = row["TargetHealth"]
        return h["State"], h.get("Reason", "")
    except (KeyError, ValueError, TypeError) as exc:
        raise Failure(f"invalid target health response for {node}") from exc


def wait_target(node, desired):
    deadline = time.monotonic() + 420
    last = None
    while time.monotonic() < deadline:
        state, reason = health(node)
        if (state, reason) != last:
            print(f"{node} ALB {state} {reason}", flush=True)
            last = state, reason
        if state == desired and (desired != "unused" or reason == "Target.NotRegistered"):
            return
        time.sleep(5)
    raise Failure(f"{node} ALB timeout waiting for {desired}; last={last}")


def require_peer(node):
    state, reason = health(node)
    if state != "healthy":
        raise Failure(f"peer {node} is {state} {reason}; keep serving targets registered")


def drain(node, peer):
    require_peer(peer)
    target("deregister-targets", node)
    wait_target(node, "unused")
    require_peer(peer)


def register(node):
    target("register-targets", node)
    wait_target(node, "healthy")


def rollback(baseline, touched):
    if not touched:
        return
    if not all(baseline.values()):
        print(f"Initial deployment incomplete on {touched}. No previous stable release. "
              "Inspect each container and ALB target before reconciling the pair.")
        return
    order = list(reversed(touched))
    if len(order) == 2 and health(order[1])[0] != "healthy":
        order.reverse()  # Restore the unavailable target while its peer can still serve.
    for node in order:
        peer, = (other for other in baseline if other != node)
        old = baseline[node]
        print(f"Rollback {node} to {old['image']} build {old['build_number']}", flush=True)
        # If it is still drained, avoid a redundant deregistration and health transition.
        require_peer(peer)
        if health(node) != ("unused", "Target.NotRegistered"):
            drain(node, peer)
        restored = release(invoke(node, "restore", old["id"]))
        if restored != old:
            raise Failure(f"rollback identity mismatch on {node}")
        register(node)
        print(f"Rollback verified {node} {old['image']} (original container {old['id']})")
    for node, old in baseline.items():
        if release(invoke(node, "probe")) != old:
            raise Failure(f"final rollback check found a different release on {node}")
        require_peer(node)
    print("Rollback complete: both original containers verified healthy. Candidate build failed.")


def recover(error, baseline, touched):
    print(f"Deployment failed: {error}", file=sys.stderr, flush=True)
    if isinstance(error, Unconfirmed):
        if not all(baseline.values()):
            print("Initial deployment has no previous stable release.", file=sys.stderr)
        raise Failure("SSM outcome unknown. Inspect the logged command, active/backup containers "
                      "and target health. Reconcile before retrying; further changes stopped.") from error
    try:
        rollback(baseline, touched)
    except Failure as exc:
        raise Failure(f"Rollback stopped: {exc}. Inspect SSM output, docker ps -a and ALB "
                      "target health. Restore and verify this host before touching its peer.") from exc
    raise error


def deploy(nodes):
    baseline = {node: release(invoke(node, "probe")) for node in nodes}
    if any(baseline.values()) != all(baseline.values()):
        raise Failure(f"mixed container presence; inspect both nodes before retrying: {baseline}")
    rolling = all(baseline.values())
    if rolling:
        previous = [{k: v for k, v in item.items() if k != "id"} for item in baseline.values()]
        if previous[0] != previous[1]:
            raise Failure("nodes serve different releases; reconcile before deploying")
        for node in nodes:
            require_peer(node)
    print("Rolling deployment" if rolling else "Initial deployment: both probes confirmed ABSENT")
    for node in nodes:
        invoke(node, "prepare")  # Confirm ECR access and pin the candidate on both hosts.
    touched = []
    try:
        for node, peer in zip(nodes, reversed(nodes)):
            if rolling:
                require_peer(peer)
            touched.append(node)  # Include even a partially completed drain/register call.
            if rolling:
                drain(node, peer)
            original = baseline[node]["id"] if rolling else "ABSENT"
            require_new(invoke(node, "deploy", original))
            register(node)
    except Failure as exc:
        recover(exc, baseline, touched)
    return baseline


def verify(baseline):
    try:
        for node in baseline:
            require_new(invoke(node, "probe"))
        try:
            result = subprocess.run(["bash", str(SCRIPTS / "verify-deployment.sh")], timeout=1000)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise Failure("could not complete final ALB verification") from exc
        if result.returncode:
            raise Failure("final ALB verification failed")
    except Failure as exc:
        # A failed read-only probe cannot leave an in-flight mutation.
        recover(Failure(str(exc)), baseline, list(baseline))
    for node, old in baseline.items():
        if old:
            try:
                invoke(node, "cleanup", old["id"])
            except Failure as exc:
                print(f"Backup cleanup warning on {node}: {exc}", file=sys.stderr)


def main(phase):
    nodes = [os.environ["APP_SERVER_1"], os.environ["APP_SERVER_2"]]
    if nodes[0] == nodes[1]:
        raise Failure("deployment requires two distinct instances")
    if phase == "all":
        verify(deploy(nodes))
        return
    checkpoint = Path(os.environ["RD_CHECKPOINT"])
    identity = [os.environ["IMAGE"], os.environ["TG_ARN"], nodes]
    if phase == "deploy":
        checkpoint.parent.mkdir(parents=True, exist_ok=True)
        baseline = deploy(nodes)
        try:
            checkpoint.write_text(json.dumps([identity, baseline]), encoding="utf-8")
        except OSError as exc:
            recover(Failure(f"could not save verification checkpoint: {exc}"), baseline, nodes)
    elif phase == "verify":
        saved, baseline = json.loads(checkpoint.read_text(encoding="utf-8"))
        if saved != identity or list(baseline) != nodes:
            raise Failure("verification checkpoint does not belong to this release")
        verify(baseline)
        checkpoint.unlink()
    else:
        raise Failure(f"unknown phase {phase}")


if __name__ == "__main__":
    try:
        main(sys.argv[1] if len(sys.argv) > 1 else "all")
    except (Failure, OSError, KeyError, ValueError) as error:
        sys.exit(f"[rolling-deploy] FATAL: {error}")
