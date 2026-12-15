# Git Upload, Release & Catalog Guide (`xpan-leica-ios`)

Standard workflow for committing changes, building `.ipa` artifacts, publishing GitHub Releases, and keeping both the **Feather/AltStore release catalog (`repo.json`)** and the **in-app LUT/engine resource catalog** in sync.

---

## 1. Pre-Flight Checklist

Before committing or tagging a release:

1. **Sync `main` first** (GitHub Actions commits `repo.json` after every release):
   ```bash
   git pull --rebase origin main
   ```
2. **Check for untracked resources & scratch files**:
   ```bash
   git status --short
   ```
   - Stage any new binary/data assets under `Sources/XPanLeica/Resources/` (`leica_engine/**`, `luts/**`, `media/**`, `sfx/**`).
   - Do **not** commit scratch review/dissect notes (e.g., `CODE_REVIEW_UNCOMMITTED.md`).
3. **Bump version & build number in `Info.plist`** (required for every release):
   - `CFBundleShortVersionString`: semantic version `X.Y.Z` (e.g., `1.5.4` or `1.6.0`).
   - `CFBundleVersion`: strictly increasing integer build number (e.g., `9` → `10`).
4. **Update description metadata if user-facing features or counts changed**:
   - `README.md` (Highlights, filter/mode counts).
   - `scripts/generate_repo_json.py` (`app_description` string, lines ~215–223) so Feather/AltStore displays the updated summary.

---

## 2. Local Release Build & Bundle Verification

Build the release `.ipa` with `xtool` and verify newly added resources are packaged inside the app bundle:

```bash
VER=$(python3 -c 'import plistlib; print(plistlib.load(open("Info.plist","rb"))["CFBundleShortVersionString"])')
xtool dev build --configuration release --ipa
mkdir -p dist
cp xtool/XPanLeica.ipa "dist/XPan-Leica-iOS-${VER}.ipa"
ls -lh "dist/XPan-Leica-iOS-${VER}.ipa"
```

Verify critical bundled assets are present inside the `.ipa`:

```bash
unzip -l "dist/XPan-Leica-iOS-${VER}.ipa" | grep -E "leica_engine/|luts/catalog\.json" | head -n 40
```

> `dist/` and `*.ipa` are gitignored — never commit `.ipa` binaries to git history.

---

## 3. Standard Git Commit & Push Pattern

Follow the repository's conventional commit style matching `git log`:

- Feature / parity release: `feat(vX.Y.Z): <concise summary>`
- Bug-fix release: `fix(vX.Y.Z): <concise summary>`
- Repo/tooling/docs only: `chore(<scope>): <concise summary>`

```bash
git add Sources/ Info.plist Package.swift README.md scripts/ .github/ UPLOAD.md
git status --short          # double-check no scratch files or stray binaries
git commit -m "feat(v${VER}): <concise summary of changes>"
git push origin main
```

> Pushing to `main` triggers `.github/workflows/build-ios.yml` (`macos-15`) unless only ignored paths (`repo.json`, `README.md`, `UPLOAD.md`, `scripts/**`, `update-feather-repo.yml`) changed.

---

## 4. Standard GitHub Release Pattern

Every GitHub Release must follow these exact conventions so `scripts/generate_repo_json.py` parses it cleanly for Feather, AltStore, and SideStore:

| Field | Required Pattern | Example |
|---|---|---|
| **Tag** | `v<CFBundleShortVersionString>` | `v1.6.0` |
| **Title** | `XPan Leica iOS v<VER> (Build <BUILD>)` | `XPan Leica iOS v1.6.0 (Build 10)` |
| **IPA Asset** | `XPan-Leica-iOS-<VER>.ipa` | `XPan-Leica-iOS-1.6.0.ipa` |
| **Release Notes** | Markdown with `###` section headings | Used to auto-build Feather `news[].caption` |

### Release Notes Template

Write release notes using `###` headings for each headline item (the generator joins `###` headings with ` • ` for the Feather news banner, and extracts `Build N` for `versions[].buildVersion`):

```markdown
## What's New in v1.6.0 (Build 10)

### 1. Headline Feature or Fix
- **Detail**: Concise user-facing explanation.

### 2. Second Headline Item
- **Detail**: Concise user-facing explanation.
```

### Publish Release via GitHub CLI (`gh`)

```bash
VER=$(python3 -c 'import plistlib; print(plistlib.load(open("Info.plist","rb"))["CFBundleShortVersionString"])')
BUILD=$(python3 -c 'import plistlib; print(plistlib.load(open("Info.plist","rb"))["CFBundleVersion"])')

gh release create "v${VER}" \
  "dist/XPan-Leica-iOS-${VER}.ipa" \
  --target main \
  --title "XPan Leica iOS v${VER} (Build ${BUILD})" \
  --notes-file /tmp/release_notes.md
```

*(Optionally pass `--draft` first to preview in GitHub UI, then publish once verified.)*

---

## 5. Catalog Changes

There are **two distinct catalogs** in this repository. Follow the matching procedure whenever either changes.

