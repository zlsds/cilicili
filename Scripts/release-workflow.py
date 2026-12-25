#!/usr/bin/env python3
"""Fixed-path release build orchestrator for cilicili.

Guarantees:
- Always uses ONE fixed absolute release worktree path (default:
  /private/tmp/cili-release-build), normalizing /tmp -> /private/tmp.
- Never creates per-version worktree paths (wt-release-XXXX) and never
  overwrites or builds inside the dev repository.
- Requires clean worktree, exact 40-char approved commit SHA, and fast-forward
  ancestry from --base-ref.
- Coordinates Cilicili & OSS heavy builds through the shared global flock lock.
- Reuses stable Xcode-major DerivedData and isolated Release SourcePackages
  cache validated by cache-key manifest.
- Defaults strictly to --dry-run; real builds require --execute AND
  --i-am-in-approved-window (quiet window 23:00-08:30 CST blocked by default).
- Never triggers automatic install, IPA upload, or git push.
"""

from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from typing import Any
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
DEV_REPO_DEFAULT = HERE.parent


def _load_build_cache():
    spec = importlib.util.spec_from_file_location("cilicili_build_cache", HERE / "build-cache.py")
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


bc = _load_build_cache()

DEFAULT_RELEASE_WORKTREE = Path("/private/tmp/cili-release-build")
DEFAULT_PATCHED_LIBMPV = Path.home() / "Library/Application Support/CiliciliResign/vendor/Libmpv-ios-arm64"
PINNED_PATCHED_LIBMPV_SHA256 = "1dfcffa2a1e18ccb5e12ae76e52130746ebd788c17ce84769c3ae61d4651f12b"
PER_VERSION_PATH_RE = re.compile(r"(?:^|/)(?:wt-)?release[-_]?build[-_]?\d+|(?:^|/)wt-release-\d+", re.IGNORECASE)
SHA40_RE = re.compile(r"^[0-9a-fA-F]{40}$")
PBX_BUILD_VER_RE = re.compile(r"(CURRENT_PROJECT_VERSION\s*=\s*)(\d+)(\s*;)")
LOCAL_TZ = ZoneInfo("Asia/Shanghai")
NIGHT_START_MIN = 23 * 60
NIGHT_END_MIN = 8 * 60 + 30


class GuardError(RuntimeError):
    """Raised when a release workflow safety guard rejects an operation."""


def run_git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(["git", "-C", str(repo), *args], text=True, capture_output=True, timeout=30)
    if check and proc.returncode != 0:
        raise GuardError(f"git {' '.join(args)} failed ({proc.returncode}): {proc.stderr.strip()}")
    return proc


def check_time_window(
    *,
    now: dt.datetime | None = None,
    approved_window: bool,
    override_night: bool,
    dry_run: bool,
) -> dict[str, Any]:
    current = (now or dt.datetime.now(LOCAL_TZ)).astimezone(LOCAL_TZ)
    minutes = current.hour * 60 + current.minute
    is_night = minutes >= NIGHT_START_MIN or minutes < NIGHT_END_MIN
    info = {
        "local_time": current.isoformat(timespec="seconds"),
        "is_night_quiet_window": is_night,
        "approved_window": approved_window,
        "override_night": override_night,
    }
    if not dry_run:
        if not approved_window:
            raise GuardError("Refusing real execution without --i-am-in-approved-window")
        if is_night and not override_night:
            raise GuardError(
                f"Refusing heavy build during quiet window ({current.strftime('%H:%M')} CST; "
                "blocked 23:00-08:30). Pass --override-night-window only with explicit approval."
            )
    return info


def validate_worktree_path(worktree: Path, dev_repo: Path) -> Path:
    resolved_wt = bc.canonical_path(worktree)
    resolved_dev = bc.canonical_path(dev_repo)
    if resolved_wt == resolved_dev:
        raise GuardError(f"Refusing to use dev repo as release worktree: {resolved_wt}")
    if resolved_dev in resolved_wt.parents:
        raise GuardError(f"Refusing release worktree nested inside dev repo: {resolved_wt}")
    if PER_VERSION_PATH_RE.search(str(worktree)):
        raise GuardError(
            f"Refusing per-version release worktree path '{worktree}'. "
            f"Use one fixed path such as {DEFAULT_RELEASE_WORKTREE}."
        )
    return resolved_wt


def verify_sha_and_ancestry(dev_repo: Path, exact_sha: str, base_ref: str) -> dict[str, Any]:
    if not SHA40_RE.match(exact_sha):
        raise GuardError(f"--sha must be an exact 40-char hex commit SHA, got: {exact_sha!r}")
    commit_type = run_git(dev_repo, "cat-file", "-t", exact_sha, check=False)
    if commit_type.returncode != 0 or commit_type.stdout.strip() != "commit":
        raise GuardError(f"SHA {exact_sha} does not exist as a commit in {dev_repo}")
    resolved_base = run_git(dev_repo, "rev-parse", "--verify", f"{base_ref}^{{commit}}").stdout.strip()
    anc = run_git(dev_repo, "merge-base", "--is-ancestor", resolved_base, exact_sha, check=False)
    if anc.returncode != 0:
        raise GuardError(
            f"SHA {exact_sha[:12]} is NOT a fast-forward descendant of {base_ref} ({resolved_base[:12]})."
        )
    ahead = int(run_git(dev_repo, "rev-list", "--count", f"{resolved_base}..{exact_sha}").stdout.strip())
    subject = run_git(dev_repo, "show", "-s", "--format=%s", exact_sha).stdout.strip()
    return {
        "exact_sha": exact_sha,
        "base_ref": base_ref,
        "base_sha": resolved_base,
        "commits_ahead": ahead,
        "subject": subject,
    }


