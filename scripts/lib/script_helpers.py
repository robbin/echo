"""Shared, offline validation for Echo's build, install and sync scripts."""

import argparse
import json
import math
import os
from pathlib import Path
import plistlib
import re
import stat
import sys
from xml.parsers.expat import ExpatError


def validate_build_metadata(bundle_id, app_version, bundle_version, display_version):
    if (not isinstance(bundle_id, str) or len(bundle_id) > 255 or
            not all(re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?", part)
                    for part in bundle_id.split("."))):
        raise ValueError("invalid BUNDLE_ID: expected dot-separated alphanumeric or hyphenated components")
    if not isinstance(app_version, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}", app_version):
        raise ValueError("invalid APP_VERSION: expected a non-empty version without whitespace or XML characters")
    if not isinstance(bundle_version, str) or not re.fullmatch(r"[1-9][0-9]*", bundle_version):
        raise ValueError("invalid BUNDLE_VERSION: expected a positive integer")
    if (not isinstance(display_version, str) or not display_version.strip() or
            len(display_version) > 256 or not display_version.isprintable()):
        raise ValueError("invalid BUILD_DISPLAY_VERSION: expected 1-256 printable characters")


def _info(bundle_id, app_version, bundle_version, display_version):
    validate_build_metadata(bundle_id, app_version, bundle_version, display_version)
    return {
        "CFBundleDevelopmentRegion": "zh_CN",
        "CFBundleExecutable": "Echo",
        "CFBundleIdentifier": bundle_id,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "Echo",
        "CFBundleDisplayName": "Echo",
        "CFBundleIconFile": "AppIcon",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": app_version,
        "CFBundleVersion": bundle_version,
        "EchoBuildVersion": display_version,
        "LSMinimumSystemVersion": "14.0",
        "LSUIElement": True,
        "NSHighResolutionCapable": True,
        "NSMicrophoneUsageDescription": "Echo 需要访问麦克风以进行实时语音转文字。",
    }


def write_info_plist(dest, bundle_id, app_version, bundle_version, display_version):
    info = _info(bundle_id, app_version, bundle_version, display_version)
    with Path(dest).open("xb") as stream:
        plistlib.dump(info, stream, sort_keys=False)


def _mode(path):
    # lstat also sees dangling symlinks. Only a missing path is safe to create.
    try:
        return path.lstat().st_mode
    except FileNotFoundError:
        return None


def _directory(path, *, optional=False):
    mode = _mode(path)
    if mode is None and optional:
        return
    if mode is None or not stat.S_ISDIR(mode):
        raise ValueError(f"{path}: expected a real directory, not a symlink or file")


def _read_app_info(app):
    contents = app / "Contents"
    for directory in (app, contents, contents / "MacOS"):
        _directory(directory)
    executable = contents / "MacOS/Echo"
    if not stat.S_ISREG(_mode(executable) or 0) or not os.access(executable, os.X_OK):
        raise ValueError(f"{executable}: expected a regular executable, not a symlink")
    plist = contents / "Info.plist"
    if not stat.S_ISREG(_mode(plist) or 0):
        raise ValueError(f"{plist}: expected a regular file, not a symlink")
    try:
        info = plistlib.loads(plist.read_bytes())
    except (plistlib.InvalidFileException, ExpatError, ValueError, TypeError, OverflowError) as exc:
        raise ValueError("invalid Info.plist") from exc
    if not isinstance(info, dict):
        raise ValueError("Info.plist must be a dictionary")
    return info


def verify_app_bundle(app_bundle, expected_bundle_id, expected_version, expected_bundle_version, expected_display_version):
    expected = _info(expected_bundle_id, expected_version, expected_bundle_version, expected_display_version)
    info = _read_app_info(Path(app_bundle))
    for key, value in expected.items():
        if type(info.get(key)) is not type(value) or info[key] != value:
            raise ValueError(f"Info.plist: unexpected or missing {key}")


def validate_build_paths(root_dir, build_dir, app_bundle):
    root, build, app = map(Path, (root_dir, build_dir, app_bundle))
    _directory(build, optional=True)
    if root.resolve() not in build.resolve().parents:
        raise ValueError("build directory must be strictly inside the repository")
    if app.parent != build or app.name != "Echo.app":
        raise ValueError("expected Echo.app directly inside the build directory")
    _directory(app, optional=True)


def _reject_constant(_value):
    raise ValueError("non-finite JSON number")


def _finite_float(value):
    number = float(value)
    if not math.isfinite(number):
        raise ValueError("non-finite JSON number")
    return number


def validate_sync_config_json(path):
    try:
        obj = json.loads(Path(path).read_text(encoding="utf-8"),
                         parse_constant=_reject_constant, parse_float=_finite_float)
    except (ValueError, RecursionError) as exc:
        # Never include the offending bytes, config values or parser diagnostics in stderr.
        raise ValueError("invalid config.json: expected strict UTF-8 JSON with finite numbers") from exc
    if not isinstance(obj, dict):
        raise ValueError("config.json must be a JSON object")
    for section in ("asr", "llm"):
        if obj.get(section) is not None and not isinstance(obj[section], dict):
            raise ValueError(f"config.json: {section} must be an object or null")


def validate_sync_targets(local_config_dir, filenames):
    directory = Path(local_config_dir)
    _directory(directory, optional=True)
    for name in filenames:
        if name not in ("config.json", "vocab.txt"):
            raise ValueError("unexpected sync filename")
        mode = _mode(directory / name)
        if mode is not None and not stat.S_ISREG(mode):
            raise ValueError(f"{name}: expected a regular file, not a symlink or directory")


def validate_install_target(repo_root, install_dir, install_app):
    build = Path(repo_root) / "build"
    directory, app = Path(install_dir), Path(install_app)
    if directory.resolve() == build.resolve() or (build.exists() and directory.exists() and directory.samefile(build)):
        raise ValueError("install directory must not alias the build directory")
    if app.parent.resolve() != directory.resolve() or app.name != "Echo.app":
        raise ValueError("expected Echo.app directly inside the install directory")
    if _mode(app) is None:
        return
    info = _read_app_info(app)
    identifier = info.get("CFBundleIdentifier")
    if (info.get("CFBundleExecutable") != "Echo" or info.get("CFBundlePackageType") != "APPL" or
            not isinstance(identifier, str) or not identifier.strip()):
        raise ValueError("target Info.plist does not identify an Echo application")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    metadata = ("bundle_id", "app_version", "bundle_version", "display_version")
    for name, function, fields in (
        ("validate-build-metadata", validate_build_metadata, metadata),
        ("validate-build-paths", validate_build_paths, ("root", "build", "app")),
        ("write-info-plist", write_info_plist, ("dest", *metadata)),
        ("verify-app-bundle", verify_app_bundle, ("app", *metadata)),
        ("validate-sync-config-json", validate_sync_config_json, ("path",)),
        ("validate-install-target", validate_install_target, ("root", "directory", "app")),
    ):
        command = commands.add_parser(name)
        for field in fields:
            command.add_argument(field)
        command.set_defaults(function=function, fields=fields)
    sync = commands.add_parser("validate-sync-targets")
    sync.add_argument("directory")
    sync.add_argument("filenames", nargs="+")
    sync.set_defaults(function=validate_sync_targets, fields=("directory", "filenames"))
    args = parser.parse_args()
    args.function(*(getattr(args, field) for field in args.fields))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError) as error:
        sys.exit(f"Error: {error}")
