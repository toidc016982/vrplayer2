#include <metal_stdlib>
using namespace metal;

constant float PI = 3.14159265359f;

struct VRUniforms {
    float3x3 rotMatrix;
    float2 resolution;
    float2 texelSize;
    float tanHalfFov;
    float distortionK1;
    float distortionK2;
    float ipdShift;
    float verticalOffset;
    float eyeScale;
    float vignetteStrength;
    float stereoConvergence;
    float sharpness;
    float contrast;
    float saturation;
    float brightness;
    int32_t isStereo;
    int32_t projectionMode;
    int32_t swapEyes;
    int32_t hasVideo;
    int32_t showCenterLine;
    int32_t pixelFormatMode;
    int32_t isFullRange;
    int32_t colorMatrixMode;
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

static float4 sampleCatmullRom(
    texture2d<float> tex,
    sampler s,
    float2 uv,
    float2 texelSize,
    float2 uvMin,
    float2 uvMax
) {
    float2 halfTexel = texelSize * 0.5f;
    float2 clampMin = uvMin + halfTexel;
    float2 clampMax = uvMax - halfTexel;

    float2 samplePos = uv / texelSize;
    float2 texPos1 = floor(samplePos - 0.5f) + 0.5f;
    float2 f = samplePos - texPos1;

    float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));
    float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);
    float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));
    float2 w3 = f * f * (-0.5f + 0.5f * f);

    float2 w12 = w1 + w2;
    float2 offset12 = w2 / max(w12, float2(1e-5f));

    float2 texPos0 = clamp((texPos1 - 1.0f) * texelSize, clampMin, clampMax);
    float2 texPos3 = clamp((texPos1 + 2.0f) * texelSize, clampMin, clampMax);
    float2 texPos12 = clamp((texPos1 + offset12) * texelSize, clampMin, clampMax);

    float4 result = float4(0.0f);
    float wSum = 0.0f;

    float wc = w12.x * w12.y;
    result += tex.sample(s, float2(texPos12.x, texPos12.y)) * wc;
    wSum += wc;

    float wt = w12.x * w0.y;
    result += tex.sample(s, float2(texPos12.x, texPos0.y)) * wt;
    wSum += wt;

    float wb = w12.x * w3.y;
    result += tex.sample(s, float2(texPos12.x, texPos3.y)) * wb;
    wSum += wb;

    float wl = w0.x * w12.y;
    result += tex.sample(s, float2(texPos0.x, texPos12.y)) * wl;
    wSum += wl;

    float wr = w3.x * w12.y;
    result += tex.sample(s, float2(texPos3.x, texPos12.y)) * wr;
    wSum += wr;

    return result / max(wSum, 1e-5f);
}

