"""Synchronize the AyuGram gitlink and validate the metadata used by Actions."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import Request, urlopen


ROOT = Path(__file__).resolve().parents[1]
UPSTREAM = "AyuGram/AyuGramDesktop"
MODULE = "upstream/AyuGramDesktop"
VERSION_FILE = "VERSION.json"
MAX_TAG_DEPTH = 8


def git(*args, cwd=None):
    return subprocess.check_output(
        ["git", *args], cwd=cwd or ROOT, text=True
    ).strip()


def api_get(repo, path):
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "AyuGram-Linux-Builder",
    }
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = Request(f"https://api.github.com/repos/{repo}/{path}", headers=headers)
    with urlopen(req, timeout=60) as response:
        return json.load(response)


def version_for(tag):
    pattern = r"v?[0-9]+(?:\.[0-9]+)+(?:[-+][0-9A-Za-z.+-]+)?"
    if not isinstance(tag, str) or not re.fullmatch(pattern, tag):
        raise ValueError(f"unexpected upstream version tag {tag!r}")
    return tag.lstrip("v")


def valid_sha(sha):
    return (
        isinstance(sha, str) and sha != "0" * 40
        and re.fullmatch("[0-9a-f]{40}", sha) is not None
    )


def resolve(requested_tag):
    if requested_tag:
        tag = requested_tag if requested_tag.startswith("v") else f"v{requested_tag}"
    else:
        tag = api_get(UPSTREAM, "releases/latest")["tag_name"]
    version = version_for(tag)
    obj = api_get(UPSTREAM, f"git/ref/tags/{quote(tag, safe='')}")["object"]
    # Annotated tags can point to other tags. Bound the number of API calls.
    for depth in range(MAX_TAG_DEPTH + 1):
        if not isinstance(obj, dict):
            break
        sha = obj.get("sha")
        if not valid_sha(sha):
            break
        if obj.get("type") == "commit":
            return {
                "version": version,
                "upstream_tag": tag,
                "upstream_commit": sha,
            }
        if obj.get("type") != "tag" or depth == MAX_TAG_DEPTH:
            break
        obj = api_get(UPSTREAM, f"git/tags/{sha}")["object"]
    raise ValueError(f"could not resolve {tag} to a commit")


def gitlink():
    entry = git("ls-files", "--stage", "--", MODULE).split()
    if not entry:
        return None
    if len(entry) != 4 or entry[0] != "160000" or entry[2:] != ["0", MODULE]:
        raise ValueError(f"expected a single gitlink at {MODULE}")
    return entry[1]


def stage_submodule(sha):
    (ROOT / MODULE).mkdir(parents=True, exist_ok=True)
    config = ROOT / ".gitmodules"
    if not config.exists():
        with config.open("x", encoding="utf-8") as out:
            out.write(
                f'[submodule "{MODULE}"]\n'
                f"\tpath = {MODULE}\n"
                f"\turl = https://github.com/{UPSTREAM}.git\n"
                "\tshallow = true\n"
            )
        git("add", "--", ".gitmodules")
    git("update-index", "--add", "--cacheinfo", f"160000,{sha},{MODULE}")


def build_key():
    # A failed rebuild of an existing tag must be retried too. Ignore unrelated
    # commits (e.g. README changes) and compare only files used by the build.
    entries = git(
        "ls-files", "--stage", "--", VERSION_FILE, MODULE, ".gitmodules",
        "scripts", "packaging", "Makefile", ".github/workflows",
    )
    return hashlib.sha256(entries.encode()).hexdigest()


def release_complete(repo, target, *, require_key=False):
    tag = target["upstream_tag"]
    try:
        release = api_get(repo, f"releases/tags/{quote(tag, safe='')}")
    except HTTPError as exc:
        if exc.code == 404:
            return False
        raise
    if release.get("draft") or release.get("tag_name") != tag:
        return False
    version = target["version"]
    packages = (
        f"AyuGram-{version}-linux-x86_64.tar.xz",
        f"AyuGram-{version}-x86_64.AppImage",
    )
    uploaded = {
        asset["name"]: asset.get("digest") for asset in release.get("assets", [])
        if asset.get("state") == "uploaded" and asset.get("size", 0) > 0
    }
    if not all(name in uploaded for name in (*packages, "SHA256SUMS")):
        return False
    # A failed overwrite can leave three files from different runs. When GitHub
    # supplies digests, reconstruct the manifest produced by package-all.sh.
    if all((uploaded[name] or "").startswith("sha256:") for name in (*packages, "SHA256SUMS")):
        manifest = "".join(f"{uploaded[name][7:]}  {name}\n" for name in packages)
        if uploaded["SHA256SUMS"] != "sha256:" + hashlib.sha256(manifest.encode()).hexdigest():
            return False
    marker = re.search(r"<!-- build-inputs: ([0-9a-f]{64}) -->", release.get("body") or "")
    if marker is None:
        return not require_key
    return marker[1] == build_key()


def outputs(target):
    return {
        "version": target["version"],
        "tag": target["upstream_tag"],
        "commit": target["upstream_commit"],
    }


def sync(data, args):
    target = resolve(args.tag)
    sha = target["upstream_commit"]
    version_changed = any(data.get(k) != v for k, v in target.items())
    changed = gitlink() != sha or version_changed or not (ROOT / ".gitmodules").is_file()

    if changed and not args.check:
        module = ROOT / MODULE
        if (module / ".git").exists() and git("rev-parse", "HEAD", cwd=module) != sha:
            try:
                git("fetch", "--depth", "1", "origin", sha, cwd=module)
            except subprocess.CalledProcessError:
                git("fetch", "origin", target["upstream_tag"], cwd=module)
            git("checkout", "--detach", sha, cwd=module)
        stage_submodule(sha)
        if version_changed:
            # Keep the tested image even when the upstream Dockerfile changes.
            data.update(target)
            (ROOT / VERSION_FILE).write_text(
                json.dumps(data, indent=2) + "\n", encoding="utf-8"
            )

    # A push may have built the same files using a temporary gitlink. Only
    # skip a rebuild after a repair if the published build key matches.
    should_build = changed or args.force_build
    if args.release_repo and not args.force_build and not version_changed:
        should_build = not release_complete(
            args.release_repo, target, require_key=changed
        )
        if should_build:
            print("==> release is missing, incomplete or outdated, retrying build")

    print(f"==> {target['upstream_tag']} ({sha}), changed={str(changed).lower()}")
    return dict(outputs(target), changed=str(changed).lower(), should_build=str(should_build).lower())


def metadata(data, *, restore=False):
    if version_for(data["upstream_tag"]) != data["version"]:
        raise ValueError("VERSION.json version does not match upstream_tag")
    sha = data.get("upstream_commit")
    if not valid_sha(sha):
        raise ValueError("invalid upstream_commit in VERSION.json")
    tracked = gitlink()
    if tracked is not None and tracked != sha:
        raise ValueError(
            f"VERSION.json pins {sha}, but {MODULE} points to {tracked}. "
            "Run 'Sync AyuGram upstream' with the intended tag."
        )
    if tracked is None or not (ROOT / ".gitmodules").is_file():
        if not restore:
            raise ValueError(
                f"missing submodule {MODULE} or .gitmodules; "
                "run python3 scripts/upstream.py metadata --restore"
            )
        # A file upload cannot carry Git's mode 160000. Restore only missing
        # entries in this checkout. The sync workflow commits them separately.
        stage_submodule(sha)
        print(f"==> restored {MODULE} at {sha} from VERSION.json")
    return outputs(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    update = commands.add_parser("sync", help="track an upstream release")
    update.add_argument("--tag", default="", help="vX.Y.Z (default: latest release)")
    update.add_argument("--check", action="store_true", help="leave files and index unchanged")
    update.add_argument("--release-repo", help="retry unpublished builds in OWNER/REPO")
    update.add_argument("--force-build", action="store_true")
    check = commands.add_parser("metadata", help="validate VERSION.json against the Git index")
    check.add_argument(
        "--restore", action="store_true",
        default=os.environ.get("GITHUB_ACTIONS") == "true",
        help="stage a missing submodule from VERSION.json (automatic in Actions)",
    )
    for cmd in (update, check):
        cmd.add_argument("--github-output", type=Path)
    args = parser.parse_args()
    data = json.loads((ROOT / VERSION_FILE).read_text(encoding="utf-8"))
    if args.command == "sync":
        result = sync(data, args)
    else:
        result = metadata(data, restore=args.restore)
        if args.github_output:
            result.update(builder_sha=git("rev-parse", "HEAD"), build_key=build_key())
    if args.github_output:
        with args.github_output.open("a", encoding="utf-8") as out:
            for key, value in result.items():
                print(f"{key}={value}", file=out)


if __name__ == "__main__":
    try:
        main()
    except (OSError, URLError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit(f"error: {exc}")
