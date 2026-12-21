# XPan Leica (iOS) — Processing Modes, Color Order & Filter Pipelines

Complete technical reference of every capture/processing mode, RAW development engine, grading stage order (including exactly where **Leica Authentic**, **Leica Vibrant**, and **Authentic Lighting** run relative to filters), and the pipeline routing for all **251 built-in filters** (plus custom `.cube` LUTs and saved recipes).

---

## 1. End-to-End Architecture Overview

Every capture mode produces a base frame (single ISP JPEG, 16-bit developed RAW `CIImage`, merged multi-frame buffer, Night stack, Long Exposure stack, or Double Exposure blend) and hands it to `ImagePipeline` (`Sources/XPanLeica/ImagePipeline.swift`), which runs in a **16-bit half-float (`RGBAh`) GPU `CIContext`**.

```mermaid
flowchart TD
    A["Sensor Capture Mode\n(Normal / Fast / Burst / HQ / HQ RAW / UP / Night / Long Exp / Double Exp)"] --> B["Optional Pre-Grading Stage\n(CIRAWFilter 16-bit develop / Homography Multi-Frame Merge /\nLunaNightAccumulator / LongExposureAccumulator / DoubleExp Blend)"]
    B --> C["Aspect Crop (cropToBody)\nXPAN 65:24 long-edge · 4:3 · 3:2 · 16:9 · 1:1\n(Night & Long Exp crop before accumulation)"]
    C --> D["ImagePipeline.applyGrading\nStage 0: Quality80 Head\nStage 1: Primary Filter (1 of 21 pipelines)\nStage 2: Global Leica Style (AUTH / VIB)\nStage 2B: Authentic Lighting (DSLR De-HDR + Person Mask)\nStage 2C: NightHighlights.shoulder (max once)\nStage 2D: LeicaDynamicRange (Night stacks only)\nStage 3: 2D Tone × Color Palette\nStage 4: Pro Manual Color Adjustments (PaletteValues)\nStage 5: Halation / Bloom / Sharpen + Single MadridShader Finish"]
    D --> E["Optional Corner Badge (LUNA.) & Frame Watermark (24 styles)"]
    E --> F["JPEG Export (0.97 quality) + EXIF + Optional DNG Pairing -> Photos"]
```

### Live Viewfinder vs. Full-Resolution Capture vs. Auri Lab

| Path | `isPreview` | Working Input | Key Differences |
| :--- | :---: | :--- | :--- |
| **Live 60fps Viewfinder** (`CameraEngine.captureOutput`) | `true` | NV12 video buffer rendered off-main-thread to `CAMetalLayer` | Skips Stage 0 `Quality80`, Stage 2C `NightHighlights.shoulder`, Stage 2D `LeicaDynamicRange`, full-res `.bin` shading/IPE, Halation, Bloom, Sharpen, and Madrid grain. Uses fast preview proxies for `Leica Authentic`/`Vibrant` (`cv_bixi_*` + `LeicaDaylight`), `Leica Color V3` (PNG LUT), and async-refreshed `m9_distill` grids (~4.5 Hz). |
| **Full-Resolution Capture** (`renderFull` / `renderFullCI`) | `false` | Full-res ISP JPEG, 16-bit `CIRAWFilter` `CIImage`, or merged stack | Runs the complete multi-stage Metal + MPSGraph + Vision + CoreImage pipeline at full resolution. |
| **Auri Lab** (`PhotoLabView`) | `false` | Ungraded master image (1080px downscale for Lab preview, full-res for export) | Runs `ImagePipeline.shared.renderFull(...)` (`isPreview: false`) for both preview and export, so Lab previews match the full-res science 1:1. |

> **Fast pass-through optimization:** When `filterKey == "original"`, `leicaStyle == .off`, `authenticLighting == false`, `palette.isNeutral`, `adjust.isZero`, and `!isNightStack`, `applyGrading` returns the input `CIImage` untouched with zero processing overhead.

---

## 2. Capture & Processing Modes

All camera modes are defined in `CaptureMode` (`AppModels.swift`) and dispatched by `CameraEngine.triggerCapture` (`CameraEngine.swift`).

### 2.1 Single-Shot Modes (`Normal`, `Fast`, `Hold-to-Burst`)

| Mode | Capture Engine (`NormalAlgo`) | Hardware Priority | Queue Behavior | Output & DNG Behavior |
| :--- | :--- | :--- | :--- | :--- |
| **Normal** | User-selected: **Hardware ISP**, **RAW 1× HDR+**, or **Process Zero (RAW)** | `.quality` | Serial background FIFO queue (max depth: 8 with RAW, 14 without) | Plays Film Develop or Curtain Shutter FX. Saves optional ungraded original if `Keep Full-Frame Original` is enabled. Attaches DNG only if `Save RAW (DNG)` is ON (Process Zero included). |
| **Fast** (More menu) | Forced **Hardware ISP** (ignores `normalAlgo`) | `.speed` (ZSL) | Background FIFO queue (max depth 14) | Disables Film Develop cutscene; uses instant shutter blink. |
| **Hold-to-Burst** (hold shutter > 0.36s in `Normal` or `Fast`) | `Fast` -> ISP; `Normal` -> `normalAlgo` | `.speed` | Fires every 280 ms (ISP) or 420 ms (RAW) up to queue cap (8 RAW / 14 ISP) | Disables Film Develop overlay; fast subtle shutter blink. |

#### The 3 Capture Engines (`NormalAlgo`) & 3 `CIRAWFilter` Development Styles

When `Normal` uses `RAW 1× HDR+` or `Process Zero` (or `HQ RAW` / `Night` captures Bayer RAW), `ImagePipeline.developRawDng` develops the DNG into a 16-bit float `CIImage` via Apple's `CIRAWFilter` (if the active lens does not expose RAW—for example during digital zoom—it falls back gracefully to Hardware ISP):

