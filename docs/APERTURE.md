# Aperture simulation (bokeh + sunstars)

PHOTO tab → `ƒ` button beside the flip-camera button → bottom sheet. Off by default; when off, the pipeline is unchanged.

| File | Role |
| :--- | :--- |
| `ApertureModel.swift` | Styles, ƒ-stop coupling, aperture masks, focus picking. Foundation only, unit tested. |
| `ApertureShaders.swift` | Metal kernels. |
| `ApertureEngine.swift` | Runs the kernels for the viewfinder and stills. |
| `ApertureDepth.swift` | Depth Anything V2 Small (Core ML) + Vision faces and person matte. |
| `ApertureControls.swift` | Settings store, dock button, sheet. |

Hooks in existing files: `RenderParams.aperture`, the first lines of `ImagePipeline.applyGrading`, two orientation
stamps in `CameraEngine` (`captureSingle`, `captureOutput`), and the button/sheet in `GCamCameraView`.

## Pipeline

1. Disparity at 518×392, normalized. Focus = tapped point, else largest face, else the nearer part of the centre.
2. Half-res linear HDR colour + signed blur radius, using joint bilateral depth upsampling. People in the focal plane are locked sharp.
3. Scatter-as-gather over a Vogel disc. Each tap tests the aperture mask, so every shape uses the same code path.
   Foreground and background accumulate separately, so backgrounds never leak onto a sharp subject.
4. Sunstars: isolated bright points → Kawase streaks, one per ray (even blades N rays, odd blades 2N).
5. Full-res composite with ISO-matched grain, then normal grading, so the result inherits the film look.

AUTO couples everything to the ƒ-stop. CREATIVE keeps blade shape and rays at every stop.

## Differences from aperture.md

- Highlights use a boosted gather, not a separate splat pass; shapes were already crisp.
- Native `AVDepthData` / LiDAR is not used: it needs Apple's fused cameras and the app locks physical lenses.
  Any source that fills `ApertureDepthMap` can be added in `ApertureDepthEstimator`.
- Not implemented: FFT mode, imported PNG masks, Photo Lab controls, XPAN/Night/HQ modes.

## Tests

`scripts/aperture/run_tests.sh` needs only swiftc and clang++. It checks the pure logic, then compiles the real shader
source through a CPU `metal_stdlib` shim. That shim is not Apple's compiler, so a first run on a device still matters:
look for `Aperture:` in the console.