def check_worktree_clean(worktree: Path) -> None:
    if not worktree.exists():
        return
    if not (worktree / ".git").exists():
        raise GuardError(f"Existing path {worktree} is not a git worktree; refusing to overwrite.")
    status = run_git(worktree, "status", "--porcelain")
    if status.stdout.strip():
        preview = "; ".join(status.stdout.strip().splitlines()[:5])
        raise GuardError(f"Release worktree {worktree} is DIRTY; refusing checkout: {preview}")


def plan_version_bump(pbxproj_path: Path, target_build: int, floor_build: int | None = None) -> dict[str, Any]:
    if not pbxproj_path.is_file():
        raise GuardError(f"Missing pbxproj: {pbxproj_path}")
    text = pbxproj_path.read_text(encoding="utf-8")
    matches = [int(m.group(2)) for m in PBX_BUILD_VER_RE.finditer(text)]
    if len(matches) != 6:
        raise GuardError(f"Expected 6 CURRENT_PROJECT_VERSION entries, found {len(matches)}")
    unique = sorted(set(matches))
    if len(unique) != 1:
        raise GuardError(f"Desynced CURRENT_PROJECT_VERSION values across configs: {unique}")
    existing = unique[0]
    if target_build <= existing:
        raise GuardError(f"Refusing non-monotonic bump: target {target_build} <= current {existing}")
    if floor_build is not None and target_build <= floor_build:
        raise GuardError(f"Refusing bump <= baseline floor: target {target_build} <= floor {floor_build}")
    updated = PBX_BUILD_VER_RE.sub(rf"\g<1>{target_build}\g<3>", text)
    return {"from_build": existing, "to_build": target_build, "entries": len(matches), "updated_content": updated}


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--dev-repo", type=Path, default=DEV_REPO_DEFAULT)
    p.add_argument("--worktree", type=Path, default=DEFAULT_RELEASE_WORKTREE)
    p.add_argument("--sha", required=True, help="Exact 40-char approved prod commit SHA")
    p.add_argument("--base-ref", default="release/installed", help="FF ancestry guard base ref")
    p.add_argument("--bump-build", type=int, default=None, help="Optional monotonic version-only bump")
    p.add_argument("--floor-build", type=int, default=None, help="Highest installed/staged build floor")
    p.add_argument("--bundle-id", default="app.cilicili.personal")
    p.add_argument("--derived-data", type=Path, default=None)
    p.add_argument("--source-packages", type=Path, default=None)
    p.add_argument("--lock-file", type=Path, default=None)
    p.add_argument("--patched-libmpv", type=Path, default=DEFAULT_PATCHED_LIBMPV)
    p.add_argument("--expected-libmpv-sha", default=PINNED_PATCHED_LIBMPV_SHA256)
    p.add_argument("--min-free-gb", type=float, default=bc.MIN_FREE_GB)
    p.add_argument("--execute", action="store_true", help="Run real build instead of dry-run")
    p.add_argument("--i-am-in-approved-window", action="store_true")
    p.add_argument("--override-night-window", action="store_true")
    p.add_argument("--json", action="store_true")
    return p


