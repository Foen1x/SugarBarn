#!/usr/bin/env python3
"""Import file icon artwork and associations from the pinned upstream VSIX releases."""

import argparse
import json
import posixpath
import re
import shutil
import subprocess
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
from pathlib import Path
from zipfile import ZipFile

THEMES = {
    "material": ("5.41.0", ("material-icon-theme",), "Material Icon Theme", "Material Extensions",
                 "https://github.com/material-extensions/vscode-material-icon-theme"),
    "vscode-icons": ("13.0.0", ("vscode-icons",), "vscode-icons", "VSCode Icons Team",
                     "https://github.com/vscode-icons/vscode-icons"),
    "ayu": ("1.6.0", ("ayu",), "Ayu", "Ayu Theme contributors", "https://github.com/ayu-theme/vscode-ayu"),
    "great-icons": ("2.1.125", ("vscode-great-icons",), "VSCode Great Icons", "Emmanuel Béziat",
                    "https://github.com/EmmanuelBeziat/vscode-great-icons"),
    "file-icons": ("1.1.0", ("file-icons",), "file-icons", "file-icons contributors",
                   "https://github.com/file-icons/vscode"),
    "icons": ("1.3.0", ("icons",), "Icons", "Yusif Aliyev and Mhammed Talhaouy",
              "https://github.com/yusifaliyevpro/vscode-icons"),
    "symbols": ("0.0.26", ("symbols",), "Symbols", "Miguel Solorio", "https://github.com/miguelsolorio/vscode-symbols"),
    "catppuccin": ("1.26.0", ("catppuccin-mocha", "catppuccin-latte"), "Catppuccin Icons",
                   "Catppuccin contributors", "https://github.com/catppuccin/vscode-icons"),
    "bearded": ("1.22.0", ("bearded-icons",), "Bearded Icons", "BeardedBear",
                "https://github.com/BeardedBear/bearded-icons/tree/a8f1e17bf390788780bbb0a2f5ffa899e62b888c"),
    "atom-material": ("2.0.1", ("a-file-icon-vscode",), "Atom Material Icons", "Elior Boukhobza and Philipp Kief",
                      "https://github.com/AtomMaterialUI/a-file-icon-vscode"),
}


