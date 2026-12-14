import Foundation
import simd

/// Active GPU shader mode for the full-width Touch Bar OLED canvas.
public enum BarShaderMode: Float, Sendable {
    /// Mode 0: True-black #000000 canvas + optional edge-breath notification glow,
    /// touch-follow luminous spotlight, and 2px bottom neon progress bar.
    case ambient = 0.0
    /// Mode 1: 60 FPS GPU multi-ribbon OLED aurora wave (Handy FFT / Demo Aurora).
    case aurora = 1.0
    /// Mode 2: Full-width liquid neon slider wave / toast glow (Volume / Brightness / Toast).
    case hudSlider = 2.0
}

/// 16-byte aligned uniform block shared 1:1 between Swift and Metal Shading Language (160 bytes).
/// Every member is a `SIMD4<Float>` (`float4` in MSL) to guarantee identical padding across Swift 6 and MSL.
public struct BarShaderUniforms: Equatable, Sendable {
    /// x = width (px), y = height (px), z = animation time (s), w = mode (0=ambient, 1=aurora, 2=hudSlider)
    public var params0: SIMD4<Float>
    /// x = subMode (aurora: 0=rec/demo, 1=transcribing, 2=processing; hud: 0=vol, 1=bright, 2=toast),
    /// y = hudLevel (0..1), z = hudAlpha (0..1), w = hudMuted (0 or 1)
    public var params1: SIMD4<Float>
    /// x = touchX (-1 or 0..1), y = touchIntensity (0..1), z = progressValue (-1 or 0..1), w = notifyIntensity (0..1)
    public var params2: SIMD4<Float>
    /// rgb = notification accent color (0..1), a = auroraFade (0..1)
    public var notifyColor: SIMD4<Float>
    /// rgb = progress bar accent color (0..1), a = smoothed audio energy (0..1)
    public var progressColor: SIMD4<Float>
    /// rgb = HUD toast/slider custom accent color (0..1), a = subtle extra phase/pulse
    public var hudAccent: SIMD4<Float>
    /// 16 smoothed FFT bins packed into four float4 registers (indices 0..15).
    public var levels0: SIMD4<Float>
    public var levels1: SIMD4<Float>
    public var levels2: SIMD4<Float>
    public var levels3: SIMD4<Float>

    public init(
        resolution: SIMD2<Float> = SIMD2<Float>(2008, 60),
        time: Float = 0,
        mode: BarShaderMode = .ambient
    ) {
        self.params0 = SIMD4<Float>(resolution.x, resolution.y, time, mode.rawValue)
        self.params1 = SIMD4<Float>(0, 0, 0, 0)
        self.params2 = SIMD4<Float>(-1, 0, -1, 0)
        self.notifyColor = SIMD4<Float>(0.22, 0.74, 0.97, 0)
        self.progressColor = SIMD4<Float>(0.22, 0.74, 0.97, 0)
        self.hudAccent = SIMD4<Float>(0.22, 0.74, 0.97, 0)
        self.levels0 = .zero
        self.levels1 = .zero
        self.levels2 = .zero
        self.levels3 = .zero
    }

    public mutating func setLevels(_ bins: [Float]) {
        @inline(__always)
        func value(_ i: Int) -> Float {
            guard i < bins.count else { return 0 }
            let v = bins[i]
            return v.isFinite ? min(1, max(0, v)) : 0
        }
        levels0 = SIMD4<Float>(value(0), value(1), value(2), value(3))
        levels1 = SIMD4<Float>(value(4), value(5), value(6), value(7))
        levels2 = SIMD4<Float>(value(8), value(9), value(10), value(11))
        levels3 = SIMD4<Float>(value(12), value(13), value(14), value(15))
    }
}

/// Runtime-compiled Metal Shading Language source for BarOS.
/// Compiled via `MTLDevice.makeLibrary(source:options:)` — requires ZERO Xcode.app / `metal` CLI tools.
public enum BarMetalShaders {
    public static let vertexFunctionName = "barFullscreenVertex"
    public static let fragmentFunctionName = "barOLEDFragment"

