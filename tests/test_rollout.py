"""Offline regression tests. The AWS double implements only the CLI calls Jenkins may make."""
import io
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace
from uuid import UUID

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import rollout as rd


NODES = ["i-one", "i-two"]
ENV = dict(AWS_REGION="test-region", ECR_REGISTRY="registry", IMAGE="registry/app:new",
           APP_VERSION="1.0.0", BUILD_NUMBER="4", GIT_COMMIT="deadbeef", TG_ARN="test-tg",
           APP_SERVER_1=NODES[0], APP_SERVER_2=NODES[1], DEPLOY_FORCE_FAILURE="false")
OLD = dict(image="registry/app:old", version="0.9", build_number="3", git_commit="old")
NEW = dict(image=ENV["IMAGE"], version="1.0.0", build_number="4", git_commit="deadbeef")


class Cloud:
    def __init__(self):
        self.old = {node: dict(OLD, id=str(i + 1) * 64) for i, node in enumerate(NODES)}
        self.current = self.old.copy()
        self.health = dict.fromkeys(NODES, ("healthy", ""))
        self.commands = {}
        self.events = []
        self.fault = {}
        self.lookup_errors = []
        self.verify_rc = 0

    def remote(self, node, action):
        self.events.append((action, node))
        result = self.fault.get((action, node))
        if result:
            return result
        if action == "deploy":
            self.current[node] = dict(NEW, id="a" * 64)
        if action == "restore":
            self.current[node] = self.old[node]
        record = self.current[node]
        return ("Success", json.dumps(record) if record else "ABSENT")

    def cli(self, argv, **kwargs):
        if argv[0] == "bash":
            assert argv[-1].endswith("verify-deployment.sh")
            return SimpleNamespace(returncode=self.verify_rc)
        assert argv[0] == "aws" and argv[-4:] == ["--region", ENV["AWS_REGION"], "--output", "json"]
        def arg(key):
            return argv[argv.index(key) + 1]
        action = argv[2]
        if action == "send-command":
            assert arg("--document-name") == "AWS-RunShellScript"
            payload = arg("--parameters")
            rd.validate_parameters(payload)
            prefix = json.loads(payload)["commands"][0].split(" flock -n ", 1)[0]
            params = dict(item.split("=", 1) for item in shlex.split(prefix)[2:])
            node = arg("--instance-ids")
            assert node == params["RD_INSTANCE"]
            status, output = self.remote(node, params["RD_MODE"])
            if status == "AccessDenied":
                return SimpleNamespace(returncode=254, stderr="(AccessDeniedException)")
            cid = str(UUID(int=len(self.commands) + 1))
            self.commands[cid] = dict(CommandId=cid, InstanceId=node, Status=status,
                                      ResponseCode=0 if status == "Success" else 1,
                                      StandardOutputContent=output, StandardErrorContent="")
            value = {"Command": {"CommandId": cid}}
        elif action == "get-command-invocation":
            assert "--command-invocation-id" not in argv
            if self.lookup_errors:
                return SimpleNamespace(returncode=254, stderr=self.lookup_errors.pop(0))
            value = self.commands[arg("--command-id")]
            assert value["InstanceId"] == arg("--instance-id")
        else:
            assert arg("--target-group-arn") == ENV["TG_ARN"]
            node = arg("--targets").split(",")[0].split("=")[1]
            if action == "describe-target-health":
                state, reason = self.health[node]
                value = {"TargetHealthDescriptions": [{"Target": {"Id": node, "Port": 8080},
                         "TargetHealth": {"State": state, "Reason": reason}}]}
            else:
                self.events.append((action, node))
                if action == "register-targets":
                    self.health[node] = ("healthy", "")
                else:
                    assert action == "deregister-targets"
                    peer, = (p for p in NODES if p != node)
                    assert self.health[peer][0] == "healthy"
                    self.health[node] = ("unused", "Target.NotRegistered")
                value = None
        return SimpleNamespace(returncode=0, stdout=json.dumps(value))


@pytest.fixture
def cloud(monkeypatch):
    for key, value in ENV.items():
        monkeypatch.setenv(key, value)
    cloud = Cloud()
    monkeypatch.setattr(rd.subprocess, "run", cloud.cli)
    monkeypatch.setattr(rd.time, "sleep", lambda _: None)
    return cloud


