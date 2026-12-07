"""Materialize pinned runtime files, capture provenance and validate final app bundles."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import urllib.request
import zipfile

BUILD = Path(os.environ["PAROLU_BUILD"])
INPUTS = Path("BuildInputs")
ASSEMBLED = BUILD / "assembled"
RUNTIME_VERSION = "1.31.1"
NUGET_HASH = "6871ccbc97f3d5bdb4095a1dcec33aa78d56f6ed8de5980ef5fa1d9f2e7c679a"


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def prepare():
    info = json.loads((INPUTS / "input-hashes.json").read_text())
    for name, digest in info.items():
        path = INPUTS / name
        if not path.is_file() or sha(path) != digest:
            raise RuntimeError(f"Stale or invalid build input: {name}")
    package = BUILD / "ort.nupkg"
    if not package.exists():
        url = f"https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/{RUNTIME_VERSION}/microsoft.ml.onnxruntime.{RUNTIME_VERSION}.nupkg"
        subprocess.run(["curl", "-fsSL", "--retry", "3", url, "-o", str(package)], check=True)
    if sha(package) != NUGET_HASH:
        raise RuntimeError("The Microsoft ONNX Runtime package does not match the pinned SHA-256.")
    with zipfile.ZipFile(package) as archive:
        def extract(name, destination):
            target = INPUTS / destination
            target.parent.mkdir(exist_ok=True, parents=True)
            with archive.open(name) as source, target.open("wb") as stream:
                shutil.copyfileobj(source, stream)
        for name in archive.namelist():
            if name.startswith("build/native/include/") and name.endswith(".h"):
                extract(name, "ORTHeaders/" + Path(name).name)
            elif name in {"LICENSE", "Privacy.md", "ThirdPartyNotices.txt"}:
                extract(name, "Notices/ONNX-" + name)
        extract("runtimes/osx-arm64/native/libonnxruntime.dylib", "ORTMac/libonnxruntime.dylib")
        extract("runtimes/ios/native/onnxruntime.xcframework.zip", "ORTMobile/mobile.zip")
    subprocess.run(["ditto", "-x", "-k", str(INPUTS / "ORTMobile/mobile.zip"), str(INPUTS / "ORTMobile")], check=True)
    library_path = INPUTS / "ORTMac/libonnxruntime.dylib"
    subprocess.run(["install_name_tool", "-id", "@rpath/libonnxruntime.dylib", str(library_path)], check=True)


def destinations():
    available = json.loads((BUILD / "devices.json").read_text())["devices"]
    runtimes = sorted((key for key in available if ".iOS-" in key),
                      key=lambda key: tuple(map(int, key.rsplit("iOS-", 1)[1].split("-"))), reverse=True)
    for family in ("iPhone", "iPad"):
        candidates = [(runtime, dev) for runtime in runtimes for dev in available[runtime]
                      if dev.get("isAvailable") and dev["name"].startswith(family)]
        if not candidates:
            raise RuntimeError(f"No available {family} simulator")
        runtime, device = candidates[0]
        print(f"{family}\t{device['udid']}\t{device['name']} · {runtime}")


def screenshots(platform, attachments):
    src = Path(attachments)
    manifest = json.loads((src / "manifest.json").read_text())
    destination = ASSEMBLED / "screenshots" / platform
    destination.mkdir(parents=True, exist_ok=True)
    images = {}
    expected = ("01-legilo", "02-klasikaj-verkoj", "03-sonlibroj", "04-biblioteko")
    for test in manifest:
        for attachment in test["attachments"]:
            title = attachment.get("suggestedHumanReadableName", "")
            exported = attachment.get("exportedFileName")
            for name in expected:
                if name in title and exported:
                    path = src / exported
                    if path.read_bytes()[:8] != b"\x89PNG\r\n\x1a\n":
                        raise RuntimeError(f"Invalid PNG attachment for {platform}: {name}")
                    shutil.copyfile(path, destination / f"{name}.png")
                    images[name] = sha(path)
    if len(images) != len(expected):
        raise RuntimeError(f"Missing application captures for {platform}: {sorted(images)}")


def value(bundle, mac):
    with (bundle / ("Contents/Info.plist" if mac else "Info.plist")).open("rb") as stream:
        return plistlib.load(stream)


def validate(label, path):
    app = Path(path)
    is_mac = label == "macOS"
    source = json.loads((INPUTS / "input-hashes.json").read_text())
    info = value(app, is_mac)
    if info["CFBundleIdentifier"] != "hu.ilei.parolu.app":
        raise RuntimeError("Unexpected application bundle ID.")
    base = app / "Contents" if is_mac else app
    extension = base / "PlugIns/Vera.appex"
    voice = value(extension, is_mac)
    if (voice["CFBundleIdentifier"] != "hu.ilei.parolu.app.vera"
            or voice["CFBundleShortVersionString"] != info["CFBundleShortVersionString"]
            or voice["CFBundleVersion"] != info["CFBundleVersion"]):
        raise RuntimeError("The packaged Vera provider metadata does not match the app.")
    binary = base / "MacOS/Parolu" if is_mac else base / "Parolu"
    slices = command("lipo", "-archs", str(binary)).split()
    if slices != ["arm64"]:
        raise RuntimeError(f"Unexpected {label} architectures: {slices}")
    platform = command("xcrun", "vtool", "-show-build", str(binary))
    if ("platform MACOS" if is_mac else "platform IOS") not in platform or "IOSSIMULATOR" in platform:
        raise RuntimeError(f"Incorrect Mach-O platform for {label}.")
    families = info.get("UIDeviceFamily", [])
    if not is_mac and sorted(families) != [1, 2]:
        raise RuntimeError("The device app must support both iPhone and iPad.")
    resources = base / "Resources" if is_mac else base
    for notice in ("LICENSE", "SwiftSoup-LICENSE.txt", "ZIPFoundation-LICENSE.txt", "Tesseract-Apple-LICENSE.txt"):
        if not (resources / notice).is_file() or (resources / notice).stat().st_size == 0:
            raise RuntimeError(f"Missing packaged {label} notice: {notice}")
    extension_resources = extension / "Contents/Resources" if is_mac else extension
    for location in (resources, extension_resources):
        for name in ("vera.onnx", "vera.onnx.json"):
            relative = f"Runtime/{name}"
            if sha(location / relative) != source[relative]:
                raise RuntimeError(f"{label} embedded Vera hash mismatch: {relative}")
    for relative in (key for key in source if key.startswith("Books/") or key.endswith("epo.traineddata")):
        if sha(resources / relative) != source[relative]:
            raise RuntimeError(f"{label} embedded resource mismatch: {relative}")
    icon_info = "CFBundleIconName" if is_mac else "CFBundleIcons"
    if not (info.get(icon_info) or info.get("CFBundleIconFile")):
        raise RuntimeError(f"Missing {label} app icon.")
    if is_mac:
        if not (base / "Frameworks/libonnxruntime.dylib").is_file():
            raise RuntimeError("Missing packaged macOS ONNX Runtime.")
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    else:
        for executable in (binary, extension / "Vera"):
            symbols = command("nm", "-U", str(executable))
            if "_OrtGetApiBase" not in symbols or "onnxruntime.framework" in command("otool", "-L", str(executable)):
                raise RuntimeError(f"iOS ONNX Runtime is not statically present in {executable.name}.")
    facts = {"architectures": slices, "families": families, "logicalVersion": info["CFBundleShortVersionString"],
             "buildVersion": info["CFBundleVersion"], "machO": platform, "signed": "ad hoc" if is_mac else "unsigned"}
    (BUILD / f"bundle-{label}.json").write_text(json.dumps(facts, indent=2))


def bundle_facts():
    return {path.stem.removeprefix("bundle-"): json.loads(path.read_text())
            for path in BUILD.glob("bundle-*.json")}


def manifest():
    facts = bundle_facts()
    versions = {(item["logicalVersion"], item["buildVersion"]) for item in facts.values()}
    if set(facts) != {"macOS", "iOS-iPadOS"} or len(versions) != 1:
        raise RuntimeError("Both application packages must be validated and share the same version.")
    source = json.loads((INPUTS / "input-hashes.json").read_text())
    files = {path.relative_to(ASSEMBLED).as_posix(): {"bytes": path.stat().st_size, "sha256": sha(path)}
             for path in sorted(ASSEMBLED.rglob("*")) if path.is_file()}
    checks = dict(line.split("\t", 1) for line in (BUILD / "checks.tsv").read_text().splitlines())
    value = {
        "sourceSHA": os.environ.get("GITHUB_SHA") or command("git", "rev-parse", "HEAD"),
        "runID": os.environ.get("GITHUB_RUN_ID"),
        "runner": command("sw_vers"),
        "xcode": (BUILD / "xcode.txt").read_text().strip(),
        "bundles": facts,
        "modelSourceSHA256": {name: digest for name, digest in source.items() if name.startswith("Runtime/vera.")},
        "configuration": "Release",
        "screenshots": "Debug, native XCUITest attachments, same source revision",
        "verification": checks,
        "files": files,
        "gaps": ["No notarization or Developer ID signing", "No iPhone/iPad provisioning or physical-device installation",
                 "System voice registration and other-app accessibility require platform permissions and verification"],
    }
    (ASSEMBLED / "release-info.json").write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def ui_diagnostics(attachments):
    root = Path(attachments)
    manifest = json.loads((root / "manifest.json").read_text())
    output = ASSEMBLED / "diagnostics" / root.name.removeprefix("attachments-")
    output.mkdir(parents=True, exist_ok=True)
    for test in manifest:
        for item in test["attachments"]:
            name = item.get("suggestedHumanReadableName", "")
            exported = item.get("exportedFileName", "")
            if not exported or Path(exported).name != exported:
                continue
            source = root / exported
            preserve = name.startswith(("diagnostic-export-window", "App UI hierarchy", "Complete Issue Description"))
            if preserve and source.is_file() and source.stat().st_size <= 4 * 1024 * 1024:
                shutil.copyfile(source, output / exported)
    crash_dir = Path.home() / "Library/Logs/DiagnosticReports"
    for source in sorted(crash_dir.glob("Parolu*.ips"))[-3:]:
        if source.is_file() and source.stat().st_size <= 4 * 1024 * 1024:
            shutil.copyfile(source, output / source.name)


def partial_manifest():
    source = json.loads((INPUTS / "input-hashes.json").read_text())
    checks = dict(line.split("\t", 1) for line in (BUILD / "checks.tsv").read_text().splitlines())
    facts = bundle_facts()
    verified = {platform: package for platform, result, package in (
        ("macOS", "packagedMacLaunch", "Parolu-macOS.dmg"),
        ("iOS-iPadOS", "packagedMobileValidation", "Parolu-iOS-iPadOS.ipa"),
    ) if platform in facts and checks.get(result) == "passed"}
    paths = [path for group in ("screenshots", "diagnostics") for path in (ASSEMBLED / group).rglob("*") if path.is_file()]
    paths.extend(ASSEMBLED / name for name in verified.values())
    files = {path.relative_to(ASSEMBLED).as_posix(): {"bytes": path.stat().st_size, "sha256": sha(path)}
             for path in sorted(paths)}
    if not files:
        return
    value = {
        "sourceSHA": os.environ.get("GITHUB_SHA") or command("git", "rev-parse", "HEAD"),
        "runID": os.environ.get("GITHUB_RUN_ID"),
        "runner": command("sw_vers"),
        "xcode": (BUILD / "xcode.txt").read_text().strip(),
        "configuration": "Release" if verified else "Debug",
        "screenshots": "Debug, native XCUITest attachments, same source revision",
        "bundles": {platform: facts[platform] for platform in verified},
        "modelSourceSHA256": {name: digest for name, digest in source.items() if name.startswith("Runtime/vera.")},
        "verification": checks,
        "files": files,
        "partial": True,
    }
    (ASSEMBLED / "release-info.json").write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


actions = {"prepare": prepare, "destinations": destinations, "screenshots": screenshots, "validate": validate,
           "manifest": manifest, "partial-manifest": partial_manifest, "ui-diagnostics": ui_diagnostics}
actions[sys.argv[1]](*sys.argv[2:])
