"""Publish verified Parolu installers from the final Windows release stage."""

import io
import json
from pathlib import Path
import re
from tempfile import TemporaryDirectory
from urllib.error import HTTPError
from urllib.request import Request, urlopen
import zipfile

from transfer import BUILD, aead, run, sha

DEVELOPMENT = "awender/parolu-mac"
DISTRIBUTION = "awender/parolu-mac-releases"
PACKAGES = ("Parolu-macOS.dmg", "Parolu-iOS-iPadOS.ipa")
CHECKS = ("macOS", "macOSCore", "iPhone", "iPad", "packagedMacLaunch", "packagedMobileValidation")


def version(tag: str) -> tuple[int, ...]:
    if not re.fullmatch(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", tag):
        raise RuntimeError(f"Unexpected release tag: {tag}")
    return tuple(map(int, tag[1:].split(".")))


def verified_dist(directory: Path) -> tuple[str, dict]:
    manifest = json.loads((directory / "release-info.json").read_text(encoding="utf-8"))
    commit, run_id = manifest["sourceSHA"], manifest["runID"]
    if not re.fullmatch(r"[a-f0-9]{40}", commit) or not re.fullmatch(r"[0-9]+", run_id):
        raise RuntimeError("Invalid DIST provenance.")
    mac, mobile = (manifest["bundles"][name] for name in ("macOS", "iOS-iPadOS"))
    tag = f"v{mac['logicalVersion']}"
    version(tag)
    if (manifest.get("partial") or manifest["configuration"] != "Release"
            or any(manifest["verification"].get(check) != "passed" for check in CHECKS)
            or mobile["logicalVersion"] != mac["logicalVersion"] or set(mobile["families"]) != {1, 2}):
        raise RuntimeError("DIST is missing required platform validation or has inconsistent metadata.")
    for name in PACKAGES:
        asset = directory / name
        info = manifest["files"][name]
        if asset.stat().st_size != info["bytes"] or sha(asset) != info["sha256"]:
            raise RuntimeError(f"DIST checksum or size mismatch: {name}")
    return tag, manifest


def releases() -> list[dict]:
    batches = json.loads(run("gh", "api", "--paginate", "--slurp", f"repos/{DISTRIBUTION}/releases"))
    return [release for batch in batches for release in batch]


def check_ci_manifest(directory: Path, commit: str, run_id: str) -> None:
    key = bytes.fromhex((BUILD / f"transfer-{commit}.key").read_text())
    with TemporaryDirectory() as temporary:
        run("gh", "run", "download", run_id, "--repo", DEVELOPMENT, "-n", f"parolu-{commit}", "--dir", temporary)
        encrypted = (Path(temporary) / "parolu-output.aes").read_bytes()
        data = aead(encrypted, key, b"parolu-build-output-v1", decrypt=True)
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            if archive.read("release-info.json") != (directory / "release-info.json").read_bytes():
                raise RuntimeError("The local DIST manifest differs from the authenticated CI manifest.")


def missing_assets(release: dict, manifest: dict) -> list[str]:
    missing = dict.fromkeys(PACKAGES)
    for asset in release["assets"]:
        name = asset["name"]
        if name not in missing:
            raise RuntimeError(f"Unexpected or duplicate release asset: {name}")
        local = manifest["files"][name]
        if (asset["state"] != "uploaded" or asset["size"] != local["bytes"]
                or asset.get("digest") != f"sha256:{local['sha256']}"):
            raise RuntimeError(f"Release asset differs from the verified DIST: {name}")
        del missing[name]
    return list(missing)


def remove_failed_uploads(release: dict) -> None:
    for asset in release["assets"][:]:
        if asset["name"] in PACKAGES and asset["state"] == "starter" and asset["size"] == 0:
            run("gh", "api", "--method", "DELETE", f"repos/{DISTRIBUTION}/releases/assets/{asset['id']}")
            release["assets"].remove(asset)


def anonymous_latest() -> dict | None:
    try:
        request = Request(f"https://api.github.com/repos/{DISTRIBUTION}/releases/latest",
                          headers={"Accept": "application/vnd.github+json"})
        with urlopen(request, timeout=30) as response:
            return json.load(response)
    except HTTPError as error:
        if error.code != 404:
            raise
        return None


def publish(directory: Path, notes: Path, *, push_reviewed: bool = False) -> None:
    tag, manifest = verified_dist(directory)
    if not notes.read_text(encoding="utf-8").strip():
        raise RuntimeError("Public release notes are empty.")
    commit, run_id = manifest["sourceSHA"], manifest["runID"]
    run_info = json.loads(run("gh", "api", f"repos/{DEVELOPMENT}/actions/runs/{run_id}"))
    if (run_info["head_sha"] != commit or run_info["head_branch"] != "ci-validation"
            or run_info["path"].split("@")[0] != ".github/workflows/apple.yml"
            or run_info["status"] != "completed" or run_info["conclusion"] != "success"):
        raise RuntimeError("DIST does not match a successful Apple validation run.")
    check_ci_manifest(directory, commit, run_id)
    repo = json.loads(run("gh", "api", f"repos/{DISTRIBUTION}"))
    if repo["full_name"] != DISTRIBUTION or repo["visibility"] != "public":
        raise RuntimeError("The release repository must be public.")

    latest = anonymous_latest()
    matching = [release for release in releases() if release["tag_name"] == tag]
    if len(matching) > 1:
        raise RuntimeError(f"Multiple releases exist for {tag}.")
    release = matching[0] if matching else None
    if latest and version(latest["tag_name"]) > version(tag):
        raise RuntimeError("This DIST is older than the current public release.")
    if push_reviewed:
        if (run("git", "branch", "--show-current").strip() != b"main"
                or run("git", "rev-parse", "HEAD").decode().strip() != commit
                or run("git", "status", "--porcelain").strip()
                or run("git", "remote", "get-url", "--push", "origin").decode().strip()
                != f"https://github.com/{DEVELOPMENT}.git"):
            raise RuntimeError("Finalization requires a clean main at the verified commit and its expected origin.")
        run("git", "push", "origin", f"{commit}:refs/heads/main")
    comparison = run("gh", "api", f"repos/{DEVELOPMENT}/compare/{commit}...main", "--jq", ".status").decode().strip()
    if comparison not in ("ahead", "identical"):
        raise RuntimeError("The verified DIST source must already be on the development default branch.")
    if release is None:
        run("gh", "release", "create", tag, "--repo", DISTRIBUTION, "--draft", "--latest=false",
            "--title", f"Parolu! {tag[1:]}", "--notes-file", str(notes))
        release = next(item for item in releases() if item["tag_name"] == tag)
    if release["draft"]:
        remove_failed_uploads(release)
        pending = missing_assets(release, manifest)
        if pending:
            run("gh", "release", "upload", tag, "--repo", DISTRIBUTION,
                *(str(directory / name) for name in pending))
        release = next(item for item in releases() if item["id"] == release["id"])
        if missing_assets(release, manifest):
            raise RuntimeError("Draft is missing verified installers.")
        run("gh", "release", "edit", tag, "--repo", DISTRIBUTION, "--notes-file", str(notes),
            "--draft=false", "--latest")
    elif missing_assets(release, manifest) or release["prerelease"]:
        raise RuntimeError("Existing published release is incomplete or marked as a prerelease.")

    latest = anonymous_latest()
    if not latest or latest["tag_name"] != tag or missing_assets(latest, manifest):
        raise RuntimeError(f"Anonymous access did not confirm {tag} as the latest complete release.")
    for name in PACKAGES:
        url = f"https://github.com/{DISTRIBUTION}/releases/latest/download/{name}"
        with urlopen(Request(url, headers={"Range": "bytes=0-0"}), timeout=30) as response:
            if response.status not in (200, 206) or not response.read(1):
                raise RuntimeError(f"Anonymous download failed: {url}")
    print(f"Verified public release {tag}: {latest['html_url']}")