| Engine / Style | Source Capture | `CIRAWFilter` Configuration | Post-Demosaic Polish |
| :--- | :--- | :--- | :--- |
| **Hardware ISP** (`hardwareIsp`) | Native Apple Photonic Engine / Deep Fusion JPEG | *(Not used)* | Passes directly into `renderFull` with zero redundant NR. |
| **RAW 1× HDR+** (`rawHdr`, also used by **HQ RAW**) | Bayer RAW or Apple ProRAW DNG | `boost=0.78`, `boostShadow=0.58`, `shadowBias=0.14`, `EDR=0.85`, `localToneMap=0.42`, ISO-aware luma NR (`0.06..0.32`), chroma NR `0.45`, `sharpness=0.24`, `detail=0.30`, `contrast=0.12`, `moire=0.25`, gamut mapping ON, lens correction ON | Subtle 16-bit `CIHighlightShadowAdjust` (`shadow=0.18`, `highlight=0.86`). |
| **Process Zero (RAW)** (`processZero`) | **Bayer RAW preferred** (`preferBayerOnly: true`) | All boosts, EDR, local tone-mapping, luma NR, sharpening, detail, contrast, moiré, and despeckle set to **`0.0`**. Tiny chroma NR floor (`0.10`) only to suppress Bayer color confetti while preserving 100% organic luminance grain. | Gentle analog highlight shoulder `CIToneCurve` (`(0,0), (0.25,0.245), (0.50,0.51), (0.78,0.79), (1.0,0.99)`). Exports JPEG by default; attaches DNG only when `Save RAW (DNG)` is ON. |
| **Night RAW** (`nightRaw`, internal to **Night Mode**) | **Strict Bayer RAW only** (`bayerOnlyNoProRaw: true`) | All boosts, local tone-map, sharpening, detail, contrast, luma NR, and **gamut mapping** disabled (`0.0` / `false`). Tiny chroma NR floor (`0.15`). | Pure linear sensor photons fed straight into `LunaNightAccumulator`. |

---

### 2.2 Multi-Frame Computational Modes (`HQ` Tab)

Tapping **HQ** in the bottom bar opens the top switcher for **HQ**, **HQ RAW**, and **ULTRA PIXEL**. All three fire a tight AE/AF/AWB-locked pipelined burst (`captureRapidBurstData`), where each next frame triggers immediately on `didCapturePhotoFor` (exposure completion) rather than waiting for encoding.

| Sub-Mode | Frame Count | Capture Format & Priority | Resolution / Scale | Queue Mode | Merge Engine |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **HQ** (`Multi-Frame`) | **4 frames** (Photo) / **5 frames** (XPAN) | sRGB JPEG (`.speed` ZSL) | Native sensor (`1.0×`, up to 8064px) | Background FIFO queue (viewfinder unlocks immediately after burst) | `mergeMultiFrameCI` (8-bit sRGB linearized per strip) |
| **HQ RAW** (`16-bit DNG`) | **3 frames** | Bayer RAW preferred / ProRAW fallback (`.balanced`) | Native sensor (`1.0×`) | Background FIFO queue; attaches Frame 0 DNG | Each DNG developed with `developRawDng(.rawHdr)`, then fused via `mergeMultiFrameCI(..., isLinearInput: true)` in **unclamped float32 linear `RGBAf`** |
| **ULTRA PIXEL (`UP`)** | **4 frames** (48MP Pro sensors) / **6 frames** (12MP sensors) | Native 48MP Quad-Bayer (`.balanced`, `useMaxResolution: true`) or 12MP (`.speed`) | Native 48MP (`1.0×`, up to 8064px) **or** `2.0×` sub-pixel shift-and-add on 12MP (`SubPixelSuperResEngine`, up to 8064px) | **Synchronous** (`isCapturing = true`, refuses start if background queue is non-empty so 48MP buffers never overlap in RAM) | `mergeMultiFrameCI` with file-backed `mmap` (`PROT_READ`) for >64 MB outputs to avoid Jetsam dirty-heap spikes |

#### How `mergeMultiFrameCI` Works (Shared by HQ, HQ RAW & Ultra Pixel)
1. **Anchor Selection:** Scores sharpness of every frame; picks **Frame 0** (exact shutter click) unless it is <78% as sharp as the sharpest frame. Rejects heavily motion-blurred frames (<65% of sharpest).
2. **Photometrically Verified 3×3 Homography Alignment:** Computes a single shared perceptual EV lift proxy from the anchor, evaluates `VNHomographicImageRegistrationRequest` (both forward `M` and inverse `M⁻¹`) plus pure translation (`VNTranslationalImageRegistrationRequest`), scores candidates using unclamped edge-weighted MAD, enforces ISO-scaled robust MAD + global/edge inlier gates (`>=72%` inliers, `>=68%` edge inliers), and polishes with **1:1 full-res sub-pixel refinement** (`1.0 -> 0.5 -> 0.25 px` on a 384px center crop).
3. **Inter-Frame Exposure Equalization:** Matches each frame's linear mean luma to the anchor (clamped to `[0.84, 1.20]`).
4. **Strip-Streamed Anti-Ghosting Fusion:** Streams 64–512 row horizontal strips (`RGBAf` linear for HQ RAW, linearized `RGBA8` for JPEG), computing full **3×3 (9-tap) RGB patch deltas** + **full-RGB local edge gradients** with a sharp **Tukey biweight cutoff** (`hard 0` past `1.30 × thr`) so moving subjects never ghost.
5. **Output & Detail Polish:** Applies C1-smooth `tanh` highlight rolloff past `0.85` on linear RAW stacks, builds a ≤4096px ungraded master for Auri Lab, adds subtle `CISharpenLuminance` (`0.18` for HQ, `0.22` after shift-and-add, `0.34` for the resampling fallback), and hands off to `ImagePipeline.renderFullCI`.

#### 2× Sub-Pixel Shift-and-Add (12MP Ultra Pixel)
`mergeMultiFrameCI` solves each frame's alignment as a matrix (`computeHomographyMatrix`) and `SubPixelSuperResEngine` reads the frame's untouched native pixels: every output pixel gathers the 3×3 native pixels around its true position, weighted by an edge-following Gaussian (σ `0.27` px base, stretched along edges), frame sharpness and a 3×3 motion check. Where only the anchor contributed (movement), a clamped cubic upscale of the anchor takes over. It runs in 256-row strips in linear light. If Metal, disk or alignment fails, the resampling merge above runs instead. Tests: `scripts/superres/run_tests.sh`.

#### Auri Library
Every capture mode also stores its **ungraded** master plus an editable recipe in `Application Support/AuriLibrary` (`AuriLibraryStore`). RAW 1× HDR+ and Process Zero store a 10-bit HEIC of the RAW development, not Apple's JPEG. Lab exposure (±2 EV) is applied in linear light before the look. The storage limit (default 3 GB) removes the oldest photos that are not favorites. Tests: `scripts/library/run_tests.sh`.

