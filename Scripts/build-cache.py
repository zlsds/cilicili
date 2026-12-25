#!/usr/bin/env python3
"""Manage cilicili's shared DerivedData, SourcePackages, cache keys, and global build lock."""

from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import uuid


ROOT = Path(__file__).resolve().parent.parent
BUILD_ROOT = ROOT / "build"
DEFAULT_CACHE_BASE = Path("/private/tmp/cili-build-cache")
SHARED_ROOT = DEFAULT_CACHE_BASE / "DerivedData"
TEMP_ROOT = DEFAULT_CACHE_BASE / "Temp" / "DerivedData"
LOCK_ROOT = DEFAULT_CACHE_BASE / "Temp" / ".build-cache-locks"
STAGING_ROOT = DEFAULT_CACHE_BASE / "staging"
MARKER = ".cilicili-temporary-derived-data.json"
RETENTION = dt.timedelta(days=7)
LABEL_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$")

DEFAULT_GLOBAL_LOCK_PATH = Path.home() / "Library/Application Support/SideloadBuildLocks/global-heavy-build.lock"
DEFAULT_RELEASE_SOURCE_PACKAGES = DEFAULT_CACHE_BASE / "SourcePackages-release"
WARN_FREE_GB = 50.0
MIN_FREE_GB = 25.0


def now() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


def timestamp(value: dt.datetime) -> str:
    return value.isoformat(timespec="seconds")


def parse_timestamp(value: str) -> dt.datetime:
    parsed = dt.datetime.fromisoformat(value)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def canonical_path(path: Path) -> Path:
    """Normalize macOS /tmp -> /private/tmp and resolve symlinks cleanly."""
    return path.expanduser().resolve()


def global_lock_path() -> Path:
    override = os.environ.get("SIDELOAD_GLOBAL_BUILD_LOCK", "").strip()
    return Path(override).expanduser() if override else DEFAULT_GLOBAL_LOCK_PATH


def release_source_packages_path() -> Path:
    override = os.environ.get("CILICILI_RELEASE_SOURCE_PACKAGES", "").strip()
    return Path(override).expanduser() if override else DEFAULT_RELEASE_SOURCE_PACKAGES


def xcode_version_full() -> str:
    try:
        result = subprocess.run(
            ["xcodebuild", "-version"],
            check=True,
            capture_output=True,
            text=True,
            timeout=15,
        )
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        raise RuntimeError(f"Unable to read the selected Xcode version: {error}") from error
    return " ".join(line.strip() for line in result.stdout.splitlines() if line.strip())


def xcode_major() -> str:
    version_text = xcode_version_full()
    match = re.search(r"\bXcode\s+(\d+)(?:\.|\s|$)", version_text)
    if not match:
        raise RuntimeError(f"Could not parse the selected Xcode version: {version_text}")
    return match.group(1)


def sdk_version(sdk: str = "iphoneos") -> str:
    try:
        result = subprocess.run(
            ["xcrun", "--sdk", sdk, "--show-sdk-version"],
            check=True,
            capture_output=True,
            text=True,
            timeout=15,
        )
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return "unknown"
    return result.stdout.strip() or "unknown"


def staging_root_path() -> Path:
    override = os.environ.get("CILICILI_STAGING_ROOT", "").strip()
    return canonical_path(Path(override)) if override else STAGING_ROOT


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def disk_space_info(target: Path, *, min_free_gb: float | None = None, warn_free_gb: float | None = None) -> dict[str, object]:
    probe = target
    while not probe.exists() and probe != probe.parent:
        probe = probe.parent
    usage = shutil.disk_usage(probe)
    free_gb = usage.free / (1024 ** 3)
    total_gb = usage.total / (1024 ** 3)
    floor = MIN_FREE_GB if min_free_gb is None else min_free_gb
    warn = WARN_FREE_GB if warn_free_gb is None else warn_free_gb
    status = "ok"
    if free_gb < floor:
        status = "blocked"
    elif free_gb < warn:
        status = "warn"
    return {
        "probe_path": str(probe),
        "free_gb": round(free_gb, 2),
        "total_gb": round(total_gb, 2),
        "used_pct": round((1 - usage.free / usage.total) * 100, 1) if usage.total else None,
        "warn_free_gb": warn,
        "min_free_gb": floor,
        "status": status,
    }


