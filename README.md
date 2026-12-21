# XPan Leica (iOS)

Native SwiftUI + Metal CoreImage + AVFoundation camera and photo lab for iPhone (iOS 17+), built with `xtool`.

## Install & Auto-Update with Feather (AltStore / SideStore)

Add this repository URL in **Feather** (**Sources → `+` → Add Source**) for one-tap downloads, signing, version history, and automatic future updates:

```text
https://raw.githubusercontent.com/HyzacXD/xpan-leica-ios/main/repo.json
```

Or open directly on iPhone (Safari):
- **Feather**: `feather://source/https://raw.githubusercontent.com/HyzacXD/xpan-leica-ios/main/repo.json`
- **AltStore**: `altstore://source?url=https://raw.githubusercontent.com/HyzacXD/xpan-leica-ios/main/repo.json`
- **SideStore**: `sidestore://source?url=https://raw.githubusercontent.com/HyzacXD/xpan-leica-ios/main/repo.json`

`repo.json` is automatically updated by GitHub Actions (`.github/workflows/update-feather-repo.yml`) whenever a new GitHub Release is published.

> **Downloading older versions in Feather:** Open **XPan Leica** inside the source → scroll to **What's New → Version History** → **long-press** any older version row and tap the download arrow.

## Highlights
- **GCam-Style Vertical Portrait UI** with Dynamic Island clearance, floating EV slider, tap-to-focus, tap-and-hold **AE/AF LOCK**, and always-on continuous **AF-C**.
- **Forced Physical Telephoto & Manual Macro**: Direct physical lens locking for Ultra-Wide (`0.5×`), Wide (`1×` / `2×`), Telephoto (`3× 77mm` / `5× 120mm`), plus a dedicated manual **Macro** button (zero unwanted auto-macro).
- **Hardware Buttons**: Volume up or down takes a photo (hold for burst). Camera Control (iOS 18+), the Action button and Shortcuts can open the app.
- **Curved Semicircle Arc Zoom Wheel**: Swipe up on the lens bar and slide along the curved arc for continuous focal-length scrubbing with haptic optical detents.
- **Virtual Aperture** (Photo mode): f-stop ruler with haptic stops, depth-aware shaped bokeh and sunstars, with LiDAR-measured distances on Pro iPhones.
- **253 Filters & 3D LUTs** with grouped sections and pinned **★ Favorites** (Camera + Auri Lab):
  - **LUNA.4I Neural AI Suite** (`LUNA Cinema`, `LUNA Vibrant`, `LUNA Real Color` — trained 6→24→16→3 residual MLPs + adaptive 17³ 3D LUT)
  - **Leica Looks & Legendary M** (Leica Authentic/Vibrant/Classic/Chrome/Brass/Teal/B&W, Leica Color V3, Leica M9 CCD LUTs, Toning B&W)
  - **Camera Looks** (Hasselblad Blue / Blue II, Kodak Portra 160, Sigma BF, Ricoh GR III, Fuji CC/NC/NN/C200, Kodak 5207/5219/Slide 64, Canon G12/G7X II, Lumix S9)
  - **XPan & Analog Film Halation** (Natural, XPan Chrome, Golden Hour, Portra 400, Ektar 100, Velvia 50, Tri-X 400, CineStill 800T) + Film, Cinematic, Standard, Portrait, Studio Lighting, AI Scenes, Log/Pro, and custom `.cube` import.
- **Auri Library & Auri Lab**: every shot keeps an ungraded master with an editable recipe (looks, light, exposure, aperture, crop and frame); configurable storage limit.
- **Computational Capture Modes**: Normal (`LUNA.4I`), Fast ZSL, Multi-Frame `HQ`, `HQ RAW` (DNG), `UP` (Ultra Pixel), `LUNA Night` (linear multi-frame merge + on-device AI denoise with adjustable amount), `Long Exposure` (mean + light-trail), `Double Exposure`, `Live Art`, gyro-guided `XPAN Panorama` (65:24), and mechanical wind-up `Self-Timer`.
- **24 Leica, Hasselblad, XPan, 35mm Film & Polaroid Frames** with authentic Leica red-dot badge and EXIF metadata preservation.
- **Vertically Formatted Cutscenes**: Portrait-native Launch Intro, interactive 5-slide Feature Tour, Film Develop choreography, HQ grid, and LUNA Night starfield dial.

## Build `.ipa` Locally with `xtool`

```bash
python3 scripts/package_ipa.py
```

Output is written to `dist/`. Sideload via SideStore, AltStore, Sideloadly, or TrollStore, or run `xtool dev` with an iPhone connected over USB.