---

### 2.3 Night Mode (`LUNA Night`)

Selectable durations in the top status strip: **`3s` / `5s` (default) / `8s` / `10s`** (tap shutter early to finish early).

1. **Scene & Exposure Setup (`engageSlowShutterForNight`):**
   - **Bright/Daylight scenes:** Locks converged AE/AF/AWB cleanly without forcing slow shutter; captures a fast **4-frame** clean merge.
   - **Dark/Dim scenes:** Uncaps frame duration and awaits `setExposureModeCustom` with zoom-aware OIS handheld caps so shots stay sharp:
     - **Handheld Wide / UW (<2×):** max `1/10s` (100 ms), ISO up to `3200`
     - **Handheld 2×–4.5×:** max `1/15s` (67 ms)
     - **Handheld 4.5×+ Tele:** max `1/25s` (40 ms)
     - **Tripod steady (gyro detected):** max `0.50s`, ISO capped at `1600`
   - Scales target frame count by duration (`3s -> 6f`, `5s -> 9f`, `8s -> 12f`, `10s -> 14f`).
   - Uses **16-bit Bayer RAW (`.nightRaw`)** automatically when on a `1.0×` native lens with flash off; otherwise uses OIS sRGB JPEG stills.
   - Rejects any burst frame whose `exposure × ISO` product drifts >12% from Frame 0.
2. **Highlight Anchor Bracket (-2 EV):** In dark scenes, captures 1 short-exposure JPEG (`0.25×` shutter, zoom-capped) to recover bright streetlights and neon signs (`>0.72` linear).
3. **Immediate Hardware Reset:** Awaits `restoreCameraAfterSpecialCaptureAsync(forceUnlockExposure: true)` before releasing the viewfinder, then queues the stack to the background FIFO worker.
4. **Stacking & Local-Bilateral Tone-Mapping (`LunaNightAccumulator`):**
   - Canvas capped to ≤6.5 MP (or ≤3.0 MP if low-storage disk spill fallback is triggered); file-backed `MmapFloatBuffer` planes keep heap RAM minimal.
   - Shared-EV homography + sub-pixel alignment (skipped on tripod), blur rejection (`q < 0.68`, weight `q⁴`), **per-band rolling-shutter 50/60 Hz flicker equalization**, Immerkær noise-sigma estimation, and **4×4 block-guide + per-pixel motion weighting** (`fw / (1 + d⁴)`).
   - **AI denoise runs first in `finalize()`** (`IroNightNeuralDenoiser`, Settings → *Night AI Denoise*, default on at 85): a 12-layer CNN cleans the merged stack while it is still **linear Float32**, before black point, white balance, tone mapping and 8-bit output. The accumulator weight plane tells it how many frames each pixel really received, so motion areas are cleaned harder. If the GPU network is unavailable or its output fails a sanity check, the stack is left untouched and the classic `IroSotaDenoiser` does the work after tone mapping, as in v1.8.0. When the AI pass succeeds, `IroSotaDenoiser` runs its dark-corner colour correction only (`castCorrectionOnly`).
   - `finalize()` then performs per-channel black-point subtraction (eliminates purple shadow cast), adaptive night exposure lift, 25% grey-world WB pull, **1/8-scale local-bilateral illumination base layer** (lifts shadows up to 8× without halos), `0.80` `tanh` highlight knee, deep-black chroma desaturation, and subtle cinematic S-curve.
5. **Post-Stack Grading:** Passes to `ImagePipeline.renderFull` with `isNightStack = true` (which enables **Stage 0 `QualityPass.finish`** with spatial detail recovery, **Stage 2C `NightHighlights.shoulder`**, and **Stage 2D `LeicaDynamicRange`** paired against the pre-grade reference).

---

### 2.4 Long Exposure (`Ambilight` — 6 Sub-Modes)

Streams portrait-locked video frames (10 Hz throttle, max 600 frames, capped at 60 s for `BULB`), rotates to gravity orientation, crops to `CaptureBody`, and accumulates in linear light inside `LongExposureAccumulator` using parameters loaded from `Resources/leica_engine/ambilight_parameter.xml`. Selectable durations: **`BULB` (0 = manual stop) / `2s` / `4s` / `8s` / `15s` / `30s`**.

| Mode | XML Engine | Exposure Rules (`engageSmoothShutterForLongExp`) | Max Resolution (XML) | Default Duration | Handheld Stabilization | Accumulation Algorithm |
| :--- | :---: | :--- | :---: | :---: | :--- | :--- |
| **NEON** (`Neon Trails`) | `0` | EV `-1.5`, shutter `1/20s` (50 ms), auto-derived ISO | `2006 × 1504` | `2s` | Translation (cached + Vision) | Linear mean + Float16 RGB **peak-hold trails** blended by `smoothstep(0.05, 0.22, peakY - meanY)` |
| **SILKY** (`Silky Water`) | `1` | **AE Auto** (EV `0`, `continuousAutoExposure`, unlocked shutter/ISO) | `3008 × 2256` | `2s` | Translation | **Pure linear temporal mean** (no peak buffers) |
| **LIGHT** (`Light Painting`) | `2` | Fixed **ISO 50**, shutter `1/3s` (333 ms) | `4012 × 3008` | `BULB` (0) | Translation | Linear mean + **zero-decay peak-hold** (`smoothstep(0.03, 0.08, peakY - meanY)`) |
| **STARS** (`Star Trails`) | `3` | **ISO 800**, exposure-derived shutter bounded by sensor `[minD, maxD]` | `4012 × 3008` | `30s` | **3×3 Vision Homography** | **Sky-masked peak-hold** combining delta + sky luma weights |
| **CROWD** (`Moving Crowd`) | `4` | **ISO 800** (or lower if daylight hits `minD`), exposure-derived shutter | `2006 × 1504` | `2s` | Translation | **64×64 block inlier Welford σ motion mask** blends crisp EMA-trimmed static architecture with silky temporal-mean crowd blur |
| **SKY** (`Starry Sky`) | `5` *(uses XML 3)* | **ISO 800**, exposure-derived shutter bounded by sensor `[minD, maxD]` | `4012 × 3008` | `2s` | **3×3 Vision Homography** | Aligned low-noise linear mean stack + `0.45×` pinpoint star peak preservation |

