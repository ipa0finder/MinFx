#include <metal_stdlib>
using namespace metal;

// `mid` is RIFE's output (or a source frame when gated) and may be lower-res than `out`.
// `out` is rgba16Float at full output size.
kernel void processFrame(texture2d<float, access::sample> a   [[texture(0)]],
                         texture2d<float, access::sample> b   [[texture(1)]],
                         texture2d<float, access::sample> mid [[texture(2)]],
                         texture2d<float, access::write>  out [[texture(3)]],
                         constant float &t [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
    float3 color = mid.sample(s, uv).rgb;
    // ---- FX HOOK: float math goes here (a, b, t are available) ----
    out.write(float4(color, 1.0), gid);
}

// rgba16Float -> 8-bit. Dither stays under half a code value, so untouched 8-bit pixels round back unchanged.
kernel void encodeFrame(texture2d<float, access::read>  src [[texture(0)]],
                        texture2d<float, access::write> out [[texture(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float noise = fract(sin(dot(float2(gid), float2(12.9898, 78.233))) * 43758.5453);
    float3 color = src.read(gid).rgb + (noise - 0.5) * 0.98 / 255.0;
    out.write(float4(saturate(color), 1.0), gid);
}
