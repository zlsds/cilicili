#!/usr/bin/env python3
"""Lightweight unit tests for Scripts/build-cache.py and Scripts/release-workflow.py."""

from __future__ import annotations

import datetime as dt
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from zoneinfo import ZoneInfo

SCRIPTS_DIR = Path(__file__).resolve().parent.parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


bc = _load("cilicili_build_cache_test", "build-cache.py")
rw = _load("cilicili_release_workflow_test", "release-workflow.py")

FAKE_PBX = "\n".join(["\t\t\t\tCURRENT_PROJECT_VERSION = 1091;"] * 6) + "\n"


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(cwd), *args], text=True, capture_output=True, check=True).stdout.strip()


class BuildCacheAndReleaseTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cili-wf-test-"))
        self.repo = self.tmp / "dev-repo"
        self.repo.mkdir()
        git(self.repo, "init", "-b", "main")
        git(self.repo, "config", "user.email", "test@example.com")
        git(self.repo, "config", "user.name", "Test")
        pbx = self.repo / "bili.xcodeproj/project.pbxproj"
        pbx.parent.mkdir(parents=True)
        pbx.write_text(FAKE_PBX, encoding="utf-8")
        pkg = self.repo / "bili.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        pkg.parent.mkdir(parents=True)
        pkg.write_text('{"version": 3, "pins": [{"identity":"mpvkit"}]}', encoding="utf-8")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-m", "base")
        self.base_sha = git(self.repo, "rev-parse", "HEAD")
        git(self.repo, "branch", "release/installed", self.base_sha)

        (self.repo / "fix.txt").write_text("ok\n", encoding="utf-8")
        pkg.write_text('{"version": 3, "pins": [{"identity":"mpvkit-v2"}]}', encoding="utf-8")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-m", "approved")
        self.approved_sha = git(self.repo, "rev-parse", "HEAD")

        git(self.repo, "checkout", "-b", "div", self.base_sha)
        (self.repo / "div.txt").write_text("nope\n", encoding="utf-8")
        git(self.repo, "add", "div.txt")
        git(self.repo, "commit", "-m", "diverged")
        self.div_sha = git(self.repo, "rev-parse", "HEAD")
        git(self.repo, "checkout", "main")
        # Mutate dev repo's Package.resolved AFTER branching to verify workflow hashes target SHA's git blob, not dev repo.
        pkg.write_text('{"version": 3, "pins": [{"identity":"dev-dirty-drift"}]}', encoding="utf-8")

        self.wt = self.tmp / "cili-release-build"
        self.dd = self.tmp / "dd"
        self.dd.mkdir()
        self.lock = self.tmp / "global.lock"
        self.libmpv = self.tmp / "Libmpv-ios-arm64"
        self.libmpv.write_bytes(b"fake-libmpv")
        self.libmpv_sha = bc.sha256_file(self.libmpv)

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _args(self, **overrides):
        ns = rw.build_arg_parser().parse_args([
            "--dev-repo", str(self.repo),
            "--worktree", str(self.wt),
            "--sha", self.approved_sha,
            "--base-ref", "release/installed",
            "--derived-data", str(self.dd),
            "--source-packages", str(self.tmp / "sp-release"),
            "--staging-root", str(self.tmp / "staging"),
            "--lock-file", str(self.lock),
            "--patched-libmpv", str(self.libmpv),
            "--expected-libmpv-sha", self.libmpv_sha,
            "--min-free-gb", "0.1",
        ])
        for k, v in overrides.items():
            setattr(ns, k, v)
        return ns

    def test_defaults_point_to_private_tmp(self) -> None:
        self.assertTrue(str(bc.DEFAULT_CACHE_BASE).startswith("/private/tmp/cili-build-cache"))
        self.assertTrue(str(bc.SHARED_ROOT).startswith("/private/tmp/cili-build-cache/"))
        self.assertTrue(str(bc.DEFAULT_RELEASE_SOURCE_PACKAGES).startswith("/private/tmp/cili-build-cache/"))
        self.assertTrue(str(bc.STAGING_ROOT).startswith("/private/tmp/cili-build-cache/"))

    def test_command_with_derived_data_handles_equals_form(self) -> None:
        cmd = bc.command_with_derived_data(
            ["xcodebuild", "-derivedDataPath=/old", "-derivedDataPath", "/old2", "build"],
            Path("/new/dd"),
        )
        self.assertEqual(cmd, ["xcodebuild", "build", "-derivedDataPath", "/new/dd"])

    def test_package_resolved_hashes_target_sha_blob(self) -> None:
        expected_sha = bc.sha256_bytes(b'{"version": 3, "pins": [{"identity":"mpvkit-v2"}]}')
        got_sha, got_src, _ = rw.resolve_target_package_resolved(self.repo, self.approved_sha, self.wt)
        self.assertEqual(got_sha, expected_sha)
        self.assertTrue(got_src.startswith("git_sha:"))

    def test_bump_rejected_by_default_and_expected_build_checked(self) -> None:
        with self.assertRaisesRegex(rw.GuardError, "Refusing to dirty"):
            rw.run_workflow(self._args(bump_build=1092))
        rep = rw.run_workflow(self._args(expected_build=1091))
        self.assertEqual(rep["git_guard"]["target_sha_build"], 1091)
        with self.assertRaisesRegex(rw.GuardError, "expected 1099"):
            rw.run_workflow(self._args(expected_build=1099))

    def test_cache_key_hit_and_miss(self) -> None:
        k1 = bc.compute_cache_key(
            configuration="Release", sdk="iphoneos", arch="arm64", swift_mode="wholemodule",
            libmpv_sha256="abc", native_resize=True, worktree_path=self.wt,
            package_resolved_sha256="pkg1", package_resolved_source="git_sha:abc",
        )
        bc.write_cache_key(self.dd, "Release", k1)
        self.assertTrue(bc.check_cache_key(self.dd, "Release", k1)["cache_hit"])

        k2 = bc.compute_cache_key(
            configuration="Release", sdk="iphoneos", arch="arm64", swift_mode="wholemodule",
            libmpv_sha256="xyz", native_resize=True, worktree_path=self.wt,
            package_resolved_sha256="pkg1", package_resolved_source="git_sha:abc",
        )
        res = bc.check_cache_key(self.dd, "Release", k2)
        self.assertFalse(res["cache_hit"])
        self.assertEqual(res["changed_fields"], ["patched_libmpv_sha256"])

    def test_global_lock_contention_and_no_nested_deadlock(self) -> None:
        self.lock.write_text('{"app":"oss","pid":12345}', encoding="utf-8")
        fd = os.open(self.lock, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(RuntimeError, "busy.*oss"):
                with bc.GlobalHeavyBuildLock(self.lock, nonblocking=True, read_only=True):
                    pass

            # Nested call from same lock holder exporting SIDELOAD_GLOBAL_LOCK_HELD must NOT deadlock.
            env = os.environ.copy()
            env.update({
                "SIDELOAD_GLOBAL_BUILD_LOCK": str(self.lock),
                "SIDELOAD_GLOBAL_LOCK_HELD": str(self.lock),
                "CILICILI_DERIVED_DATA_PATH": str(self.dd),
                "CILICILI_BUILD_CACHE_LOCK_ROOT": str(self.tmp / "locks"),
                "BUILD_CACHE_SKIP_DISK_CHECK": "1",
            })
            proc = subprocess.run(
                ["python3", str(SCRIPTS_DIR / "build-cache.py"), "run", "--", "python3", "-c", "print('nested-ok')"],
                env=env,
                text=True,
                capture_output=True,
                timeout=10,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "nested-ok")
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)

    def test_dry_run_ok_and_guards(self) -> None:
        rep = rw.run_workflow(self._args(bump_build=1092, allow_ephemeral_bump=True, floor_build=1091))
        self.assertEqual(rep["mode"], "dry-run")
        self.assertTrue(rep["libmpv"]["verified"])
        self.assertFalse(self.wt.exists())

        with self.assertRaisesRegex(rw.GuardError, "dev repo"):
            rw.run_workflow(self._args(worktree=self.repo))
        with self.assertRaisesRegex(rw.GuardError, "per-version"):
            rw.run_workflow(self._args(worktree=self.tmp / "wt-release-1092"))
        with self.assertRaisesRegex(rw.GuardError, "40-char"):
            rw.run_workflow(self._args(sha=self.approved_sha[:8]))

        git(self.repo, "branch", "-f", "release/installed", self.approved_sha)
        with self.assertRaisesRegex(rw.GuardError, "NOT a fast-forward descendant"):
            rw.run_workflow(self._args(sha=self.div_sha))

    def test_night_window_and_dirty_worktree(self) -> None:
        night = dt.datetime(2026, 12, 26, 1, 0, tzinfo=ZoneInfo("Asia/Shanghai"))
        with self.assertRaisesRegex(rw.GuardError, "quiet window"):
            rw.check_time_window(now=night, approved_window=True, override_night=False, dry_run=False)
        git(self.repo, "worktree", "add", "--detach", str(self.wt), self.approved_sha)
        (self.wt / "dirty.txt").write_text("x", encoding="utf-8")
        with self.assertRaisesRegex(rw.GuardError, "DIRTY"):
            rw.run_workflow(self._args())


if __name__ == "__main__":
    unittest.main(verbosity=2)