@pytest.mark.parametrize("payload", ["", "{", "null", "{}", '{"commands":[],"executionTimeout":["600"]}',
                         '{"commands":["x"],"executionTimeout":"600"}',
                         '{"commands":[4],"executionTimeout":["600"]}'])
def test_invalid_payload_never_submitted(cloud, monkeypatch, payload):
    monkeypatch.setattr(rd, "parameters", lambda *_: payload)
    with pytest.raises(rd.Failure, match="payload generation or validation"):
        rd.invoke(NODES[0], "probe")
    assert not cloud.events


def test_generation_failure_never_submitted(cloud, monkeypatch):
    def fail(*_):
        raise OSError("generator error")
    monkeypatch.setattr(rd, "parameters", fail)
    with pytest.raises(rd.Failure, match="generator error"):
        rd.invoke(NODES[0], "probe")
    assert not cloud.events


def bash():
    git_bash = Path("C:/Program Files/Git/bin/bash.exe")
    return str(git_bash) if os.name == "nt" and git_bash.exists() else shutil.which("bash") or pytest.skip("requires bash")


def test_payload_shell_roundtrip():
    value = "quote'\" $(echo expanded) `date` $HOME \\ tab\t\nSECOND=line"
    payload = rd.parameters({"RD_VALUE": value}, 'printf "%s" "$RD_VALUE"')
    rd.validate_parameters(payload)
    command, = json.loads(payload)["commands"]
    # Exercise the generated POSIX wrapper without taking the production host lock.
    result = subprocess.run([bash(), "-s"], input=command.replace(
        "flock -n /run/lock/rolldeploy.lock ", ""), text=True, capture_output=True, check=True)
    assert result.stdout == value


@pytest.mark.parametrize("cid", [None, "", "None", "not-an-id"])
def test_invalid_command_id_stops_polling(cloud, monkeypatch, cid):
    calls = []
    def send(*args):
        calls.append(args[:2])
        return {"Command": {"CommandId": cid}}
    monkeypatch.setattr(rd, "aws", send)
    with pytest.raises(rd.Unconfirmed):
        rd.invoke(NODES[0], "probe")
    assert calls == [("ssm", "send-command")]


def test_initial_and_eventual_consistency(cloud):
    cloud.current = dict.fromkeys(NODES)
    cloud.health = dict.fromkeys(NODES, ("unhealthy", "Target.FailedHealthChecks"))
    cloud.lookup_errors = ["(InvocationDoesNotExist)"]
    rd.main("all")
    assert cloud.events == [(a, n) for a in ("probe", "prepare") for n in NODES] + [
        (a, n) for n in NODES for a in ("deploy", "register-targets")] + [("probe", n) for n in NODES]


def test_rolling_order_across_pipeline_stages(cloud, tmp_path, monkeypatch):
    monkeypatch.setenv("RD_CHECKPOINT", str(tmp_path / "jenkins-tmp" / "release.json"))
    rd.main("deploy")
    rd.main("verify")
    assert cloud.events == [(a, n) for a in ("probe", "prepare") for n in NODES] + [
        (a, n) for n in NODES for a in ("deregister-targets", "deploy", "register-targets")
    ] + [(a, n) for a in ("probe", "cleanup") for n in NODES]


@pytest.mark.parametrize("status,stdout", [
    ("Failed", "ABSENT"), ("TimedOut", ""), ("Cancelled", ""), ("Undeliverable", ""),
    ("AccessDenied", ""), ("Success", ""), ("Success", "debug RD_ABSENT"), ("Success", "{}")])
def test_inspection_errors_fail_closed(cloud, status, stdout):
    cloud.fault["probe", NODES[1]] = (status, stdout)
    with pytest.raises(rd.Failure):
        rd.deploy(NODES)
    assert cloud.events == [("probe", n) for n in NODES]


def test_mixed_state_stops(cloud):
    cloud.current[NODES[0]] = None
    with pytest.raises(rd.Failure, match="mixed"):
        rd.deploy(NODES)
    assert cloud.events == [("probe", n) for n in NODES]


