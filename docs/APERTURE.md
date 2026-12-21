# Aperture simulation (bokeh + sunstars)

PHOTO tab → `ƒ` button beside the flip-camera button → bottom sheet. Off by default; when off, the pipeline is unchanged.

| File | Role |
| :--- | :--- |
| `ApertureModel.swift` | Styles, ƒ-stop coupling, aperture masks, focus picking. Foundation only, unit tested. |
| `ApertureShaders.swift` | Metal kernels. |
| `ApertureEngine.swift` | Runs the kernels for the viewfinder and stills. |
| `ApertureLights.swift` | Decides which bright spots are real lights. Foundation only, unit tested. |
| `ApertureDepth.swift` | Depth Anything V2 Small (Core ML), LiDAR input, Vision faces and person matte. |
| `ApertureControls.swift` | Settings store, dock button, sheet. |
| `ApertureRuler.swift` | ƒ-stop ruler: fixed needle, sliding scale, haptic tick on every stop. |

Hooks in existing files: `RenderParams.aperture`, `ExifMetadata.metricDepth`, the first lines of
`ImagePipeline.applyGrading`, the button/sheet in `GCamCameraView`, and in `CameraEngine` two orientation stamps plus the
LiDAR camera (`physicalLiDAR`, `configureDepthDelivery`, `applyLiDARPreference`, photo depth in the capture delegate).

## Pipeline

1. Disparity at 518×392, scaled to real distances by LiDAR when available (below), else normalized. Focus = tapped point, else largest face, else the nearer part of the centre.
2. Half-res linear HDR colour + signed blur radius, using joint bilateral depth upsampling. People in the focal plane are locked sharp.
3. Scatter-as-gather over a Vogel disc. Each tap tests the aperture mask, so every shape uses the same code path.
   Foreground and background accumulate separately, so backgrounds never leak onto a sharp subject.
4. Sunstars: detected lights → Kawase streaks, one per ray (even blades N rays, odd blades 2N).
   A light must be clipped, small, compact, dark on every side and glowing into its surroundings, in a dim scene
   (fades out between EV 8 and EV 10). Hard glints on chrome or wet plastic indoors can still pass.
5. Full-res composite with ISO-matched grain, then normal grading, so the result inherits the film look.

AUTO couples everything to the ƒ-stop. CREATIVE keeps blade shape and rays at every stop.

## LiDAR (Pro iPhones)

Used only while the effect is on, in the PHOTO tab, on the main camera up to 2x, with RAW saving off and the standard
capture engine. The session then runs on `.builtInLiDARDepthCamera`; everything else keeps the normal main camera.
`ApertureDepthFusion` fits the neural map to LiDAR's metres, so edges come from the model and distances from LiDAR.
If they disagree or LiDAR has too few returns, the neural map is used alone. The sheet shows which source is active.

## Viewfinder and stills

They use separate Metal queues and CIContexts, and live frames wait for the GPU once. The Film Develop animation is
skipped while the effect is on, because it holds a frozen frame until the photo is finished.
Settings → hardware report shows the slowest viewfinder frame, the last photo's render time and any GPU error.

## Differences from aperture.md

- Highlights use a boosted gather, not a separate splat pass; shapes were already crisp.
- Apple's dual-camera portrait depth is not used: it needs the fused cameras and the app locks physical lenses.
- Not implemented: FFT mode, imported PNG masks, LiDAR depth for photos re-edited in Auri Lab (AI depth is used), XPAN/Night/HQ modes.

## Tests

`scripts/aperture/run_tests.sh` needs only swiftc and clang++. It checks the pure logic, then compiles the real shader
source through a CPU `metal_stdlib` shim. That shim is not Apple's compiler, so a first run on a device still matters:
look for `Aperture:` in the console.
