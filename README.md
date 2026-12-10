# IdolAR

Point an iPhone at an object, tap it, and a 3D Gaussian-splat copy of it appears in AR at real-world size. Everything runs on the phone: no server.

```
camera frame (ARKit)
  └─ tap → Vision foreground-instance mask on a crop around the tap → RGBA cut-out
  └─ AR size: raycast the outline onto the supporting surface (lying flat) and onto a vertical plane (standing)
cut-out ──► mlx-serve engine, in-process (libmlxserve.a, Idol plugin, MLX on Metal)
              DINOv3 → (release) → FLUX.2 VAE → (release) → denoiser 5 steps → octree → Gaussian decoder
            ◄── KHR_gaussian_splatting GLB
splat ──► clean / ground / scale by whichever AR size matches the model's shape
      ──► RealityKit GaussianSplatComponent (iOS 27) → tap a surface to place; drag / rotate / pinch
```

- **Model:** [Idol Turbo](https://huggingface.co/speridlabs/idol) (Speri Labs, Apache-2.0), as the 8-bit mlx-serve pack
  (`ddalcu/Idol-MLX-Serve-8bit` with Idol Turbo's merged denoiser from `cfahlgren1/Idol-Turbo-MLX-8bit`, hash-checked).
  The app downloads it on first launch (~2.6 GB); BiRefNet is skipped because the app sends cut-outs with real alpha.
- **Engine:** [mlx-serve](https://github.com/ddalcu/mlx-serve) (MIT) built as an iOS static library, plus
  `engine/mlx-serve-ios.patch`, which fixes the iOS build graph and keeps Idol under iOS's ~6.1 GB per-app memory limit
  (DINOv3, the VAE and the denoiser/decoders are each resident only while needed; the unused unconditional context is
  skipped when guidance is 0; MLX's buffer cache is capped at 96 MB). Peak footprint is about 3.2 GB.

## Build

Requirements: Apple Silicon Mac with Xcode 27 (iOS 27 SDK + Metal toolchain), an iPhone on iOS 27 with Developer Mode on.

1. `engine/build_engine.command` — clones mlx-serve at the pinned commit, applies the patch, builds MLX + mlx-c (static,
   iOS arm64, with `mlx.metallib`) and `libmlxserve.a` into `~/Developer/idolar-engine/out`, then runs step 2.
2. `engine/install_app.command` — signed build of `app/IdolAR.xcodeproj` with your Xcode team, install, and launch on the
   connected iPhone, capturing the console to `engine/logs/device/console.log`.

`engine/build_app.command` is an unsigned compile/link check; `engine/device_logs.command` pulls crash and jetsam reports.

## Use

1. Move the phone until ARKit finds the table or floor.
2. Shutter → tap the object (tap again to redo the cut-out) → **Generate 3D**.
3. Tap a surface to place it. **Upright** rotates the model 90° if it comes out on its side (remembered).

## Credits

Idol / Idol Turbo by Speri Labs (Apache-2.0; DINOv3 under its own licence). mlx-serve by ddalcu (MIT);
`app/IdolAR/ANEStub.c` is taken from it. MLX by Apple (MIT).
