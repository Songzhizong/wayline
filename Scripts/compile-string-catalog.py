"""Build Wayline's stringUnit translations with standalone Command Line Tools."""

import json
import plistlib
import sys
from pathlib import Path


def compile_catalog(source, destination):
    catalog = json.loads(source.read_text(encoding="utf-8"))
    if catalog["version"] != "1.0":
        raise ValueError(f"Unsupported String Catalog version in {source}")

    tables = {}
    for key, entry in catalog["strings"].items():
        if entry.get("shouldTranslate") is False:
            continue
        for language, translation in entry.get("localizations", {}).items():
            # Variations and substitutions require .stringsdict output. Never drop them silently.
            if translation.keys() != {"stringUnit"}:
                raise ValueError(f"{key!r} ({language}) requires Xcode's xcstringstool")
            tables.setdefault(language, {})[key] = translation["stringUnit"]["value"]
        tables.setdefault(catalog["sourceLanguage"], {}).setdefault(key, key)

    for language, strings in tables.items():
        directory = destination / f"{language}.lproj"
        directory.mkdir(parents=True, exist_ok=True)
        with (directory / f"{source.stem}.strings").open("wb") as output:
            plistlib.dump(strings, output, fmt=plistlib.FMT_BINARY)


if __name__ == "__main__":
    source, destination = map(Path, sys.argv[1:])
    compile_catalog(source, destination)