def enforce_disk_floor(target: Path) -> dict[str, object]:
    env_min = os.environ.get("BUILD_CACHE_MIN_FREE_GB", "").strip()
    min_free = float(env_min) if env_min else MIN_FREE_GB
    info = disk_space_info(target, min_free_gb=min_free)
    if os.environ.get("BUILD_CACHE_SKIP_DISK_CHECK") == "1":
        return info
    if info["status"] == "blocked":
        raise RuntimeError(
            f"Disk free space too low ({info['free_gb']} GiB < {min_free} GiB floor on {info['probe_path']}). "
            "Trash verified expired build intermediates before running heavy builds."
        )
    if info["status"] == "warn":
        print(
            f"build-cache: WARNING low disk space ({info['free_gb']} GiB free, "
            f"{info['used_pct']}% used on {info['probe_path']})",
            file=sys.stderr,
        )
    return info


def shared_path() -> Path:
    override = os.environ.get("CILICILI_DERIVED_DATA_PATH", "").strip()
    if override:
        return canonical_path(Path(override))
    return SHARED_ROOT / f"Xcode-{xcode_major()}"


def resolved_lock_root() -> Path:
    override = os.environ.get("CILICILI_BUILD_CACHE_LOCK_ROOT", "").strip()
    return canonical_path(Path(override)) if override else LOCK_ROOT


def ensure_directory(path: Path, *, create: bool) -> Path | None:
    if path.is_symlink():
        raise RuntimeError(f"Refusing symlinked build-cache directory: {path}")
    if not path.exists():
        if not create:
            return None
        path.mkdir(parents=True, exist_ok=True)
    if not path.is_dir():
        raise RuntimeError(f"Build-cache path is not a directory: {path}")
    resolved = path.resolve(strict=True)
    if resolved != path:
        raise RuntimeError(f"Build-cache directory resolves outside its expected path: {path}")
    return resolved


def ensure_temp_root(*, create: bool) -> Path | None:
    base = TEMP_ROOT.parent.parent
    if ensure_directory(base, create=create) is None:
        return None
    if ensure_directory(TEMP_ROOT.parent, create=create) is None:
        return None
    return ensure_directory(TEMP_ROOT, create=create)


def ensure_shared_cache(path: Path, *, create: bool) -> Path | None:
    base = SHARED_ROOT.parent
    if ensure_directory(base, create=create) is None:
        return None
    if ensure_directory(SHARED_ROOT, create=create) is None:
        return None
    return ensure_directory(path, create=create)


def ensure_shared_cache_root(*, create: bool) -> Path | None:
    base = SHARED_ROOT.parent
    if ensure_directory(base, create=create) is None:
        return None
    return ensure_directory(SHARED_ROOT, create=create)


def ensure_lock_root() -> Path:
    base = LOCK_ROOT.parent.parent
    if ensure_directory(base, create=True) is None:
        raise RuntimeError(f"Could not prepare cache base directory: {base}")
    if ensure_directory(LOCK_ROOT.parent, create=True) is None:
        raise RuntimeError(f"Could not prepare temporary directory: {LOCK_ROOT.parent}")
    if ensure_directory(LOCK_ROOT, create=True) is None:
        raise RuntimeError(f"Could not prepare build-cache lock directory: {LOCK_ROOT}")
    return LOCK_ROOT


def lock_path(cache_path: Path) -> Path:
    digest = hashlib.sha256(str(cache_path.resolve()).encode()).hexdigest()[:24]
    return resolved_lock_root() / f"{digest}.lock"


