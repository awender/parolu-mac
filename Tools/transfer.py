"""Capture the central inputs and transfer encrypted archives to/from GitHub Actions."""
from __future__ import annotations

import argparse
import base64
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import shutil
import stat
import subprocess
import sys
import time
import zipfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
INPUTS = ROOT / "BuildInputs"
BOOKS = ("catalog.json", "Kredu_min,_Sinjorino!.epub", "Mirinda_amo.epub", "Verda_koro.epub", "kredu-min.png", "mirinda-amo.png")
MODEL_FILES = ("vera.onnx", "vera.onnx.json")


def run(*arguments: str, data: bytes | None = None) -> bytes:
    return subprocess.run(arguments, cwd=ROOT, input=data, stdout=subprocess.PIPE, check=True).stdout


def sha(path: Path) -> str:
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def capture() -> Path:
    central = Path(r"H:\script\onnx_player")
    reference = Path(r"H:\script\Parolu!")
    asset_source = reference / "src/Parolu/Assets/Books"
    snapshots = BUILD / "snapshots"
    snapshots.mkdir(exist_ok=True, parents=True)
    target = snapshots / f"{secrets.token_hex(12)}.zip"
    files: dict[str, str] = {}
    with zipfile.ZipFile(target, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=3) as bundle:
        for directory, source, names in [("Runtime", central, MODEL_FILES), ("Books", asset_source, BOOKS)]:
            for name in names:
                path = source / name
                if not path.is_file() or path.stat().st_size == 0:
                    raise RuntimeError(f"Missing or empty central build input: {path}")
                expected = sha(path)
                key = f"{directory}/{name}"
                with path.open("rb") as source_file, bundle.open(key, "w") as stored:
                    shutil.copyfileobj(source_file, stored)
                with bundle.open(key) as stored:
                    actual = hashlib.file_digest(stored, "sha256").hexdigest()
                if actual != expected or sha(path) != expected:
                    raise RuntimeError(f"Central input changed during snapshot: {path}")
                files[key] = expected
        with zipfile.ZipFile(reference / "vendor/runtime.zip") as old:
            for source, output in (
                ("tessdata/epo.traineddata", "Runtime/tessdata/epo.traineddata"),
                ("licenses/Tesseract-Apache-2.0.txt", "Notices/Tesseract-Apache-2.0.txt"),
                ("licenses/Tesseract-data-Apache-2.0.txt", "Notices/Tesseract-data-Apache-2.0.txt"),
                ("licenses/LAME-LGPL-2.0.txt", "Notices/LAME-LGPL-2.0.txt"),
            ):
                content = old.read(source)
                bundle.writestr(output, content)
                files[output] = hashlib.sha256(content).hexdigest()
        bundle.writestr("input-hashes.json", json.dumps(files, indent=2, sort_keys=True))
    return target


def unpack(data: bytes, target: Path) -> None:
    target.mkdir(exist_ok=False, parents=True)
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        for item in archive.infolist():
            parts = PurePosixPath(item.filename).parts
            mode = (item.external_attr >> 16) & 0xFFFF
            if (not parts or item.filename.startswith("/") or "\\" in item.filename or ":" in item.filename
                    or any(part in {"..", "."} for part in parts) or stat.S_ISLNK(mode)):
                raise RuntimeError("Archive contains an invalid entry.")
            path = target.joinpath(*parts)
            if item.is_dir():
                path.mkdir(exist_ok=True, parents=True)
            else:
                path.parent.mkdir(exist_ok=True, parents=True)
                with archive.open(item) as source, path.open("xb") as output:
                    shutil.copyfileobj(source, output)


def aead(data: bytes, key: bytes, label: bytes, decrypt: bool = False) -> bytes:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM

    cipher = AESGCM(key)
    if decrypt:
        return cipher.decrypt(data[:12], data[12:], label)
    nonce = secrets.token_bytes(12)
    return nonce + cipher.encrypt(nonce, data, label)


def blob_ids(repository: str, encrypted: bytes) -> list[str]:
    ids = []
    chunk_size = 5 * 1024 * 1024
    for start in range(0, len(encrypted), chunk_size):
        data = json.dumps({"encoding": "base64", "content": base64.b64encode(encrypted[start:start + chunk_size]).decode("ascii")})
        reply = run("gh", "api", "--method", "POST", f"repos/{repository}/git/blobs", "--input", "-", "--jq", ".sha", data=data.encode())
        identifier = reply.decode().strip()
        if not re.fullmatch(r"[a-f0-9]{40}", identifier):
            raise RuntimeError("Unexpected GitHub blob identifier.")
        ids.append(identifier)
    return ids