def write_json(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


class GlyphArtwork:
    def __init__(self, archive, config_path, fonts):
        from fontTools.ttLib import TTFont

        self.fonts = {}
        self.outlines = {}
        for font in fonts:
            font_id = font["id"]
            # DevOpicons bundles glyphs from several sources. Use fonts with verified notices.
            if font_id not in {"fi", "mf", "fa", "octicons"}:
                continue
            path = posixpath.join(posixpath.dirname(config_path), font["src"][0]["path"])
            parsed = TTFont(BytesIO(archive.read(posixpath.normpath(path))))
            self.fonts[font_id] = (parsed.getGlyphSet(), parsed.getBestCmap())

    def svg(self, definition, appearance):
        from fontTools.pens.boundsPen import BoundsPen
        from fontTools.pens.svgPathPen import SVGPathPen

        font_id = definition["fontId"]
        if font_id not in self.fonts:
            return None
        character = definition["fontCharacter"]
        codepoint = int(character[1:], 16) if character.startswith(chr(92)) else ord(character)
        key = (font_id, codepoint)
        if key not in self.outlines:
            glyphs, cmap = self.fonts[font_id]
            name = cmap.get(codepoint)
            if name is None:
                return None
            glyph = glyphs[name]
            bounds = BoundsPen(glyphs)
            glyph.draw(bounds)
            if not bounds.bounds:
                return None
            pen = SVGPathPen(glyphs)
            glyph.draw(pen)
            self.outlines[key] = (bounds.bounds, pen.getCommands())
        (left, bottom, right, top), outline = self.outlines[key]
        size = definition.get("fontSize", "100%")
        scale = 84 * float(size.rstrip("%")) / 100 / max(right - left, top - bottom)
        color = definition.get("fontColor", "#606060" if appearance == "light" else "#b7b7b7")
        if not re.fullmatch(r"#[0-9A-Fa-f]{6}", color):
            raise ValueError(f"Unexpected icon color: {color}")
        center_x, center_y = (left + right) / 2, (bottom + top) / 2
        svg = (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">'
               f'<path fill="{color}" d="{outline}" transform="translate(64 64) '
               f'scale({scale} {-scale}) translate({-center_x} {-center_y})"/></svg>')
        return svg.encode()


# vscode-icons licenses branded artwork separately. Select the general-purpose
# artwork and keep the upstream associations that refer to those assets.
VSCODE_GENERIC_FILES = {
    "audio", "binary", "cert", "cheader", "config", "csv", "db", "diff",
    "font", "image", "ini", "key", "license", "log", "markdown", "patch",
    "shell", "test", "text", "textile", "todo", "video", "xml", "yaml", "zip",
}
VSCODE_GENERIC_FOLDERS = {
    "audio", "backup", "binary", "build", "config", "db", "docs", "download",
    "fonts", "images", "include", "lib", "log", "public", "script", "src", "test", "tmp", "video",
}


def include_icon(theme, source):
    if theme != "vscode-icons":
        return True
    name = Path(source).stem
    return (
        name in {"default_file", "default_file_light", "default_folder", "default_folder_light"}
        or name.removeprefix("file_type_").removesuffix("_light") in VSCODE_GENERIC_FILES
        or name.removeprefix("folder_type_").removesuffix("_light") in VSCODE_GENERIC_FOLDERS
    )


def export_variant(archive, theme, entry, output, appearance, renderer):
    configuration_path = posixpath.normpath("extension/" + entry)
    original = json.loads(archive.read(configuration_path))
    variant = original.get("light", {}) if appearance == "light" else {}
    definitions = original["iconDefinitions"]
    assets = {}
    glyphs = GlyphArtwork(archive, configuration_path, original["fonts"]) if theme == "file-icons" else None
    collected = {}
    archive_paths = set(archive.namelist())

    def add_asset(icon_id):
        definition = definitions.get(icon_id, {})
        icon_path = definition.get("iconPath")
        if not icon_path:
            if glyphs is None or not definition.get("fontCharacter"):
                return None
            artwork = glyphs.svg(definition, appearance)
            if artwork is None:
                return None
            filename = f"{appearance}-{icon_id}.png"
            if not re.fullmatch(r"[A-Za-z0-9_.-]+\.png", filename):
                raise ValueError(f"Unexpected glyph identifier: {icon_id}")
            assets[filename] = artwork
            return filename
        source = posixpath.normpath(posixpath.join(posixpath.dirname(configuration_path), icon_path))
        if not source.startswith("extension/") or not source.endswith((".svg", ".png")) or not include_icon(theme, source):
            return None
        if source not in archive_paths:
            return None
        filename = Path(source).stem + ".png"
        if theme == "catppuccin":
            filename = f"{appearance}-{filename}"
        if theme in {"atom-material", "great-icons", "symbols"}:
            filename = Path(source).parent.name + "-" + filename
        previous = assets.setdefault(filename, source)
        if previous != source:
            raise ValueError(f"Duplicate icon name: {filename}")
        return filename

    def collect(icon_id):
        if icon_id not in collected:
            collected[icon_id] = add_asset(icon_id)
        return collected[icon_id]

    mapping = {key: collect(variant.get(key)) or collect(original.get(key)) for key in ("file", "folder")}
    if not all(mapping.values()):
        raise ValueError(f"Missing default artwork for {theme} {appearance}")
    for key in ("fileNames", "fileExtensions", "folderNames"):
        mapping[key] = {}
        for associations in (original.get(key, {}), variant.get(key, {})):
            for name, icon_id in associations.items():
                if filename := collect(icon_id):
                    mapping[key][name.lower()] = filename

    icons = output / "icons"
    icons.mkdir(parents=True, exist_ok=True)
    def render(item):
        filename, source = item
        target = icons / filename
        if isinstance(source, str) and source.endswith(".png"):
            target.write_bytes(archive.read(source))
        elif not target.exists():
            subprocess.run(
                [renderer, "--width", "128", "--height", "128", "--keep-aspect-ratio", "--output", str(target)],
                input=archive.read(source) if isinstance(source, str) else source, check=True,
            )

    with ThreadPoolExecutor(max_workers=6) as pool:
        list(pool.map(render, assets.items()))
    (output / f"{appearance}.json").write_text(json.dumps(mapping, indent=2, sort_keys=True) + "\n")
    print(f"{theme} {appearance}: {len(assets)} icons, "
          f"{sum(len(mapping[key]) for key in ('fileNames', 'fileExtensions', 'folderNames'))} associations")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archives", type=Path, help="Directory containing VSIX files named by theme ID")
    parser.add_argument("--theme", action="append", choices=THEMES,
                        help="Reimport an individual theme. Repeat for multiple themes.")
    parser.add_argument("--metadata-only", action="store_true", help="Write only manifests and the catalog")
    args = parser.parse_args()
    renderer = shutil.which("rsvg-convert")
    if not args.metadata_only and not renderer:
        parser.error("rsvg-convert is required to import the artwork")
    resources = Path(__file__).resolve().parents[1] / "Sources/Macosplorer/Resources/FileIconThemes"
    write_json(resources / "catalog.json", list(THEMES))

    for theme in args.theme or THEMES:
        version, variants, title, author, source = THEMES[theme]
        root = resources / theme
        root.mkdir(exist_ok=True)
        write_json(root / "manifest.json", {
            "formatVersion": 1, "id": theme, "title": title,
            "author": author, "version": version, "source": source,
        })
        if args.metadata_only:
            continue
        with ZipFile(args.archives / f"{theme}.vsix") as archive:
            metadata = json.loads(archive.read("extension/package.json"))
            if metadata["version"] != version:
                raise ValueError(f"Expected {theme} {version}, got {metadata['version']}")
            entries = {item["id"]: item["path"] for item in metadata["contributes"]["iconThemes"]}
            shutil.rmtree(root / "icons", ignore_errors=True)
            for appearance, variant in zip(("dark", "light"), (variants[0], variants[-1])):
                export_variant(archive, theme, entries[variant], root, appearance, renderer)
            license_path = next(name for name in archive.namelist()
                                if name.lower() in {"extension/license.txt", "extension/license.md"})
            (root / "LICENSE.txt").write_bytes(archive.read(license_path))


if __name__ == "__main__":
    main()
