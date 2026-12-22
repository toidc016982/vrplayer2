#include <metal_stdlib>
using namespace metal;

constant float PI = 3.14159265359f;

struct VRUniforms {
    float3x3 rotMatrix;
    float2 resolution;
    float tanHalfFov;
    float distortionK1;
    float distortionK2;
    float ipdShift;
    float verticalOffset;
    float eyeScale;
    float vignetteStrength;
    int32_t isStereo;
    int32_t projectionMode;
    int32_t swapEyes;
    int32_t hasVideo;
    int32_t showCenterLine;
    int32_t pixelFormatMode;
    int32_t isFullRange;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut vrVertexShader(uint vertexID [[vertex_id]]) {
    constexpr float2 positions[4] = {
        float2(-1.0f, -1.0f),
        float2( 1.0f, -1.0f),
        float2(-1.0f,  1.0f),
        float2( 1.0f,  1.0f)
    };
    constexpr float2 uvs[4] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f)
    };

    VertexOut out;
    out.position = float4(positions[vertexID], 0.0f, 1.0f);
    out.uv = uvs[vertexID];
    return out;
}

static float4 renderCalibrationGrid(float u, float v, float3 dir, int eye, int isStereo) {
    float gridU = abs(fract(u * 12.0f) - 0.5f);
    float gridV = abs(fract(v * 6.0f) - 0.5f);
    float line = smoothstep(0.03f, 0.0f, min(gridU, gridV));

    float horizon = smoothstep(0.015f, 0.0f, abs(dir.y));
    float frontMark = smoothstep(0.055f, 0.018f, length(float2(u - 0.5f, v - 0.5f)));

    float3 sky = mix(
        float3(0.05f, 0.09f, 0.18f),
        float3(0.08f, 0.19f, 0.34f),
        clamp(dir.y * 0.5f + 0.5f, 0.0f, 1.0f)
    );
    float3 col = mix(sky, float3(0.22f, 0.74f, 0.97f), line * 0.45f);
    col = mix(col, float3(0.98f, 0.75f, 0.14f), horizon * 0.85f);
    col = mix(col, float3(0.13f, 0.83f, 0.93f), frontMark * 0.90f);

    if (isStereo == 1) {
        float3 eyeTint = (eye == 0) ? float3(0.0f, 0.04f, 0.06f) : float3(0.06f, 0.02f, 0.0f);
        col += eyeTint * 0.35f;
    }
    return float4(col, 1.0f);
}