def upload(repository: str) -> tuple[str, set[int]]:
    source = run("git", "rev-parse", "HEAD").decode().strip()
    if run("git", "status", "--porcelain", "--untracked-files=normal").strip():
        raise RuntimeError("Commit or exclude worktree changes before submitting a reviewed revision.")
    snapshot = capture()
    key_name = f"transfer-{source}.key"
    key_file = BUILD / key_name
    if key_file.exists():
        key = bytes.fromhex(key_file.read_text())
    else:
        key = secrets.token_bytes(32)
        with key_file.open("x") as stream:
            stream.write(key.hex())
    encrypted = aead(snapshot.read_bytes(), key, b"parolu-build-input-v1")
    run("gh", "secret", "set", "PAROLU_TRANSFER_KEY", "--repo", repository, data=key.hex().encode())
    ids = ",".join(blob_ids(repository, encrypted))
    digest = hashlib.sha256(encrypted).hexdigest()
    for variable, value in (("PAROLU_INPUT_BLOBS", ids), ("PAROLU_INPUT_DIGEST", digest), ("PAROLU_INPUT_SOURCE", source)):
        run("gh", "variable", "set", variable, "--repo", repository, "--body", value)
    previous_ids = {item["databaseId"] for item in validation_runs(repository, source)}
    head = subprocess.run(["git", "ls-remote", "--heads", "origin", "refs/heads/ci-validation"],
                          cwd=ROOT, stdout=subprocess.PIPE, check=True).stdout.decode()
    if head.startswith(source):
        run("gh", "workflow", "run", "apple.yml", "--repo", repository, "--ref", "ci-validation",
            "-f", f"blobs={ids}", "-f", f"input_sha256={digest}")
    else:
        subprocess.run(["git", "push", "origin", f"{source}:refs/heads/ci-validation"], cwd=ROOT, check=True)
    print(f"Submitted {source}; encrypted inputs {digest}.", flush=True)
    return source, previous_ids


def validation_runs(repository: str, commit: str) -> list[dict]:
    return json.loads(run("gh", "run", "list", "--repo", repository, "--workflow", "apple.yml", "--branch", "ci-validation",
                          "--commit", commit, "--limit", "20", "--json", "databaseId,url"))


def wait_and_retrieve(repository: str, commit: str, previous_ids: set[int]) -> None:
    for _ in range(10):
        runs = [item for item in validation_runs(repository, commit) if item["databaseId"] not in previous_ids]
        if runs:
            if len(runs) != 1:
                raise RuntimeError(f"Multiple matching Actions runs for {commit}; use retrieve with the intended run ID.")
            info = runs[0]
            break
        time.sleep(60)
    else:
        raise RuntimeError(f"No matching Actions run appeared for {commit}.")
    print(info["url"], flush=True)
    run_id = str(info["databaseId"])
    process = subprocess.run(["gh", "run", "watch", run_id, "--repo", repository, "--interval", "60", "--exit-status"], cwd=ROOT)
    if process.returncode:
        artifacts = json.loads(run("gh", "api", f"repos/{repository}/actions/runs/{run_id}/artifacts", "--jq", ".artifacts"))
        if not any(item["name"] == f"parolu-{commit}" and not item["expired"] for item in artifacts):
            raise RuntimeError(f"Actions run {run_id} failed before producing verified output.")
    retrieve(repository, run_id, commit)
    if process.returncode:
        raise RuntimeError(f"Actions run {run_id} failed; any verified outputs have been retained.")


def receive() -> None:
    repository = os.environ["GITHUB_REPOSITORY"]
    blob_list = os.environ["PAROLU_BLOBS"].split(",")
    if not 1 <= len(blob_list) <= 64 or any(not re.fullmatch(r"[0-9a-f]{40}", blob) for blob in blob_list):
        raise RuntimeError("Missing or invalid encrypted inputs for this build.")
    encrypted = bytearray()
    for blob in blob_list:
        encrypted += run("gh", "api", f"repos/{repository}/git/blobs/{blob}", "-H", "Accept: application/vnd.github.raw+json")
    if hashlib.sha256(encrypted).hexdigest() != os.environ["PAROLU_INPUT_DIGEST"]:
        raise RuntimeError("Encrypted input SHA-256 mismatch.")
    data = aead(bytes(encrypted), bytes.fromhex(os.environ["PAROLU_TRANSFER_KEY"]), b"parolu-build-input-v1", decrypt=True)
    unpack(data, INPUTS)
    manifest = json.loads((INPUTS / "input-hashes.json").read_text())
    for name in MODEL_FILES:
        path = f"Runtime/{name}"
        if path not in manifest or sha(INPUTS / path) != manifest[path]:
            raise RuntimeError(f"Central model pair mismatch: {path}")