def test_unhealthy_peer_and_pull_failure_stop_before_drain(cloud):
    cloud.health[NODES[1]] = ("unhealthy", "Target.Timeout")
    with pytest.raises(rd.Failure, match="unhealthy"):
        rd.deploy(NODES)
    cloud.health[NODES[1]] = ("healthy", "")
    cloud.fault["prepare", NODES[1]] = ("Failed", "")
    with pytest.raises(rd.Failure, match="remote command failed"):
        rd.deploy(NODES)
    assert not any(a in ("deploy", "deregister-targets") for a, _ in cloud.events)


@pytest.mark.parametrize("index", [0, 1])
def test_failed_rollout_reverts_only_touched_in_reverse(cloud, index):
    cloud.fault["deploy", NODES[index]] = ("Failed", "local /health returned 503")
    with pytest.raises(rd.Failure):
        rd.deploy(NODES)
    assert [n for a, n in cloud.events if a == "restore"] == NODES[:index+1][::-1]
    assert [n for a, n in cloud.events if a == "deploy"] == NODES[:index+1]
    assert cloud.current == cloud.old and all(s == "healthy" for s, _ in cloud.health.values())


def test_failed_restore_stops_recovery(cloud):
    cloud.fault["deploy", NODES[1]] = ("Failed", "")
    cloud.fault["restore", NODES[1]] = ("Failed", "")
    with pytest.raises(rd.Failure, match="Rollback stopped"):
        rd.deploy(NODES)
    assert cloud.events[-1] == ("restore", NODES[1])
    assert cloud.health[NODES[0]][0] == "healthy"


def test_initial_failure_no_restore(cloud):
    cloud.current = dict.fromkeys(NODES)
    cloud.fault["deploy", NODES[1]] = ("Failed", "")
    with pytest.raises(rd.Failure):
        rd.deploy(NODES)
    assert "restore" not in [a for a, _ in cloud.events]


def test_wrong_candidate_metadata_fails_before_promotion(cloud):
    cloud.fault["deploy", NODES[0]] = ("Success", json.dumps(dict(NEW, id="a"*64, git_commit="old")))
    with pytest.raises(rd.Failure, match="release mismatch"):
        rd.deploy(NODES)
    assert ("deploy", NODES[1]) not in cloud.events
    assert ("restore", NODES[0]) in cloud.events


def test_malformed_aws_invocation_cannot_confirm_absence(cloud, monkeypatch):
    real = rd.aws
    def broken(*args):
        response = real(*args)
        if args[1] == "get-command-invocation":
            response.pop("ResponseCode")
        return response
    monkeypatch.setattr(rd, "aws", broken)
    with pytest.raises(rd.Unconfirmed, match="unconfirmed SSM outcome"):
        rd.deploy(NODES)
    assert cloud.events == [("probe", NODES[0])]


def test_register_error_does_not_promote_second_node(cloud, monkeypatch):
    original = rd.target
    failed = False
    def target(action, node):
        nonlocal failed
        if action == "register-targets" and not failed:
            failed = True
            raise rd.Failure("registration denied")
        return original(action, node)
    monkeypatch.setattr(rd, "target", target)
    with pytest.raises(rd.Failure, match="registration denied"):
        rd.deploy(NODES)
    assert ("deploy", NODES[1]) not in cloud.events
    assert cloud.current == cloud.old


def test_uncertain_mutation_stops_before_restore(cloud):
    cloud.fault["deploy", NODES[0]] = ("UnexpectedStatus", "")
    with pytest.raises(rd.Failure, match="outcome unknown"):
        rd.deploy(NODES)
    assert cloud.events[-1] == ("deploy", NODES[0])


def test_final_alb_failure_rolls_back_both(cloud):
    cloud.verify_rc = 1
    with pytest.raises(rd.Failure, match="final ALB"):
        rd.main("all")
    assert [n for a, n in cloud.events if a == "restore"] == NODES[::-1]
    assert cloud.current == cloud.old


def test_draining_unused_wrong_reason_is_not_complete(cloud, monkeypatch):
    cloud.health[NODES[0]] = ("unused", "Target.NotInUse")
    ticks = iter([0, 1, 421])
    monkeypatch.setattr(rd.time, "monotonic", lambda: next(ticks))
    with pytest.raises(rd.Failure, match="NotInUse"):
        rd.wait_target(NODES[0], "unused")


