#!/usr/bin/env python3
"""Collect CI build artifacts and generate update.json + SHA256SUMS for a release."""

import argparse
import datetime
import hashlib
import json
import pathlib
import shutil
import sys


def fail(message: str) -> None:
    print(f"error: {message}", file=sys.stderr)
    sys.exit(1)


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("input_dir", type=pathlib.Path)
    parser.add_argument("output_dir", type=pathlib.Path)
    parser.add_argument("--version", required=True)
    parser.add_argument(
        "--display-version",
        default=None,
        help="Version written to update.json (defaults to --version)",
    )
    parser.add_argument("--tag", required=True)
    parser.add_argument("--repo", required=True, help="GitHub repo: owner/name")
    args = parser.parse_args()

    if not args.input_dir.is_dir():
        fail(f"input directory not found: {args.input_dir}")
    if "/" not in args.repo:
        fail(f"invalid GitHub repository: {args.repo}")

    files = [
        p
        for p in args.input_dir.rglob("*")
        if p.is_file() and not p.name.startswith(".")
    ]

    def pick(suffix: str, label: str) -> pathlib.Path:
        matches = [p for p in files if p.name.endswith(suffix)]
        if len(matches) != 1:
            names = ", ".join(sorted(p.name for p in matches)) or "none"
            fail(f"expected exactly one {label} matching *{suffix}, found: {names}")
        path = matches[0]
        if f"-{args.version}-" not in path.name and f"_{args.version}_" not in path.name:
            fail(
                f"{label} filename does not contain version {args.version}: {path.name}"
            )
        return path

    linux_portable = pick("-linux-x64-portable.tar.gz", "Linux portable archive")
    linux_deb = pick("_amd64.deb", "Linux deb package")
    linux_rpm = pick(".x86_64.rpm", "Linux rpm package")
    windows_portable = pick("-windows-x64-portable.zip", "Windows portable archive")
    windows_setup = pick("-windows-x64-setup.exe", "Windows installer")
    macos_portable = pick("-macos-portable.zip", "macOS portable archive")
    macos_dmg = pick("-macos-installer.dmg", "macOS dmg")
    macos_pkg = pick("-macos-installer.pkg", "macOS pkg")

    selected = [
        linux_portable,
        linux_deb,
        linux_rpm,
        windows_portable,
        windows_setup,
        macos_portable,
        macos_dmg,
        macos_pkg,
    ]

    args.output_dir.mkdir(parents=True, exist_ok=True)

    def copy_and_describe(path: pathlib.Path) -> dict:
        target = args.output_dir / path.name
        shutil.copy2(path, target)
        return {
            "name": path.name,
            "url": f"https://github.com/{args.repo}/releases/download/{args.tag}/{path.name}",
            "sha256": sha256_file(target),
            "size": target.stat().st_size,
        }

    manifest = {
        "schema": 1,
        "version": args.display_version or args.version,
        "tag": args.tag,
        "publishedAt": datetime.datetime.now(datetime.timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        ),
        "releaseUrl": f"https://github.com/{args.repo}/releases/tag/{args.tag}",
        "platforms": {
            "linux": {
                "portable": copy_and_describe(linux_portable),
                "installers": [
                    copy_and_describe(linux_deb),
                    copy_and_describe(linux_rpm),
                ],
            },
            "windows": {
                "portable": copy_and_describe(windows_portable),
                "installer": copy_and_describe(windows_setup),
            },
            "macos": {
                "portable": copy_and_describe(macos_portable),
                "installers": [
                    copy_and_describe(macos_dmg),
                    copy_and_describe(macos_pkg),
                ],
            },
        },
    }

    update_path = args.output_dir / "update.json"
    update_path.write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )

    checksum_lines = []
    for path in sorted(selected, key=lambda p: p.name):
        target = args.output_dir / path.name
        checksum_lines.append(f"{sha256_file(target)}  {path.name}")
    (args.output_dir / "SHA256SUMS").write_text(
        "\n".join(checksum_lines) + "\n", encoding="utf-8"
    )

    print(
        f"version={args.display_version or args.version} package_version={args.version} tag={args.tag}"
    )
    for path in sorted(args.output_dir.iterdir()):
        if path.is_file():
            print(f"{path.name} ({path.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
