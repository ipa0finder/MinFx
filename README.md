# MinFx
On-device video time-remapping and RIFE interpolation for iOS 16+.

1. Push to GitHub. Actions builds `MinFx-unsigned.ipa` (download from the run's artifacts).
2. Sideload it with your signer.
3. Put a RIFE v4 ncnn model folder (`flownet.param`, `flownet.bin`) in Files and import it into a tier.
   Start with `models/rife-v4.6` from nihui/rife-ncnn-vulkan. Use newer v4 exports for Medium/Large.

`#process` port: `processFrame` in `Sources/Metal/Shaders.metal` (pixel math) and
`VideoPipeline.swift` (timing and gating).
