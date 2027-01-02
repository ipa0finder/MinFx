#include <metal_stdlib>
using namespace metal;

struct Light { float4 position, color, shape; };
struct Uniforms { float4 ambient, fog, fogShape, gray, info, mask; };

constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);

// Joint bilateral upsample from exact low-res texels, so depth edges follow image edges.
kernel void depthUpsample(texture2d<float, access::sample> image [[texture(0)]],
                          texture2d<float, access::sample> low [[texture(1)]],
                          texture2d<float, access::write> out [[texture(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
    int2 lowSize = int2(low.get_width(), low.get_height());
    float2 p = uv * float2(lowSize) - 0.5;
    int2 nearest = int2(floor(p + 0.5));
    float3 center = image.sample(linearClamp, uv).rgb;
    float sum = 0, total = 0;
    for (int y = -3; y <= 3; y++) {
        for (int x = -3; x <= 3; x++) {
            int2 t = clamp(nearest + int2(x, y), int2(0), lowSize - 1);
            float3 diff = image.sample(linearClamp, (float2(t) + 0.5) / float2(lowSize)).rgb - center;
            float2 off = float2(t) - p;
            float spatial = exp(-dot(off, off) / 3.0);
            float w = spatial * (exp(-dot(diff, diff) * 150.0) + 0.00001);
            sum += low.read(uint2(t)).r * w;
            total += w;
        }
    }
    out.write(float4(sum / max(total, 1e-9)), gid);
}

// Edge-preserving smoothing used only for normals.
kernel void depthSmooth(texture2d<float, access::sample> image [[texture(0)]],
                        texture2d<float, access::sample> depth [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(out.get_width(), out.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    float2 step = max(1.0, size.x / 500.0) / size;
    float3 center = image.sample(linearClamp, uv).rgb;
    float d = depth.sample(linearClamp, uv).r;
    float sum = 0, total = 0;
    for (int y = -3; y <= 3; y++) {
        for (int x = -3; x <= 3; x++) {
            float2 q = uv + float2(x, y) * step;
            float value = depth.sample(linearClamp, q).r;
            float3 diff = image.sample(linearClamp, q).rgb - center;
            float w = exp(-float(x * x + y * y) / 8.0 - (value - d) * (value - d) * 600.0 - dot(diff, diff) * 8.0);
            sum += value * w;
            total += w;
        }
    }
    out.write(float4(sum / total), gid);
}

constant float tanHalf = 0.55;   // about a 58 degree vertical field of view

static float3 viewPosition(float2 uv, float z, float aspect) {
    return float3((uv.x * 2 - 1) * aspect * tanHalf * z, (uv.y * 2 - 1) * tanHalf * z, z);
}
static float sceneZ(texture2d<float, access::sample> depth, float2 uv, float relief) {
    return 2.0 - (depth.sample(linearClamp, uv).r - 0.5) * 1.6 * relief;
}

kernel void relightFrame(texture2d<float, access::sample> image [[texture(0)]],
                         texture2d<float, access::sample> depth [[texture(1)]],
                         texture2d<float, access::write> out [[texture(2)]],
                         texture2d<float, access::sample> soft [[texture(3)]],
                         texture2d<float, access::sample> subject [[texture(4)]],
                         constant Uniforms &u [[buffer(0)]],
                         constant Light *lights [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(out.get_width(), out.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    float aspect = u.info.z, relief = u.fogShape.w;
    int view = int(u.info.x);
    float3 source = image.sample(linearClamp, uv).rgb;
    float d = depth.sample(linearClamp, uv).r;

    // Normals: on each axis use the smaller one-sided difference, so silhouettes don't flip them.
    float2 e = float2(max(2.0, size.x / 400.0)) / size;
    float zc = sceneZ(soft, uv, relief);
    float right = sceneZ(soft, uv + float2(e.x, 0), relief) - zc, left = zc - sceneZ(soft, uv - float2(e.x, 0), relief);
    float down = sceneZ(soft, uv + float2(0, e.y), relief) - zc, up = zc - sceneZ(soft, uv - float2(0, e.y), relief);
    float gx = abs(right) < abs(left) ? right : left;
    float gy = abs(down) < abs(up) ? down : up;
    float3 center = viewPosition(uv, zc, aspect);
    float3 dx = viewPosition(uv + float2(e.x, 0), zc + gx, aspect) - center;
    float3 dy = viewPosition(uv + float2(0, e.y), zc + gy, aspect) - center;
    float3 n = normalize(cross(dy, dx));
    if (n.z > 0) n = -n;
    float z = sceneZ(depth, uv, relief);

    // m = how much this pixel belongs to the masked area (1 when the mask is off).
    float m = 1;
    if (u.mask.x > 0.5) {
        float s = u.mask.x > 1.5 ? smoothstep(u.mask.z - u.mask.w, u.mask.z + u.mask.w, d)
                                 : subject.sample(linearClamp, uv).r;
        m = u.mask.y > 0.5 ? 1 - s : s;
    }
    if (view == 6) {
        out.write(float4(float3(m), 1), gid);
        return;
    }
    if (view == 1 || view == 2) {
        float g = saturate((d - u.gray.y) / max(u.gray.x - u.gray.y, 0.001));
        g = pow(g, u.gray.z);
        if (u.gray.w > 0.5) g = 1 - g;
        float3 heat = saturate(float3(1.5 - abs(4 * g - 3), 1.5 - abs(4 * g - 2), 1.5 - abs(4 * g - 1)));
        out.write(float4((view == 1 ? float3(g) : heat) * m, 1), gid);
        return;
    }
    if (view == 3) {
        out.write(float4(float3(n.x, -n.y, -n.z) * 0.5 + 0.5, 1), gid);
        return;
    }

    float3 base = pow(source, float3(2.2));
    float3 p = viewPosition(uv, z, aspect);
    float3 v = normalize(-p);
    float3 diffuseLight = pow(u.ambient.rgb, float3(2.2)) * u.ambient.a;
    float3 highlights = 0;
    // Pure black ink gets no added light.
    float ink = smoothstep(0.002, 0.02, dot(base, float3(0.2126, 0.7152, 0.0722)));
    // Edge only on the near side of a depth step, about two pixels wide.
    float2 o = float2(max(1.5, size.x / 640.0)) / size;
    float behind = max(max(sceneZ(depth, uv - float2(o.x, 0), relief), sceneZ(depth, uv + float2(o.x, 0), relief)),
                       max(sceneZ(depth, uv - float2(0, o.y), relief), sceneZ(depth, uv + float2(0, o.y), relief)));
    float edge = saturate((behind - z - 0.08) * 6.0);
    float3 glow = 0;
    int count = int(u.info.y);
    for (int i = 0; i < count; i++) {
        Light light = lights[i];
        float lz = mix(3.0, 0.6, light.position.z);
        float3 lp = viewPosition(light.position.xy, lz, aspect);
        bool directional = light.position.w > 0.5;
        float3 toLight = directional ? lp - float3(0, 0, 2) : lp - p;
        float span = length(toLight);
        float3 l = toLight / max(span, 0.001);
        float r = max(light.shape.x, 0.05);
        float falloff = directional ? 1.0 : 1.0 / (1.0 + span * span / (r * r));
        float3 power = pow(light.color.rgb, float3(2.2)) * light.color.a * falloff * m;

        // Screen-space shadow: march towards the light and look for something in front.
        float hits = 0;
        float reach = directional ? 1.0 : span;
        for (int s = 1; s <= 12; s++) {
            float3 q = p + l * reach * (float(s) / 13.0);
            if (q.z <= 0.1) break;
            float2 quv = float2(q.x / (q.z * aspect * tanHalf), q.y / (q.z * tanHalf)) * 0.5 + 0.5;
            if (any(quv < 0) || any(quv > 1)) break;
            float front = q.z - sceneZ(depth, quv, relief);
            if (front > 0.04 && front < 0.5) hits += 1;
        }
        float shadow = 1.0 - saturate(hits / 3.0) * 0.8;

        float diffuse = saturate((dot(n, l) + 0.15) / 1.15);
        float specular = pow(saturate(dot(n, normalize(l + v))), 32.0) * light.shape.y;
        float rim = (pow(1.0 - saturate(dot(n, v)), 5.0) * 0.35 + edge) * light.shape.z * 0.5;
        diffuseLight += diffuse * power * shadow;
        highlights += specular * diffuse * power * shadow + rim * power * (base + 0.06);
        float2 away = (uv - light.position.xy) * float2(aspect, 1);
        glow += pow(light.color.rgb, float3(2.2)) * light.color.a * exp(-dot(away, away) * 10.0);
    }
    float3 color = base * diffuseLight + highlights * ink;
    float haze = 1.0 - exp(-u.fog.a * max(0.0, (1.0 - d) - u.fogShape.x) * u.fogShape.y);
    color = mix(color, pow(u.fog.rgb, float3(2.2)) * 0.5, float3(saturate(haze)));
    color += glow * m * u.fogShape.z * (0.03 * ink + u.fog.a * 0.2);
    color = color / (1.0 + max(color - 1.0, float3(0)));
    float3 lit = pow(saturate(color), float3(1.0 / 2.2));
    if (view == 4 && uv.x < 0.5) lit = source;
    if (view == 4 && abs(uv.x - 0.5) < 1.5 / size.x) lit = float3(1);
    out.write(float4(lit, 1), gid);
}
