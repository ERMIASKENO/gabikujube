"""Verify ShopSphere dev resource-group presence only; never change Azure."""

import re
import subprocess
import sys
from pathlib import Path

TFVARS = Path(__file__).resolve().parents[2] / "infra/terraform/stacks/platform/envs/dev.tfvars"
PLATFORM = "rg-shopsphere-dev"
NODES = "rg-shopsphere-dev-nodes"
SHARED = "rg-shopsphere-tfstate"
UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"


class Unverified(Exception):
    """Only fixed, non-sensitive messages may be displayed."""


def dev_subscription():
    # Read the two literal header assignments, not arbitrary HCL expressions.
    lines = [s.strip() for s in TFVARS.read_text(encoding="utf-8").splitlines()
             if s.strip() and not s.lstrip().startswith(("#", "//"))]
    if len(lines) >= 2 and re.fullmatch(r'env\s*=\s*"dev"', lines[0]):
        match = re.fullmatch(rf'subscription_id\s*=\s*"({UUID})"', lines[1])
        if match and not any(re.match(r"(env|subscription_id)\s*=", s) for s in lines[2:]):
            return match[1].lower()
    raise Unverified("expected a single literal dev subscription pin in dev.tfvars")


def az(*args):
    response = subprocess.run(
        ["az", *args, "--only-show-errors"], check=True, timeout=30,
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    return response.stdout.strip()


def verify():
    pin = dev_subscription()
    active = az("account", "show", "--query", "id", "--output", "tsv")
    if active.lower() != pin.encode("ascii"):
        raise Unverified("active subscription does not match the reviewed dev pin")

    present = {}
    for group in (SHARED, PLATFORM, NODES):
        answer = az("group", "exists", "--subscription", pin, "--name", group, "--output", "json")
        if answer not in (b"true", b"false"):
            raise Unverified(f"unexpected presence response for {group}")
        present[group] = answer == b"true"
        print(f"{group}: {'present' if present[group] else 'absent'}")
    if not present[SHARED]:
        raise Unverified("shared state group is absent; stop and escalate")
    if present[PLATFORM] or present[NODES]:
        print("OUTSTANDING: at least one dev group is still present.")
        return 1
    print("GROUP CHECK COMPLETE: both dev groups are absent and the shared state group is present.")
    return 0


def main():
    try:
        return verify()
    except Unverified as error:
        print(f"UNVERIFIED: {error}.", file=sys.stderr)
    except (OSError, UnicodeError, subprocess.SubprocessError):
        print("UNVERIFIED: could not read dev.tfvars or complete an Azure CLI read.", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