All 6 modes finish in `LongExposureAccumulator.render()` with per-mode XML RGB gains (`pp_param_6/7/8`, e.g., `1.2 / 1.1 / 0.9` or `1.1 / 1.1 / 0.9` for Silky Water) + soft `0.86` `tanh` highlight rolloff, and then run through the full `ImagePipeline.renderFull` color grading and framing chain.

---

### 2.5 Double Exposure (`DOUBLE EXP`)

1. **Shot 1:** Captures a single `.quality` JPEG, locks `doubleExpFirstOrientation`, and displays Shot 1 as a 48% translucent viewfinder ghost overlay (orientation-mapped so landscape Shot 1 aligns 1:1 on the portrait screen).
2. **Shot 2:** Captures a second `.quality` JPEG locked to Shot 1's orientation.
3. **Linear Blend (`blendDoubleExposure`):** Normalizes both frames to upright aspect-fill, converts sRGB -> linear (`pow(x, 2.2)`), blends `(lin1 + lin2) * 0.5 * 1.3` (`GAIN = 1.3`), converts back to sRGB, and sends the blended master through `ImagePipeline.renderFull` (with active crop, filter, Leica Style, Authentic Lighting, and frame).

---

### 2.6 Aspect Crops, EXIF & RAW Pairing

- **Long-Edge Aspect Crop (`cropToBody`):** Always orients non-square crops along the captured frame's long edge (`XPAN 65:24` in landscape or `24:65` in portrait matching the vertical viewfinder strip, `4:3`, `3:2`, `16:9`, and `1:1`).
- **EXIF & HDR Gainmap Hygiene:** Re-encodes upright (`orientation = 1`, JPEG quality `0.97`), strips stale Apple MakerNote gainmap headroom keys (`33` & `48`) so iOS Photos EDR never overlays a 90°-rotated ghost gainmap, and preserves full camera EXIF.
- **PhotoKit DNG Pairing:** Pairs RAW DNG as `.alternatePhoto` only when `canPairRaw` is true (non-XPAN, no auto-frame), orientations match, and oriented dimensions match within ±4 px (re-orienting the paired JPEG back to raw sensor layout when needed); otherwise saves JPEG and DNG cleanly as separate Photos assets.

---

## 3. Exact Grading Order: Where Leica Authentic, Leica Vibrant & Authentic Lighting Run

### Short Answer

> - **Top-Bar `LEICA` Global Toggle (`AUTH` / `VIB`):** Runs in **Stage 2 — AFTER the Primary Filter (Stage 1)**, at `0.90` strength.
>   - **Anti-Double-Stack Guard:** If your Primary Filter is already one of the **7 core Leica style filters** (`Leica M9 Legendary`, `Leica M9 Vibrant`, `Leica M3 Monopan`, `Leica Authentic`, `Leica Vibrant`, `Leica CV Day`, `Leica CV Night`), Stage 2 is **automatically skipped** so Leica Authentic/Vibrant is never double-applied!
> - **`Leica Authentic` / `Leica Vibrant` selected in the Filter Library:** Runs in **Stage 1 (as the Primary Filter)** at your Filter Strength slider value, and sets `ranLeicaStyleCore = true` so Stage 2 is skipped.
> - **Top-Bar `LIGHT` Toggle (`Authentic Lighting`):** Runs in **Stage 2B — AFTER both the Primary Filter (Stage 1) and Global Leica Style (Stage 2)**.

---

### Complete Stage-by-Stage Order Inside `ImagePipeline.applyGrading`

Before Stage 0, if a **Saved Custom Recipe (`SavedPreset`)** is selected, `applyGrading` unpacks its `baseFilterKey`, multiplies `effectiveStrength = sp.filterStrength * params.filterStrength`, and uses the recipe's saved `leicaStyle`, `palette`, and `adjust` *only if* the live UI controls are currently at their defaults (`.off` / neutral / zero). Effective color intensity is computed as:
- `scaledStrength = clamp(effectiveStrength * effectivePalette.colorCharacter, 0.0, 1.8)`
- `unitStrength = min(1.0, scaledStrength)`

| Stage | Name | Preview (`60fps`) | Full-Res / Lab | Exact Behavior & Conditions |
| :---: | :--- | :---: | :---: | :--- |
| **0** | **`Quality80` Head** | Skipped | Runs (except `logProfile`, `customUserCube`) | **Night stacks:** `QualityPass.finish` (`ChromaPass` Co/Cg denoise + Y-gated `LowLightPass` edge-preserving bilateral denoise + `SpatialPass.detail` unsharp micro-detail recovery).<br>**Other captures with `iso >= 360` or dim/dark:** `ChromaPass + LowLightPass`.<br>*Snapshots `preGradeRef` right after Stage 0 for Stage 2D.* |
| **1** | **Primary Filter** | Runs | Runs | Routes the active filter through **1 of 21 `LeicaFilterPipeline` paths** (see §4) when `scaledStrength > 0.002`. Sets flags: `ranLeicaStyleCore`, `ranPersonMask`, `ranNightShoulder`. |
| **2** | **Global Leica Style (`AUTH` / `VIB`)** | Runs (proxy) | Runs (full engine) | **Runs AFTER Stage 1** at `strength = 0.90` if `effectiveLeicaStyle` is `.authentic` or `.vibrant` **AND** `!ranLeicaStyleCore`. Uses `applyAuthenticLeicaApkLook` (details below). |
| **2B** | **Authentic Lighting (`LIGHT` toggle)** | Runs (DSLR shader + Vision mask) | Runs (DSLR shader + M9.bin + Vision mask) | **Runs AFTER Stage 1 & Stage 2** when `params.authenticLighting == true`:<br>1. `DslrAuthenticLightingEngine` (`dslr_authentic_lighting` Metal kernel: linear-light cosine⁴ optical falloff, fixed-exposure de-HDR S-curve, subtractive shadow color density, subtle cool-shadow/warm-highlight split-tone).<br>2. *(Full-res only)* `LeicaParamsShadingEngine` (`.m9`, `"common"`, LUT `0.14`, shading `0.45`).<br>3. `LeicaQuality80Engine.applyPersonMaskedFinish` (Vision person segmentation: `subjectLightLift: 0.03`, `skinProtectStrength: 0.28`) — **skipped** if Stage 1 (`portraitLeica`) already ran person masking! |
| **2C** | **`NightHighlights.shoulder`** | Skipped | Runs (max once) | Triggers on dark scenes (`p50 < 0.30`, or forced by `hdr_flower` in Stage 1). Softly compresses highlights above `0.72` via `0.72 + 0.28u / (1 + 0.32u)`. Skipped for `logProfile`, `customUserCube`, and non-Night `original`. |
| **2D** | **`LeicaDynamicRange`** | Skipped | Night stacks only | Runs at `strength = 0.85` on `isNightStack` (except `logProfile`), paired against `preGradeRef` from Stage 0 for shadow depth around `yH = 0.14` and highlight recovery above `0.65`. |
| **3** | **2D Tone × Color Palette** | Runs | Runs | Applies `CIGammaAdjust` (`power = 2^(-0.5 * toneNorm)`) and `CIVibrance` (`amount = colorNorm * 0.65`). Note: `palette.color` also scales `colorCharacter` (`0.2..1.8`) in Stage 1! |
| **4** | **Pro Manual Color Adjustments** | Runs | Runs | Exact `leica.apk` `PaletteValues.pixel` Metal kernel for `contrast`, `saturation`, `temperature`, and `tint`. |
| **5** | **FilmFx & Unified `MadridShader` Finish** | Vignette only | Halation, Soft Glow, Sharpen, Vignette & Grain | *(Full-res only)*:<br>1. **Dual-radius colored Halation** (Screen blend) if `defaultHalo + halationBoost > 0.01`.<br>2. **Soft Glow (`CIBloom`)** if `defaultSoftGlow > 0.01`.<br>3. **Luminance Sharpen (`CISharpenLuminance`)** if `xpan.sh + sharpness > 0.01`.<br>*(Preview + Full-res)*:<br>4. **Single Unified `MadridShader` (`frag_madrid.c`)** density vignette + *(full-res only)* 6-tap hash grain. |