def run_workflow(args: argparse.Namespace) -> dict[str, Any]:
    dry_run = not args.execute
    t0 = time.monotonic()
    stages: dict[str, float] = {}

    def mark(name: str, start: float) -> None:
        stages[name] = round(time.monotonic() - start, 4)

    s = time.monotonic()
    window = check_time_window(
        approved_window=args.i_am_in_approved_window,
        override_night=args.override_night_window,
        dry_run=dry_run,
    )
    mark("time_window_check", s)

    dd = args.derived_data or bc.shared_path()
    sp = args.source_packages or bc.release_source_packages_path()
    lock_file = args.lock_file or bc.global_lock_path()

    s = time.monotonic()
    disk = bc.disk_space_info(dd, min_free_gb=args.min_free_gb)
    if disk["status"] == "blocked":
        raise GuardError(
            f"Disk free space too low ({disk['free_gb']} GiB < {args.min_free_gb} GiB floor on {disk['probe_path']})."
        )
    mark("disk_check", s)

    s = time.monotonic()
    wt = validate_worktree_path(args.worktree, args.dev_repo)
    check_worktree_clean(wt)
    mark("worktree_guard", s)

    s = time.monotonic()
    git_guard = verify_sha_and_ancestry(args.dev_repo, args.sha, args.base_ref)
    mark("git_ancestry_guard", s)

    s = time.monotonic()
    with bc.GlobalHeavyBuildLock(lock_file, nonblocking=True, read_only=dry_run):
        mark("global_lock", s)

        bump_plan = None
        if args.bump_build is not None:
            pbx = (wt / "bili.xcodeproj/project.pbxproj") if wt.exists() else (args.dev_repo / "bili.xcodeproj/project.pbxproj")
            plan = plan_version_bump(pbx, args.bump_build, args.floor_build)
            bump_plan = {k: v for k, v in plan.items() if k != "updated_content"}

        libmpv_sha = "stock"
        libmpv_verified = False
        if args.patched_libmpv.is_file():
            libmpv_sha = bc.sha256_file(args.patched_libmpv)
            if libmpv_sha != args.expected_libmpv_sha:
                raise GuardError(
                    f"Patched Libmpv SHA mismatch: {libmpv_sha} != {args.expected_libmpv_sha}"
                )
            libmpv_verified = True
        elif not dry_run:
            raise GuardError(f"Missing patched Libmpv binary: {args.patched_libmpv}")

        pkg_file = args.dev_repo / "bili.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        key = bc.compute_cache_key(
            configuration="Release",
            sdk="iphoneos",
            arch="arm64",
            swift_mode="wholemodule",
            libmpv_sha256=libmpv_sha,
            native_resize=libmpv_verified,
            disable_upstream_updates=True,
            worktree_path=wt,
            package_resolved=pkg_file,
        )
        cache_status = bc.check_cache_key(dd, "Release", key)

        if not dry_run:
            # Controlled worktree setup / detached checkout to exact approved SHA.
            if not wt.exists():
                run_git(args.dev_repo, "worktree", "add", "--detach", str(wt), args.sha)
            else:
                run_git(wt, "checkout", "--detach", args.sha)
            if args.bump_build is not None:
                pbx = wt / "bili.xcodeproj/project.pbxproj"
                plan = plan_version_bump(pbx, args.bump_build, args.floor_build)
                pbx.write_text(plan["updated_content"], encoding="utf-8")

            env = os.environ.copy()
            env.update({
                "UNSIGNED_IPA_BUNDLE_IDENTIFIER": args.bundle_id,
                "GITHUB_SHA": args.sha,
                "CILICILI_PROJECT_ROOT": str(wt),
                "CILICILI_PACKAGE_RESOLVED": str(pkg_file),
                "CILICILI_DERIVED_DATA_PATH": str(dd),
                "CILICILI_RELEASE_SOURCE_PACKAGES": str(sp),
                "CILICILI_BUILD_CACHE_LOCK_ROOT": str(args.dev_repo / "build/Temp/.build-cache-locks"),
                "CILICILI_PATCHED_LIBMPV_IOS_ARM64": str(args.patched_libmpv),
                "SIDELOAD_GLOBAL_BUILD_LOCK": str(lock_file),
                "SIDELOAD_GLOBAL_LOCK_HELD": str(lock_file),
                "BUILD_WINDOW_APPROVED": "1",
                "ALLOW_NIGHT_BUILD": "1" if args.override_night_window else "0",
            })
            # Always execute the audited tooling from dev_repo while targeting the fixed worktree.
            build_script = args.dev_repo / "Scripts/build-release-unsigned-ipa.sh"
            tb = time.monotonic()
            proc = subprocess.run(["zsh", str(build_script)], cwd=str(wt), env=env)
            mark("release_build_script", tb)
            if proc.returncode != 0:
                raise GuardError(f"Release build failed with exit code {proc.returncode}")

    stages["total"] = round(time.monotonic() - t0, 4)
    return {
        "mode": "dry-run" if dry_run else "execute",
        "status": "ok",
        "window": window,
        "disk": disk,
        "worktree": {"path": str(wt), "exists": wt.exists()},
        "git_guard": git_guard,
        "version_bump": bump_plan,
        "libmpv": {"path": str(args.patched_libmpv), "sha256": libmpv_sha, "verified": libmpv_verified},
        "cache": {"derived_data": str(dd), "source_packages": str(sp), "reuse": cache_status},
        "global_lock": str(lock_file),
        "stages_sec": stages,
    }


def main() -> int:
    args = build_arg_parser().parse_args()
    try:
        report = run_workflow(args)
    except (GuardError, RuntimeError, ValueError) as exc:
        print(json.dumps({"status": "rejected", "error": str(exc)}, indent=2, ensure_ascii=False), file=sys.stderr)
        return 2

    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(f"[{report['mode'].upper()} OK] sha={args.sha[:12]} ahead={report['git_guard']['commits_ahead']} wt={report['worktree']['path']}")
        print(f"  disk: {report['disk']['free_gb']} GiB free ({report['disk']['used_pct']}% used) [{report['disk']['status']}]")
        print(f"  cache: hit={report['cache']['reuse']['cache_hit']} ({report['cache']['reuse']['reason']}) key={report['cache']['reuse']['digest'][:16]}")
        print(f"  libmpv: verified={report['libmpv']['verified']} sha={report['libmpv']['sha256'][:12]}")
        print(f"  sourcePackages: {report['cache']['source_packages']}")
        print(f"  globalLock: {report['global_lock']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