def test_pending_ssm_poll_is_bounded(cloud, monkeypatch):
    cloud.fault["probe", NODES[0]] = ("InProgress", "")
    ticks = iter([0, 1, 695])
    monkeypatch.setattr(rd.time, "monotonic", lambda: next(ticks))
    with pytest.raises(rd.Unconfirmed, match="timed out"):
        rd.deploy(NODES)
    assert cloud.events == [("probe", NODES[0])]


def embedded(filename):
    return (ROOT / filename).read_text(encoding="utf-8").split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]


@pytest.mark.parametrize("bad", [False, True])
def test_remote_inspection_checks_real_endpoint_contract(monkeypatch, capsys, bad):
    from app.app import create_app
    import urllib.request
    env = dict(APP_VERSION="1.0.0", BUILD_NUMBER="4", GIT_COMMIT="deadbeef", INSTANCE_ID=NODES[0],
               AVAILABILITY_ZONE="az-a", FORCE_UNHEALTHY="false")
    for k, v in env.items():
        monkeypatch.setenv(k, v)
    client = create_app().test_client()
    class Response(io.BytesIO):
        status = 200
    def fetch(url, timeout):
        return Response(client.get(url.removeprefix("http://127.0.0.1:8080")).data)
    monkeypatch.setattr(urllib.request, "urlopen", fetch)
    if bad:
        env["GIT_COMMIT"] = "wrong"
    config = dict(Image=ENV["IMAGE"], Env=[f"{k}={v}" for k, v in env.items()])
    record = dict(Id="a"*64, Config=config, State={"Running": True}, Image="sha256:123")
    monkeypatch.setattr(subprocess, "check_output", lambda argv, **kw:
                        "sha256:123" if argv[1] == "image" else json.dumps([record]))
    monkeypatch.setattr(sys, "argv", ["-", "rolldeploy", NODES[0]])
    code = embedded("scripts/deploy-container.sh")
    if bad:
        with pytest.raises(SystemExit, match="mismatch"):
            exec(code, {})
    else:
        exec(code, {})
        assert rd.release(capsys.readouterr().out) == dict(NEW, id="a"*64)


@pytest.mark.parametrize("path", ["health", "version", "api/info"])
def test_final_endpoint_gate(path, monkeypatch):
    from app.app import create_app
    for k, v in dict(ENV, INSTANCE_ID=NODES[0], FORCE_UNHEALTHY="false").items():
        monkeypatch.setenv(k, v)
    body = create_app().test_client().get("/" + path).get_json()
    monkeypatch.setattr(sys, "argv", ["-", path])
    monkeypatch.setenv("BODY", json.dumps(body))
    code = embedded("scripts/verify-deployment.sh")
    exec(code, {})
    body["app_name"] = "wrong"
    monkeypatch.setenv("BODY", json.dumps(body))
    with pytest.raises(SystemExit):
        exec(code, {})


@pytest.mark.parametrize("commit,success", [("deadbeef", True), ("stale", False)])
def test_verify_script_through_listener_double(monkeypatch, commit, success):
    from app.app import create_app
    for key, value in dict(ENV, INSTANCE_ID=NODES[0], GIT_COMMIT=commit, FORCE_UNHEALTHY="false").items():
        monkeypatch.setenv(key, value)
    client = create_app().test_client()
    doubles = r"""
aws() {
    case "$2" in
        describe-target-health) echo healthy ;;
        describe-load-balancers) echo mock-alb ;;
        *) return 99 ;;
    esac
}
curl() {
    case "${*: -1}" in
        */health) echo "$HEALTH_BODY" ;;
        */version) echo "$VERSION_BODY" ;;
        */api/info) echo "$INFO_BODY" ;;
        *) return 99 ;;
    esac
}
python3() { "$TEST_PYTHON" "$@"; }
"""
    env = dict(os.environ, **ENV, ALB_NAME="mock-alb", TEST_PYTHON=Path(sys.executable).as_posix(),
               HEALTH_BODY=client.get("/health").get_data(as_text=True),
               VERSION_BODY=client.get("/version").get_data(as_text=True),
               INFO_BODY=client.get("/api/info").get_data(as_text=True))
    result = subprocess.run([bash(), "-s"], input=doubles + (ROOT / "scripts/verify-deployment.sh").read_text(
        encoding="utf-8"), text=True, capture_output=True, env=env)
    assert (result.returncode == 0) == success, result.stderr
    assert ("VERIFICATION PASSED" in result.stdout) == success