### Inside `applyAuthenticLeicaApkLook` (Used by Both Global `AUTH`/`VIB` and Filter `leica_authentic`/`leica_vibrant`)

| Mode | Live 60fps Preview (`isPreview == true`) | Full-Resolution Capture / Photo Lab (`isPreview == false`) |
| :--- | :--- | :--- |
| **Leica Authentic** | 1. `cv_bixi_common.png` (or `cv_bixi_night.png` in low light) 33³ LUT @ `1.00 × s`<br>2. `LeicaDaylight` (Authentic) Metal kernel @ `0.45 × s` | 1. `FilmInput` Metal kernel (5×5 + 9×9 joint-bilateral, white-point, center micro-light, ISO gamma, skin-safe WB) @ `0.85 × s`<br>2. `B43Tone` 17³ delta LUT (`b43tone_lut17.bin`) @ `0.85 × s`<br>3. `LeicaDaylight` (Authentic) @ `0.78 × s`<br>4. `LeicaParamsShadingEngine` (`m9.bin`, `"common"`/`"night"`, LUT `0.25 × s`, shading `0.55 × s`)<br>5. `LeicaIpeAeEngine` (`gamma152` + `cc15` + `ae_m9`) @ `0.22 × s` |
| **Leica Vibrant** | 1. `cv_bixi_common.png` / `cv_bixi_night.png` 33³ LUT @ `0.55 × s`<br>2. `LeicaDaylight` (Vibrant) @ `0.55 × s`<br>3. `PreviewTone.lmLook(mode: 3)` @ `0.35 × s` | 1. `FilmInput` Metal kernel @ `0.85 × s`<br>2. `B43Tone` 17³ delta LUT @ `0.65 × s`<br>3. `LeicaDaylight` (Vibrant) @ `0.85 × s`<br>4. `LeicaParamsShadingEngine` (`m9.bin`, `"common"`/`"night"`, LUT `0.18 × s`, shading `0.35 × s`)<br>5. `LeicaIpeAeEngine` (`gamma152` + `cc15` + `ae_m9`) @ `0.22 × s` |

### Anti-Double-Stacking Rules (Vignette, Grain & Person Mask)

- **Vignette (`effVig`):** Computed ONCE in Stage 5 via `max(neuralVig, catalogVig, styleVig, authLightVig) + vignetteBoost/100`:
  - `neuralVig`: `0.72` (M9 Legendary, M3 Monopan), `0.42` (M9 Vibrant)
  - `styleVig`: `0.62` (Global Authentic), `0.24` (Global Vibrant) *(Note: still enters `max()` even if Stage 2 color pass was skipped by `ranLeicaStyleCore`)*
  - `authLightVig`: `0.0` (Authentic Lighting already applies linear-light cosine⁴ optical falloff in Stage 2B)
  - `catalogVig`: `0.0` for `cameraLookCLU1` (`cl_*` already renders its own `ToneMath.film` vignette), otherwise `entry.defaultVignette * strength * 1.4`
- **Grain (`effGrain`):** Computed ONCE in Stage 5 via `max(neuralGrain, catalogGrain) + grainBoost/100`:
  - `neuralGrain`: `0.26` (M9 Legendary & M9 Vibrant), `0.0` (M3 Monopan — `M3Mono` already renders bilinear 1400 px silver-halide grain)
  - `catalogGrain`: `0.0` for all `cl_*` Camera Looks (`ToneMath.film` already renders 3-band film grain), otherwise `entry.defaultGrain * strength`
- **Vision Person Mask:** Runs at most once — if Stage 1 (`portraitLeica`) ran it, Stage 2B (`Authentic Lighting`) skips its person mask (`skipPersonMask: true`).

---

## 4. All 251 Filters Mapped to Their Exact Pipelines

Every entry in `Resources/luts/catalog.json` (251 built-in looks) plus user `.cube` imports and saved recipes is routed by `LeicaFilterPipeline.resolve(for:isLowLight:)` (`ImagePipeline.swift`).

### 4.1 Master Pipeline Summary Table

