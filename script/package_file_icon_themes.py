#!/usr/bin/env python3
"""Build Macosplorer theme ZIPs and their GitHub Release catalog."""

import argparse
import hashlib
import json
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

REPO = Path(__file__).resolve().parents[1]
ASSET_ROOT = "https://github.com/Foen1x/macosplorer/releases/download/file-icon-themes"


def add(archive, name, contents):
    archive.writestr(ZipInfo(name), contents, compress_type=ZIP_DEFLATED)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--themes", type=Path, default=REPO / "Sources/Macosplorer/Resources/FileIconThemes",
                        help="Directory with catalog.json and one subdirectory per theme")
    parser.add_argument("--base-url", default=ASSET_ROOT, help="GitHub Release URL prefix for attachments")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)

    entries = []
    for identifier in json.loads((args.themes / "catalog.json").read_text()):
        root = args.themes / identifier
        metadata = (root / "manifest.json").read_bytes()
        manifest = json.loads(metadata)
        if manifest["id"] != identifier:
            raise ValueError(f"Theme ID does not match its directory: {identifier}")
        target = args.output / f"{identifier}.macosplorer-theme.zip"
        notices = [f"{manifest['title']} {manifest['version']} — {manifest['author']}\n{manifest['source']}\n"]
        notices.extend(path.read_text(encoding="utf-8") for path in sorted(root.glob("*.txt")))
        if len(notices) == 1:
            raise ValueError(f"Missing license: {identifier}")
        with ZipFile(target, "w") as archive:
            add(archive, "manifest.json", metadata)
            add(archive, "LICENSE.txt", "\n\n".join(notices).encode())
            for appearance in ("light", "dark"):
                add(archive, f"{appearance}.json", (root / f"{appearance}.json").read_bytes())
            for icon in sorted((root / "icons").glob("*.png")):
                add(archive, f"icons/{icon.name}", icon.read_bytes())
        digest = hashlib.sha256(target.read_bytes()).hexdigest()
        entries.append({"manifest": manifest, "download": f"{args.base_url.rstrip('/')}/{target.name}", "sha256": digest})
    catalog = {"formatVersion": 1, "themes": entries}
    (args.output / "catalog.json").write_text(json.dumps(catalog, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