fragment float4 vrFragmentShader(
    VertexOut in [[stage_in]],
    constant VRUniforms& u [[buffer(0)]],
    texture2d<float> videoTex [[texture(0)]],
    texture2d<float> chromaTex [[texture(1)]],
    texture2d<float> chromaVTex [[texture(2)]]
) {
    constexpr sampler texSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    if (u.isStereo == 1 && u.showCenterLine == 1 && abs(in.uv.x - 0.5f) < 0.0014f) {
        return float4(0.22f, 0.24f, 0.28f, 1.0f);
    }

    int eye = (u.isStereo == 1 && in.uv.x >= 0.5f) ? 1 : 0;
    float localX = (u.isStereo == 1)
        ? (eye == 0 ? in.uv.x * 2.0f : (in.uv.x - 0.5f) * 2.0f)
        : in.uv.x;

    // Normalized eye coordinates: [-1, 1], +Y is up.
    float2 p = float2(localX * 2.0f - 1.0f, 1.0f - in.uv.y * 2.0f);
    if (u.isStereo == 1) {
        p.x += (eye == 0) ? -u.ipdShift : u.ipdShift;
        p.y += u.verticalOffset;
        p /= max(0.35f, u.eyeScale);
        if (abs(p.x) > 1.0f || abs(p.y) > 1.0f) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
    }

    float eyeWidth = (u.isStereo == 1) ? (u.resolution.x * 0.5f) : u.resolution.x;
    float eyeAspect = eyeWidth / max(1.0f, u.resolution.y);
    float2 pc = float2(p.x * eyeAspect, p.y);
    float2 pd = pc;

    float vignette = 1.0f;
    if (u.isStereo == 1) {
        if (u.distortionK1 > 0.0005f || u.distortionK2 > 0.0005f) {
            float r2 = dot(pc, pc) / max(1.0f, eyeAspect * eyeAspect);
            float distScale = 1.0f + u.distortionK1 * r2 + u.distortionK2 * r2 * r2;
            pd = pc * distScale;
            if (abs(pd.x) > eyeAspect || abs(pd.y) > 1.0f) {
                return float4(0.0f, 0.0f, 0.0f, 1.0f);
            }
        }
        if (u.vignetteStrength > 0.005f) {
            float edge = max(abs(pd.x) / max(0.001f, eyeAspect), abs(pd.y));
            float fade = 1.0f - smoothstep(1.0f - 0.28f * u.vignetteStrength, 1.0f, edge);
            vignette = mix(1.0f, fade, u.vignetteStrength);
        }
    }

    float3 rayCam = normalize(float3(pd.x * u.tanHalfFov, pd.y * u.tanHalfFov, -1.0f));
    float3 dir = normalize(u.rotMatrix * rayCam);

    float lon = atan2(dir.x, -dir.z);
    float lat = asin(clamp(dir.y, -1.0f, 1.0f));

    float uCoord = 0.5f + lon / (2.0f * PI);
    float vCoord = 0.5f - lat / PI;

    if (u.hasVideo == 0) {
        float4 grid = renderCalibrationGrid(uCoord, vCoord, dir, eye, u.isStereo);
        return float4(grid.rgb * vignette, 1.0f);
    }

    int effectiveEye = (u.swapEyes == 1) ? (1 - eye) : eye;
    float2 texUv = float2(uCoord, vCoord);

    if (u.projectionMode == 1) {
        // 360° 3D Over-Under
        texUv = float2(uCoord, effectiveEye == 0 ? vCoord * 0.5f : 0.5f + vCoord * 0.5f);
    } else if (u.projectionMode == 2) {
        // 360° 3D Side-by-Side
        texUv = float2(effectiveEye == 0 ? uCoord * 0.5f : 0.5f + uCoord * 0.5f, vCoord);
    } else if (u.projectionMode == 3) {
        // 180° 3D Side-by-Side (VR180)
        float u180 = 0.5f + lon / PI;
        if (u180 < 0.0f || u180 > 1.0f) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        texUv = float2(effectiveEye == 0 ? u180 * 0.5f : 0.5f + u180 * 0.5f, vCoord);
    } else if (u.projectionMode == 4) {
        // 180° 3D Over-Under
        float u180 = 0.5f + lon / PI;
        if (u180 < 0.0f || u180 > 1.0f) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        texUv = float2(u180, effectiveEye == 0 ? vCoord * 0.5f : 0.5f + vCoord * 0.5f);
    } else if (u.projectionMode == 5) {
        // 180° 2D Mono
        float u180 = 0.5f + lon / PI;
        if (u180 < 0.0f || u180 > 1.0f) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        texUv = float2(u180, vCoord);
    }

    float3 rgb;
    if (u.pixelFormatMode == 1 || u.pixelFormatMode == 2) {
        float y = videoTex.sample(texSampler, texUv).r;
        float cb;
        float cr;
        if (u.pixelFormatMode == 1) {
            float2 cbcr = chromaTex.sample(texSampler, texUv).rg;
            cb = cbcr.x - 0.5f;
            cr = cbcr.y - 0.5f;
        } else {
            cb = chromaTex.sample(texSampler, texUv).r - 0.5f;
            cr = chromaVTex.sample(texSampler, texUv).r - 0.5f;
        }
        if (u.isFullRange == 1) {
            rgb.r = y + 1.5748f * cr;
            rgb.g = y - 0.1873f * cb - 0.4681f * cr;
            rgb.b = y + 1.8556f * cb;
        } else {
            float yv = 1.164384f * (y - 16.0f / 255.0f);
            rgb.r = yv + 1.792741f * cr;
            rgb.g = yv - 0.213249f * cb - 0.532909f * cr;
            rgb.b = yv + 2.112402f * cb;
        }
        rgb = clamp(rgb, 0.0f, 1.0f);
    } else {
        rgb = videoTex.sample(texSampler, texUv).rgb;
    }
    return float4(rgb * vignette, 1.0f);
}
