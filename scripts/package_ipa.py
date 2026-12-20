#!/usr/bin/env python3
"""Build the release app with xtool and package dist/Auri-iOS-<version>.ipa.

Does what `xtool dev build --ipa` cannot:
- puts the Lock Screen extension in Extensions/ (xtool only knows PlugIns/)
- gives it the app's version numbers, which iOS requires to match
- writes the App Intents metadata that Apple's tools only generate on macOS
"""

import json
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "xtool" / "XPanLeica.app"
EXTENSION = "LockCapture"
# Must match Sources/XPanLeica/OpenCameraIntent.swift
INTENT = "OpenCameraIntent"
TITLE = "Open Auri Camera"
DESCRIPTION = "Opens the Auri camera."


def intent_metadata(mangled: str, module: str) -> dict:
    protocol = "com.apple.link.systemProtocol.CameraCapture"
    action = {
        "assistantDefinedSchemaTraits": [],
        "assistantDefinedSchemas": [],
        "authenticationPolicy": 0,
        "availabilityAnnotations": {"LNPlatformNameWildcard": {"introducedVersion": "*"}},
        "descriptionMetadata": {"descriptionText": {"alternatives": [], "key": DESCRIPTION}, "searchKeywords": []},
        "effectiveBundleIdentifiers": [],
        "fullyQualifiedTypeName": f"{module}.{INTENT}",
        "identifier": INTENT,
        "isAuthPolExplicit": False,
        "isDiscoverable": True,
        "mangledTypeName": mangled,
        "mangledTypeNameByBundleIdentifier": {},
        "mangledTypeNameByBundleIdentifierV2": {},
        "mangledTypeNameV2": mangled,
        "openAppWhenRun": True,
        "outputFlags": 0,
        "parameters": [],
        "presentationStyle": 0,
        "requiredCapabilities": [],
        "supportedModes": 2,
        "systemProtocolMetadata": [protocol, {"empty": {}}],
        "systemProtocolMetadataV2": [protocol, {"empty": {}}],
        "systemProtocols": [protocol],
        "title": {"alternatives": [], "key": TITLE},
        "typeSpecificMetadata": [],
        "visibilityMetadata": {"assistantOnly": False, "isDiscoverable": True},
    }
    return {
        "actions": {INTENT: action},
        "assistantEntities": [],
        "assistantIntentNegativePhrases": [],
        "assistantIntents": [],
        "autoShortcuts": [],
        "entities": {},
        "enums": [],
        "generator": {"name": "xcode-tools", "version": "27A266a"},
        "negativePhrases": [],
        "queries": {},
        "shortcutTileColor": 14,
        "version": 1,
    }


def write_metadata(bundle: Path, module: str) -> None:
    # Plain Swift mangling; only valid while the module and intent names share no words
    mangled = f"{len(module)}{module}{len(INTENT)}{INTENT}V"
    # The linker silently drops unreferenced code, which leaves an app that installs but never shows up for Camera Control
    binary = (bundle / module).read_bytes()
    for symbol in ("_main", f"_$s{mangled}Mn"):
        if b"\0" + symbol.encode() + b"\0" not in binary:
            sys.exit(f"{bundle.name}: {symbol} is missing from the binary; see keep() in Package.swift")
    out = bundle / "Metadata.appintents"
    out.mkdir(exist_ok=True)
    (out / "extract.actionsdata").write_text(json.dumps(intent_metadata(mangled, module), separators=(",", ":")))
    (out / "version.json").write_text(json.dumps({"toolsVersion": "27A266a", "version": "3.0"}, indent=2))


def main() -> None:
    subprocess.run(["xtool", "dev", "build", "--configuration", "release"], cwd=ROOT, check=True)
    app_info = plistlib.loads((APP / "Info.plist").read_bytes())

    appex = APP / "Extensions" / f"{EXTENSION}.appex"
    appex.parent.mkdir()
    shutil.move(APP / "PlugIns" / appex.name, appex)
    (APP / "PlugIns").rmdir()

    info = plistlib.loads((appex / "Info.plist").read_bytes())
    info.pop("NSExtension", None)  # xtool's placeholder for old-style extensions
    for key in ("CFBundleShortVersionString", "CFBundleVersion", "CFBundleSupportedPlatforms", "UIDeviceFamily"):
        info[key] = app_info[key]
    info["UIRequiredDeviceCapabilities"] = ["arm64"]
    (appex / "Info.plist").write_bytes(plistlib.dumps(info))

    write_metadata(APP, "XPanLeica")
    write_metadata(appex, EXTENSION)

    payload = ROOT / "xtool" / "Payload"
    shutil.rmtree(payload, ignore_errors=True)
    payload.mkdir()
    shutil.copytree(APP, payload / APP.name, symlinks=True)
    ipa = ROOT / "dist" / f"Auri-iOS-{app_info['CFBundleShortVersionString']}.ipa"
    if len(sys.argv) > 1:
        ipa = Path(sys.argv[1]).resolve()
    ipa.parent.mkdir(exist_ok=True)
    ipa.unlink(missing_ok=True)
    subprocess.run(["zip", "-qry", ipa, "Payload"], cwd=payload.parent, check=True)
    shutil.rmtree(payload)
    print(f"Wrote {ipa}")


if __name__ == "__main__":
    main()
