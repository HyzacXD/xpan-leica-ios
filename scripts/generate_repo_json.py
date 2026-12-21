#!/usr/bin/env python3
"""Generate a Feather / AltStore / SideStore compatible repo.json from GitHub Releases."""

from __future__ import annotations

import json
import os
import plistlib
import re
import sys
import urllib.request
from pathlib import Path
from typing import Any

REPO_OWNER = os.environ.get("REPO_OWNER", "HyzacXD")
REPO_NAME = os.environ.get("REPO_NAME", "xpan-leica-ios")
REPO_BRANCH = os.environ.get("REPO_BRANCH", "main")
DEVELOPER_NAME = os.environ.get("DEVELOPER_NAME", "HyzacXD")
TINT_COLOR = "#E30613"
MIN_OS_VERSION = "17.0"

ROOT = Path(__file__).resolve().parent.parent


def raw_url(rel_path: str) -> str:
    return f"https://raw.githubusercontent.com/{REPO_OWNER}/{REPO_NAME}/{REPO_BRANCH}/{rel_path}"


def read_bundle_id() -> str:
    xtool_yml = ROOT / "xtool.yml"
    if xtool_yml.exists():
        for line in xtool_yml.read_text(encoding="utf-8").splitlines():
            m = re.match(r"^\s*bundleID\s*:\s*([^\s#]+)", line)
            if m:
                return m.group(1).strip().strip("\"'")
    return "com.xpanleica.camera"


def read_info_plist() -> dict[str, Any]:
    plist_path = ROOT / "Info.plist"
    if plist_path.exists():
        with plist_path.open("rb") as f:
            return plistlib.load(f)
    return {}


def fetch_releases() -> list[dict[str, Any]]:
    url = f"https://api.github.com/repos/{REPO_OWNER}/{REPO_NAME}/releases?per_page=50"
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": f"{REPO_NAME}-feather-repo-generator",
    }
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"

    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not isinstance(data, list):
        raise RuntimeError(f"Unexpected GitHub API response: {type(data)}")
    return data


def clean_release_notes(body: str) -> str:
    """Convert GitHub Markdown release notes into clean, readable text for Feather/AltStore."""
    if not body:
        return "Bug fixes and improvements."

    lines: list[str] = []
    for raw_line in body.splitlines():
        line = raw_line.rstrip()
        # Convert markdown headings (## / ###) to clean section headers
        heading = re.match(r"^#{1,6}\s+(.*)$", line)
        if heading:
            text = heading.group(1).strip()
            text = re.sub(r"[`*]", "", text)
            if lines and lines[-1] != "":
                lines.append("")
            lines.append(text)
            continue

        # Convert markdown bullet points to clean bullets
        bullet = re.match(r"^(\s*)[-*]\s+(.*)$", line)
        if bullet:
            indent = "  " if len(bullet.group(1)) >= 2 else ""
            text = bullet.group(2).strip()
            text = re.sub(r"\*\*(.+?)\*\*", r"\1", text)
            text = re.sub(r"`([^`]+)`", r"\1", text)
            lines.append(f"{indent}• {text}")
            continue

        line = re.sub(r"\*\*(.+?)\*\*", r"\1", line)
        line = re.sub(r"`([^`]+)`", r"\1", line)
        lines.append(line)

    # Collapse 3+ blank lines into 2
    cleaned = "\n".join(lines).strip()
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned)
    return cleaned or "Bug fixes and improvements."


def parse_version(tag_name: str) -> str:
    v = tag_name.strip()
    if v.lower().startswith("v") and len(v) > 1 and v[1].isdigit():
        v = v[1:]
    return v


def parse_build_number(release: dict[str, Any], version: str, plist: dict[str, Any]) -> str | None:
    for field in (release.get("name") or "", release.get("body") or ""):
        m = re.search(r"\bBuild\s+(\d+)\b", field, re.IGNORECASE)
        if m:
            return m.group(1)
    if plist.get("CFBundleShortVersionString") == version and plist.get("CFBundleVersion"):
        return str(plist["CFBundleVersion"])
    return None


def summarize_caption(raw_body: str, cleaned_notes: str, max_len: int = 220) -> str:
    headings = []
    for line in (raw_body or "").splitlines():
        m = re.match(r"^###\s+(.*)$", line.strip())
        if m:
            h = re.sub(r"[`*]", "", m.group(1)).strip()
            h = re.sub(r"^\d+\.\s+", "", h)
            if h:
                headings.append(h)

    if headings:
        summary = " • ".join(headings)
    else:
        bullets = [
            line.lstrip("• ").strip()
            for line in cleaned_notes.splitlines()
            if line.strip().startswith("•")
        ]
        summary = " ".join(bullets[:2]) if bullets else " ".join(cleaned_notes.split())

    if len(summary) > max_len:
        summary = summary[: max_len - 1].rstrip(" ,;:-•") + "…"
    return summary