### A. Feather / AltStore / SideStore Release Catalog (`repo.json`)

- **Source of truth:** Published GitHub Releases containing an `.ipa` asset + `Info.plist` + `xtool.yml`.
- **Automatic update:** Publishing, editing, or deleting a GitHub Release automatically triggers `.github/workflows/update-feather-repo.yml`, which runs `python3 scripts/generate_repo_json.py` and commits:
  ```text
  chore(repo): update Feather repo.json for vX.Y.Z [skip ci]
  ```
- **After publishing a release**, wait ~30 seconds for the workflow to finish, verify it succeeded, and pull the bot commit back into your local branch:
  ```bash
  gh run list --workflow=update-feather-repo.yml --limit 3
  git pull --rebase origin main
  ```
- **Manual regeneration / verification** (if you edited `scripts/generate_repo_json.py` or want to force a refresh without creating a new release):
  ```bash
  gh workflow run update-feather-repo.yml
  # or locally (uses GH_TOKEN / GITHUB_TOKEN if rate-limited):
  GH_TOKEN=$(gh auth token) python3 scripts/generate_repo_json.py
  git diff repo.json
  ```
- **Important rules for `repo.json`:**
  - Never hand-edit `repo.json` for release entries — always let `scripts/generate_repo_json.py` generate it from GitHub Releases so `size`, `downloadURL`, `date`, `versions[]`, and `news[]` stay byte-accurate.
  - Keep older releases published on GitHub so Feather's **Version History** downgrade list stays intact.

### B. In-App Filter / LUT & Engine Resource Catalog

Whenever you add, remove, rename, or replace filters, LUTs, or `leica.apk` engine assets:

1. **Resource directories (`Package.swift`):**
   Ensure files live inside one of the `.copy(...)` directories declared in `Package.swift`:
   - `Sources/XPanLeica/Resources/luts/` (`catalog.json` + PNG 3D LUTs)
   - `Sources/XPanLeica/Resources/leica_engine/` (`.bin`, `.rgb`, `.json`, `.xml`, `cameralook/tone-*.lut`)
   - `Sources/XPanLeica/Resources/media/`
   - `Sources/XPanLeica/Resources/sfx/`
   *(If adding a brand-new top-level resource folder, register it in `Package.swift` `resources: [...]`.)*
2. **Filter metadata & routing:**
   - Update `Sources/XPanLeica/Resources/luts/catalog.json` and check `LutCatalog.swift` parsing/categories.
   - For CameraLook (`cl_*`) changes: keep `CameraLookToneEngine.cluKeyOrder` in `LeicaReferenceAndTone.swift`, `cameralook_tone_params.json`, and `Resources/leica_engine/cameralook/tone-{0..N}.lut` in identical index order.
   - Verify `LeicaFilterPipeline.resolve(for:)` (`ImagePipeline.swift`) and `FilterLibrarySheet.swift` badge/subtitle routing for every new or modified filter key.
3. **Stage binary assets explicitly:**
   - Binary files (`*.lut`, `*.bin`, `*.png`, `*.xml`) are easy to leave untracked. Verify with `git status --short` before committing.
4. **Update catalog counts in docs & Feather catalog:**
   - If the total filter or frame count changes, update `README.md` and `app_description` in `scripts/generate_repo_json.py`.
5. **Verify inside the compiled `.ipa`:**
   - Run the `unzip -l` check from Section 2 to confirm `Bundle.module` actually contains every new catalog file before tagging the release.

---

## 6. End-to-End Quick Reference

```bash
# 1. Sync & inspect
git pull --rebase origin main
git status --short

# 2. Bump Info.plist (CFBundleShortVersionString & CFBundleVersion)

# 3. Build & verify IPA
VER=$(python3 -c 'import plistlib; print(plistlib.load(open("Info.plist","rb"))["CFBundleShortVersionString"])')
BUILD=$(python3 -c 'import plistlib; print(plistlib.load(open("Info.plist","rb"))["CFBundleVersion"])')
xtool dev build --configuration release --ipa
mkdir -p dist && cp xtool/XPanLeica.ipa "dist/XPan-Leica-iOS-${VER}.ipa"
unzip -l "dist/XPan-Leica-iOS-${VER}.ipa" | grep -c "leica_engine/"

# 4. Commit & push code + resources (excluding scratch review files)
git add Sources/ Info.plist Package.swift README.md scripts/ .github/ UPLOAD.md
git commit -m "feat(v${VER}): <summary>"
git push origin main

# 5. Publish GitHub Release (auto-updates repo.json via GitHub Actions)
gh release create "v${VER}" "dist/XPan-Leica-iOS-${VER}.ipa" \
  --target main \
  --title "XPan Leica iOS v${VER} (Build ${BUILD})" \
  --notes-file /tmp/release_notes.md

# 6. Wait for update-feather-repo workflow & pull updated repo.json
gh run watch $(gh run list --workflow=update-feather-repo.yml --limit 1 --json databaseId -q '.[0].databaseId')
git pull --rebase origin main
```