    public static let source: String = #"""
#include <metal_stdlib>
using namespace metal;

constant float kPi = 3.14159265359f;

struct BarShaderUniforms {
    float4 params0;       // x=resX, y=resY, z=time, w=mode (0=ambient, 1=aurora, 2=hud)
    float4 params1;       // x=subMode, y=hudLevel, z=hudAlpha, w=hudMuted
    float4 params2;       // x=touchX, y=touchIntensity, z=progressVal, w=notifyIntensity
    float4 notifyColor;   // rgb=notifyAccent, a=auroraFade
    float4 progressColor; // rgb=progressAccent, a=audioEnergy
    float4 hudAccent;     // rgb=hudAccent, a=reserved
    float4 levels0;       // FFT bins 0..3
    float4 levels1;       // FFT bins 4..7
    float4 levels2;       // FFT bins 8..11
    float4 levels3;       // FFT bins 12..15
};

struct VertexOut {
    float4 position [[position]];
    float2 uv; // (0,0) bottom-left .. (1,1) top-right
};

vertex VertexOut barFullscreenVertex(uint vid [[vertex_id]]) {
    const float2 positions[3] = {
        float2(-1.0f, -1.0f),
        float2( 3.0f, -1.0f),
        float2(-1.0f,  3.0f)
    };
    VertexOut out;
    float2 p = positions[vid];
    out.position = float4(p, 0.0f, 1.0f);
    out.uv = (p + 1.0f) * 0.5f;
    return out;
}

static inline float getBin(constant BarShaderUniforms& u, int idx) {
    idx = clamp(idx, 0, 15);
    int vecIdx = idx >> 2;
    int comp = idx & 3;
    float4 v = (vecIdx == 0) ? u.levels0 :
               (vecIdx == 1) ? u.levels1 :
               (vecIdx == 2) ? u.levels2 : u.levels3;
    return (comp == 0) ? v.x :
           (comp == 1) ? v.y :
           (comp == 2) ? v.z : v.w;
}

static inline float sampleFFT(constant BarShaderUniforms& u, float normPos) {
    float f = clamp(normPos, 0.0f, 1.0f) * 15.0f;
    int i0 = int(floor(f));
    int i1 = min(i0 + 1, 15);
    float frac = f - float(i0);
    return mix(getBin(u, i0), getBin(u, i1), frac);
}

// Evaluates a single glowing OLED aurora wave ribbon with 3-tier Gaussian bloom
// (wide OLED halo + medium neon glow + white-hot core).
static inline float3 evalRibbon(
    float2 uv,
    float t,
    float env,
    float localMod,
    float freq,
    float speed,
    float phaseOff,
    float amp,
    float3 col,
    float intensity
) {
    float wave =
        sin(uv.x * kPi * freq + t * speed + phaseOff) * 0.64f +
        sin(uv.x * kPi * (freq * 1.85f) - t * (speed * 1.35f) + phaseOff * 1.7f) * 0.36f;

    float yCenter = 0.5f + wave * env * localMod * amp;
    float d = abs(uv.y - yCenter);

    float core = exp(-d * d * 960.0f);
    float glow = exp(-d * d * 88.0f);
    float halo = exp(-d * d * 15.0f);

    float edgeMask = smoothstep(0.0f, 0.08f, env);
    float3 hotCoreCol = min(float3(1.0f), col + float3(0.42f));

    float3 contrib =
        col * (halo * 0.24f + glow * 0.58f) +
        hotCoreCol * (core * 0.96f);

    return contrib * intensity * edgeMask;
}

// ============================================================================
// Mode 0: True-Black Ambient / Base OLED Surface
// ============================================================================
static inline float3 renderAmbient(float2 uv, constant BarShaderUniforms& u) {
    float2 res = max(u.params0.xy, float2(1.0f));
    float t = u.params0.z;
    float aspect = res.x / res.y;

    float3 color = float3(0.0f);

    // 1. Soft OLED edge-breath glow on the right edge when a notification is active
    float notifyIntensity = clamp(u.params2.w, 0.0f, 1.0f);
    if (notifyIntensity > 0.001f) {
        float breath = 0.52f + 0.48f * sin(t * 2.8f);
        float rightDist = max(0.0f, 1.0f - uv.x);
        float vertBell = pow(max(1e-5f, sin(kPi * uv.y)), 0.72f);

        float bleed = exp(-rightDist * 26.0f) * vertBell * 0.40f;
        float rim = exp(-rightDist * 310.0f) * vertBell * 0.96f;
        float rimShimmer = 0.86f + 0.14f * sin(uv.y * 8.0f - t * 4.2f);
        color += u.notifyColor.rgb * (bleed + rim * rimShimmer) * breath * notifyIntensity;
    }

    // 2. Subtle touch-follow luminous spotlight under finger
    float touchX = u.params2.x;
    float touchIntensity = clamp(u.params2.y, 0.0f, 1.0f);
    if (touchIntensity > 0.001f && touchX >= 0.0f) {
        float dx = (uv.x - touchX) * aspect;
        float dy = uv.y - 0.5f;
        float spot = exp(-(dx * dx * 0.16f + dy * dy * 2.4f));
        float bottomSheen = exp(-dx * dx * 0.34f) * exp(-uv.y * 13.0f);
        float3 touchCol = float3(0.26f, 0.78f, 1.0f);
        color += touchCol * (spot * 0.22f + bottomSheen * 0.32f) * touchIntensity;
    }

    // 3. Razor-thin 2px bottom neon progress bar when state.progress != nil
    float progressVal = u.params2.z;
    if (progressVal >= 0.0f) {
        float p = clamp(progressVal, 0.0f, 1.0f);
        float py = uv.y * res.y; // 0 at bottom edge, 60 at top (@2x)

        // Subtle full-width base hairline track
        float trackMask = 1.0f - smoothstep(1.0f, 2.2f, py);
        color += u.progressColor.rgb * (trackMask * 0.07f);

        if (p > 0.001f) {
            float fillMask = 1.0f - smoothstep(max(0.0f, p - 0.002f), p + 0.002f, uv.x);
            float barCore = (1.0f - smoothstep(1.4f, 2.5f, py)) * fillMask;
            float barBloom = exp(-max(0.0f, py - 1.0f) * 0.46f) * fillMask * 0.30f;

            float tipDx = (uv.x - p) * aspect;
            float tipGlow = exp(-(tipDx * tipDx * 11.0f + py * py * 0.07f));
            float shimmer = 0.90f + 0.10f * sin(uv.x * 30.0f - t * 5.2f);
            float3 hotTip = min(float3(1.0f), u.progressColor.rgb + float3(0.45f));

            color += u.progressColor.rgb * (barCore * 0.98f * shimmer + barBloom)
                   + hotTip * (tipGlow * 0.78f);
        }
    }

    return color;
}

// ============================================================================
// Mode 1: 60 FPS GPU Multi-Ribbon OLED Aurora (Handy / Demo Aurora)
// ============================================================================
static inline float3 renderAurora(float2 uv, constant BarShaderUniforms& u) {
    float t = u.params0.z;
    float subMode = u.params1.x; // 0=recording/demo, 1=transcribing, 2=processing
    float fade = clamp(u.notifyColor.a, 0.0f, 1.0f);
    float energy = clamp(u.progressColor.a, 0.0f, 1.0f);

    // Smooth Hann-like edge taper so the aurora melts into pure #000000 OLED at both ends
    float env = pow(max(1e-5f, sin(kPi * uv.x)), 1.55f);
    float3 color = float3(0.0f);

    if (subMode < 0.5f) {
        // ------------------------------------------------------------------
        // SubMode 0: Recording / Demo Aurora (Electric Cyan / Magenta / Violet)
        // ------------------------------------------------------------------
        float breathe = 0.5f + 0.5f * sin(t * 3.0f);
        float distFromCenter = abs(uv.x - 0.5f); // 0..0.5
        float fftLocal = sampleFFT(u, distFromCenter * 2.0f);
        float localMod = 0.55f + 1.18f * fftLocal;

        // 1. Center-mirrored glowing FFT harmonic micro-bars along the spine
        if (distFromCenter < 0.27f) {
            float normCenter = distFromCenter / 0.27f;
            float barCoord = normCenter * 16.0f;
            int barIdx = clamp(int(floor(barCoord)), 0, 15);
            float barLocalX = fract(barCoord) - 0.5f;

            float binVal = getBin(u, barIdx);
            float idle = 0.07f + 0.05f * sin(t * 2.6f + float(barIdx) * 0.45f);
            float level = max(idle, binVal);
            float taper = 1.0f - (float(barIdx) / 16.0f) * 0.52f;
            float halfBarH = max(0.045f, level * taper * 0.40f);

            float horizMask = 1.0f - smoothstep(0.14f, 0.28f, abs(barLocalX));
            float vertDist = abs(uv.y - 0.5f);
            float vertMask = 1.0f - smoothstep(max(0.0f, halfBarH - 0.03f), halfBarH + 0.045f, vertDist);

            float tCol = float(barIdx) / 15.0f;
            // Coral-magenta center -> electric violet mid -> electric cyan outer
            float3 midCol = float3(0.62f, 0.28f, 1.0f);
            float3 barCol = (tCol < 0.5f)
                ? mix(float3(1.0f, 0.20f, 0.52f), midCol, tCol * 2.0f)
                : mix(midCol, float3(0.0f, 0.90f, 1.0f), (tCol - 0.5f) * 2.0f);

            float barAlpha = (0.18f + 0.48f * level) * horizMask * vertMask;
            color += barCol * barAlpha;
        }

        // 2. Subtle ambient vocal plasma bed
        float bedGlow = exp(-abs(uv.y - 0.5f) * 5.0f) * env * (0.06f + 0.16f * energy);
        float3 bedTint = mix(float3(0.45f, 0.12f, 0.85f), float3(0.0f, 0.65f, 0.95f), uv.x);
        color += bedTint * bedGlow;

        // 3. Four additive OLED aurora ribbons
        float ampPrimary = 0.14f + breathe * 0.05f + energy * 0.34f;
        float ampSecond  = 0.11f + breathe * 0.04f + energy * 0.28f;
        float ampThird   = 0.09f + breathe * 0.03f + energy * 0.24f;
        float ampUnder   = 0.12f + energy * 0.22f;

        // Hot Magenta / Coral vocal primary ribbon
        color += evalRibbon(uv, t, env, localMod, 3.6f,  5.2f, 0.0f, ampPrimary, float3(1.00f, 0.18f, 0.52f), 0.96f);
        // Electric Violet counter-flowing harmonic ribbon
        color += evalRibbon(uv, t, env, localMod, 4.8f, -4.1f, 2.1f, ampSecond,  float3(0.60f, 0.28f, 1.00f), 0.88f);
        // Electric Cyan high-frequency shimmer ribbon
        color += evalRibbon(uv, t, env, localMod, 6.2f,  6.4f, 4.2f, ampThird,   float3(0.00f, 0.90f, 1.00f), 0.86f);
        // Deep Sky / Indigo silk under-wave
        color += evalRibbon(uv, t, env, 0.85f + 0.4f * fftLocal, 2.4f, -2.9f, 1.1f, ampUnder, float3(0.18f, 0.45f, 1.00f), 0.45f);
    } else if (subMode < 1.5f) {
        // ------------------------------------------------------------------
        // SubMode 1: Transcribing (Warm Gold / Amber Sweep)
        // ------------------------------------------------------------------
        // Subtle warm amber horizon filament
        float horizon = exp(-abs(uv.y - 0.5f) * 52.0f) * env * 0.22f;
        color += float3(0.96f, 0.62f, 0.06f) * horizon;

        // Ping-pong warm gold/ivory warp comet with directional luminous trail
        float cometPos = 0.5f + 0.43f * sin(t * 4.2f);
        float cometDir = cos(t * 4.2f);
        float dx = uv.x - cometPos;
        float tailTightness = (dx * cometDir < 0.0f) ? 6.2f : 22.0f;
        float dy = (uv.y - 0.5f) * 2.3f;

        float cometTrail = exp(-(dx * dx * tailTightness * tailTightness + dy * dy * 3.8f));
        float cometCore  = exp(-(dx * dx * 1600.0f + dy * dy * 24.0f));
        color += float3(0.96f, 0.58f, 0.05f) * (cometTrail * 0.92f);
        color += float3(1.00f, 0.95f, 0.78f) * (cometCore * 1.15f);

        // Flowing liquid gold & deep amber ribbons
        color += evalRibbon(uv, t, env, 1.0f, 4.8f,  8.6f, 0.0f, 0.25f, float3(1.00f, 0.76f, 0.16f), 0.92f);
        color += evalRibbon(uv, t, env, 1.0f, 3.2f, -6.8f, 1.8f, 0.21f, float3(0.96f, 0.44f, 0.04f), 0.78f);
        color += evalRibbon(uv, t, env, 1.0f, 6.4f, 10.2f, 3.5f, 0.14f, float3(1.00f, 0.90f, 0.52f), 0.50f);
    } else {
        // ------------------------------------------------------------------
        // SubMode 2: Processing (Emerald / Teal Pulse)
        // ------------------------------------------------------------------
        float pulse = 0.68f + 0.32f * sin(t * 3.8f);
        float radialDist = abs(uv.x - 0.5f);
        float ripple = 0.5f + 0.5f * sin(radialDist * 28.0f - t * 6.2f);

        // Outward-traveling emerald/teal plasma pulse bed
        float bedGlow = exp(-abs(uv.y - 0.5f) * 7.5f) * env * (0.10f + 0.18f * ripple) * pulse;
        color += mix(float3(0.06f, 0.76f, 0.48f), float3(0.08f, 0.72f, 0.78f), radialDist * 2.0f) * bedGlow;

        // Silky additive emerald / teal / mint ribbons
        color += evalRibbon(uv, t, env, 1.0f, 3.2f,  4.4f, 0.0f, 0.28f * pulse, float3(0.13f, 0.77f, 0.37f), 0.94f);
        color += evalRibbon(uv, t, env, 1.0f, 4.6f, -3.6f, 2.2f, 0.24f * pulse, float3(0.08f, 0.72f, 0.66f), 0.86f);
        color += evalRibbon(uv, t, env, 1.0f, 6.2f,  5.6f, 4.0f, 0.18f,         float3(0.24f, 0.94f, 0.74f), 0.74f);
    }

    // Filmic soft highlight compression so overlapping ribbons glow hot without harsh clipping,
    // while exact zero remains pure #000000 OLED black.
    color = 1.0f - exp(-color * 1.18f);
    return color * fade;
}

// ============================================================================
// Mode 2: Liquid Metal Volume / Brightness / Toast Slider Wave
// ============================================================================
static inline float3 renderHUDSlider(float2 uv, constant BarShaderUniforms& u) {
    float2 res = max(u.params0.xy, float2(1.0f));
    float t = u.params0.z;
    float aspect = res.x / res.y;

    float subMode = u.params1.x; // 0=volume, 1=brightness, 2=toast
    float level = clamp(u.params1.y, 0.0f, 1.0f);
    float hudAlpha = clamp(u.params1.z, 0.0f, 1.0f);
    float muted = u.params1.w;

    if (hudAlpha <= 0.001f) {
        return float3(0.0f);
    }

    float3 color = float3(0.0f);

    if (subMode >= 1.5f) {
        // Toast glow: minimalist centered accent sheen + delicate top/bottom neon filaments
        float hEnv = pow(max(1e-5f, sin(kPi * uv.x)), 1.6f);
        float centerBloom = exp(-abs(uv.y - 0.5f) * 4.2f) * hEnv * 0.20f;
        float bottomLine = exp(-uv.y * 28.0f) * hEnv * 0.72f;
        float topLine = exp(-(1.0f - uv.y) * 28.0f) * hEnv * 0.35f;
        float shimmer = 0.88f + 0.12f * sin(uv.x * 16.0f - t * 4.0f);
        color = u.hudAccent.rgb * (centerBloom + (bottomLine + topLine) * shimmer);
        return color * hudAlpha;
    }

    // Palette selection: Cyan for Volume, Crimson pulse for Muted, Warm Amber/White for Brightness
    float3 primaryCol;
    float3 secondaryCol;
    float3 crestCol;
    float mutePulse = 1.0f;

    if (subMode < 0.5f) {
        if (muted > 0.5f) {
            primaryCol   = float3(0.94f, 0.22f, 0.28f);
            secondaryCol = float3(0.68f, 0.08f, 0.16f);
            crestCol     = float3(1.00f, 0.72f, 0.76f);
            mutePulse    = 0.52f + 0.48f * sin(t * 6.5f);
        } else {
            primaryCol   = float3(0.18f, 0.78f, 1.00f);
            secondaryCol = float3(0.02f, 0.46f, 0.88f);
            crestCol     = float3(0.84f, 0.98f, 1.00f);
        }
    } else {
        primaryCol   = float3(0.98f, 0.68f, 0.14f);
        secondaryCol = float3(0.94f, 0.46f, 0.05f);
        crestCol     = float3(1.00f, 0.97f, 0.86f);
    }

    const float marginL = 0.025f;
    const float marginR = 0.975f;
    float fillX = mix(marginL, marginR, level);

    float inTrack = smoothstep(marginL - 0.004f, marginL + 0.004f, uv.x)
                  * (1.0f - smoothstep(marginR - 0.004f, marginR + 0.004f, uv.x));

    // 1. Subtle dark-glass base hairline rail near bottom edge (py ~ 3px)
    float py = uv.y * res.y;
    float railDy = py - 3.0f;
    float railMask = exp(-railDy * railDy * 0.45f) * inTrack;
    color += primaryCol * (railMask * 0.10f * mutePulse);

    // 2. Filled glowing liquid bar + flowing neon wave across [marginL .. fillX]
    float fillMask = smoothstep(marginL - 0.004f, marginL + 0.004f, uv.x)
                   * (1.0f - smoothstep(max(marginL - 0.003f, fillX - 0.003f), fillX + 0.003f, uv.x));

    if (level > 0.001f || muted > 0.5f) {
        float activeFill = (muted > 0.5f) ? max(fillMask, inTrack * 0.28f) : fillMask;
        float fillFrac = clamp((uv.x - marginL) / max(0.001f, fillX - marginL), 0.0f, 1.0f);
        float3 barGrad = mix(secondaryCol, primaryCol, fillFrac);

        // Crisp 3px bottom neon bar + upward OLED bloom
        float neonRail = (1.0f - smoothstep(2.0f, 4.2f, py)) * activeFill;
        float railBloom = exp(-max(0.0f, py - 2.0f) * 0.24f) * activeFill * 0.34f;
        float shimmer = 0.86f + 0.14f * sin(uv.x * 28.0f - t * 6.5f);
        color += barGrad * (neonRail * 0.96f * shimmer + railBloom) * mutePulse;

        // Flowing liquid harmonic ribbon inside filled region peaking near the slider head
        float waveEnv = activeFill * pow(max(1e-5f, sin(kPi * fillFrac)), 0.65f);
        float waveY = 0.5f + sin(uv.x * 24.0f - t * 5.8f) * 0.16f * waveEnv
                           + sin(uv.x * 42.0f + t * 4.2f) * 0.07f * waveEnv;
        float waveDist = abs(uv.y - waveY);
        float waveCore = exp(-waveDist * waveDist * 420.0f) * waveEnv;
        float waveGlow = exp(-waveDist * waveDist * 40.0f) * waveEnv;
        color += (barGrad * waveGlow * 0.42f + crestCol * waveCore * 0.65f) * mutePulse;
    }

    // 3. Luminous radial bloom + vertical light crest + expanding ripple centered at fillX
    float dx = (uv.x - fillX) * aspect; // units of Touch Bar height
    float dy = uv.y - 0.5f;
    float radialBloom = exp(-(dx * dx * 0.14f + dy * dy * 2.4f));
    float rippleWave = 0.5f + 0.5f * sin(abs(dx) * 4.2f - t * 8.0f);
    float rippleMask = exp(-abs(dx) * 0.48f) * exp(-dy * dy * 4.5f) * rippleWave;
    float vertBeacon = exp(-dx * dx * 28.0f) * smoothstep(0.0f, 0.25f, max(0.0f, sin(kPi * uv.y)));

    color += primaryCol * (radialBloom * 0.52f + rippleMask * 0.24f) * mutePulse;
    color += crestCol * (vertBeacon * 0.95f) * mutePulse;

    // Filmic soft highlight roll-off
    color = 1.0f - exp(-color * 1.15f);
    return color * hudAlpha;
}

fragment float4 barOLEDFragment(
    VertexOut in [[stage_in]],
    constant BarShaderUniforms& u [[buffer(0)]]
) {
    float mode = u.params0.w;
    float3 color;
    if (mode < 0.5f) {
        color = renderAmbient(in.uv, u);
    } else if (mode < 1.5f) {
        color = renderAurora(in.uv, u);
    } else {
        color = renderHUDSlider(in.uv, u);
    }
    return float4(clamp(color, 0.0f, 1.0f), 1.0f);
}
"""#
}