def test_jenkins_smoke_gate_and_shell_syntax(monkeypatch):
    contents = (ROOT / "Jenkinsfile").read_text(encoding="utf-8")
    for block in re.findall(r"\bsh '''(.*?)'''", contents, flags=re.S):
        subprocess.run([bash(), "-n"], input=block.replace("\\\\", "\\"), text=True, check=True)
    code = contents.split("python3 -c '", 1)[1].split("'\n", 1)[0]
    for k, v in ENV.items():
        monkeypatch.setenv(k, v)
    for commit, expected in [("deadbeef", 0), ("wrong", 1)]:
        body = json.dumps(dict(version="1.0.0", build_number="4", git_commit=commit))
        assert subprocess.run([sys.executable, "-c", code], input=body, text=True).returncode == expected


@pytest.mark.parametrize("mode,active,backup,forced,docker_error,rc,events", [
    ("probe", "", "", False, False, 0, []),
    ("probe", "", "", False, True, 17, []),
    ("probe", "", "old", False, False, 1, []),
    ("prepare", "", "", False, False, 0, ["login", "pull"]),
    ("deploy", "", "", False, False, 0, ["run"]),
    ("deploy", "old", "", True, False, 1, ["stop", "rename", "run"]),
    ("restore", "new", "old", False, False, 0, ["rm", "rename", "start"]),
    ("restore", "new", "unrelated", False, False, 1, []),
])
def test_remote_bash_actions(mode, active, backup, forced, docker_error, rc, events):
    # Shell functions intercept every external Docker, AWS, HTTP and sleep operation.
    # The Python release inspection is exercised separately against the Flask routes.
    doubles = r"""
docker() {
    case "$1" in
        ps) [[ $DOCKER_ERROR == false ]] || return 17
            case "${*: -1}" in
                *previous*) echo "$BACKUP" ;;
                *) echo "$ACTIVE" ;;
            esac ;;
        inspect) echo "$RD_IMAGE" ;;
        image) return 0 ;;
        login) read -r token; [[ $token == mock-token ]] || return 98; echo "op=login" >&2 ;;
        pull) [[ $2 == "$RD_IMAGE" ]] || return 98; echo "op=pull" >&2 ;;
        stop|rename|run|rm|start) echo "op=$1 $*" >&2 ;;
        *) return 99 ;;
    esac
}
curl() {
    case "${*: -1}" in
        */token) echo token ;;
        */instance-id) echo "$RD_INSTANCE" ;;
        */availability-zone) echo az-a ;;
        */health) if [[ $RD_FORCE_UNHEALTHY == true ]]; then echo 503; else echo 200; fi ;;
        *) return 99 ;;
    esac
}
aws() { [[ $1 == ecr && $2 == get-login-password ]] || return 99; echo mock-token; }
flock() { return 99; }
python3() { cat >/dev/null; echo inspected; }
sleep() { :; }
"""
    env = dict(os.environ, RD_MODE=mode, RD_INSTANCE=NODES[0], RD_ORIGINAL="old" if active else "ABSENT",
               RD_REGION=ENV["AWS_REGION"], RD_REGISTRY=ENV["ECR_REGISTRY"],
               RD_BUILD_NUMBER="4", RD_APP_VERSION="1.0.0", RD_IMAGE=ENV["IMAGE"], RD_GIT_COMMIT="deadbeef",
               RD_FORCE_UNHEALTHY=str(forced).lower(), DOCKER_ERROR=str(docker_error).lower(),
               ACTIVE=active, BACKUP=backup)
    result = subprocess.run([bash(), "-s"], input=doubles + (ROOT / "scripts/deploy-container.sh").read_text(
        encoding="utf-8"), env=env, text=True, capture_output=True)
    assert result.returncode == rc, result.stderr
    assert re.findall(r"^op=(\w+)", result.stderr, re.M) == events
    if mode == "probe":
        assert (result.stdout.strip() == "ABSENT") == (rc == 0)
    if "run" in events:
        assert f"FORCE_UNHEALTHY={str(forced).lower()}" in result.stderr
        assert "--restart unless-stopped -p 8080:8080" in result.stderr
    if forced:
        assert "last HTTP status 503" in result.stderr
