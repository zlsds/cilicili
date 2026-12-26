#!/usr/bin/env python3
"""Fail-closed source/target and build/test identity receipts. Never builds or installs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
MAC = "MacClient/Sources/CiliciliMac"
IOS = "bili/Sources/"
INPUTS = ("bili/", "biliTests/", "biliUITests/", "bili.xcodeproj/", "MacClient/",
          "Config/", "vendor/", "Scripts/", ".github/workflows/")


def run(root, *args):
    return subprocess.check_output(args, cwd=root)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def file_digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def canonical_digest(value):
    return digest(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def git_index(root):
    entries = {}
    for item in run(root, "git", "ls-files", "-z", "--stage").split(b"\0"):
        if not item:
            continue
        meta, raw = item.split(b"\t", 1)
        mode, oid, stage = meta.decode().split()
        if stage != "0":
            raise ValueError("unmerged source index")
        entries[os.fsdecode(raw)] = (mode, oid)
    return entries


def xcode_target(root):
    project = json.loads(run(root, "/usr/bin/plutil", "-convert", "json", "-o", "-",
                             "bili.xcodeproj/project.pbxproj"))
    objects = project["objects"]
    targets = [o for o in objects.values() if o.get("isa") == "PBXNativeTarget"
               and o.get("name") == "bili" and o.get("productType") == "com.apple.product-type.application"]
    if len(targets) != 1:
        raise ValueError("expected exactly one bili application target")
    target = targets[0]
    roots = [objects[x] for x in target.get("fileSystemSynchronizedGroups", [])]
    synced = [x for x in roots if x.get("isa") == "PBXFileSystemSynchronizedRootGroup" and x.get("path") == "bili"]
    if len(synced) != 1 or synced[0].get("exceptions") or synced[0].get("explicitFolders"):
        raise ValueError("bili source membership requires review: synchronized group missing/has exceptions")
    # Do not allow additional test root to be implicitly compiled into app.
    if {x.get("path") for x in roots} != {"bili"}:
        raise ValueError("unexpected app source roots")
    configs = [objects[x] for x in objects[target["buildConfigurationList"]]["buildConfigurations"]]
    config = {c["name"]: c["buildSettings"].get("TARGETED_DEVICE_FAMILY") for c in configs}
    if not {"Debug", "Release"} <= config.keys() or any({x.strip() for x in str(v).split(",")} != {"1", "2"} for v in config.values()):
        raise ValueError("expected universal iPhone/iPad target for every app configuration")
    product_ids = target.get("packageProductDependencies", [])
    mpv = [objects[x] for x in product_ids if objects[x].get("productName") == "MPVKit"]
    frameworks = [objects[x] for x in target["buildPhases"] if objects[x].get("isa") == "PBXFrameworksBuildPhase"]
    if len(mpv) != 1 or not any(objects[f].get("productRef") in product_ids
                               and objects[objects[f]["productRef"]].get("productName") == "MPVKit"
                               for phase in frameworks for f in phase.get("files", [])
                               if objects[f].get("productRef") in product_ids):
        raise ValueError("MPVKit is not linked by the universal app target")
    return {"target": "bili", "source_root": "bili", "configurations": config, "mpv_link_declared": True}


def check_shared(root, index, contract):
    links = {}
    local = set()
    for source in (root / MAC).rglob("*.swift"):
        path = source.relative_to(root).as_posix()
        mode = index.get(path, ("", ""))[0]
        if source.is_symlink():
            if mode != "120000":
                raise ValueError(f"untracked/unregistered symlink: {path}")
            target = os.readlink(source)
            if os.path.isabs(target):
                raise ValueError(f"absolute symlink: {path}")
            resolved = source.resolve(strict=True)
            try:
                resolved_path = resolved.relative_to(root).as_posix()
            except ValueError:
                raise ValueError(f"source escapes checkout: {path}") from None
            if not resolved_path.startswith(IOS) or resolved.suffix != ".swift":
                raise ValueError(f"noncanonical shared target: {path}")
            if not resolved.is_file() or index.get(resolved_path, ("", ""))[0] not in {"100644", "100755"}:
                raise ValueError(f"canonical shared target is not tracked regular source: {path}")
            if source.parent.joinpath(target).absolute().resolve() != resolved:
                raise ValueError(f"invalid link resolution: {path}")
            if target != os.path.relpath(resolved, source.parent):
                raise ValueError(f"noncanonical/multi-hop link: {path}")
            # Index content must agree, not merely working-tree bytes.
            if run(root, "git", "cat-file", "-p", index[path][1]).decode() != target:
                raise ValueError(f"working symlink differs from staged target: {path}")
            if resolved_path in links.values():
                raise ValueError(f"duplicate shared source membership: {path}")
            links[path] = resolved_path
        else:
            if mode not in {"100644", "100755"}:
                raise ValueError(f"untracked Mac Swift source: {path}")
            local.add(path[len(MAC)+1:])
    required = contract["canonical_shared"]
    if any(links.get(path) != target for path, target in required.items()):
        missing = sorted(path for path, target in required.items() if links.get(path) != target)
        raise ValueError(f"required shared source missing/copied/retargeted: {missing}")
    allowed = set(contract["native_adapter_allowlist"])
    blockers = contract["unshared_backend_blockers"]
    if local != allowed | set(blockers):
        raise ValueError(f"Mac source inventory changed; update reviewed adapter/shared contract: {sorted(local ^ (allowed | set(blockers)))}")
    return {"canonical_links": links, "native_adapter_allowlist": contract["native_adapter_allowlist"],
            "unshared_backend_blockers": blockers,
            "required_unified_behaviors": contract["required_unified_behaviors"],
            "complete_backend_parity": not blockers,
            "mac_source_membership": sorted([p[len(MAC)+1:] for p in links] + list(local))}


def snapshot(root):
    index = git_index(root)
    contract = json.loads((root/"Config/shared-backend-contract.json").read_text())
    shared = check_shared(root, index, contract)
    ios = xcode_target(root)
    untracked = {os.fsdecode(x) for x in run(root, "git", "ls-files", "--others", "--exclude-standard", "-z").split(b"\0") if x}
    files = {}
    for path in sorted(set(index) | untracked):
        if not path.startswith(INPUTS):
            continue
        f = root/path
        if f.is_symlink():
            files[path] = {"kind": "symlink", "sha256": digest(os.fsencode(os.readlink(f)))}
        elif f.is_file():
            # No source text, auth values or absolute paths are included.
            files[path] = {"kind": "file", "sha256": file_digest(f)}
        elif path in index:
            files[path] = {"kind": "missing"}
    # Ignored Swift files still enter Xcode/SwiftPM automatic source membership.
    # Reject them explicitly instead of hashing only the Git-visible files.
    for source_root in ("bili", "biliTests", "biliUITests", MAC):
        for file in (root/source_root).rglob("*.swift"):
            path = file.relative_to(root).as_posix()
            if path not in index and path not in untracked:
                raise ValueError(f"ignored Swift source would enter build: {path}")
    diff_hash = digest(run(root, "git", "diff", "--binary", "HEAD", "--", *[p.rstrip("/") for p in INPUTS]))
    return {"schema": 1, "commit": run(root, "git", "rev-parse", "HEAD").decode().strip(),
            "source_manifest_sha256": canonical_digest(files), "dirty_diff_sha256": diff_hash,
            "dirty": bool(untracked & files.keys()) or diff_hash != digest(b""),
            "untracked_inputs": sorted(untracked & files.keys()),
            "shared": shared, "ios_target": ios, "source_manifest": files}


def verify_mac_description(description, source, dump):
    targets = [x for x in description.get("targets", []) if x.get("name") == "CiliciliMac"]
    if len(targets) != 1:
        raise ValueError("SwiftPM actual CiliciliMac source membership unavailable")
    t = targets[0]
    if set(t.get("sources", [])) != set(source["shared"]["mac_source_membership"]):
        raise ValueError("SwiftPM CiliciliMac membership differs from shared source manifest")
    if t.get("path") != "Sources/CiliciliMac":
        raise ValueError("unexpected SwiftPM app target path")
    dt = [x for x in dump.get("targets", []) if x.get("name") == "CiliciliMac"]
    if len(dt) != 1 or not any(d.get("product", [None])[0] == "MPVKit" for d in dt[0].get("dependencies", []) if "product" in d):
        raise ValueError("native SwiftPM target does not include MPVKit; no-MPV build is not acceptable")


def verify_xcode_settings(settings, configuration, expected_platform):
    rows = [x["buildSettings"] for x in settings if x.get("target") == "bili"]
    if len(rows) != 1:
        raise ValueError("actual Xcode bili build settings missing")
    row = rows[0]
    if row.get("CONFIGURATION") != configuration or {x.strip() for x in row.get("TARGETED_DEVICE_FAMILY", "").split(",")} != {"1", "2"}:
        raise ValueError("actual Xcode app configuration is not universal/matching")
    if row.get("PLATFORM_NAME") != expected_platform:
        raise ValueError("actual Xcode platform mismatch")


def app_identity(root, app, platform):
    if app.suffix != ".app" or not app.is_dir():
        raise ValueError("must supply real .app bundle, not CLI/benchmark/version number")
    mac = platform == "macos"
    info = app / ("Contents/Info.plist" if mac else "Info.plist")
    pl = plistlib.loads(info.read_bytes())
    if pl.get("CFBundlePackageType") != "APPL":
        raise ValueError("bundle is not an application")
    executable = pl.get("CFBundleExecutable", "")
    if executable != ("CiliciliMac" if mac else "bili"):
        raise ValueError("wrong executable (CLI/test runner is not the app)")
    executable = app / ("Contents/MacOS" if mac else "") / executable
    if not executable.is_file() or executable.is_symlink():
        raise ValueError("missing or symlinked application executable")
    build = run(root, "xcrun", "vtool", "-show-build", str(executable)).decode(errors="replace")
    expected = "MACOS" if mac else ("IOSSIMULATOR" if platform.endswith("-simulator") else "IOS")
    actual = set(re.findall(r"^\s*platform\s+(\S+)\s*$", build, re.M))
    if actual != {expected}:
        raise ValueError(f"Mach-O platform differs: expected {expected}, actual {sorted(actual)}")
    symbols = run(root, "xcrun", "nm", str(executable)).decode(errors="replace")
    if not re.search(r"\b_mpv_create$", symbols, re.M) or not re.search(r"\b_mpv_command(?:_async)?$", symbols, re.M):
        raise ValueError("MPV symbol evidence missing; no-MPV/stripped unverified app remains HOLD")
    return {"executable_sha256": file_digest(executable), "info_plist_sha256": file_digest(info),
            "bundle_id": pl.get("CFBundleIdentifier"), "version": pl.get("CFBundleShortVersionString"),
            "build": pl.get("CFBundleVersion"), "mach_o_platform": expected, "mpv_linked_evidence": True}


def write_json(path, data):
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(data, sort_keys=True, indent=2, ensure_ascii=False)+"\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    sub = parser.add_subparsers(dest="command", required=True)
    check = sub.add_parser("snapshot")
    check.add_argument("--output", required=True)
    check.add_argument("--require-parity", action="store_true")
    receipt = sub.add_parser("receipt")
    for arg in ("snapshot", "app", "configuration", "runtime", "scope", "output"):
        receipt.add_argument("--"+arg, required=True)
    receipt.add_argument("--platform", required=True, choices=["macos", "iphone-device", "ipad-device", "iphone-simulator", "ipad-simulator"])
    receipt.add_argument("--kind", required=True, choices=["build-only","actual-app"])
    receipt.add_argument("--result", required=True, choices=["pass","fail","not-measured"])
    receipt.add_argument("--mac-describe")
    receipt.add_argument("--mac-dump")
    receipt.add_argument("--xcode-settings")
    receipt.add_argument("--dependency-lock", action="append", default=[])
    receipt.add_argument("--fixture", action="append", default=[])
    receipt.add_argument("--runtime-evidence")
    receipt.add_argument("--build-evidence", required=True)
    args = parser.parse_args()
    root = args.root.resolve()
    try:
        source = snapshot(root)
        if args.command == "snapshot":
            write_json(args.output, source)
            parity = source["shared"]["complete_backend_parity"]
            print(f"Shared source structure valid; backend parity {'GO' if parity else 'HOLD'}; commit {source['commit']}; manifest {source['source_manifest_sha256']}")
            return 1 if args.require_parity and not parity else 0
        previous = json.loads(Path(args.snapshot).read_text())
        if previous != source:
            raise ValueError("source changed since pre-build snapshot; artifact provenance unverified")
        if args.platform == "macos":
            verify_mac_description(json.loads(Path(args.mac_describe).read_text()), source,
                                   json.loads(Path(args.mac_dump).read_text()))
        else:
            expected = "iphonesimulator" if args.platform.endswith("-simulator") else "iphoneos"
            verify_xcode_settings(json.loads(Path(args.xcode_settings).read_text()), args.configuration, expected)
        app = app_identity(root, Path(args.app), args.platform)
        if not args.dependency_lock:
            raise ValueError("actual resolved dependency lock/manifest required")
        if args.kind == "actual-app" and (not args.runtime_evidence or not args.fixture):
            raise ValueError("actual app test requires runtime evidence and explicit fixture(s)")
        scope = json.loads(Path(args.scope).read_text())
        if not isinstance(scope, dict) or not {"test_ids", "conditions"} <= scope.keys():
            raise ValueError("scope JSON requires test_ids and conditions")
        # Scope and fixture details stay local; only content hashes and counts are exported.
        proof = file_digest(Path(args.runtime_evidence)) if args.runtime_evidence else None
        comparable = source["shared"]["complete_backend_parity"] and args.kind == "actual-app" and args.result == "pass"
        data = {"schema":1,"commit":source["commit"],"source_manifest_sha256":source["source_manifest_sha256"],
                "dirty_diff_sha256":source["dirty_diff_sha256"],"dirty":source["dirty"],"artifact":app,
                "platform":args.platform,"configuration":args.configuration,"runtime":args.runtime,
                "kind":args.kind,"reported_result":args.result,"scope_sha256":canonical_digest(scope),
                "fixture_sha256":[file_digest(Path(p)) for p in args.fixture],
                "dependency_lock_sha256":[file_digest(Path(p)) for p in args.dependency_lock],
                "runtime_evidence_sha256":proof, "build_evidence_sha256":file_digest(Path(args.build_evidence)),
                "backend_parity":"GO" if source["shared"]["complete_backend_parity"] else "HOLD",
                "cross_platform_comparison":"eligible-for-evidence-review" if comparable else "HOLD"}
        write_json(args.output, data)
        print(f"Receipt written; cross-platform comparison={data['cross_platform_comparison']}")
        return 0 if comparable or args.kind == "build-only" else 1
    except (OSError, ValueError, TypeError, KeyError, subprocess.CalledProcessError) as error:
        print(f"HOLD: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