def seal_output() -> None:
    directory = BUILD / "assembled"
    archive = io.BytesIO()
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_STORED) as output:
        manifest = json.loads((directory / "release-info.json").read_text(encoding="utf-8"))
        for name in sorted([*manifest["files"], "release-info.json"]):
            output.write(directory / name, name)
    encrypted = aead(archive.getvalue(), bytes.fromhex(os.environ["PAROLU_TRANSFER_KEY"]), b"parolu-build-output-v1")
    (BUILD / "parolu-output.aes").write_bytes(encrypted)


def retrieve(repository: str, run_id: str, commit: str) -> None:
    run_info = json.loads(run("gh", "run", "view", run_id, "--repo", repository, "--json", "headBranch,headSha,status,conclusion"))
    if run_info["headBranch"] != "ci-validation" or run_info["headSha"] != commit or run_info["status"] != "completed":
        raise RuntimeError(f"Run {run_id} does not match completed candidate {commit}.")
    staging = BUILD / "retrieval" / run_id
    staging.mkdir(exist_ok=False, parents=True)
    run("gh", "run", "download", run_id, "--repo", repository, "-n", f"parolu-{commit}", "--dir", str(staging))
    encrypted = (staging / "parolu-output.aes").read_bytes()
    key = bytes.fromhex((BUILD / f"transfer-{commit}.key").read_text())
    result = staging / "verified"
    unpack(aead(encrypted, key, b"parolu-build-output-v1", decrypt=True), result)
    manifest = json.loads((result / "release-info.json").read_text(encoding="utf-8"))
    if manifest["sourceSHA"] != commit or manifest["runID"] != run_id:
        raise RuntimeError("Output provenance does not match the requested run.")
    for name, info in manifest["files"].items():
        path = result / name
        if path.stat().st_size != info["bytes"] or sha(path) != info["sha256"]:
            raise RuntimeError(f"File checksum or size mismatch: {name}")
    dist = ROOT / "DIST"
    expected = {"Parolu-macOS.dmg", "Parolu-iOS-iPadOS.ipa"}
    if run_info["conclusion"] != "success" or manifest.get("partial") or not expected.issubset(manifest["files"]):
        print(f"Partial build retained at {result}", file=sys.stderr)
        return
    if dist.exists():
        print(f"Verified replacement retained at {result}; existing DIST is intact pending archival.", file=sys.stderr)
        return
    result.rename(dist)
    print(dist)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["capture", "submit-reviewed", "receive", "seal-output", "retrieve", "publish-dist"])
    parser.add_argument("--repository", default="awender/parolu-mac")
    parser.add_argument("--run-id")
    parser.add_argument("--commit")
    parser.add_argument("--submit-only", action="store_true", help="Leave monitoring and retrieval to the caller.")
    parser.add_argument("--dist", type=Path, default=ROOT / "DIST", help="Verified output directory for publish-dist.")
    parser.add_argument("--notes", type=Path, help="Public release notes with corresponding-source and notice links.")
    parser.add_argument("--push-reviewed", action="store_true",
                        help="Fast-forward origin/main to the verified source before public distribution.")
    args = parser.parse_args()
    if args.command == "capture":
        print(capture())
    elif args.command == "submit-reviewed":
        commit, previous_ids = upload(args.repository)
        if not args.submit_only:
            wait_and_retrieve(args.repository, commit, previous_ids)
    elif args.command == "receive":
        receive()
    elif args.command == "seal-output":
        seal_output()
    elif args.command == "publish-dist":
        if not args.notes:
            parser.error("--notes is required for public distribution")
        from publish_dist import publish

        publish(args.dist.resolve(), args.notes.resolve(strict=True), push_reviewed=args.push_reviewed)
    elif not args.run_id or not args.commit:
        parser.error("--run-id and --commit are required for retrieval")
    else:
        retrieve(args.repository, args.run_id, args.commit)


if __name__ == "__main__":
    main()
