# Night AI Denoise: training and tests

| File | Purpose |
| :--- | :--- |
| `run_tests.sh [ref-dir]` | Builds and tests `IroNightDenoiseCore.swift` on Linux or macOS. No iPhone or GPU needed. With a reference folder it also runs the bundled weights. |
| `convert_ffdnet.py` | Loads the FFDNet starting weights through an allow-list unpickler and re-saves them safely. |
| `get_hdris.py`, `prepare_hdris.py` | Download and pack CC0 HDRIs from Poly Haven (linear light, many night scenes). |
| `sim.py`, `estim.py` | Night burst simulator (Bayer noise, demosaic, shifts, weighted merge, tone lift) and a port of the v1.8.0 denoiser as the baseline. |
| `train.py` | Fine-tunes on merged, variance-stabilised bursts. |
| `evaluate.py` | Held-out comparison: merged, v1.8.0, stock FFDNet, ours before and after tone mapping. |
| `export.py` | Writes `iro_night_denoise_f16.bin` and `iro_night_denoise_check.bin`. |

```bash
export WORK=/path/to/scratch          # needs ~2 GB; Python with torch, numpy, pillow
curl -L -o $WORK/ffdnet_color.pth https://github.com/cszn/KAIR/releases/download/v1.0/ffdnet_color.pth
python convert_ffdnet.py && python get_hdris.py && python prepare_hdris.py
# 12 Kodak test images go to $WORK/kodak/k01.png ... (evaluation only, never trained on)
MIN=55 python train.py                # writes $WORK/iro_ft.pt
python evaluate.py
mkdir -p $WORK/ref
python export.py ../../Sources/XPanLeica/Resources/leica_engine $WORK/ref
./run_tests.sh $WORK/ref
python export.py ../../Sources/XPanLeica/Resources/leica_engine $WORK/ref compare   # Swift vs PyTorch
```

`vstOffset`, the 2 px Laplacian and the sigma-map formula must stay identical in `train.py` and `IroNightDenoiseCore.swift`.
Training is time-limited, so a rerun gives similar weights, not identical ones.

## Results (simulated bursts: 12 Kodak photos + 8 held-out HDRIs, none used for training)

PSNR in dB after tone mapping, higher is better:

| | 12 frames, low noise | 6 frames, medium | 3 frames, high |
| :--- | ---: | ---: | ---: |
| Merged, no denoise | 33.57 | 26.87 | 20.34 |
| v1.8.0 denoiser | 32.89 | 29.15 | 25.00 |
| Ours after tone mapping (best of 5 strengths) | 35.61 | 32.04 | 27.63 |
| Ours before tone mapping, amount 85 (app default) | 36.40 | 32.10 | 27.46 |
| Ours before tone mapping, amount 100 | 36.16 | 32.26 | 28.00 |

Tried and rejected: smoothing again with the classic denoiser afterwards (costs up to 2.3 dB), a second training round
with a local-average colour loss, and restoring low-frequency colour from the merge (both neutral or worse).