static float sampleLuma(
    texture2d<float> videoTex,
    sampler s,
    float2 uv,
    int32_t pixelFormatMode
) {
    if (pixelFormatMode == 1 || pixelFormatMode == 2) {
        return videoTex.sample(s, uv).r;
    }
    float3 rgb = videoTex.sample(s, uv).rgb;
    return dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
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

    int effectiveEye = (u.swapEyes == 1) ? (1 - eye) : eye;
    bool isStereoProjection = (u.projectionMode != 0 && u.projectionMode != 5);
    float convLon = (u.isStereo == 1 && isStereoProjection)
        ? (effectiveEye == 0 ? -u.stereoConvergence : u.stereoConvergence)
        : 0.0f;

    float lon = atan2(dir.x, -dir.z);
    float lat = asin(clamp(dir.y, -1.0f, 1.0f));

    float uCoord = fract(0.5f + (lon + convLon) / (2.0f * PI));
    float vCoord = 0.5f - lat / PI;

    if (u.hasVideo == 0) {
        float4 grid = renderCalibrationGrid(uCoord, vCoord, dir, eye, u.isStereo);
        return float4(grid.rgb * vignette, 1.0f);
    }

    float2 texUv = float2(uCoord, vCoord);
    float2 uvMin = float2(0.0f, 0.0f);
    float2 uvMax = float2(1.0f, 1.0f);

    if (u.projectionMode == 1) {
        // 360° 3D Over-Under
        float yOff = (effectiveEye == 0) ? 0.0f : 0.5f;
        texUv = float2(uCoord, yOff + vCoord * 0.5f);
        uvMin = float2(0.0f, yOff);
        uvMax = float2(1.0f, yOff + 0.5f);
    } else if (u.projectionMode == 2) {
        // 360° 3D Side-by-Side
        float xOff = (effectiveEye == 0) ? 0.0f : 0.5f;
        texUv = float2(xOff + uCoord * 0.5f, vCoord);
        uvMin = float2(xOff, 0.0f);
        uvMax = float2(xOff + 0.5f, 1.0f);
    } else if (u.projectionMode == 3) {
        // 180° 3D Side-by-Side (VR180)
        float u180 = 0.5f + (lon + convLon) / PI;
        if (u180 < 0.0f || u180 > 1.0f) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        float xOff = (effectiveEye == 0) ? 0.0f : 0.5f;
        texUv = float2(xOff + u180 * 0.5f, vCoord);
        uvMin = float2(xOff, 0.0f);
        uvMax = float2(xOff + 0.5f, 1.0f);
    } else if (u.projectionMode == 4) {
        // 180° 3D Over-Under
        float u180 = 0.5f + (lon + convLon) / PI;
        if (u180 < 0.0f || u180 > 1.0f) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        float yOff = (effectiveEye == 0) ? 0.0f : 0.5f;
        texUv = float2(u180, yOff + vCoord * 0.5f);
        uvMin = float2(0.0f, yOff);
        uvMax = float2(1.0f, yOff + 0.5f);
    } else if (u.projectionMode == 5) {
        // 180° 2D Mono
        float u180 = 0.5f + (lon + convLon) / PI;
        if (u180 < 0.0f || u180 > 1.0f) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        texUv = float2(u180, vCoord);
    } else if (u.projectionMode == 6 || u.projectionMode == 7 || u.projectionMode == 8) {
        // Fisheye 180° / 190° / 200° (MKX200) 3D Side-by-Side
        float c = cos(convLon);
        float s = sin(convLon);
        float3 dirConv = float3(dir.x * c - dir.z * s, dir.y, dir.x * s + dir.z * c);
        float halfFovDeg = (u.projectionMode == 6) ? 90.0f : ((u.projectionMode == 7) ? 95.0f : 100.0f);
        float halfFovRad = halfFovDeg * (PI / 180.0f);
        float theta = acos(clamp(-dirConv.z, -1.0f, 1.0f));
        if (theta > halfFovRad) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        float r = (theta / halfFovRad) * 0.5f;
        float phi = atan2(dirConv.y, dirConv.x);
        float fu = 0.5f + r * cos(phi);
        float fv = 0.5f - r * sin(phi);
        float xOff = (effectiveEye == 0) ? 0.0f : 0.5f;
        texUv = float2(xOff + fu * 0.5f, fv);
        uvMin = float2(xOff, 0.0f);
        uvMax = float2(xOff + 0.5f, 1.0f);
    }

    // Sample center texel via 5-tap Catmull-Rom Bicubic (clamped per eye) to eliminate square pixel/block artifacts.
    float4 centerSample = (u.texelSize.x > 0.0f && u.texelSize.y > 0.0f)
        ? sampleCatmullRom(videoTex, texSampler, texUv, u.texelSize, uvMin, uvMax)
        : videoTex.sample(texSampler, texUv);
    float centerLuma = (u.pixelFormatMode == 1 || u.pixelFormatMode == 2)
        ? centerSample.r
        : dot(centerSample.rgb, float3(0.2126f, 0.7152f, 0.0722f));

    // Luma-only Contrast Adaptive Sharpening (CAS) with anti-ringing clamp inside active eye UV bounds.
    float sharpenDelta = 0.0f;
    if (u.sharpness > 0.01f && u.texelSize.x > 0.0f && u.texelSize.y > 0.0f) {
        float2 halfTexel = u.texelSize * 0.5f;
        float2 lumaMin = uvMin + halfTexel;
        float2 lumaMax = uvMax - halfTexel;
        float2 dx = float2(u.texelSize.x, 0.0f);
        float2 dy = float2(0.0f, u.texelSize.y);
        float lc = centerLuma;
        float ll = sampleLuma(videoTex, texSampler, clamp(texUv - dx, lumaMin, lumaMax), u.pixelFormatMode);
        float lr = sampleLuma(videoTex, texSampler, clamp(texUv + dx, lumaMin, lumaMax), u.pixelFormatMode);
        float lt = sampleLuma(videoTex, texSampler, clamp(texUv - dy, lumaMin, lumaMax), u.pixelFormatMode);
        float lb = sampleLuma(videoTex, texSampler, clamp(texUv + dy, lumaMin, lumaMax), u.pixelFormatMode);

        float mn = min(lc, min(min(ll, lr), min(lt, lb)));
        float mx = max(lc, max(max(ll, lr), max(lt, lb)));
        float amp = clamp(min(mn, 1.0f - mx) / max(mx, 0.001f), 0.0f, 1.0f);
        float w = sqrt(amp) * (-0.16f * u.sharpness);
        float avgN = 0.25f * (ll + lr + lt + lb);
        sharpenDelta = clamp((lc - avgN) * (-w * 4.0f), -0.12f, 0.12f);
    }

    float3 rgb;
    if (u.pixelFormatMode == 1 || u.pixelFormatMode == 2) {
        float y = clamp(centerSample.r + sharpenDelta, 0.0f, 1.0f);
        float cb;
        float cr;
        if (u.pixelFormatMode == 1) {
            float2 cbcr = (u.texelSize.x > 0.0f && u.texelSize.y > 0.0f)
                ? sampleCatmullRom(chromaTex, texSampler, texUv, u.texelSize * 2.0f, uvMin, uvMax).rg
                : chromaTex.sample(texSampler, texUv).rg;
            cb = cbcr.x - 0.5f;
            cr = cbcr.y - 0.5f;
        } else {
            float2 chromaUV = clamp(texUv, uvMin + u.texelSize, uvMax - u.texelSize);
            cb = chromaTex.sample(texSampler, chromaUV).r - 0.5f;
            cr = chromaVTex.sample(texSampler, chromaUV).r - 0.5f;
        }

        if (u.colorMatrixMode == 1) {
            // ITU-R BT.601
            if (u.isFullRange == 1) {
                rgb.r = y + 1.402000f * cr;
                rgb.g = y - 0.344136f * cb - 0.714136f * cr;
                rgb.b = y + 1.772000f * cb;
            } else {
                float yv = 1.164384f * (y - 16.0f / 255.0f);
                rgb.r = yv + 1.596027f * cr;
                rgb.g = yv - 0.391762f * cb - 0.812968f * cr;
                rgb.b = yv + 2.017232f * cb;
            }
        } else if (u.colorMatrixMode == 2) {
            // ITU-R BT.2020
            if (u.isFullRange == 1) {
                rgb.r = y + 1.474600f * cr;
                rgb.g = y - 0.164553f * cb - 0.571353f * cr;
                rgb.b = y + 1.881400f * cb;
            } else {
                float yv = 1.164384f * (y - 16.0f / 255.0f);
                rgb.r = yv + 1.678674f * cr;
                rgb.g = yv - 0.187326f * cb - 0.650424f * cr;
                rgb.b = yv + 2.141772f * cb;
            }
        } else {
            // ITU-R BT.709
            if (u.isFullRange == 1) {
                rgb.r = y + 1.574800f * cr;
                rgb.g = y - 0.187324f * cb - 0.468124f * cr;
                rgb.b = y + 1.855600f * cb;
            } else {
                float yv = 1.164384f * (y - 16.0f / 255.0f);
                rgb.r = yv + 1.792741f * cr;
                rgb.g = yv - 0.213249f * cb - 0.532909f * cr;
                rgb.b = yv + 2.112402f * cb;
            }
        }
        rgb = clamp(rgb, 0.0f, 1.0f);
    } else {
        rgb = centerSample.rgb + sharpenDelta;
        rgb = clamp(rgb, 0.0f, 1.0f);
    }

    // Contrast, Brightness, and Saturation adjustments
    rgb = (rgb - 0.5f) * u.contrast + 0.5f + u.brightness;
    float lum = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    rgb = mix(float3(lum), rgb, u.saturation);
    rgb = clamp(rgb, 0.0f, 1.0f);

    // Subtle triangular 8-bit dithering to eliminate banding / square compression blocks in dark gradients.
    float2 dPos = in.position.xy;
    float r1 = fract(sin(dot(dPos, float2(12.9898f, 78.233f))) * 43758.5453f);
    float r2 = fract(sin(dot(dPos + float2(1.0f, 1.0f), float2(12.9898f, 78.233f))) * 43758.5453f);
    float dither = (r1 + r2 - 1.0f) * (0.5f / 255.0f);

    return float4(clamp(rgb * vignette + dither, 0.0f, 1.0f), 1.0f);
}