| # | Pipeline (`LeicaFilterPipeline`) | Count | Badge | Sets `ranLeicaStyleCore`? | Stage 0 / 2C? | Preview Path (`60fps`) | Full-Res Capture / Lab Path |
| :-: | :--- | :-: | :---: | :---: | :---: | :--- | :--- |
| 1 | `.original` | 1 | — | No | Stage 0 yes (if graded); Stage 2C Night-only | Pass-through | Pass-through |
| 2 | `.m9Legendary` | 1 | `M9` | **Yes** | Yes | Cached `m9_distill` MPSGraph + `B43Tone` + `LeicaDaylight` (Auth) | `FilmInput` -> `m9_distill` MPSGraph (aspect-fit two-stage Resize + Metal affine/residual) -> `B43Tone` -> `LeicaDaylight` (Auth) -> `M9ReferenceTone` (LCT1, `0.55`) -> `LeicaParams` (`m9.bin`, LUT `0.28`, shade `0.72`) |
| 3 | `.m9Vibrant` | 1 | `M9` | **Yes** | Yes | Cached `m9_distill` + `B43Tone` + `LeicaDaylight` (Vib) + `PreviewLmLook(3)` | `FilmInput` -> `m9_distill` MPSGraph -> `B43Tone` -> `LeicaDaylight` (Vib) -> `M9ReferenceTone` (LCT1, `0.42`) -> `LeicaParams` (`m9.bin`, LUT `0.28`, shade `0.72`) |
| 4 | `.m3Monopan` | 1 | `M3` | **Yes** | Yes | `LeicaParams` (`m3.bin` LUT only) -> `M3Mono` (`grainScale: 0.55`) | `FilmInput` -> `LeicaParams` (`m3.bin` LUT + shading) -> `M3Mono.convert` (`0.54R+0.40G+0.06B`, 256-step S-curve, 1400 px bilinear silver grain) |
| 5 | `.leicaAuthentic` | 1 | `LEICA` | **Yes** | Yes | `cv_bixi_*` LUT + `LeicaDaylight` (Auth) | `FilmInput` -> `B43Tone` -> `LeicaDaylight` (Auth) -> `LeicaParams` (`m9.bin` `0.25/0.55`) -> `IPE/AE` (`0.22`) |
| 6 | `.leicaVibrant` | 1 | `LEICA` | **Yes** | Yes | `cv_bixi_*` LUT + `LeicaDaylight` (Vib) + `PreviewLmLook(3)` | `FilmInput` -> `B43Tone` -> `LeicaDaylight` (Vib) -> `LeicaParams` (`m9.bin` `0.18/0.35`) -> `IPE/AE` (`0.22`) |
| 7 | `.leicaCvBixi` | 2 | `LEICA` | **Yes** | Yes | 33³ PNG Cube + `LeicaDaylight` (Auth, `0.45`) | 33³ PNG Cube -> `LeicaDaylight` (Auth, `0.45`) -> `LeicaParams` (`m9.bin`, `"common"`/`"night"`, `0.25/0.55`) -> `IPE/AE` (`0.22`) |
| 8 | `.leicaColorM9Bin` | 6 | `LEICA` | No | Yes | 33³ PNG Cube | 33³ PNG Cube -> `LeicaParams` (`m9.bin`, `"common"`/`"night"`, LUT `0.18`, shade `0.35`) |
| 9 | `.leicaM9CCD` | 6 | `M9` | No | Yes | 33³ PNG Cube (`m9_ccd_*.png`) | 33³ PNG Cube (`m9_ccd_*.png`) + Stage 5 Madrid only (no FilmInput/B43/bin stacking) |
| 10 | `.leicaColorV3(0..4)` | 5 | `V3` | No | Yes | 33³ PNG Cube (`lv3_1..5.png`) | `SceneColorTransferAndReferenceEngine` (`leica-color-v3.rgb` + `scene-transfer.bin` LCT1 adaptive 33³ LUT for forced profile `0..4`) |
| 11 | `.leicaPreset` | 3 | `LEICA` | No | Yes | CoreImage preset (`CISepiaTone` / `CIColorControls` / `CITemperatureAndTint`) | Same CoreImage preset + Stage 5 `Soft Glow` (for `leica_90_soft`) & Madrid vignette (no `.bin` shading) |
| 12 | `.monochromeCube` | 7 | `MONO` | No | Yes | 33³ B&W PNG Cube | 33³ B&W PNG Cube + Stage 5 Madrid finish (never applies color `m3.bin` tint) |
| 13 | `.xpanMono` | 2 | `M3` | No | Yes | Procedural 17³ `XPanFilterMath` Cube | Procedural 17³ `XPanFilterMath` Cube -> `M3Mono.convert` (`grainScale: 0.45`) + Stage 5 Halation/Madrid |
| 14 | `.cameraLookCLU1` | 23 | `LOOK` | No | Yes | Single-pass Metal `CLU1` tetrahedral 3D LUT + curves + `intensify` + `ToneMath.film` (preview grain off) | Same single-pass Metal `CLU1` tetrahedral 3D LUT (`tone-0..22.lut`) + RGB/Luma curves + `ToneMath.intensify` + `ToneMath.film` clarity/vignette/3-band grain (PNG cube is fallback only; skips Stage 5 catalog vignette & grain) |
| 15 | `.portraitLeica` | 28 | `PORTRAIT` | No | Yes | 33³ PNG Cube | 33³ PNG Cube -> Vision `applyPersonMaskedFinish` (`subjectLightLift: 0.08`, `skinProtectStrength: 0.32`) -> Stage 5 Madrid (no `m9.bin`) |
| 16 | `.aiSceneLeica(scene)` | 33 | `SCENE` | No | Yes | 33³ PNG Cube | 33³ PNG Cube -> `LeicaParams` (`m9.bin`, scene-mapped class, LUT `0.18`, shade `0.35`) -> Stage 5 Madrid |
| 17 | `.cubeMadrid` | 117 | — | No | Yes | 33³ PNG Cube or 17³ `XPanFilterMath` Cube | 33³ PNG Cube or 17³ `XPanFilterMath` Cube -> Stage 5 Halation/Glow/Sharpen/Madrid (no `.bin`). Special case: `hdr_flower` forces `NightHighlights.shoulder(force: true)`! |
| 18 | `.logProfile` | 4 | `LOG` | No | **Bypassed** (0, 2C, 2D skipped) | Pure 33³ PNG Cube | Pure 33³ PNG Cube (no Quality80, no NightHighlights.shoulder, no LeicaDynamicRange) |
| 19 | `.hdrToneIpe` | 1 | `HDR` | No | Yes | 33³ PNG Cube (`hdr_tone.png`) | 33³ PNG Cube -> `LeicaIpeAeEngine` (`gamma152` + `cc15` + `ae_m9`, `0.35`) |
| 20 | `.proPaletteDetent` | 8 | `PRO` | No | Yes | 33³ Catalog Detent PNG Cube (`n_*.png`) | Pure 33³ Catalog Detent PNG Cube (`n_*.png`) |
| 21 | `.customUserCube` | User | `CUBE` | No | **Bypassed** (0, 2C skipped) | User-imported `.cube` 3D LUT (≤64³, >64 downsampled to 33³) | Pure user `.cube` 3D LUT without unrequested Leica shading |
| — | **Saved Recipe** (`SavedPreset`) | User | `CUSTOM` | Inherits base | Inherits base | Unpacks base filter key + saved strength, Leica Style, 2D Palette & Pro Adjust, then routes via base filter's pipeline | Same as preview, full-res |