def build_repo_json() -> dict[str, Any]:
    bundle_id = read_bundle_id()
    plist = read_info_plist()
    app_name = str(plist.get("CFBundleDisplayName") or "Auri")
    icon_url = raw_url("Resources/AppIcon.png")
    repo_url = f"https://github.com/{REPO_OWNER}/{REPO_NAME}"

    privacy_keys = [
        "NSCameraUsageDescription",
        "NSPhotoLibraryUsageDescription",
        "NSPhotoLibraryAddUsageDescription",
        "NSMotionUsageDescription",
    ]
    privacy = {k: str(plist[k]) for k in privacy_keys if k in plist}

    releases = fetch_releases()

    versions: list[dict[str, Any]] = []
    news: list[dict[str, Any]] = []

    for rel in releases:
        if rel.get("draft"):
            continue
        assets = rel.get("assets") or []
        ipa_assets = [a for a in assets if str(a.get("name", "")).lower().endswith(".ipa")]
        if not ipa_assets:
            continue

        ipa = ipa_assets[0]
        tag = str(rel.get("tag_name") or "")
        version = parse_version(tag)
        if not version:
            continue

        date_str = str(rel.get("published_at") or rel.get("created_at") or "")
        cleaned_notes = clean_release_notes(str(rel.get("body") or ""))
        build_num = parse_build_number(rel, version, plist)

        entry: dict[str, Any] = {
            "version": version,
            "date": date_str,
            "localizedDescription": cleaned_notes,
            "downloadURL": str(ipa["browser_download_url"]),
            "size": int(ipa["size"]),
            "minOSVersion": MIN_OS_VERSION,
        }
        if build_num:
            entry["buildVersion"] = build_num

        versions.append(entry)

        if len(news) < 5:
            news.append(
                {
                    "title": str(rel.get("name") or f"{app_name} v{version}"),
                    "identifier": f"xpan-leica-release-{tag}",
                    "caption": summarize_caption(str(rel.get("body") or ""), cleaned_notes),
                    "tintColor": TINT_COLOR,
                    "date": date_str,
                    "url": str(rel.get("html_url") or f"{repo_url}/releases/tag/{tag}"),
                    "appID": bundle_id,
                    "notify": len(news) == 0,
                }
            )

    if not versions:
        raise RuntimeError("No published GitHub Releases containing an .ipa asset were found.")

    latest = versions[0]

    app_description = (
        "Native SwiftUI + Metal camera and photo lab for iPhone (iOS 17+) featuring authentic "
        "Leica M9/M3 color science, neural m9_distill GPU pipeline, XPan 65:24 panoramic capture, "
        "Hardware ISP / RAW 1x HDR+ / Process Zero Bayer RAW engines, DSLR Fixed-Exposure "
        "Authentic Lighting, Virtual Aperture with shaped bokeh & sunstars, OIS Homography Night Mode "
        "stacking with on-device AI denoise, Smart Long Exposure, "
        "48MP Ultra Pixel, background burst/processing queue, 253 curated LUTs & looks, the Auri Library with re-editable masters, and 24 Leica & XPan frames.\n\n"
        f"Tip: To download or downgrade to an older version in Feather, tap {app_name} → "
        "scroll to What's New → Version History → long-press any version and tap Download."
    )

    app_entry: dict[str, Any] = {
        "name": app_name,
        "bundleIdentifier": bundle_id,
        "developerName": DEVELOPER_NAME,
        "subtitle": "Leica Color Science, XPan 65:24 & Process Zero RAW Camera",
        "localizedDescription": app_description,
        "iconURL": icon_url,
        "tintColor": TINT_COLOR,
        "category": "photo-video",
        "beta": False,
        "version": latest["version"],
        "versionDate": latest["date"],
        "versionDescription": latest["localizedDescription"],
        "downloadURL": latest["downloadURL"],
        "size": latest["size"],
        "versions": versions,
        "appPermissions": {
            "entitlements": [],
            "privacy": privacy,
        },
    }

    return {
        "name": f"{app_name} Repository",
        "identifier": "com.xpanleica.repo",
        "subtitle": f"Official {app_name} iOS Releases",
        "description": (
            f"Official Feather, AltStore, and SideStore source for {app_name} iOS. "
            "Automatically updated from GitHub Releases for effortless signing and updates."
        ),
        "iconURL": icon_url,
        "website": repo_url,
        "tintColor": TINT_COLOR,
        "featuredApps": [bundle_id],
        "apps": [app_entry],
        "news": news,
    }


def main() -> int:
    output_path = ROOT / "repo.json"
    repo_data = build_repo_json()
    output_path.write_text(
        json.dumps(repo_data, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    latest = repo_data["apps"][0]
    print(
        f"Wrote {output_path} with {len(latest['versions'])} versions "
        f"(latest: v{latest['version']}, {latest['size']} bytes)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
