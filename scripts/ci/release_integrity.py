"""Plan a release from the request, never from whichever artifacts survived."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys


NAME = re.compile(r"[a-z0-9][a-z0-9-]*")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
TAG = re.compile(r"[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}")
PLACEHOLDER = "sha256:" + "0" * 64


def require(condition, message):
    if not condition:
        raise ValueError(message)


def selection(request, apps):
    catalog = {p.name for p in apps.iterdir() if p.is_dir()}
    requested = sorted(catalog) if request.strip() == "all" else [s.strip() for s in request.split(",")]
    require(requested and all(NAME.fullmatch(s) and s in catalog for s in requested),
            "empty, invalid or unknown service; use all or comma-separated names from apps/")
    return sorted(set(requested))


def manifest(service, data):
    require(isinstance(data, dict), f"{service}: missing image record")
    digest, tag = data.get("digest"), data.get("tag")
    require(isinstance(digest, str) and DIGEST.fullmatch(digest) and digest != PLACEHOLDER,
            f"{service}: invalid or placeholder digest")
    require(isinstance(tag, str) and TAG.fullmatch(tag), f"{service}: invalid tag")
    return {"service": service, "digest": digest, "tag": tag}


def artifacts(expected, root, sha):
    require(isinstance(expected, list) and expected and all(isinstance(s, str) and NAME.fullmatch(s) for s in expected)
            and len(expected) == len(set(expected)), "expected a nonempty, unique service matrix")
    require(re.fullmatch(r"[0-9a-f]{40}", sha), "invalid workflow commit SHA")
    require(root.is_dir(), "no digest artifacts downloaded")
    actual = {p.name for p in root.iterdir()}
    wanted = {f"digest-{s}" for s in expected}
    require(actual == wanted, f"release set mismatch: missing={sorted(wanted-actual)} unexpected={sorted(actual-wanted)}")
    items = []
    for service in sorted(expected):
        bundle = root / f"digest-{service}"
        path = bundle / f"{service}.json"
        require(bundle.is_dir() and not bundle.is_symlink() and set(bundle.iterdir()) == {path}
                and path.is_file() and not path.is_symlink(), f"{service}: expected exactly one matching digest file")
        item = json.loads(path.read_text())
        require(isinstance(item, dict) and item.get("service") == service, f"{service}: wrong artifact identity")
        item = manifest(service, item)
        require(item["tag"] == sha[:7], f"{service}: artifact tag differs from workflow commit")
        items.append(item)
    return items


def read_image(path):
    require(path.is_file(), f"missing GitOps values: {path}")
    return json.loads(subprocess.check_output(["yq", "-o=json", ".image", str(path)], text=True))


def git_plan(expected, target, root, read=read_image):
    require(target in {"staging", "prod"}, "Git promotion requires staging or prod")
    previous = "dev" if target == "staging" else "staging"
    items = []
    for service in expected:
        item = manifest(service, read(root / previous / "apps" / f"{service}.yaml"))
        current = read(root / target / "apps" / f"{service}.yaml")
        require(isinstance(current, dict) and isinstance(current.get("digest"), str)
                and DIGEST.fullmatch(current["digest"]), f"{service}: missing or invalid target digest")
        if current["digest"] != item["digest"]:
            items.append(item)
        else:
            print(f"{service}: target already pins the requested digest", file=sys.stderr)
    return items


def main():
    mode, = sys.argv[1:]
    if mode == "record":
        items = artifacts(json.loads(os.environ["EXPECTED"]), Path("digests"), os.environ["GITHUB_SHA"])
    else:
        services = selection(os.environ["SERVICES"], Path("apps"))
        if mode == "select":
            print(json.dumps(services, separators=(",", ":")))
            return
        require(mode == "promote", "unknown release operation")
        source, target = os.environ["SOURCE"], os.environ["TARGET"]
        if source == "ci-artifacts":
            require(target in {"dev", "staging", "prod"}, "unsupported promotion target")
            items = artifacts(services, Path("digests"), os.environ["GITHUB_SHA"])
        else:
            require(source == "git", "unknown promotion source")
            items = git_plan(services, target, Path("gitops/envs"))
    print("items=" + json.dumps(items, separators=(",", ":")))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"release integrity check failed: {error}")