*Total built-in filters: `1+1+1+1+1+1+2+6+6+5+3+7+2+23+28+33+117+4+1+8 = 251`.*

---

### 4.2 Detailed Filter Roster by Pipeline

#### 1. Leica Neural Engine (3 filters — `Leica Neural` category)
- **`.m9Legendary`** (`aiMode = 1`): `Leica M9 Legendary` (`leica_m9_neural`, migrates legacy `luna_cinema`)
- **`.m9Vibrant`** (`aiMode = 2`): `Leica M9 Vibrant` (`leica_m9_vibrant`, migrates legacy `luna_vibrant`)
- **`.m3Monopan`** (`aiMode = 3`): `Leica M3 Monopan` (`leica_m3_monopan`, migrates legacy `luna_real`)
- *Plug-in hook:* `ImagePipeline.customNeuralStyleEngine` (`NeuralStyleEngineProtocol`) can override these 3 neural modes if a CoreML plug-in is attached and loaded.

#### 2. Leica Signature & Core (`Leica` category — 30 filters total)
- **`.original` (1):** `Original` (`original`)
- **`.leicaAuthentic` (1):** `Leica Authentic` (`leica_authentic`, `vig=0.36`)
- **`.leicaVibrant` (1):** `Leica Vibrant` (`leica_vibrant`, `vig=0.10`)
- **`.leicaCvBixi` (2):** `Leica CV Day` (`cv_bixi_common`), `Leica CV Night` (`cv_bixi_night`)
- **`.leicaColorM9Bin` (6):** `Leica Classic` (`l_cls`), `Leica Contemporary` (`l_cnt`), `Leica Chrome` (`l_chr`), `Leica Eternal` (`l_etn`), `Leica Brass` (`l_brs`), `Leica Teal` (`l_tel`)
- **`.leicaM9CCD` (6):** `Leica M9 CCD` (`leica_m9` -> loads `m9_ccd_classic.png`), `Leica M9 CCD Classic` (`m9_ccd_classic`), `Leica M9 CCD Natural` (`m9_ccd_natural`), `Leica M9 CCD Warm` (`m9_ccd_warm`), `Leica M9 CCD Night` (`m9_ccd_ext_1`), `Leica M9 CCD Vivid` (`m9_ccd_ext_2`)
- **`.leicaColorV3` (5):** `Leica Color V3 Classic` (`lv3_1` -> mode `0`), `Deep` (`lv3_2` -> `1`), `Olive` (`lv3_3` -> `2`), `Warm` (`lv3_4` -> `3`), `Silver` (`lv3_5` -> `4`)
- **`.leicaPreset` (3):** `Leica Sepia` (`leica_sepia`), `Leica Blue` (`leica_blue`), `Leica 90mm Soft` (`leica_90_soft`, `softGlow=0.55`)
- **`.monochromeCube` (5 in `Leica`, plus 2 in `Film`/`Portrait` = 7 total):** `Leica B&W` (`l_ia`), `Leica BW NAT` (`bw_nat`), `Leica BW HC` (`bw_hc`), `Leica Toning B&W` (`eff_tbw`), `Leica Classic Mono` (`norm_classic_mono`), plus `H-400 B&W` (`norm_h400`, Film) and `Street B&W` (`pstyle_bw`, Portrait)

#### 3. Camera Looks — Exact CLU1 Tetrahedral Engine (23 filters — `Camera Looks` category)
All 23 `cl_*` looks route to **`.cameraLookCLU1`** (`CameraLookToneEngine`, using Big-Endian 32-bit float binary `leica_engine/cameralook/tone-0..22.lut` + curves + `ToneMath.intensify` + `ToneMath.film`):
- `Ricoh GR III` (`cl_ricoh_gr3`), `Sigma BF` (`cl_sigma_bf`), `Fuji CC II` (`cl_fuji_cc2`), `Pearl` (`cl_pearl`, also `softGlow=0.15`), `DJI Pocket` (`cl_pocket`), `Fuji NN` (`cl_fuji_nn`), `Fuji NC` (`cl_fuji_nc`), `Ricoh Positive` (`cl_ricoh_pos`), `Ricoh Negative` (`cl_ricoh_neg`), `All-Round 400` (`cl_allround_400`), `Hasselblad Blue` (`cl_hassel_blue`), `Kodak 5207` (`cl_kodak_5207`), `Fuji CC` (`cl_fuji_cc`), `800T Cool` (`cl_800t_cool`), `Fuji C200` (`cl_fuji_c200`), `Canon G7X II` (`cl_canon_g7x2`), `Kodak 5219` (`cl_kodak_5219`), `Classic U` (`cl_classic_u`), `Canon G12` (`cl_canon_g12`), `Kodak Slide 64` (`cl_kodak_64`), `Kodak Portra 160` (`cl_portra_160`), `Hasselblad Blue II` (`cl_hassel_blue2`), `Lumix S9 Warm` (`cl_lumix_s9`).

#### 4. XPan & Film — Procedural 17³ `XPanFilterMath` Cubes (13 filters — `XPan & Film` category)
None of these use PNG LUTs; `buildXPanCube` compiles their `XPanFilterMath` (S-curve contrast, black lift, RGB channel gains, temp/tint, saturation/mono, quadratic shadow/highlight split-toning) into a cached 17³ GPU `ColorCube`:
- **`.xpanMono` (2):** `XPan Mono` (`xpan_mono`), `Tri-X 400` (`xpan_trix400`, `halo=0.10`, `grain=0.62`) -> procedural 17³ cube + full-res `M3Mono.convert` (`grainScale: 0.45`).
- **`.cubeMadrid` (11):** `Natural` (`xpan_natural`), `Portrait Soft` (`xpan_portrait`), `Landscape` (`xpan_landscape`), `XPan Chrome` (`xpan_chrome`), `Golden Hour` (`xpan_golden`), `Fuji Film` (`xpan_fuji`), `Vivo Zeiss` (`xpan_zeiss`), `Portra 400` (`xpan_portra400`, `halo=0.22`, `grain=0.28`), `Ektar 100` (`xpan_ektar100`, `halo=0.12`, `grain=0.12`), `Velvia 50` (`xpan_velvia50`, `halo=0.08`, `grain=0.10`), `CineStill 800T` (`xpan_cinestill800t`, `halo=0.85`, `grain=0.38`).