class GlobalHeavyBuildLock:
    """Shared cross-project lock coordinating Cilicili and OSS heavy builds/resigns."""

    def __init__(self, path: Path | None = None, *, nonblocking: bool = True, read_only: bool = False):
        self.path = path or global_lock_path()
        self.nonblocking = nonblocking
        self.read_only = read_only
        self.fd: int | None = None

    def _read_owner(self) -> str:
        try:
            return self.path.read_text(encoding="utf-8", errors="replace").strip()[:200] or "unknown owner"
        except OSError:
            return "unknown owner"

    def __enter__(self) -> "GlobalHeavyBuildLock":
        no_follow = getattr(os, "O_NOFOLLOW", 0)
        if self.read_only:
            if self.path.exists():
                if self.path.is_symlink():
                    raise RuntimeError(f"Refusing symlinked global build lock: {self.path}")
                fd = os.open(self.path, os.O_RDONLY | no_follow)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    fcntl.flock(fd, fcntl.LOCK_UN)
                except BlockingIOError as exc:
                    raise RuntimeError(f"Global heavy-build lock busy ({self.path}): {self._read_owner()}") from exc
                finally:
                    os.close(fd)
            return self

        self.path.parent.mkdir(parents=True, exist_ok=True)
        if self.path.is_symlink():
            raise RuntimeError(f"Refusing symlinked global build lock: {self.path}")
        self.fd = os.open(self.path, os.O_CREAT | os.O_RDWR | no_follow, 0o600)
        flags = fcntl.LOCK_EX | (fcntl.LOCK_NB if self.nonblocking else 0)
        try:
            fcntl.flock(self.fd, flags)
        except BlockingIOError as exc:
            owner = self._read_owner()
            os.close(self.fd)
            self.fd = None
            raise RuntimeError(f"Global heavy-build lock busy ({self.path}): {owner}") from exc
        os.ftruncate(self.fd, 0)
        payload = json.dumps({"pid": os.getpid(), "app": "cilicili", "at": timestamp(now())})
        os.write(self.fd, payload.encode("utf-8"))
        return self

    def __exit__(self, *_: object) -> None:
        if self.fd is not None:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)
                self.fd = None


class CacheLock:
    def __init__(self, cache_path: Path, *, nonblocking: bool = False):
        self.path = lock_path(cache_path)
        self.nonblocking = nonblocking
        self.fd: int | None = None

    def __enter__(self) -> "CacheLock":
        if os.environ.get("CILICILI_BUILD_CACHE_LOCK_ROOT", "").strip():
            self.path.parent.mkdir(parents=True, exist_ok=True)
        else:
            ensure_lock_root()
        if self.path.is_symlink():
            raise RuntimeError(f"Refusing symlinked build-cache lock: {self.path}")
        no_follow = getattr(os, "O_NOFOLLOW", 0)
        self.fd = os.open(self.path, os.O_CREAT | os.O_RDWR | no_follow, 0o600)
        flags = fcntl.LOCK_EX | (fcntl.LOCK_NB if self.nonblocking else 0)
        try:
            fcntl.flock(self.fd, flags)
        except BlockingIOError:
            os.close(self.fd)
            self.fd = None
            raise
        return self

    def __exit__(self, *_: object) -> None:
        if self.fd is not None:
            fcntl.flock(self.fd, fcntl.LOCK_UN)
            os.close(self.fd)
            self.fd = None


def write_marker(path: Path, metadata: dict[str, object]) -> None:
    marker_path = path / MARKER
    temporary_path = path / f"{MARKER}.new"
    temporary_path.write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
    temporary_path.replace(marker_path)


