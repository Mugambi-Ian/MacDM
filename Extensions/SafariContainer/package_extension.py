#!/usr/bin/env python3
"""Copies the web extension into a folder the app build can bundle.

    package_extension.py chromium|safari <source> <destination>

Both variants leave out the tests. The Safari one also adjusts the manifest (spec/07 section 5.2).
The destination is replaced.
"""

import json
import shutil
import sys
from pathlib import Path

VARIANTS = ("chromium", "safari")
EXCLUDED = shutil.ignore_patterns("tests", "__pycache__", ".*")
ALL_SITES = "<all_urls>"


def safari_manifest(manifest):
    """The Safari manifest, made from the Chromium one. The argument is not changed."""
    result = json.loads(json.dumps(manifest))
    # Safari has no downloads API. Without it the scripts intercept link clicks by default.
    result["permissions"] = [p for p in result.get("permissions", []) if p != "downloads"]
    result.pop("minimum_chrome_version", None)
    # Click interception is on from the start, so no option is ever switched on that could ask for
    # website access. Declaring it here makes Safari offer it.
    optional = result.get("optional_host_permissions", [])
    if ALL_SITES in optional:
        result["host_permissions"] = result.get("host_permissions", []) + [ALL_SITES]
        result["optional_host_permissions"] = [p for p in optional if p != ALL_SITES]
        if not result["optional_host_permissions"]:
            del result["optional_host_permissions"]
    return result


def package(variant, source, destination):
    source, destination = Path(source), Path(destination)
    if variant not in VARIANTS:
        raise ValueError(f"unknown variant: {variant}")
    manifest = json.loads((source / "manifest.json").read_text(encoding="utf-8"))
    if destination.exists():
        # Only something this script could have made is ever removed.
        if any(destination.iterdir()) and not (destination / "manifest.json").is_file():
            raise ValueError(f"not replacing {destination}: it is not an extension folder")
        shutil.rmtree(destination)
    shutil.copytree(source, destination, ignore=EXCLUDED)
    if variant == "safari":
        text = json.dumps(safari_manifest(manifest), indent=2) + "\n"
        (destination / "manifest.json").write_text(text, encoding="utf-8")


def main(arguments):
    if len(arguments) != 3 or arguments[0] not in VARIANTS:
        print("usage: package_extension.py chromium|safari <source> <destination>", file=sys.stderr)
        return 64
    package(*arguments)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