#### 5. Portrait (28 filters in `.portraitLeica` + 1 in `.monochromeCube`)
- All 28 color Portrait looks (`pstyle_*` except `pstyle_bw`, `pstar_*`, `mk_*`, `lt2_*`, etc.) route to **`.portraitLeica`**: 33³ PNG Cube -> full-res Vision `VNGeneratePersonSegmentationRequest` skin protection & subtle subject lift -> Stage 5 Madrid.
- `Street B&W` (`pstyle_bw`) routes to **`.monochromeCube`**.

#### 6. AI Scenes (33 filters — `AI Scenes` category)
All 33 `scene_*` filters route to **`.aiSceneLeica(mappedScene)`**: 33³ PNG Cube -> full-res `LeicaParamsShadingEngine` (`m9.bin`, LUT `0.18`, shading `0.35`) with exact 5-class bin mapping:
- `Scene Green Plants` (`scene_green_plants`) -> `"plants"`
- `Scene Food` (`scene_food`) -> `"food"`
- `Scene Sunrise Sunset` (`scene_sunrise_sunset`) -> `"sunrise_sunset"`
- `Scene Night` (`scene_night`) -> `"night"`
- `Scene Human` (`scene_human`) -> `"protrait"` *(exact verbatim key inside `leica_filter_param_m9_snapshot.bin`)*
- Remaining 28 `scene_*` looks (`scene_autumn`, `scene_backlight`, `scene_beach`, `scene_building`, `scene_sky`, `scene_snow`, etc.) -> `"common"`

#### 7. Classic Film, Cinematic, Lighting & Standard (106 filters in `.cubeMadrid` + 1 in `.monochromeCube`)
- **Film (20 `.cubeMadrid` + 1 `.monochromeCube`):** `film_cc`, `film_nc`, `norm_fe250`, `norm_fr500`, `norm_c50d`, `norm_c64`, `norm_g200`, `norm_p100f`, `norm_p160nc`, `norm_p400h` (`softGlow=0.14`), `norm_v5207`, `norm_bf70`, `norm_f50`, `norm_r600`, `norm_600f`, `norm_film`, `norm_neg_film`, `norm_filene`, `norm_classical`, `norm_bbp` -> 33³ PNG Cube + Stage 5 Madrid grain/vignette. (`norm_h400` routes to `.monochromeCube`.)
- **Cinematic (20 `.cubeMadrid`):** `eff_*` and `norm_blackgold` / `norm_blackice` / `norm_green_night`, etc. -> 33³ PNG Cube + Stage 5 Madrid.
- **Lighting (15 `.cubeMadrid`):** `light_2_*` studio lighting LUTs -> 33³ PNG Cube + Stage 5 Madrid.
- **Standard (51 `.cubeMadrid`):** Everyday `norm_*` / `hdr_*` LUTs -> 33³ PNG Cube + Stage 5 Madrid.
  - **Special case:** `HDR Flower` (`hdr_flower`) additionally runs `NightHighlights.shoulder(force: true)` on full-res capture.

#### 8. Log & Pro Calibration (13 filters — `Log / Pro` category)
- **`.logProfile` (4):** `Log to Rec.709` (`log_709`), `Log Film 1` (`log_film1`), `Log Film 2` (`log_film2`), `Log Film 3` (`log_film3`) — pure 33³ LUT; bypasses Quality80, NightHighlights.shoulder, and LeicaDynamicRange.
- **`.hdrToneIpe` (1):** `HDR Tone` (`hdr_tone`) — 33³ PNG Cube + full-res `LeicaIpeAeEngine` (`gamma152` + `cc15` + `ae_m9`, `0.35`).
- **`.proPaletteDetent` (8):** `Leica Tone +/-` (`n_tone_p`, `n_tone_m`), `Leica Vibrance +/-` (`n_vib_p`, `n_vib_m`), `Leica Temp +/-` (`n_temp_p`, `n_temp_m`), `Leica Tune +/-` (`n_tune_p`, `n_tune_m`) — direct catalog 33³ detent LUTs.

---

## 5. Bundled Engine Assets & Source Map

| Engine / Component | Source File | Bundled Assets (`Sources/XPanLeica/Resources/`) |
| :--- | :--- | :--- |
| **Core Grading & Multi-Frame Merge** | `ImagePipeline.swift` | `luts/catalog.json`, 200+ `luts/*.png` (198×198 33³ LUT strips) |
| **Leica Neural M9 / M3 & Shaders** | `LeicaApkEngine.swift` | `leica_engine/m9_distill_weights.bin` (654,684 B), `leica_engine/b43tone_lut17.bin` (17³ delta LUT) |
| **Leica Params Shading, LCT1, CLU1, Quality80, IPE & DSLR Authentic Lighting** | `LeicaReferenceAndTone.swift` | `leica_engine/leica_filter_param_m9_snapshot.bin`, `leica_filter_param_m3.bin`, `leica-color-v3.rgb`, `scene-transfer.bin`, `cameralook/tone-0..22.lut`, `ipe_ae_compact.json` |
| **Night AI Denoise (CNN)** | `IroNightDenoiseCore.swift`, `IroNightNeuralDenoiser.swift` | `leica_engine/iro_night_denoise_f16.bin`, `iro_night_denoise_check.bin` (built by `scripts/night_denoise/`) |
| **Night Stack & 6-Mode Ambilight Long Exposure** | `LunaAiEngine.swift` | `leica_engine/ambilight_parameter.xml` |
| **Capture Dispatcher, Hardware Lenses & Preview** | `CameraEngine.swift` | — |
| **Filter Catalog & Custom `.cube` Loader** | `LutCatalog.swift` | `luts/catalog.json` + user `Documents/custom_luts/*.cube` & `saved_presets.json` |