def read_marker(path: Path) -> dict[str, object] | None:
    try:
        metadata = json.loads((path / MARKER).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(metadata, dict):
        return None
    if metadata.get("schema") != 1 or metadata.get("project_root") != str(ROOT):
        return None
    try:
        recorded_path = Path(str(metadata["derived_data_path"])).resolve(strict=True)
        expected_root = ensure_temp_root(create=False)
    except (KeyError, OSError, RuntimeError):
        return None
    if expected_root is None or recorded_path != path.resolve(strict=True) or recorded_path.parent != expected_root:
        return None
    return metadata


def compute_cache_key(
    *,
    configuration: str,
    sdk: str = "iphoneos",
    arch: str = "arm64",
    swift_mode: str = "wholemodule",
    libmpv_sha256: str = "stock",
    native_resize: bool = False,
    disable_upstream_updates: bool = True,
    worktree_path: Path | None = None,
    package_resolved: Path | None = None,
    package_resolved_sha256: str | None = None,
    package_resolved_source: str | None = None,
) -> dict[str, object]:
    if package_resolved_sha256 is not None:
        pkg_sha = package_resolved_sha256
        pkg_src = package_resolved_source or "explicit_sha256"
    else:
        pkg_file = package_resolved or (
            ROOT / "bili.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        )
        if pkg_file.is_file():
            pkg_sha = sha256_file(pkg_file)
            pkg_src = package_resolved_source or str(pkg_file)
        else:
            pkg_sha = "missing"
            pkg_src = package_resolved_source or "missing"
    wt = canonical_path(worktree_path or ROOT)
    payload = {
        "package_resolved_sha256": pkg_sha,
        "package_resolved_source": pkg_src,
        "xcode_version": xcode_version_full(),
        "sdk": sdk,
        "sdk_version": sdk_version(sdk),
        "arch": arch,
        "configuration": configuration,
        "swift_compilation_mode": swift_mode,
        "patched_libmpv_sha256": libmpv_sha256,
        "native_resize": native_resize,
        "disable_upstream_updates": disable_upstream_updates,
        "worktree_path": str(wt),
    }
    digest = hashlib.sha256(json.dumps(payload, sort_keys=True).encode("utf-8")).hexdigest()
    return {"digest": digest, "inputs": payload}


def manifest_path_for(cache_dir: Path, configuration: str) -> Path:
    return cache_dir / f".cilicili-cache-key-{configuration.lower()}.json"


def check_cache_key(cache_dir: Path, configuration: str, expected: dict[str, object]) -> dict[str, object]:
    mpath = manifest_path_for(cache_dir, configuration)
    if not mpath.is_file():
        return {"cache_hit": False, "reason": "no_manifest", "manifest_path": str(mpath), "digest": expected["digest"]}
    try:
        prev = json.loads(mpath.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {"cache_hit": False, "reason": "corrupt_manifest", "manifest_path": str(mpath), "digest": expected["digest"]}
    if prev.get("digest") == expected["digest"]:
        return {"cache_hit": True, "reason": "exact_match", "manifest_path": str(mpath), "digest": expected["digest"]}
    prev_inputs = prev.get("inputs", {}) if isinstance(prev.get("inputs"), dict) else {}
    cur_inputs = expected.get("inputs", {}) if isinstance(expected.get("inputs"), dict) else {}
    changed = sorted(k for k, v in cur_inputs.items() if prev_inputs.get(k) != v)
    return {
        "cache_hit": False,
        "reason": "key_mismatch",
        "changed_fields": changed,
        "manifest_path": str(mpath),
        "digest": expected["digest"],
    }


def write_cache_key(cache_dir: Path, configuration: str, expected: dict[str, object]) -> Path:
    mpath = manifest_path_for(cache_dir, configuration)
    mpath.parent.mkdir(parents=True, exist_ok=True)
    tmp = mpath.with_suffix(".json.new")
    tmp.write_text(json.dumps(expected, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    tmp.replace(mpath)
    return mpath


def temporary_path(label: str, major: str) -> Path:
    if not LABEL_PATTERN.fullmatch(label):
        raise ValueError("Temporary cache labels must use 1-40 letters, numbers, dots, underscores or hyphens.")
    temp_root = ensure_temp_root(create=True)
    if temp_root is None:
        raise RuntimeError(f"Could not prepare temporary DerivedData root: {TEMP_ROOT}")
    created = now()
    name = (
        f"cilicili-{label}-Xcode-{major}-{created.strftime('%Y%m%dT%H%M%SZ')}"
        f"-{os.getpid()}-{uuid.uuid4().hex[:8]}"
    )
    path = temp_root / name
    path.mkdir(mode=0o700)
    resolved_root = temp_root
    if path.resolve(strict=True).parent != resolved_root:
        raise RuntimeError(f"Refusing temporary cache outside {resolved_root}: {path}")
    write_marker(
        path,
        {
            "schema": 1,
            "project_root": str(ROOT),
            "derived_data_path": str(path.resolve()),
            "label": label,
            "xcode_major": major,
            "state": "running",
            "created_at": timestamp(created),
            "started_at": timestamp(created),
        },
    )
    return path


def command_with_derived_data(command: list[str], cache_path: Path) -> list[str]:
    if not command or Path(command[0]).name != "xcodebuild":
        return command
    result: list[str] = []
    index = 0
    while index < len(command):
        token = command[index]
        if token == "-derivedDataPath":
            index += 2
            continue
        if token.startswith("-derivedDataPath="):
            index += 1
            continue
        result.append(token)
        index += 1
    result.extend(["-derivedDataPath", str(cache_path)])
    return result


def _mark_temp_failed(cache_path: Path, **extra: object) -> None:
    metadata = read_marker(cache_path) or {}
    metadata.update({"state": "failed", "failed_at": timestamp(now()), **extra})
    write_marker(cache_path, metadata)


def run_command(command: list[str], label: str | None) -> int:
    if not command:
        raise ValueError("Provide a command after '--'.")

    major = xcode_major()
    if label:
        cache_path = temporary_path(label, major)
    else:
        override = os.environ.get("CILICILI_DERIVED_DATA_PATH", "").strip()
        if override:
            candidate = canonical_path(Path(override))
            if candidate.is_symlink():
                raise RuntimeError(f"Refusing symlinked DerivedData override: {override}")
            candidate.mkdir(parents=True, exist_ok=True)
            cache_path = candidate
        else:
            cache_path = ensure_shared_cache(SHARED_ROOT / f"Xcode-{major}", create=True)
            if cache_path is None:
                raise RuntimeError(f"Could not prepare shared DerivedData: {SHARED_ROOT}")

    enforce_disk_floor(cache_path)

    held_cache = os.environ.get("CILICILI_CACHE_LOCK_HELD", "")
    already_holds_this_cache = bool(held_cache) and canonical_path(Path(held_cache)) == canonical_path(cache_path)
    held_global = os.environ.get("SIDELOAD_GLOBAL_LOCK_HELD", "")
    gpath = global_lock_path()
    already_holds_global = bool(held_global) and canonical_path(Path(held_global)) == canonical_path(gpath)

    environment = os.environ.copy()
    environment["CILICILI_DERIVED_DATA_PATH"] = str(cache_path)
    environment["CILICILI_CACHE_LOCK_HELD"] = str(cache_path)
    environment["SIDELOAD_GLOBAL_LOCK_HELD"] = str(gpath)
    command = command_with_derived_data(command, cache_path)

    try:
        from contextlib import ExitStack

        with ExitStack() as stack:
            if not already_holds_global:
                stack.enter_context(GlobalHeavyBuildLock(gpath, nonblocking=True))
            if not already_holds_this_cache:
                stack.enter_context(CacheLock(cache_path))
            result = subprocess.run(command, cwd=ROOT, env=environment)
    except KeyboardInterrupt:
        if label:
            _mark_temp_failed(cache_path, exit_status=130)
            print(f"Temporary cache retained for diagnosis: {cache_path}", file=sys.stderr)
        return 130
    except OSError as error:
        if label:
            _mark_temp_failed(cache_path, error=str(error))
        raise RuntimeError(f"Could not start build command: {error}") from error

    if label:
        metadata = read_marker(cache_path) or {}
        if result.returncode == 0:
            metadata.update({"state": "completed", "completed_at": timestamp(now())})
            with CacheLock(cache_path):
                write_marker(cache_path, metadata)
                safe_remove_temporary_cache(cache_path, metadata)
            print(f"Removed successful temporary cache: {cache_path}")
        else:
            metadata.update(
                {"state": "failed", "failed_at": timestamp(now()), "exit_status": result.returncode}
            )
            with CacheLock(cache_path):
                write_marker(cache_path, metadata)
            expires = now() + RETENTION
            print(
                f"Build failed; temporary cache retained until at least {timestamp(expires)}: {cache_path}",
                file=sys.stderr,
            )
    if result.returncode == 0:
        clean(execute=True, quiet=True)
    return result.returncode


def safe_remove_temporary_cache(path: Path, metadata: dict[str, object]) -> None:
    """Remove one validated, marked immediate child of build/Temp/DerivedData."""
    try:
        expected_root = ensure_temp_root(create=False)
        if expected_root is None:
            raise RuntimeError("temporary cache root is missing")
        if path.is_symlink() or not path.is_dir():
            raise RuntimeError("cache is not a real directory")
        resolved = path.resolve(strict=True)
        if resolved.parent != expected_root or metadata.get("project_root") != str(ROOT):
            raise RuntimeError("cache path is outside the approved temporary cache root")
        if metadata.get("derived_data_path") != str(resolved):
            raise RuntimeError("cache marker does not match the directory")
        if not shutil.rmtree.avoids_symlink_attacks:
            raise RuntimeError("this Python does not provide symlink-safe recursive removal")
    except (OSError, RuntimeError) as error:
        raise RuntimeError(f"Refusing to remove temporary cache {path}: {error}") from error
    shutil.rmtree(resolved)


def directory_size(path: Path) -> int:
    total = 0
    for current, directories, files in os.walk(path, followlinks=False):
        directories[:] = [name for name in directories if not (Path(current) / name).is_symlink()]
        for name in files:
            try:
                total += (Path(current) / name).lstat().st_size
            except OSError:
                pass
    return total


def human_size(size: int) -> str:
    amount = float(size)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if amount < 1024 or unit == "TiB":
            return f"{amount:.1f} {unit}"
        amount /= 1024
    return f"{amount:.1f} TiB"


def temporary_candidates() -> list[tuple[Path, dict[str, object]]]:
    temp_root = ensure_temp_root(create=False)
    if temp_root is None:
        return []
    candidates: list[tuple[Path, dict[str, object]]] = []
    expected_root = temp_root
    for path in sorted(temp_root.iterdir()):
        if path.is_symlink() or not path.is_dir() or not path.name.startswith("cilicili-"):
            continue
        try:
            if path.resolve(strict=True).parent != expected_root:
                continue
        except (OSError, RuntimeError):
            continue
        metadata = read_marker(path)
        if metadata is not None:
            candidates.append((path, metadata))
    return candidates


def status() -> int:
    stable = shared_path()
    disk = disk_space_info(stable)
    print(f"Shared DerivedData: {stable}")
    current_cache = ensure_shared_cache(stable, create=False)
    print(f"  {human_size(directory_size(current_cache)) if current_cache else 'not created'}")
    print(f"Release SourcePackages: {release_source_packages_path()}")
    rsp = release_source_packages_path()
    print(f"  {human_size(directory_size(rsp)) if rsp.is_dir() else 'not created'}")
    print(f"Global build lock: {global_lock_path()}")
    print(f"Disk: {disk['free_gb']} GiB free ({disk['used_pct']}% used) [{disk['status']}]")
    shared_root = ensure_shared_cache_root(create=False)
    if shared_root is not None:
        total = 0
        for path in sorted(shared_root.iterdir()):
            if path.is_symlink() or not path.is_dir() or not re.fullmatch(r"Xcode-\d+", path.name):
                continue
            size = directory_size(path)
            total += size
            if path != current_cache:
                print(f"  {path.name}: {human_size(size)}")
        print(f"Shared total: {human_size(total)}")
    print(f"Temporary root: {TEMP_ROOT}")
    candidates = temporary_candidates()
    if not candidates:
        print("  no managed temporary caches")
        return 0
    total = 0
    for path, metadata in candidates:
        size = directory_size(path)
        total += size
        print(f"  {metadata.get('state', 'unknown'):9} {human_size(size):>10}  {path.name}")
    print(f"Temporary total: {human_size(total)}")
    return 0


def clean(execute: bool, *, quiet: bool = False) -> int:
    cutoff = now() - RETENTION
    action = "DELETE" if execute else "DRY-RUN"
    if not quiet:
        print(f"{action}: managed temporary DerivedData older than 7 days (cutoff {timestamp(cutoff)})")
    eligible = 0
    total_bytes = 0
    for path, metadata in temporary_candidates():
        age_value = metadata.get("failed_at") or metadata.get("completed_at") or metadata.get("started_at") or metadata.get("created_at")
        try:
            age = parse_timestamp(str(age_value))
        except (TypeError, ValueError):
            if not quiet:
                print(f"SKIP invalid timestamp: {path}")
            continue
        if age > cutoff:
            if not quiet:
                print(f"KEEP younger than 7 days: {path} ({human_size(directory_size(path))})")
            continue

        try:
            with CacheLock(path, nonblocking=True):
                current = read_marker(path)
                if current is None:
                    if not quiet:
                        print(f"SKIP invalid marker: {path}")
                    continue
                if not execute:
                    size = directory_size(path)
                    eligible += 1
                    total_bytes += size
                    if not quiet:
                        print(f"WOULD DELETE: {path} ({human_size(size)})")
                    continue
                size = directory_size(path)
                safe_remove_temporary_cache(path, current)
                eligible += 1
                total_bytes += size
                if not quiet:
                    print(f"DELETED: {path} ({human_size(size)})")
        except BlockingIOError:
            if not quiet:
                print(f"KEEP in use: {path}")
        except (OSError, RuntimeError) as error:
            if not quiet:
                print(f"SKIP unsafe cache {path}: {error}")

    if not quiet and not execute and eligible == 0:
        print("No eligible temporary caches.")
    if not quiet and not execute:
        print("Preview only. Add --execute to remove eligible directories.")
    if not quiet and eligible > 0:
        verb = "Would free" if not execute else "Freed"
        print(f"{verb} approximately {human_size(total_bytes)} across {eligible} cache(s).")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="action", required=True)
    subparsers.add_parser("path", help="print the shared cache path for the selected Xcode major")
    subparsers.add_parser("release-source-packages", help="print the isolated Release SourcePackages cache path")
    subparsers.add_parser("staging-root", help="print the project-specific /private/tmp staging root")
    subparsers.add_parser("global-lock-path", help="print the shared Cilicili/OSS global lock path")
    subparsers.add_parser("status", help="show managed cache paths and disk use")
    clean_parser = subparsers.add_parser("clean", help="preview or clean temporary caches older than 7 days")
    clean_parser.add_argument("--execute", action="store_true", help="delete eligible, unlocked temporary caches")

    for cmd_name in ("check-key", "write-key"):
        kp = subparsers.add_parser(cmd_name, help=f"{cmd_name} for DerivedData reuse validation")
        kp.add_argument("--derived-data", type=Path, default=None)
        kp.add_argument("--configuration", default="Release")
        kp.add_argument("--sdk", default="iphoneos")
        kp.add_argument("--arch", default="arm64")
        kp.add_argument("--swift-mode", default="wholemodule")
        kp.add_argument("--libmpv-sha", default="stock")
        kp.add_argument("--native-resize", action="store_true")
        kp.add_argument("--disable-upstream-updates", action="store_true", default=True)
        kp.add_argument("--worktree", type=Path, default=None)
        kp.add_argument("--package-resolved", type=Path, default=None)
        kp.add_argument("--package-resolved-sha", default=None)
        kp.add_argument("--package-resolved-source", default=None)

    run_parser = subparsers.add_parser("run", help="run a build with an explicit, locked DerivedData path")
    run_parser.add_argument("--temporary", metavar="LABEL", help="use an isolated cache, removed after success")
    run_parser.add_argument("command", nargs=argparse.REMAINDER, help="command and arguments after --")
    args = parser.parse_args()

    try:
        if args.action == "path":
            print(shared_path())
            return 0
        if args.action == "release-source-packages":
            print(release_source_packages_path())
            return 0
        if args.action == "staging-root":
            print(staging_root_path())
            return 0
        if args.action == "global-lock-path":
            print(global_lock_path())
            return 0
        if args.action == "status":
            return status()
        if args.action == "clean":
            return clean(args.execute)
        if args.action in ("check-key", "write-key"):
            dd = args.derived_data or shared_path()
            key = compute_cache_key(
                configuration=args.configuration,
                sdk=args.sdk,
                arch=args.arch,
                swift_mode=args.swift_mode,
                libmpv_sha256=args.libmpv_sha,
                native_resize=args.native_resize,
                disable_upstream_updates=args.disable_upstream_updates,
                worktree_path=args.worktree,
                package_resolved=args.package_resolved,
                package_resolved_sha256=args.package_resolved_sha,
                package_resolved_source=args.package_resolved_source,
            )
            if args.action == "check-key":
                print(json.dumps(check_cache_key(dd, args.configuration, key), indent=2))
                return 0
            written = write_cache_key(dd, args.configuration, key)
            print(json.dumps({"written": str(written), "digest": key["digest"]}, indent=2))
            return 0
        if args.action == "run":
            command = args.command[1:] if args.command[:1] == ["--"] else args.command
            return run_command(command, args.temporary)
    except (RuntimeError, ValueError) as error:
        print(f"build-cache: {error}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    sys.exit(main())
