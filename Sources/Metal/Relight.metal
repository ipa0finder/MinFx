#include <metal_stdlib>
using namespace metal;

struct Light { float4 position, color, shape; };
struct Uniforms { float4 ambient, fog, fogShape, gray, info; };

constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);

// Joint bilateral upsample: low-res depth follows the edges of the full-res image.
kernel void depthUpsample(texture2d<float, access::sample> image [[texture(0)]],
                          texture2d<float, access::sample> low [[texture(1)]],
                          texture2d<float, access::write> out [[texture(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
    float2 texel = 1.0 / float2(low.get_width(), low.get_height());
    float3 center = image.sample(linearClamp, uv).rgb;
    float sum = 0, total = 0;
    for (int y = -2; y <= 2; y++) {
        for (int x = -2; x <= 2; x++) {
            float2 p = uv + float2(x, y) * texel;
            float3 d = image.sample(linearClamp, p).rgb - center;
            float w = exp(-float(x * x + y * y) / 4.0 - dot(d, d) * 40.0) + 1e-5;
            sum += low.sample(linearClamp, p).r * w;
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
                         constant Uniforms &u [[buffer(0)]],
                         constant Light *lights [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(out.get_width(), out.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    float aspect = u.info.z, relief = u.fogShape.w;
    int view = int(u.info.x);
    float3 source = image.sample(linearClamp, uv).rgb;
    float d = depth.sample(linearClamp, uv).r;

    // Normals from central differences, a few pixels apart to avoid banding.
    float2 e = float2(max(2.0, size.x / 400.0)) / size;
    float zl = sceneZ(depth, uv - float2(e.x, 0), relief), zr = sceneZ(depth, uv + float2(e.x, 0), relief);
    float zu = sceneZ(depth, uv - float2(0, e.y), relief), zd = sceneZ(depth, uv + float2(0, e.y), relief);
    float z = sceneZ(depth, uv, relief);
    float3 dx = viewPosition(uv + float2(e.x, 0), zr, aspect) - viewPosition(uv - float2(e.x, 0), zl, aspect);
    float3 dy = viewPosition(uv + float2(0, e.y), zd, aspect) - viewPosition(uv - float2(0, e.y), zu, aspect);
    float3 n = normalize(cross(dy, dx));
    if (n.z > 0) n = -n;

    if (view == 1 || view == 2) {
        float g = saturate((d - u.gray.y) / max(u.gray.x - u.gray.y, 0.001));
        g = pow(g, u.gray.z);
        if (u.gray.w > 0.5) g = 1 - g;
        float3 heat = saturate(float3(1.5 - abs(4 * g - 3), 1.5 - abs(4 * g - 2), 1.5 - abs(4 * g - 1)));
        out.write(float4(view == 1 ? float3(g) : heat, 1), gid);
        return;
    }
    if (view == 3) {
        out.write(float4(float3(n.x, -n.y, -n.z) * 0.5 + 0.5, 1), gid);
        return;
    }

    float3 base = pow(source, float3(2.2));
    float3 p = viewPosition(uv, z, aspect);
    float3 v = normalize(-p);
    float3 color = base * pow(u.ambient.rgb, float3(2.2)) * u.ambient.a;
    float edge = saturate((z - min(min(zl, zr), min(zu, zd))) * -4.0 + (max(max(zl, zr), max(zu, zd)) - z) * 4.0);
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
        float3 power = pow(light.color.rgb, float3(2.2)) * light.color.a * falloff;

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
        float rim = (pow(1.0 - saturate(dot(n, v)), 3.0) + edge) * light.shape.z * 0.5;
        color += (base * diffuse + specular * diffuse) * power * shadow + rim * power * (0.15 + base);
        float2 away = (uv - light.position.xy) * float2(aspect, 1);
        glow += pow(light.color.rgb, float3(2.2)) * light.color.a * exp(-dot(away, away) * 10.0);
    }
    float haze = 1.0 - exp(-u.fog.a * max(0.0, (1.0 - d) - u.fogShape.x) * u.fogShape.y);
    color = mix(color, pow(u.fog.rgb, float3(2.2)) * 0.5, float3(saturate(haze)));
    color += glow * u.fogShape.z * (0.04 + u.fog.a * 0.2);
    color = color / (1.0 + max(color - 1.0, float3(0)));
    float3 lit = pow(saturate(color), float3(1.0 / 2.2));
    if (view == 4 && uv.x < 0.5) lit = source;
    if (view == 4 && abs(uv.x - 0.5) < 1.5 / size.x) lit = float3(1);
    out.write(float4(lit, 1), gid);
}
