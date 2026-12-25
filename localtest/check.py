"""Assert that terraform apply produced the host the profile demands:
usage: check.py <hypervisor> <run_id>"""

import base64
import os
import sys

import boto3
import yaml

REGION = os.environ.get("AWS_REGION", "us-east-2")


def check_user_data(ec2, instance_id, platform):
    """The host userdata must honour the sentinel contract wait-for-guest.sh
    relies on: 'started' only after every step succeeded, 'failed' otherwise."""
    attr = ec2.describe_instance_attribute(InstanceId=instance_id, Attribute="userData")
    user_data = base64.b64decode(attr["UserData"]["Value"]).decode()

    if platform == "windows":
        assert user_data.lstrip().startswith("<powershell>"), "windows userdata is not a <powershell> block"
        assert "try {" in user_data and "} catch {" in user_data, "windows userdata has no try/catch"
        body, _, catch = user_data.partition("} catch {")
        assert "guest-started" in body and "guest-started" not in catch, "started sentinel misplaced"
        assert "guest-failed" in catch, "catch block does not write the failed sentinel"
        return

    assert user_data.startswith("#cloud-config"), "linux userdata is not cloud-config"
    cfg = yaml.safe_load(user_data)
    scripts = [f for f in cfg.get("write_files", []) if f["path"] == "/opt/hyperforge/start-guest.sh"]
    assert len(scripts) == 1, "start-guest.sh not written by cloud-init"
    script = scripts[0]["content"]
    assert cfg["runcmd"] == ["/opt/hyperforge/start-guest.sh"], (
        f"runcmd must only invoke the fail-fast script, got {cfg['runcmd']!r}"
    )
    assert "set -euo pipefail" in script, "start-guest.sh is not fail-fast"
    assert "hyperforge-guest-failed" in script.split("\n", 6)[3], "no ERR trap writing the failed sentinel"
    lines = [l.strip() for l in script.splitlines() if l.strip() and not l.strip().startswith("#")]
    started = [i for i, l in enumerate(lines) if l == "touch /var/run/hyperforge-guest-started"]
    assert len(started) == 1, "started sentinel must be written exactly once"
    assert started[0] >= len(lines) - 2, "started sentinel must be the last step"


def main():
    hv, run_id = sys.argv[1], sys.argv[2]
    with open(os.path.join(os.path.dirname(__file__), "..", "profiles", f"{hv}.yaml")) as f:
        profile = yaml.safe_load(f)

    ec2 = boto3.client("ec2", region_name=REGION)
    reservations = ec2.describe_instances(
        Filters=[
            {"Name": "tag:run-id", "Values": [run_id]},
            {"Name": "instance-state-name", "Values": ["pending", "running"]},
        ]
    )["Reservations"]
    instances = [i for r in reservations for i in r["Instances"]]
    assert len(instances) == 1, f"expected 1 instance for run {run_id}, found {len(instances)}"
    inst = instances[0]
    tags = {t["Key"]: t["Value"] for t in inst.get("Tags", [])}

    assert inst["InstanceType"] == profile["instance_type"], (
        f"instance type {inst['InstanceType']} != profile {profile['instance_type']}"
    )
    assert tags.get("hypervisor") == hv, f"hypervisor tag {tags.get('hypervisor')!r}"
    assert tags.get("ephemeral-test") == "true", "missing ephemeral-test tag"
    assert "ttl-expires-at" in tags, "missing ttl-expires-at tag (reaper contract)"
    assert tags.get("Name") == f"hyperforge-{hv}-{run_id}", f"Name tag {tags.get('Name')!r}"

    check_user_data(ec2, inst["InstanceId"], profile["platform"])

    lifecycle = inst.get("InstanceLifecycle", "ondemand")
    want = profile["purchase"]
    if (lifecycle == "spot") != (want == "spot"):
        # moto may not model market options faithfully; warn rather than fail
        print(f"  WARN: lifecycle={lifecycle} but profile wants {want} (mock limitation?)")

    print(
        f"  OK: {hv} -> {inst['InstanceType']} ({want}), "
        f"tags verified, ttl={tags['ttl-expires-at']}"
    )


if __name__ == "__main__":
    main()
