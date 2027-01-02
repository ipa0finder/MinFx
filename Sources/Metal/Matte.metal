#include <metal_stdlib>
using namespace metal;

// params: x = edge snap, y = choke (-contract ... +expand), z = feather, w = invert
constexpr sampler matteSampler(filter::linear, address::clamp_to_edge);

static float brightness(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// Guided filter, step 1: fit matte = a * brightness + b in a small window (at half resolution).
kernel void matteCoefficients(texture2d<float, access::sample> image [[texture(0)]],
                              texture2d<float, access::sample> matte [[texture(1)]],
                              texture2d<float, access::write> out [[texture(2)]],
                              constant float4 &params [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
    float2 spacing = float2(1.5) / float2(out.get_width(), out.get_height());
    float sI = 0, sP = 0, sII = 0, sIP = 0;
    for (int y = -3; y <= 3; y++) {
        for (int x = -3; x <= 3; x++) {
            float2 q = uv + float2(x, y) * spacing;
            float I = brightness(image.sample(matteSampler, q).rgb);
            float p = matte.sample(matteSampler, q).r;
            sI += I; sP += p; sII += I * I; sIP += I * p;
        }
    }
    float mI = sI / 49, mP = sP / 49;
    float a = (sIP / 49 - mI * mP) / (sII / 49 - mI * mI + mix(0.02, 0.0003, params.x));
    out.write(float4(a, mP - a * mI, 0, 0), gid);
}

// Step 2: apply at full resolution, then contract or expand.
kernel void matteRefine(texture2d<float, access::sample> image [[texture(0)]],
                        texture2d<float, access::sample> coefficients [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        texture2d<float, access::sample> matte [[texture(3)]],
                        constant float4 &params [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(out.get_width(), out.get_height());
    float radius = abs(params.y) * size.x / 150.0;
    float result = 0;
    int taps = radius > 0.5 ? 9 : 1;
    for (int i = 0; i < taps; i++) {
        float angle = float(i - 1) * 0.785398;
        float2 offset = i == 0 ? float2(0) : float2(cos(angle), sin(angle)) * radius;
        float2 uv = (float2(gid) + 0.5 + offset) / size;
        float2 ab = coefficients.sample(matteSampler, uv).rg;
        float p = matte.sample(matteSampler, uv).r;
        float guided = saturate(ab.x * brightness(image.sample(matteSampler, uv).rgb) + ab.y);
        // Only the uncertain band is snapped, so solid areas are never eaten.
        float value = mix(p, guided, params.x * saturate(p * (1 - p) * 8 + abs(guided - p)));
        if (i == 0) result = value;
        else result = params.y > 0 ? max(result, value) : min(result, value);
    }
    out.write(float4(result), gid);
}

kernel void matteFinish(texture2d<float, access::sample> matte [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        constant float4 &params [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(out.get_width(), out.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    float spacing = params.z * size.x / 400.0;
    float sum = 0, total = 0;
    for (int y = -2; y <= 2; y++) {
        for (int x = -2; x <= 2; x++) {
            float w = exp(-float(x * x + y * y) / 4.0);
            sum += matte.sample(matteSampler, uv + float2(x, y) * spacing / size).r * w;
            total += w;
        }
    }
    float value = saturate(sum / total);
    out.write(float4(params.w > 0.5 ? 1 - value : value), gid);
}

// mode: 0 ruby, 1 alpha matte, 2 checkerboard, 3 composite over black
kernel void matteOverlay(texture2d<float, access::sample> image [[texture(0)]],
                         texture2d<float, access::sample> matte [[texture(1)]],
                         texture2d<float, access::write> out [[texture(2)]],
                         constant int &mode [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
    float3 color = image.sample(matteSampler, uv).rgb;
    float m = matte.sample(matteSampler, uv).r;
    float3 result;
    if (mode == 0) result = mix(color, float3(1, 0.05, 0.1), float3(m * 0.55));
    else if (mode == 1) result = float3(m);
    else if (mode == 2) {
        float square = ((gid.x / 24 + gid.y / 24) % 2 == 0) ? 0.35 : 0.65;
        result = mix(float3(square), color, float3(m));
    } else result = color * m;
    out.write(float4(result, 1), gid);
}
