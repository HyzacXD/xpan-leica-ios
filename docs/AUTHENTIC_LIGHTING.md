# Authentic Lighting

The `LIGHT` toggle turns phone HDR off and keeps light and shadow the way they were. It follows vivo's "native light & shadow" (原生光影, X300, October 2025).

## What vivo does

| vivo | Auri |
| :--- | :--- |
| Turns HDR, XDR and tele enhancement off ([product manager's post](https://www.sina.cn/news/detail/5227814640943249.html)) | `AVCaptureDevice.isGlobalToneMappingEnabled`: one curve for the whole picture, no multi-frame fusion. Lenses without it get `.speed` processing. RAW HDR+ is developed without its HDR part (`RawDevelopmentStyle.nativeLight`). |
| Viewfinder and photo look the same | Same kernel for both, measured on the same 192 px grid. Nothing runs on the photo only. |
| Smooth EV: soft highlights instead of glaring HDR ([report](https://news.qq.com/rain/a/20260317A05Q8700)) | The gain eases off towards white, so highlights roll off and never clip. |
| Colour appearance model: tone changes do not shift colour | One gain in linear light per pixel. Colours too bright for the screen fade to white. |

vivo publishes no formulas. The left column is their description; the maths below is ours.

## Tone step (`NativeLightCore.swift`, `NativeLightEngine.swift`)

1. Shrink the picture to 192 px and take log2 luminance.
2. A guided filter finds the brightness of each area. It follows edges, so there are no halos.
3. Areas move away from the average brightness by up to 55 %. The wider the light range already is, the less happens.
4. The gain depends on the area only: texture is not sharpened.

It runs before filters and Leica styles, so every look starts from natural light.

The former version added a vignette, an S-curve, a split tone and a lift on people. All of that is gone.

## Limits

- Without fusion, dim photos have more noise and very bright skies can blow out. Night mode does its own stacking.
- The HDR switch works at capture. On older library photos only the tone step applies.
- Older library photos with the toggle on now render with this version.
- 48 MP captures keep the processing priority of their mode.

Tests: `scripts/native_light/run_tests.sh` (no iPhone needed; runs the real shader on the CPU).
