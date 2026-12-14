import Foundation
import simd

/// Active GPU shader mode for the full-width Touch Bar OLED canvas.
public enum BarShaderMode: Float, Sendable {
    /// Mode 0: True-black #000000 canvas + Micro-FX engine (up to 8 concurrent pulses),
    /// optional edge-breath notification/agent glow, touch-follow spotlight, localized touch ripple,
    /// layout switch flash, static mic-muted guard, ambient bottom edge-wave Handy FFT,
    /// and 2px bottom neon progress bar.
    case ambient = 0.0
    /// Mode 1: 60 FPS GPU multi-ribbon OLED aurora wave (Handy Full / Split Dynamic Island / Demo Aurora).
    case aurora = 1.0
    /// Mode 2: Full-width liquid neon HUD overlay (Volume / Brightness / Toast / Charging Wave / Telemetry Peek / Audio Output).
    case hudSlider = 2.0
    /// Mode 3: Full-width OLED Musical Instruments GPU layer
    /// (`subMode`: 0=Piano, 1=Drums 8-Pad, 2=Guitar 12-Fret String, 3=Theremin XY Laser Ribbon, 4=DJ 8-Pad Performance Deck).
    case instrument = 3.0
}

/// 16-byte aligned uniform block shared 1:1 between Swift and Metal Shading Language (592 bytes).
/// Every member is a `SIMD4<Float>` (`float4` in MSL) to guarantee identical layout across Swift 6 and MSL.
public struct BarShaderUniforms: Equatable, Sendable {
    /// x = width (px), y = height (px), z = animation time (s), w = mode (0=ambient, 1=aurora, 2=hudSlider, 3=instrument)
    public var params0: SIMD4<Float>
    /// x = subMode (aurora/edgeWave: 0=rec/demo, 1=transcribing, 2=processing;
    ///              hud: 0=vol, 1=bright, 2=toast, 3=chargingWave, 4=telemetryPeek, 5=audioOutput;
    ///              instrument: 0=piano, 1=drums, 2=guitar, 3=theremin, 4=dj),
    /// y = hudLevel (0..1), z = hudAlpha (0..1),
    /// w = hudMuted (0 or 1) / instrument tone variant (guitar: >0.5 Bass, drums: >0.5 909, theremin: >0.5 Lead, dj: >0.5 Minor)
    public var params1: SIMD4<Float>
    /// x = touchX (-1 or 0..1), y = touchIntensity (0..1), z = progressValue (-1 or 0..1), w = notifyIntensity (0..1)
    public var params2: SIMD4<Float>
    /// x = rippleX (-1 or 0..1), y = rippleProgress (-1 or 0..1), z = layoutFlashProgress (-1 or 0..1), w = micGuardIntensity (0..1)
    public var params3: SIMD4<Float>
    /// x = auroraSpanMinX (0..1), y = auroraSpanMaxX (0..1), z = edgeWaveIntensity (0..1), w = reserved
    public var params4: SIMD4<Float>
    /// rgb = notification/agent accent color (0..1), a = auroraFade (0..1)
    public var notifyColor: SIMD4<Float>
    /// rgb = progress bar accent color (0..1), a = smoothed audio energy (0..1)
    public var progressColor: SIMD4<Float>
    /// rgb = HUD toast/slider/charging/peek/audio accent color (0..1), a = HUD animation phase (charging sweep / audio ripple)
    public var hudAccent: SIMD4<Float>
    /// rgb = active BarTheme accent color (0..1), a = reserved
    public var themeColor: SIMD4<Float>
    /// rgb = keyboard layout switch flash accent color (0..1), a = reserved
    public var layoutFlashColor: SIMD4<Float>
    /// 16 smoothed FFT bins packed into four float4 registers (indices 0..15).
    public var levels0: SIMD4<Float>
    public var levels1: SIMD4<Float>
    public var levels2: SIMD4<Float>
    public var levels3: SIMD4<Float>

    /// Up to 8 concurrent Micro-FX pulse metadata slots: `(x, progress01, kindFloat, width)` (`kindFloat == 0` = inactive).
    public var fxMeta0: SIMD4<Float>
    public var fxMeta1: SIMD4<Float>
    public var fxMeta2: SIMD4<Float>
    public var fxMeta3: SIMD4<Float>
    public var fxMeta4: SIMD4<Float>
    public var fxMeta5: SIMD4<Float>
    public var fxMeta6: SIMD4<Float>
    public var fxMeta7: SIMD4<Float>

    /// Up to 8 concurrent Micro-FX pulse color slots: `(r, g, b, intensity)`.
    public var fxCol0: SIMD4<Float>
    public var fxCol1: SIMD4<Float>
    public var fxCol2: SIMD4<Float>
    public var fxCol3: SIMD4<Float>
    public var fxCol4: SIMD4<Float>
    public var fxCol5: SIMD4<Float>
    public var fxCol6: SIMD4<Float>
    public var fxCol7: SIMD4<Float>

    /// Instrument playing-surface horizontal span & live Jam beat pulse:
    /// `(surfaceMinXNorm, surfaceMaxXNorm, jamBeatPulse 0..1, isDownbeat 0/1)`.
    public var instrumentSpan: SIMD4<Float>
    /// Shared 6 × float4 (24-float) instrument parameter registers:
    /// - Piano (subMode 0): 24 semitone glow levels (0..23)
    /// - Drums (subMode 1): pianoGlow0..1 = 8 pad hit intensities (0..1); pianoGlow2..3 = 8 shockwave expansion progress values (0..1)
    /// - Guitar (subMode 2): pianoGlow0..2 = 12 fret pluck intensities (0..1)
    /// - Theremin (subMode 3): pianoGlow0..3 = up to 4 active/fading touch points `(normX, normY, intensity, 0)`
    /// - DJ (subMode 4): pianoGlow0..1 = 8 DJ pad intensities (0..1); pianoGlow2..3 = 8 shockwave progress values (0..1); pianoGlow4..5 = 8 held flags (0/1)
    public var pianoGlow0: SIMD4<Float>
    public var pianoGlow1: SIMD4<Float>
    public var pianoGlow2: SIMD4<Float>
    public var pianoGlow3: SIMD4<Float>
    public var pianoGlow4: SIMD4<Float>
    public var pianoGlow5: SIMD4<Float>

    public init(
        resolution: SIMD2<Float> = SIMD2<Float>(2008, 60),
        time: Float = 0,
        mode: BarShaderMode = .ambient
    ) {
        self.params0 = SIMD4<Float>(resolution.x, resolution.y, time, mode.rawValue)
        self.params1 = SIMD4<Float>(0, 0, 0, 0)
        self.params2 = SIMD4<Float>(-1, 0, -1, 0)
        self.params3 = SIMD4<Float>(-1, -1, -1, 0)
        self.params4 = SIMD4<Float>(0, 1, 0, 0)
        self.notifyColor = SIMD4<Float>(0.22, 0.74, 0.97, 0)
        self.progressColor = SIMD4<Float>(0.22, 0.74, 0.97, 0)
        self.hudAccent = SIMD4<Float>(0.22, 0.74, 0.97, 0)
        self.themeColor = SIMD4<Float>(0.22, 0.74, 0.97, 0)
        self.layoutFlashColor = SIMD4<Float>(0.22, 0.74, 0.97, 0)
        self.levels0 = .zero
        self.levels1 = .zero
        self.levels2 = .zero
        self.levels3 = .zero
        self.fxMeta0 = .zero
        self.fxMeta1 = .zero
        self.fxMeta2 = .zero
        self.fxMeta3 = .zero
        self.fxMeta4 = .zero
        self.fxMeta5 = .zero
        self.fxMeta6 = .zero
        self.fxMeta7 = .zero
        self.fxCol0 = .zero
        self.fxCol1 = .zero
        self.fxCol2 = .zero
        self.fxCol3 = .zero
        self.fxCol4 = .zero
        self.fxCol5 = .zero
        self.fxCol6 = .zero
        self.fxCol7 = .zero
        self.instrumentSpan = SIMD4<Float>(0, 1, 0, 0)
        self.pianoGlow0 = .zero
        self.pianoGlow1 = .zero
        self.pianoGlow2 = .zero
        self.pianoGlow3 = .zero
        self.pianoGlow4 = .zero
        self.pianoGlow5 = .zero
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

    public mutating func setMicroFX(slot: Int, meta: SIMD4<Float>, color: SIMD4<Float>) {
        switch slot {
        case 0: fxMeta0 = meta; fxCol0 = color
        case 1: fxMeta1 = meta; fxCol1 = color
        case 2: fxMeta2 = meta; fxCol2 = color
        case 3: fxMeta3 = meta; fxCol3 = color
        case 4: fxMeta4 = meta; fxCol4 = color
        case 5: fxMeta5 = meta; fxCol5 = color
        case 6: fxMeta6 = meta; fxCol6 = color
        case 7: fxMeta7 = meta; fxCol7 = color
        default: break
        }
    }

    public mutating func setInstrumentGlows(
        _ glows: [Float],
        minXNorm: Float,
        maxXNorm: Float,
        jamBeatPulse: Float = 0,
        isDownbeat: Float = 0
    ) {
        @inline(__always)
        func val(_ i: Int) -> Float {
            guard i < glows.count else { return 0 }
            let v = glows[i]
            return v.isFinite ? min(1, max(0, v)) : 0
        }
        let safeBeat = jamBeatPulse.isFinite ? min(1, max(0, jamBeatPulse)) : 0
        let safeDownbeat: Float = (isDownbeat.isFinite && isDownbeat > 0.5) ? 1.0 : 0.0
        instrumentSpan = SIMD4<Float>(
            min(1, max(0, minXNorm)),
            min(1, max(0, maxXNorm)),
            safeBeat,
            safeDownbeat
        )
        pianoGlow0 = SIMD4<Float>(val(0),  val(1),  val(2),  val(3))
        pianoGlow1 = SIMD4<Float>(val(4),  val(5),  val(6),  val(7))
        pianoGlow2 = SIMD4<Float>(val(8),  val(9),  val(10), val(11))
        pianoGlow3 = SIMD4<Float>(val(12), val(13), val(14), val(15))
        pianoGlow4 = SIMD4<Float>(val(16), val(17), val(18), val(19))
        pianoGlow5 = SIMD4<Float>(val(20), val(21), val(22), val(23))
    }

    public mutating func setThereminPoints(
        _ points: [SIMD4<Float>],
        minXNorm: Float,
        maxXNorm: Float,
        jamBeatPulse: Float = 0,
        isDownbeat: Float = 0
    ) {
        @inline(__always)
        func pt(_ i: Int) -> SIMD4<Float> {
            guard i < points.count else { return .zero }
            let p = points[i]
            let x = p.x.isFinite ? min(1, max(0, p.x)) : 0
            let y = p.y.isFinite ? min(1, max(0, p.y)) : 0.5
            let inten = p.z.isFinite ? min(1, max(0, p.z)) : 0
            return SIMD4<Float>(x, y, inten, 0)
        }
        let safeBeat = jamBeatPulse.isFinite ? min(1, max(0, jamBeatPulse)) : 0
        let safeDownbeat: Float = (isDownbeat.isFinite && isDownbeat > 0.5) ? 1.0 : 0.0
        instrumentSpan = SIMD4<Float>(
            min(1, max(0, minXNorm)),
            min(1, max(0, maxXNorm)),
            safeBeat,
            safeDownbeat
        )
        pianoGlow0 = pt(0)
        pianoGlow1 = pt(1)
        pianoGlow2 = pt(2)
        pianoGlow3 = pt(3)
        pianoGlow4 = .zero
        pianoGlow5 = .zero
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

// 2-octave Piano semitone centers in white-key units (0..14)
constant float kPianoKeyCenter[24] = {
    0.5f, 1.0f, 1.5f, 2.0f, 2.5f, 3.5f, 4.0f, 4.5f, 5.0f, 5.5f, 6.0f, 6.5f,
    7.5f, 8.0f, 8.5f, 9.0f, 9.5f, 10.5f, 11.0f, 11.5f, 12.0f, 12.5f, 13.0f, 13.5f
};

// 1.0 = black key (C#, D#, F#, G#, A#), 0.0 = white key
constant float kPianoKeyIsBlack[24] = {
    0.0f, 1.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 1.0f, 0.0f, 1.0f, 0.0f,
    0.0f, 1.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 1.0f, 0.0f, 1.0f, 0.0f
};

// 8-Pad OLED Drum Machine signature colors (0..7: KICK, SNARE, CLAP, CH, OH, TOM, RIM, BASS/CRASH)
constant float3 kDrumPadColors[8] = {
    float3(0.937f, 0.267f, 0.267f), // 0 KICK  #EF4444 crimson
    float3(0.961f, 0.620f, 0.043f), // 1 SNARE #F59E0B amber
    float3(0.984f, 0.443f, 0.522f), // 2 CLAP  #FB7185 coral
    float3(0.220f, 0.741f, 0.973f), // 3 CH    #38BDF8 cyan
    float3(0.376f, 0.647f, 0.980f), // 4 OH    #60A5FA sky
    float3(0.659f, 0.333f, 0.969f), // 5 TOM   #A855F7 violet
    float3(0.133f, 0.773f, 0.369f), // 6 RIM   #22C55E emerald
    float3(0.980f, 0.800f, 0.082f)  // 7 BASS  #FACC15 gold
};

// 8-Pad Live DJ Performance Deck signature colors (0..7: DROP, RISER, ROLL, CHORD, ARP, STAB, LASER, CLAP)
constant float3 kDJPadColors[8] = {
    float3(0.937f, 0.267f, 0.267f), // 0 DROP  #EF4444 red sub-shock
    float3(0.961f, 0.620f, 0.043f), // 1 RISER #F59E0B amber sweep
    float3(0.984f, 0.443f, 0.522f), // 2 ROLL  #FB7185 coral rapid pulse
    float3(0.659f, 0.333f, 0.969f), // 3 CHORD #A855F7 violet supersaw bloom
    float3(0.220f, 0.741f, 0.973f), // 4 ARP   #38BDF8 cyan shimmering arpeggio wave
    float3(0.133f, 0.773f, 0.369f), // 5 STAB  #22C55E emerald punch
    float3(0.376f, 0.647f, 0.980f), // 6 LASER #60A5FA electric blue beam
    float3(0.980f, 0.800f, 0.082f)  // 7 CLAP  #FACC15 gold burst
};

struct BarShaderUniforms {
    float4 params0;          // x=resX, y=resY, z=time, w=mode (0=ambient, 1=aurora, 2=hud, 3=instrument)
    float4 params1;          // x=subMode, y=hudLevel, z=hudAlpha, w=hudMuted / instrumentToneVariant
    float4 params2;          // x=touchX, y=touchIntensity, z=progressVal, w=notifyIntensity
    float4 params3;          // x=rippleX, y=rippleProgress, z=layoutFlashProgress, w=micGuardIntensity
    float4 params4;          // x=auroraSpanMinX, y=auroraSpanMaxX, z=edgeWaveIntensity, w=reserved
    float4 notifyColor;      // rgb=notify/agent accent, a=auroraFade
    float4 progressColor;    // rgb=progress accent, a=audioEnergy
    float4 hudAccent;        // rgb=hudAccent, a=hudPhase (charging sweep / audio wave)
    float4 themeColor;       // rgb=active BarTheme accent, a=reserved
    float4 layoutFlashColor; // rgb=layout flash accent, a=reserved
    float4 levels0;          // FFT bins 0..3
    float4 levels1;          // FFT bins 4..7
    float4 levels2;          // FFT bins 8..11
    float4 levels3;          // FFT bins 12..15

    float4 fxMeta0;          // (x, progress01, kindFloat, width)
    float4 fxMeta1;
    float4 fxMeta2;
    float4 fxMeta3;
    float4 fxMeta4;
    float4 fxMeta5;
    float4 fxMeta6;
    float4 fxMeta7;

    float4 fxCol0;           // (r, g, b, intensity)
    float4 fxCol1;
    float4 fxCol2;
    float4 fxCol3;
    float4 fxCol4;
    float4 fxCol5;
    float4 fxCol6;
    float4 fxCol7;

    float4 instrumentSpan;   // (surfaceMinXNorm, surfaceMaxXNorm, jamBeatPulse, isDownbeat)
    float4 pianoGlow0;       // Piano 0..3 | Drums/DJ pad 0..3   | Guitar fret 0..3  | Theremin pt 0
    float4 pianoGlow1;       // Piano 4..7 | Drums/DJ pad 4..7   | Guitar fret 4..7  | Theremin pt 1
    float4 pianoGlow2;       // Piano 8..11| Drums/DJ shock 0..3 | Guitar fret 8..11 | Theremin pt 2
    float4 pianoGlow3;       // Piano 12..15|Drums/DJ shock 4..7 | unused            | Theremin pt 3
    float4 pianoGlow4;       // Piano 16..19|DJ held 0..3
    float4 pianoGlow5;       // Piano 20..23|DJ held 4..7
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

static inline float4 getFXMeta(constant BarShaderUniforms& u, int idx) {
    switch (idx) {
        case 0: return u.fxMeta0;
        case 1: return u.fxMeta1;
        case 2: return u.fxMeta2;
        case 3: return u.fxMeta3;
        case 4: return u.fxMeta4;
        case 5: return u.fxMeta5;
        case 6: return u.fxMeta6;
        default: return u.fxMeta7;
    }
}

static inline float4 getFXCol(constant BarShaderUniforms& u, int idx) {
    switch (idx) {
        case 0: return u.fxCol0;
        case 1: return u.fxCol1;
        case 2: return u.fxCol2;
        case 3: return u.fxCol3;
        case 4: return u.fxCol4;
        case 5: return u.fxCol5;
        case 6: return u.fxCol6;
        default: return u.fxCol7;
    }
}

static inline float getPianoGlow(constant BarShaderUniforms& u, int idx) {
    idx = clamp(idx, 0, 23);
    int vecIdx = idx >> 2;
    int comp = idx & 3;
    float4 v;
    switch (vecIdx) {
        case 0: v = u.pianoGlow0; break;
        case 1: v = u.pianoGlow1; break;
        case 2: v = u.pianoGlow2; break;
        case 3: v = u.pianoGlow3; break;
        case 4: v = u.pianoGlow4; break;
        default: v = u.pianoGlow5; break;
    }
    return (comp == 0) ? v.x :
           (comp == 1) ? v.y :
           (comp == 2) ? v.z : v.w;
}

static inline float4 getThereminPoint(constant BarShaderUniforms& u, int idx) {
    switch (idx) {
        case 0: return u.pianoGlow0;
        case 1: return u.pianoGlow1;
        case 2: return u.pianoGlow2;
        default: return u.pianoGlow3;
    }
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
// Metal Micro-FX Engine (11 Apple-grade OLED transient effects on #000000)
// ============================================================================
static inline float3 evalSingleMicroFX(
    float2 uv,
    float2 res,
    float aspect,
    float4 meta,
    float4 colData
) {
    int kind = int(meta.z + 0.5f);
    float p = meta.y;
    float intensity = colData.w;
    if (kind <= 0 || p < 0.0f || p >= 0.98f || intensity <= 0.001f) {
        return float3(0.0f);
    }

    float ox = clamp(meta.x, 0.0f, 1.0f);
    float width = clamp(meta.w, 0.015f, 0.60f);
    float3 col = colData.rgb;
    float3 hotCol = min(float3(1.0f), col + float3(0.50f));

    float py = uv.y * res.y;             // 0 at bottom edge (above keyboard) .. res.y at top
    float pyTop = (1.0f - uv.y) * res.y; // 0 at top edge
    float fadeIn = smoothstep(0.0f, 0.05f, p + 0.02f);

    // ------------------------------------------------------------------------
    // 1 (enterWave) & 2 (cmdEnterWave): Return-key birth spark + vivid silk wavefront
    // ------------------------------------------------------------------------
    if (kind == 1 || kind == 2) {
        float eased = 1.0f - pow(max(1e-5f, 1.0f - p), 2.45f);
        float envOut = 1.0f - smoothstep(0.24f, 0.95f, p);
        float env = fadeIn * envOut;
        if (env <= 0.0005f) return float3(0.0f);

        // Crisp white-hot jewel spark born directly above physical Return key
        float sparkEnv = (1.0f - smoothstep(0.0f, 0.44f, p));
        float dx0 = (uv.x - ox) * aspect;
        float sparkCore = exp(-(dx0 * dx0 * 0.86f + py * py * 0.028f)) * sparkEnv;
        float sparkHalo = exp(-(dx0 * dx0 * 0.09f + py * py * 0.0044f)) * sparkEnv;

        // Primary silky wavefront racing outward along bottom edge + taller upward OLED bloom & veil
        float travel = eased * 0.98f;
        float dist = abs(uv.x - ox);
        float wDist = abs(dist - travel);
        float crest = exp(-wDist * wDist * 360.0f);
        float wake = (dist <= travel)
            ? exp(-(travel - dist) * 10.2f)
            : exp(-(dist - travel) * 42.0f);

        float edgeCore = 1.0f - smoothstep(2.4f, 6.2f, py);
        float edgeHalo = exp(-max(0.0f, py - 2.0f) * 0.105f);
        float veil = exp(-wDist * wDist * 96.0f) * exp(-abs(uv.y - 0.34f) * 2.8f);

        float3 c = float3(0.0f);
        c += hotCol * (sparkCore * 1.44f + crest * edgeCore * 1.38f);
        c += col * (sparkHalo * 0.64f + (wake * edgeCore * 1.02f + (crest * 0.78f + wake * 0.38f) * edgeHalo + veil * 0.42f));

        // 2 (cmdEnterWave): twin harmonic crest + crisp top-edge mirror glint
        if (kind == 2) {
            float eased2 = 1.0f - pow(max(1e-5f, 1.0f - clamp((p - 0.08f) / 0.92f, 0.0f, 1.0f)), 2.2f);
            float travel2 = eased2 * 0.94f;
            float wDist2 = abs(dist - travel2);
            float crest2 = exp(-wDist2 * wDist2 * 300.0f) * smoothstep(0.06f, 0.16f, p);
            float wake2 = ((dist <= travel2)
                ? exp(-(travel2 - dist) * 11.5f)
                : exp(-(dist - travel2) * 40.0f)) * smoothstep(0.06f, 0.16f, p);
            float topLine = 1.0f - smoothstep(2.0f, 5.2f, pyTop);
            float topHalo = exp(-max(0.0f, pyTop - 1.5f) * 0.14f);
            float3 col2 = mix(col, float3(0.64f, 0.42f, 1.00f), 0.42f);
            float3 hot2 = min(float3(1.0f), col2 + float3(0.48f));

            c += hot2 * (crest2 * edgeCore * 1.24f + crest * topLine * 0.72f);
            c += col2 * ((wake2 * edgeCore * 0.72f + crest2 * edgeHalo * 0.62f) + (wake * topLine * 0.44f + crest * topHalo * 0.30f));
        }

        return c * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 3 (copyIn): Twin ribbons glide inward from 0.0 & 1.0 -> center violet-cyan kiss
    // ------------------------------------------------------------------------
    if (kind == 3) {
        float eased = 1.0f - pow(max(1e-5f, 1.0f - p), 2.15f);
        float env = fadeIn * (1.0f - smoothstep(0.55f, 0.96f, p));
        if (env <= 0.0005f) return float3(0.0f);

        float leftHead = mix(0.0f, 0.5f, eased);
        float rightHead = mix(1.0f, 0.5f, eased);
        float dL = uv.x - leftHead;
        float dR = rightHead - uv.x;

        float tailL = (dL <= 0.0f) ? exp(dL * 8.8f) : exp(-dL * 40.0f);
        float tailR = (dR <= 0.0f) ? exp(dR * 8.8f) : exp(-dR * 40.0f);
        float headL = exp(-dL * dL * 580.0f);
        float headR = exp(-dR * dR * 580.0f);

        float edgeLine = 1.0f - smoothstep(2.4f, 6.0f, py);
        float topLine = (1.0f - smoothstep(1.8f, 4.6f, pyTop)) * 0.54f;
        float vHalo = exp(-max(0.0f, py - 2.0f) * 0.105f) * 0.56f;
        float centerVeil = (headL + headR) * exp(-abs(uv.y - 0.42f) * 2.9f) * 0.36f;

        // Luminous center convergence kiss (violet + cyan blend)
        float kissEnv = smoothstep(0.32f, 0.62f, p) * (1.0f - smoothstep(0.62f, 0.95f, p));
        float cdx = (uv.x - 0.5f) * aspect;
        float cdy = uv.y - 0.5f;
        float kissCore = exp(-(cdx * cdx * 0.34f + cdy * cdy * 3.2f)) * kissEnv;
        float kissHalo = exp(-(cdx * cdx * 0.06f + cdy * cdy * 1.45f)) * kissEnv;

        float3 cyanTint = float3(0.22f, 0.84f, 1.00f);
        float3 kissCol = mix(col, cyanTint, 0.46f);
        float3 kissHot = min(float3(1.0f), kissCol + float3(0.48f));

        float ribbons = tailL + tailR;
        float heads = headL + headR;

        float3 c = col * (ribbons * (edgeLine * 0.94f + topLine * 0.60f + vHalo) + centerVeil)
                 + hotCol * (heads * (edgeLine * 1.32f + vHalo * 0.94f))
                 + kissCol * (kissHalo * 0.70f)
                 + kissHot * (kissCore * 1.28f);

        return c * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 4 (pasteOut): Silky cyan-white wave blooms outward from center 0.5 to both edges
    // ------------------------------------------------------------------------
    if (kind == 4) {
        float eased = 1.0f - pow(max(1e-5f, 1.0f - p), 2.3f);
        float env = fadeIn * (1.0f - smoothstep(0.26f, 0.95f, p));
        if (env <= 0.0005f) return float3(0.0f);

        float rad = eased * 0.55f;
        float distC = abs(uv.x - 0.5f);
        float wDist = abs(distC - rad);
        float crest = exp(-wDist * wDist * 420.0f);
        float wake = (distC <= rad)
            ? exp(-(rad - distC) * 8.8f)
            : exp(-(distC - rad) * 38.0f);

        float cdx = (uv.x - 0.5f) * aspect;
        float cdy = uv.y - 0.5f;
        float originFlash = exp(-(cdx * cdx * 0.28f + cdy * cdy * 2.6f)) * (1.0f - smoothstep(0.0f, 0.44f, p));

        float edgeLine = 1.0f - smoothstep(2.4f, 6.0f, py);
        float topLine = (1.0f - smoothstep(1.8f, 4.6f, pyTop)) * 0.58f;
        float vHalo = exp(-max(0.0f, py - 2.0f) * 0.105f) * 0.54f;
        float veil = exp(-wDist * wDist * 110.0f) * exp(-abs(uv.y - 0.46f) * 2.6f) * 0.40f;

        float3 pearlCyan = mix(col, float3(0.84f, 0.97f, 1.00f), 0.55f);
        float3 c = col * (wake * (edgeLine * 0.90f + topLine * 0.64f + vHalo) + veil)
                 + pearlCyan * (crest * (edgeLine * 1.38f + topLine * 0.92f + vHalo * 0.96f) + originFlash * 1.18f);

        return c * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 5 (saveGlint): Vivid emerald comet sweeping 0.0 -> 1.0 along bottom OLED edge
    // ------------------------------------------------------------------------
    if (kind == 5) {
        float eased = mix(p, p * p * (3.0f - 2.0f * p), 0.65f);
        float env = smoothstep(0.0f, 0.07f, p + 0.02f) * (1.0f - smoothstep(0.74f, 0.96f, p));
        if (env <= 0.0005f) return float3(0.0f);

        float head = mix(-0.05f, 1.05f, eased);
        float dx = uv.x - head;
        float tail = (dx <= 0.0f) ? exp(dx * 6.8f) : exp(-dx * 48.0f);
        float bead = exp(-dx * dx * 1150.0f);

        float razorLine = 1.0f - smoothstep(2.2f, 5.6f, py);
        float upGlow = exp(-max(0.0f, py - 1.8f) * 0.125f) * 0.54f;
        float centerVeil = exp(-dx * dx * 180.0f) * exp(-abs(uv.y - 0.36f) * 3.0f) * 0.34f;

        float3 c = col * (tail * (razorLine * 1.22f + upGlow) + centerVeil)
                 + hotCol * (bead * (razorLine * 1.56f + upGlow * 1.25f));

        return c * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 6 (undoSweep): Vivid warm amber comet sweeping 1.0 -> 0.0 along bottom edge
    // ------------------------------------------------------------------------
    if (kind == 6) {
        float eased = mix(p, p * p * (3.0f - 2.0f * p), 0.65f);
        float env = smoothstep(0.0f, 0.07f, p + 0.02f) * (1.0f - smoothstep(0.74f, 0.96f, p));
        if (env <= 0.0005f) return float3(0.0f);

        float head = mix(1.05f, -0.05f, eased);
        float behind = uv.x - head; // > 0 is behind (to the right of head)
        float tail = (behind >= 0.0f) ? exp(-behind * 7.2f) : exp(behind * 48.0f);
        float bead = exp(-behind * behind * 1150.0f);

        float razorLine = 1.0f - smoothstep(2.2f, 5.6f, py);
        float upGlow = exp(-max(0.0f, py - 1.8f) * 0.125f) * 0.54f;
        float centerVeil = exp(-behind * behind * 180.0f) * exp(-abs(uv.y - 0.36f) * 3.0f) * 0.34f;

        float3 c = col * (tail * (razorLine * 1.22f + upGlow) + centerVeil)
                 + hotCol * (bead * (razorLine * 1.52f + upGlow * 1.22f));

        return c * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 7 (closeCollapse): Crisp silver-blue horizontal bar collapses cleanly into 0.5
    // ------------------------------------------------------------------------
    if (kind == 7) {
        float eased = pow(max(1e-5f, clamp(p, 0.0f, 1.0f)), 1.45f);
        float env = fadeIn * (1.0f - smoothstep(0.60f, 0.96f, p));
        if (env <= 0.0005f) return float3(0.0f);

        float halfW = mix(0.47f, 0.0f, eased);
        float distC = abs(uv.x - 0.5f);
        float inBar = 1.0f - smoothstep(max(0.0f, halfW - 0.014f), halfW + 0.018f, distC);
        float tipDist = abs(distC - halfW);
        float tips = exp(-tipDist * tipDist * 760.0f) * (1.0f - smoothstep(0.75f, 0.94f, p));

        float dy = abs(uv.y - 0.5f);
        float lineCore = exp(-dy * dy * 420.0f);
        float lineGlow = exp(-dy * dy * 24.0f);
        float bottomTie = (1.0f - smoothstep(1.8f, 4.8f, py)) * 0.52f;

        float pinchEnv = smoothstep(0.50f, 0.76f, p) * (1.0f - smoothstep(0.76f, 0.96f, p));
        float cdx = (uv.x - 0.5f) * aspect;
        float pinchDot = exp(-(cdx * cdx * 0.85f + dy * dy * 14.0f)) * pinchEnv;

        float3 c = col * (inBar * (lineCore * 1.02f + lineGlow * 0.44f + bottomTie))
                 + hotCol * (tips * (lineCore * 1.32f + lineGlow * 0.62f) + pinchDot * 1.25f);

        return c * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 8 (shutter): Cinematic crisp white horizontal camera shutter slit collapsing vertically
    // ------------------------------------------------------------------------
    if (kind == 8) {
        float env = smoothstep(0.0f, 0.04f, p + 0.02f) * (1.0f - smoothstep(0.72f, 0.96f, p));
        if (env <= 0.0005f) return float3(0.0f);

        float closeT = smoothstep(0.08f, 0.88f, p);
        float slitHalfH = mix(0.52f, 0.006f, pow(max(1e-5f, closeT), 0.82f));
        float dy = abs(uv.y - 0.5f);

        float hShrink = mix(0.495f, 0.14f, smoothstep(0.68f, 0.96f, p));
        float hMask = 1.0f - smoothstep(max(0.0f, hShrink - 0.03f), hShrink + 0.02f, abs(uv.x - 0.5f));

        float inSlit = 1.0f - smoothstep(max(0.0f, slitHalfH - 0.035f), slitHalfH + 0.025f, dy);
        float flashDecay = 1.0f - smoothstep(0.0f, 0.58f, p);
        float bladeDelta = (dy - slitHalfH) * 19.0f;
        float bladeEdge = exp(-(bladeDelta * bladeDelta));
        float centerRazor = exp(-dy * dy * 820.0f) * smoothstep(0.36f, 0.74f, p);

        float3 crispWhite = mix(float3(1.0f), col, 0.14f);
        float3 coolSilver = float3(0.84f, 0.94f, 1.00f);

        float3 c = crispWhite * ((inSlit * flashDecay * 0.74f) + bladeEdge * 1.12f + centerRazor * 1.42f)
                 + coolSilver * (bladeEdge * 0.40f + inSlit * flashDecay * 0.18f);

        return c * hMask * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 9 (keySpark): Vivid bottom-edge OLED keylight spark + taller upward bloom above key X
    // ------------------------------------------------------------------------
    if (kind == 9) {
        float rem = max(0.0f, 1.0f - p / 0.95f);
        float fadeOut = (rem > 1e-4f) ? pow(rem, 1.80f) : 0.0f;
        float env = fadeIn * fadeOut;
        if (env <= 0.0005f) return float3(0.0f);

        float halfW = width * 0.5f;
        float expand = 1.0f + p * 0.46f;
        float dxNorm = abs(uv.x - ox);
        // Flat jewel segment for wider keys (Spacebar) vs pinpoint jewel for single keys
        float segDist = max(0.0f, dxNorm - halfW * 0.48f);
        float sharpSigma = max(0.012f, halfW * 0.54f) * expand;
        float softSigma = max(0.028f, halfW * 1.24f) * expand;

        float qSharp = segDist / sharpSigma;
        float qSoft = segDist / softSigma;
        float hCore = exp(-(qSharp * qSharp));
        float hBloom = exp(-(qSoft * qSoft));

        float bottomCore = 1.0f - smoothstep(2.4f, 6.2f, py);
        float upBloom = exp(-max(0.0f, py - 2.0f) * 0.108f);
        float centerVeil = hCore * exp(-abs(uv.y - 0.32f) * 3.6f) * 0.24f;

        float3 c = hotCol * (hCore * bottomCore * 1.26f)
                 + col * (hBloom * bottomCore * 0.68f + hBloom * upBloom * 0.52f + centerVeil);

        return c * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 10 (languageSweep): Silky ribbon sweeping from right edge 1.0 -> 0.55
    // ------------------------------------------------------------------------
    if (kind == 10) {
        float eased = 1.0f - pow(max(1e-5f, 1.0f - p), 2.35f);
        float env = fadeIn * (1.0f - smoothstep(0.28f, 0.95f, p));
        if (env <= 0.0005f) return float3(0.0f);

        float head = mix(1.02f, 0.55f, eased);
        float behind = uv.x - head;
        float tail = (behind >= 0.0f) ? exp(-behind * 8.6f) : exp(behind * 42.0f);
        float crest = exp(-behind * behind * 620.0f);

        float bottomLine = 1.0f - smoothstep(2.2f, 5.4f, py);
        float topLine = (1.0f - smoothstep(2.0f, 5.0f, pyTop)) * 0.92f;
        float vWash = exp(-abs(uv.y - 0.5f) * 2.8f) * 0.34f;
        float rightRim = exp(-max(0.0f, 1.0f - uv.x) * 220.0f)
                       * pow(max(1e-5f, sin(kPi * uv.y)), 0.72f)
                       * (1.0f - smoothstep(0.0f, 0.62f, p)) * 1.02f;

        float3 c = col * (tail * (bottomLine * 1.10f + topLine * 1.00f + vWash) + rightRim)
                 + hotCol * (crest * (bottomLine * 1.32f + topLine * 1.12f));

        return c * env * intensity;
    }

    // ------------------------------------------------------------------------
    // 11 (appGlint): Vivid brand-colored sheen hugging the left/bottom strip
    // ------------------------------------------------------------------------
    if (kind == 11) {
        float eased = 1.0f - pow(max(1e-5f, 1.0f - p), 2.0f);
        float env = fadeIn * (1.0f - smoothstep(0.32f, 0.95f, p));
        if (env <= 0.0005f) return float3(0.0f);

        float zoneMask = 1.0f - smoothstep(0.28f, 0.44f, uv.x);
        float sweepHead = mix(-0.02f, 0.38f, eased);
        float dx = uv.x - sweepHead;
        float sheen = exp(-dx * dx * 260.0f);
        float trail = (dx <= 0.0f) ? exp(dx * 10.0f) : exp(-dx * 24.0f);

        float bottomLine = 1.0f - smoothstep(2.2f, 5.6f, py);
        float lowWash = exp(-max(0.0f, py - 1.8f) * 0.105f) * 0.42f;
        float leftRim = exp(-uv.x * 190.0f) * pow(max(1e-5f, sin(kPi * uv.y)), 0.72f)
                      * (1.0f - smoothstep(0.0f, 0.66f, p)) * 0.88f;

        float3 c = col * ((trail * (bottomLine * 1.04f + lowWash)) * zoneMask + leftRim)
                 + hotCol * (sheen * (bottomLine * 1.34f + lowWash * 0.96f) * zoneMask);

        return c * env * intensity;
    }

    return float3(0.0f);
}

// ============================================================================
// Mode 0: True-Black Ambient / Base OLED Surface
// ============================================================================
static inline float3 renderAmbient(float2 uv, constant BarShaderUniforms& u) {
    float2 res = max(u.params0.xy, float2(1.0f));
    float t = u.params0.z;
    float aspect = res.x / res.y;

    float3 color = float3(0.0f);

    // 1. Soft OLED edge-breath glow on the right edge for Notification OR Agent Status (waiting/done/error)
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

    // 2. Subtle touch-follow luminous spotlight under active finger (theme-tinted)
    float touchX = u.params2.x;
    float touchIntensity = clamp(u.params2.y, 0.0f, 1.0f);
    if (touchIntensity > 0.001f && touchX >= 0.0f) {
        float dx = (uv.x - touchX) * aspect;
        float dy = uv.y - 0.5f;
        float spot = exp(-(dx * dx * 0.16f + dy * dy * 2.4f));
        float bottomSheen = exp(-dx * dx * 0.34f) * exp(-uv.y * 13.0f);
        color += u.themeColor.rgb * (spot * 0.22f + bottomSheen * 0.32f) * touchIntensity;
    }

    // 3. Localized 240ms expanding Touch Ripple centered at lastTapX (theme-tinted)
    float rippleX = u.params3.x;
    float rippleP = u.params3.y;
    if (rippleX >= 0.0f && rippleP >= 0.0f && rippleP < 0.98f) {
        float p = clamp(rippleP, 0.0f, 1.0f);
        float eased = 1.0f - pow(max(1e-5f, 1.0f - p), 2.4f);
        float envFade = smoothstep(0.0f, 0.06f, p + 0.03f) * (1.0f - smoothstep(0.18f, 0.94f, p));
        if (envFade > 0.0005f) {
            float dx = (uv.x - rippleX) * aspect;
            float absDx = abs(dx);
            float dy = uv.y - 0.5f;

            float ringR = 0.14f + eased * 3.45f;
            float ringDist = abs(absDx - ringR);
            float ring = exp(-ringDist * ringDist * 4.4f) * exp(-abs(dy) * 1.45f);
            float centerFlash = exp(-(dx * dx * 0.65f + dy * dy * 2.8f)) * (1.0f - smoothstep(0.0f, 0.44f, p));
            float edgeSheen = exp(-ringDist * ringDist * 3.0f)
                            * (exp(-uv.y * 14.0f) + exp(-(1.0f - uv.y) * 14.0f) * 0.62f);

            float3 hotAccent = min(float3(1.0f), u.themeColor.rgb + float3(0.32f));
            color += (u.themeColor.rgb * (ring * 0.40f + centerFlash * 0.30f)
                   + hotAccent * (edgeSheen * 0.46f)) * envFade;
        }
    }

    // 4. Legacy Keyboard Layout Switch Flash (only when not driven by languageSweep Micro-FX)
    float flashP = u.params3.z;
    if (flashP >= 0.0f && flashP < 0.98f) {
        float p = clamp(flashP, 0.0f, 1.0f);
        float flashEnv = smoothstep(0.0f, 0.08f, p + 0.03f) * (1.0f - smoothstep(0.20f, 0.94f, p));
        if (flashEnv > 0.0005f) {
            float pyTop = (1.0f - uv.y) * res.y;
            float topHairline = 1.0f - smoothstep(1.2f, 2.8f, pyTop);
            float topBloom = exp(-max(0.0f, pyTop - 1.0f) * 0.32f) * 0.28f;

            float sweepCenter = mix(0.90f, 0.66f, p);
            float hSpan = smoothstep(0.56f, 0.78f, uv.x);
            float sdx = (uv.x - sweepCenter) * 9.5f;
            float sweepCrest = exp(-(sdx * sdx));

            float rightDist = max(0.0f, 1.0f - uv.x);
            float rightGlint = exp(-rightDist * 260.0f) * pow(max(1e-5f, sin(kPi * uv.y)), 0.72f) * 0.78f;

            float3 hotFlash = min(float3(1.0f), u.layoutFlashColor.rgb + float3(0.38f));
            color += (u.layoutFlashColor.rgb * ((topHairline * 0.92f + topBloom) * hSpan + rightGlint)
                   + hotFlash * (topHairline * sweepCrest * 0.78f)) * flashEnv;
        }
    }

    // 5. Metal Micro-FX Engine (up to 8 concurrent pulses, soft-knee compressed cleanly over #000000)
    float3 fxAccum = float3(0.0f);
    for (int i = 0; i < 8; ++i) {
        float4 meta = getFXMeta(u, i);
        if (meta.z > 0.5f) {
            fxAccum += evalSingleMicroFX(uv, res, aspect, meta, getFXCol(u, i));
        }
    }
    if (dot(fxAccum, fxAccum) > 1e-7f) {
        color += 1.0f - exp(-fxAccum * 1.28f);
    }

    // 6. Mic Muted Guard (0 FPS static steady crimson 2px glow bars on far-left & far-right edges)
    float micGuard = clamp(u.params3.w, 0.0f, 1.0f);
    if (micGuard > 0.001f) {
        float edgePx = min(uv.x, 1.0f - uv.x) * res.x;
        float vMask = smoothstep(0.04f, 0.18f, uv.y) * smoothstep(0.04f, 0.18f, 1.0f - uv.y);
        float barCore = (1.0f - smoothstep(2.5f, 4.5f, edgePx)) * vMask;
        float barRim  = (1.0f - smoothstep(0.5f, 2.0f, edgePx)) * vMask;
        float barBleed = exp(-max(0.0f, edgePx - 2.0f) * 0.14f) * vMask * 0.28f;

        float3 crimson = float3(0.94f, 0.20f, 0.26f);
        float3 hotRim  = float3(1.00f, 0.56f, 0.60f);
        color += (crimson * (barCore * 0.88f + barBleed) + hotRim * (barRim * 0.42f)) * micGuard;
    }

    // 7. Ambient Edge-Wave Handy FFT (sleek 6-10px live 16-bin FFT liquid ribbon along bottom edge)
    float edgeWave = clamp(u.params4.z, 0.0f, 1.0f);
    if (edgeWave > 0.001f) {
        float py = uv.y * res.y;
        if (py <= 26.0f) {
            float subMode = u.params1.x; // 0=recording, 1=transcribing, 2=processing
            float energy = clamp(u.progressColor.a, 0.0f, 1.0f);
            float hEnv = pow(max(1e-5f, sin(kPi * uv.x)), 0.72f);
            float edgeMask = smoothstep(0.0f, 0.06f, hEnv);
            float distFromCenter = abs(uv.x - 0.5f) * 2.0f;
            float vCut = 1.0f - smoothstep(14.0f, 24.0f, py);

            if (subMode < 0.5f) {
                float fftLocal = sampleFFT(u, distFromCenter);
                float w1 = 0.5f + 0.5f * sin(uv.x * kPi * 7.5f + t * 5.6f);
                float w2 = 0.5f + 0.5f * sin(uv.x * kPi * 12.0f - t * 4.4f + 1.9f);
                float crest1 = (2.0f + (3.2f + 7.5f * fftLocal) * (0.48f + 0.52f * w1) + 1.8f * energy) * hEnv;
                float crest2 = (1.6f + (2.6f + 6.0f * fftLocal) * (0.48f + 0.52f * w2) + 1.4f * energy) * hEnv;

                float3 midCol = float3(0.60f, 0.28f, 1.00f);
                float3 gradCol = (distFromCenter < 0.5f)
                    ? mix(float3(1.00f, 0.20f, 0.52f), midCol, distFromCenter * 2.0f)
                    : mix(midCol, float3(0.00f, 0.90f, 1.00f), (distFromCenter - 0.5f) * 2.0f);
                float3 col2 = mix(float3(0.00f, 0.90f, 1.00f), midCol, w2);
                float3 hotCol = min(float3(1.0f), gradCol + float3(0.40f));

                float fillMask = 1.0f - smoothstep(max(0.0f, crest1 - 1.2f), crest1 + 1.2f, py);
                float d1 = abs(py - crest1);
                float d2 = abs(py - crest2);
                float c1Core = exp(-d1 * d1 * 1.15f);
                float c1Glow = exp(-d1 * d1 * 0.14f);
                float c2Core = exp(-d2 * d2 * 1.25f);

                float3 waveCol = gradCol * (fillMask * 0.42f + c1Glow * 0.48f)
                               + hotCol * (c1Core * 0.95f)
                               + col2 * (c2Core * 0.65f);
                color += waveCol * vCut * edgeMask * edgeWave;
            } else if (subMode < 1.5f) {
                float cometPos = 0.5f + 0.44f * sin(t * 4.4f);
                float dx = uv.x - cometPos;
                float cometBell = exp(-dx * dx * 38.0f);
                float crest = max(1.0f, (2.4f + 5.6f * cometBell + 1.4f * sin(uv.x * 22.0f - t * 7.5f)) * hEnv);
                float d = abs(py - crest);
                float fillMask = 1.0f - smoothstep(max(0.0f, crest - 1.2f), crest + 1.2f, py);
                float core = exp(-d * d * 1.10f);
                float glow = exp(-d * d * 0.15f);

                float3 gold = float3(1.00f, 0.72f, 0.12f);
                float3 hotGold = float3(1.00f, 0.96f, 0.78f);
                float3 waveCol = gold * (fillMask * 0.36f + glow * 0.50f)
                               + hotGold * (core * (0.42f + 0.58f * cometBell));
                color += waveCol * vCut * edgeMask * edgeWave;
            } else {
                float ripple = 0.5f + 0.5f * sin(distFromCenter * 26.0f - t * 6.4f);
                float crest = (2.6f + 5.2f * ripple) * hEnv;
                float d = abs(py - crest);
                float fillMask = 1.0f - smoothstep(max(0.0f, crest - 1.2f), crest + 1.2f, py);
                float core = exp(-d * d * 1.15f);
                float glow = exp(-d * d * 0.15f);

                float3 emCol = mix(float3(0.13f, 0.80f, 0.42f), float3(0.08f, 0.76f, 0.72f), distFromCenter);
                float3 hotEm = min(float3(1.0f), emCol + float3(0.38f));
                float3 waveCol = emCol * (fillMask * 0.38f + glow * 0.48f) + hotEm * (core * 0.90f);
                color += waveCol * vCut * edgeMask * edgeWave;
            }
        }
    }

    // 8. Razor-thin 2px bottom neon progress bar when state.progress or agent.progress exists
    float progressVal = u.params2.z;
    if (progressVal >= 0.0f) {
        float p = clamp(progressVal, 0.0f, 1.0f);
        float py = uv.y * res.y;

        float trackMask = 1.0f - smoothstep(1.0f, 2.2f, py);
        color += u.progressColor.rgb * (trackMask * 0.07f);

        if (p > 0.001f) {
            float fillMask = 1.0f - smoothstep(max(0.0f, p - 0.002f), max(0.002f, p + 0.002f), uv.x);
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
// Mode 1: 60 FPS GPU Multi-Ribbon OLED Aurora (Full OR Split Dynamic Island)
// ============================================================================
static inline float3 renderAurora(float2 uv, constant BarShaderUniforms& u) {
    float spanMin = u.params4.x;
    float spanMax = u.params4.y;
    if (spanMax <= spanMin + 0.01f) {
        spanMin = 0.0f;
        spanMax = 1.0f;
    }

    if (uv.x <= spanMin || uv.x >= spanMax) {
        return float3(0.0f);
    }

    float localX = clamp((uv.x - spanMin) / (spanMax - spanMin), 0.0f, 1.0f);
    float2 localUV = float2(localX, uv.y);

    float t = u.params0.z;
    float subMode = u.params1.x; // 0=recording/demo, 1=transcribing, 2=processing
    float fade = clamp(u.notifyColor.a, 0.0f, 1.0f);
    float energy = clamp(u.progressColor.a, 0.0f, 1.0f);

    float sinSpan = max(1e-5f, sin(kPi * localUV.x));
    float env = pow(sinSpan, 1.55f);
    float islandMask = smoothstep(0.0f, 0.07f, sinSpan);
    float3 color = float3(0.0f);

    if (subMode < 0.5f) {
        float breathe = 0.5f + 0.5f * sin(t * 3.0f);
        float distFromCenter = abs(localUV.x - 0.5f);
        float fftLocal = sampleFFT(u, distFromCenter * 2.0f);
        float localMod = 0.55f + 1.18f * fftLocal;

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
            float vertDist = abs(localUV.y - 0.5f);
            float vertMask = 1.0f - smoothstep(max(0.0f, halfBarH - 0.03f), halfBarH + 0.045f, vertDist);

            float tCol = float(barIdx) / 15.0f;
            float3 midCol = float3(0.62f, 0.28f, 1.0f);
            float3 barCol = (tCol < 0.5f)
                ? mix(float3(1.0f, 0.20f, 0.52f), midCol, tCol * 2.0f)
                : mix(midCol, float3(0.0f, 0.90f, 1.0f), (tCol - 0.5f) * 2.0f);

            float barAlpha = (0.18f + 0.48f * level) * horizMask * vertMask;
            color += barCol * barAlpha;
        }

        float bedGlow = exp(-abs(localUV.y - 0.5f) * 5.0f) * env * (0.06f + 0.16f * energy);
        float3 bedTint = mix(float3(0.45f, 0.12f, 0.85f), float3(0.0f, 0.65f, 0.95f), localUV.x);
        color += bedTint * bedGlow;

        float ampPrimary = 0.14f + breathe * 0.05f + energy * 0.34f;
        float ampSecond  = 0.11f + breathe * 0.04f + energy * 0.28f;
        float ampThird   = 0.09f + breathe * 0.03f + energy * 0.24f;
        float ampUnder   = 0.12f + energy * 0.22f;

        color += evalRibbon(localUV, t, env, localMod, 3.6f,  5.2f, 0.0f, ampPrimary, float3(1.00f, 0.18f, 0.52f), 0.96f);
        color += evalRibbon(localUV, t, env, localMod, 4.8f, -4.1f, 2.1f, ampSecond,  float3(0.60f, 0.28f, 1.00f), 0.88f);
        color += evalRibbon(localUV, t, env, localMod, 6.2f,  6.4f, 4.2f, ampThird,   float3(0.00f, 0.90f, 1.00f), 0.86f);
        color += evalRibbon(localUV, t, env, 0.85f + 0.4f * fftLocal, 2.4f, -2.9f, 1.1f, ampUnder, float3(0.18f, 0.45f, 1.00f), 0.45f);
    } else if (subMode < 1.5f) {
        float horizon = exp(-abs(localUV.y - 0.5f) * 52.0f) * env * 0.22f;
        color += float3(0.96f, 0.62f, 0.06f) * horizon;

        float cometPos = 0.5f + 0.43f * sin(t * 4.2f);
        float cometDir = cos(t * 4.2f);
        float dx = localUV.x - cometPos;
        float tailTightness = (dx * cometDir < 0.0f) ? 6.2f : 22.0f;
        float dy = (localUV.y - 0.5f) * 2.3f;

        float cometTrail = exp(-(dx * dx * tailTightness * tailTightness + dy * dy * 3.8f));
        float cometCore  = exp(-(dx * dx * 1600.0f + dy * dy * 24.0f));
        color += (float3(0.96f, 0.58f, 0.05f) * (cometTrail * 0.92f)
               + float3(1.00f, 0.95f, 0.78f) * (cometCore * 1.15f)) * islandMask;

        color += evalRibbon(localUV, t, env, 1.0f, 4.8f,  8.6f, 0.0f, 0.25f, float3(1.00f, 0.76f, 0.16f), 0.92f);
        color += evalRibbon(localUV, t, env, 1.0f, 3.2f, -6.8f, 1.8f, 0.21f, float3(0.96f, 0.44f, 0.04f), 0.78f);
        color += evalRibbon(localUV, t, env, 1.0f, 6.4f, 10.2f, 3.5f, 0.14f, float3(1.00f, 0.90f, 0.52f), 0.50f);
    } else {
        float pulse = 0.68f + 0.32f * sin(t * 3.8f);
        float radialDist = abs(localUV.x - 0.5f);
        float ripple = 0.5f + 0.5f * sin(radialDist * 28.0f - t * 6.2f);

        float bedGlow = exp(-abs(localUV.y - 0.5f) * 7.5f) * env * (0.10f + 0.18f * ripple) * pulse;
        color += mix(float3(0.06f, 0.76f, 0.48f), float3(0.08f, 0.72f, 0.78f), radialDist * 2.0f) * bedGlow;

        color += evalRibbon(localUV, t, env, 1.0f, 3.2f,  4.4f, 0.0f, 0.28f * pulse, float3(0.13f, 0.77f, 0.37f), 0.94f);
        color += evalRibbon(localUV, t, env, 1.0f, 4.6f, -3.6f, 2.2f, 0.24f * pulse, float3(0.08f, 0.72f, 0.66f), 0.86f);
        color += evalRibbon(localUV, t, env, 1.0f, 6.2f,  5.6f, 4.0f, 0.18f,         float3(0.24f, 0.94f, 0.74f), 0.74f);
    }

    color = 1.0f - exp(-color * 1.18f);
    return color * fade * islandMask;
}

// ============================================================================
// Mode 2: Liquid Metal HUD (Volume / Brightness / Toast / Charging / Peek / Audio Output)
// ============================================================================
static inline float3 renderHUDSlider(float2 uv, constant BarShaderUniforms& u) {
    float2 res = max(u.params0.xy, float2(1.0f));
    float t = u.params0.z;
    float aspect = res.x / res.y;

    float subMode = u.params1.x; // 0=vol, 1=bright, 2=toast, 3=charging, 4=telemetryPeek, 5=audioOutput
    float level = clamp(u.params1.y, 0.0f, 1.0f);
    float hudAlpha = clamp(u.params1.z, 0.0f, 1.0f);
    float muted = u.params1.w;

    if (hudAlpha <= 0.001f) {
        return float3(0.0f);
    }

    float3 color = float3(0.0f);

    // ------------------------------------------------------------------------
    // SubMode 5: Audio Output (pearly cyan expanding concentric acoustic waves from center)
    // ------------------------------------------------------------------------
    if (subMode >= 4.5f) {
        float phase = max(0.0f, u.hudAccent.a);
        float distX = abs(uv.x - 0.5f);
        float dy = uv.y - 0.5f;
        float r = length(float2(distX * 2.15f, dy * 0.52f));

        float3 deepAqua   = float3(0.06f, 0.52f, 0.76f);
        float3 pearlyCyan = float3(0.32f, 0.88f, 0.98f);
        float3 pearlWhite = float3(0.90f, 0.99f, 1.00f);

        float edgeTaper = smoothstep(0.0f, 0.045f, uv.x) * (1.0f - smoothstep(0.955f, 1.0f, uv.x));
        float py = uv.y * res.y;
        float pyTop = (1.0f - uv.y) * res.y;
        float edgeBezel = (1.0f - smoothstep(1.2f, 3.2f, py)) * 0.65f
                        + (1.0f - smoothstep(1.2f, 3.2f, pyTop)) * 0.45f;

        // Three concentric expanding acoustic wavefronts radiating from center 0.5
        float ringAccumCore = 0.0f;
        float ringAccumHalo = 0.0f;
        for (int k = 0; k < 3; ++k) {
            float rp = fract(phase * 0.82f + float(k) * 0.3333f);
            float radius = rp * 1.14f;
            float ringEnv = smoothstep(0.0f, 0.10f, rp) * (1.0f - smoothstep(0.46f, 0.98f, rp));
            float dr = abs(r - radius);
            ringAccumCore += exp(-dr * dr * 380.0f) * ringEnv;
            ringAccumHalo += exp(-dr * dr * 38.0f) * ringEnv;
        }

        // Gentle central acoustic resonance bloom behind text
        float centerBloom = exp(-(distX * distX * 14.0f + dy * dy * 4.2f))
                          * (0.24f + 0.14f * sin(t * 4.8f));
        float bezelShimmer = edgeBezel * (0.12f + 0.68f * ringAccumHalo) * edgeTaper;

        color += deepAqua * (centerBloom * 0.55f + ringAccumHalo * 0.34f);
        color += pearlyCyan * (ringAccumHalo * 0.52f + bezelShimmer * 0.72f);
        color += pearlWhite * (ringAccumCore * 0.92f + bezelShimmer * 0.32f);

        color = 1.0f - exp(-color * 1.12f);
        return color * edgeTaper * hudAlpha;
    }

    // ------------------------------------------------------------------------
    // SubMode 4: Telemetry Peek (subtle theme-tinted horizontal glass hairlines)
    // ------------------------------------------------------------------------
    if (subMode >= 3.5f) {
        float py = uv.y * res.y;
        float hMask = smoothstep(0.025f, 0.095f, uv.x) * (1.0f - smoothstep(0.905f, 0.975f, uv.x));
        float glassWash = exp(-abs(uv.y - 0.5f) * 3.6f) * hMask * 0.09f;

        float bdy = py - 2.5f;
        float tdy = (res.y - py) - 2.5f;
        float bottomLine = exp(-(bdy * bdy) * 0.62f) * hMask * 0.58f;
        float topLine    = exp(-(tdy * tdy) * 0.62f) * hMask * 0.44f;
        float glint      = 0.86f + 0.14f * sin(uv.x * 14.0f - t * 2.4f);

        float3 accent = u.hudAccent.rgb;
        float3 bright = min(float3(1.0f), accent + float3(0.28f));
        color = accent * glassWash + mix(accent, bright, 0.35f) * (bottomLine + topLine) * glint;
        return color * hudAlpha;
    }

    // ------------------------------------------------------------------------
    // SubMode 3: Charging Wave (emerald liquid wave sweeping from left USB-C edge 0.0 -> 1.0)
    // ------------------------------------------------------------------------
    if (subMode >= 2.5f) {
        float sweepPhase = clamp(u.hudAccent.a, 0.0f, 1.35f);
        float waveHead = mix(-0.06f, 1.12f, clamp(sweepPhase, 0.0f, 1.0f));
        float py = uv.y * res.y;

        float3 deepEmerald = float3(0.02f, 0.56f, 0.32f);
        float3 neonEmerald = float3(0.13f, 0.86f, 0.46f);
        float3 mintCrest   = float3(0.78f, 1.00f, 0.90f);

        // Left USB-C port origin surge (fades gracefully as wave launches across bar)
        float usbEdgeEnv = 1.0f - smoothstep(0.16f, 0.78f, sweepPhase);
        float usbEdgeGlow = exp(-uv.x * 34.0f) * pow(max(1e-5f, sin(kPi * uv.y)), 0.55f) * usbEdgeEnv;
        float usbEdgeRim  = exp(-uv.x * 260.0f) * pow(max(1e-5f, sin(kPi * uv.y)), 0.65f) * usbEdgeEnv;
        color += neonEmerald * (usbEdgeGlow * 0.58f) + mintCrest * (usbEdgeRim * 0.95f);

        // Curved liquid wavefront crest sweeping left (0.0) -> right (1.0)
        float curvedHead = waveHead + sin(uv.y * kPi) * 0.032f;
        float distAhead = uv.x - curvedHead;
        float wake = (distAhead <= 0.0f)
            ? exp(distAhead * 5.0f)
            : exp(-distAhead * 26.0f);

        float crestDx = abs(distAhead) * aspect;
        float vBell = pow(max(1e-5f, sin(kPi * uv.y)), 0.55f);
        float crestCore = exp(-crestDx * crestDx * 12.0f) * vBell;
        float crestHalo = exp(-(crestDx * crestDx * 0.42f + (uv.y - 0.5f) * (uv.y - 0.5f) * 2.6f));
        float shimmer = 0.82f + 0.18f * sin(uv.x * 38.0f - t * 9.5f + uv.y * 5.0f);

        color += mix(deepEmerald, neonEmerald, clamp(wake, 0.0f, 1.0f)) * (wake * 0.34f * vBell * shimmer);
        color += neonEmerald * (crestHalo * 0.58f * shimmer);
        color += mintCrest * (crestCore * 1.10f);

        // Twin flowing emerald energy ribbons energized by the passing wave
        float barEnv = pow(max(1e-5f, sin(kPi * uv.x)), 0.85f);
        float ribbonBoost = 0.36f + 0.72f * wake;
        color += evalRibbon(uv, t, barEnv, ribbonBoost, 3.4f,  6.2f, 0.0f, 0.20f, neonEmerald, 0.82f);
        color += evalRibbon(uv, t, barEnv, ribbonBoost, 5.2f, -4.8f, 1.7f, 0.14f, float3(0.08f, 0.82f, 0.70f), 0.62f);

        // Bottom battery charge-level emerald rail revealed as the wave sweeps past
        float revealedFill = min(level, clamp(waveHead, 0.0f, 1.0f));
        float trackMask = 1.0f - smoothstep(1.2f, 2.5f, py);
        color += deepEmerald * (trackMask * 0.14f);
        if (revealedFill > 0.002f) {
            float fillMask = 1.0f - smoothstep(max(0.0f, revealedFill - 0.003f), max(0.003f, revealedFill + 0.003f), uv.x);
            float railCore = (1.0f - smoothstep(1.8f, 3.4f, py)) * fillMask;
            float railBloom = exp(-max(0.0f, py - 1.5f) * 0.32f) * fillMask * 0.36f;
            color += neonEmerald * (railCore * 0.95f + railBloom);
        }

        color = 1.0f - exp(-color * 1.12f);
        return color * hudAlpha;
    }

    // ------------------------------------------------------------------------
    // SubMode 2: Toast glow
    // ------------------------------------------------------------------------
    if (subMode >= 1.5f) {
        float hEnv = pow(max(1e-5f, sin(kPi * uv.x)), 1.6f);
        float centerBloom = exp(-abs(uv.y - 0.5f) * 4.2f) * hEnv * 0.20f;
        float bottomLine = exp(-uv.y * 28.0f) * hEnv * 0.72f;
        float topLine = exp(-(1.0f - uv.y) * 28.0f) * hEnv * 0.35f;
        float shimmer = 0.88f + 0.12f * sin(uv.x * 16.0f - t * 4.0f);
        color = u.hudAccent.rgb * (centerBloom + (bottomLine + topLine) * shimmer);
        return color * hudAlpha;
    }

    // ------------------------------------------------------------------------
    // SubMode 0 (Volume: Cyan / Crimson Muted) & SubMode 1 (Brightness: Amber)
    // ------------------------------------------------------------------------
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

    float py = uv.y * res.y;
    float railDy = py - 3.0f;
    float railMask = exp(-railDy * railDy * 0.45f) * inTrack;
    color += primaryCol * (railMask * 0.10f * mutePulse);

    float fillMask = smoothstep(marginL - 0.004f, marginL + 0.004f, uv.x)
                   * (1.0f - smoothstep(max(marginL - 0.003f, fillX - 0.003f), fillX + 0.003f, uv.x));

    if (level > 0.001f || muted > 0.5f) {
        float activeFill = (muted > 0.5f) ? max(fillMask, inTrack * 0.28f) : fillMask;
        float fillFrac = clamp((uv.x - marginL) / max(0.001f, fillX - marginL), 0.0f, 1.0f);
        float3 barGrad = mix(secondaryCol, primaryCol, fillFrac);

        float neonRail = (1.0f - smoothstep(2.0f, 4.2f, py)) * activeFill;
        float railBloom = exp(-max(0.0f, py - 2.0f) * 0.24f) * activeFill * 0.34f;
        float shimmer = 0.86f + 0.14f * sin(uv.x * 28.0f - t * 6.5f);
        color += barGrad * (neonRail * 0.96f * shimmer + railBloom) * mutePulse;

        float waveEnv = activeFill * pow(max(1e-5f, sin(kPi * fillFrac)), 0.65f);
        float waveY = 0.5f + sin(uv.x * 24.0f - t * 5.8f) * 0.16f * waveEnv
                           + sin(uv.x * 42.0f + t * 4.2f) * 0.07f * waveEnv;
        float waveDist = abs(uv.y - waveY);
        float waveCore = exp(-waveDist * waveDist * 420.0f) * waveEnv;
        float waveGlow = exp(-waveDist * waveDist * 40.0f) * waveEnv;
        color += (barGrad * waveGlow * 0.42f + crestCol * waveCore * 0.65f) * mutePulse;
    }

    float dx = (uv.x - fillX) * aspect;
    float dy = uv.y - 0.5f;
    float radialBloom = exp(-(dx * dx * 0.14f + dy * dy * 2.4f));
    float rippleWave = 0.5f + 0.5f * sin(abs(dx) * 4.2f - t * 8.0f);
    float rippleMask = exp(-abs(dx) * 0.48f) * exp(-dy * dy * 4.5f) * rippleWave;
    float vertBeacon = exp(-dx * dx * 28.0f) * smoothstep(0.0f, 0.25f, max(0.0f, sin(kPi * uv.y)));

    color += primaryCol * (radialBloom * 0.52f + rippleMask * 0.24f) * mutePulse;
    color += crestCol * (vertBeacon * 0.95f) * mutePulse;

    color = 1.0f - exp(-color * 1.15f);
    return color * hudAlpha;
}

// ============================================================================
// Mode 3: Full-Width OLED Musical Instruments Studio
//   subMode 0 = Piano (24 Semitones, Pitch-Mapped Liquid Neon)
//   subMode 1 = Drums (8 OLED Pads, Signature-Color Shockwave Explosions)
//   subMode 2 = Guitar (12-Fret Vibrating Luminous String + Pluck Blooms)
//   subMode 3 = Theremin (Continuous Multi-Touch XY Plasma Laser Ribbon)
//   subMode 4 = DJ Performance Deck (8 Beat- & Key-Synced Live FX Pads)
// ============================================================================
static inline float3 pianoPitchColor(float pitch01) {
    float p = clamp(pitch01, 0.0f, 1.0f);
    float3 c0 = float3(0.62f, 0.22f, 1.00f); // Bass Violet
    float3 c1 = float3(0.96f, 0.24f, 0.68f); // Magenta
    float3 c2 = float3(0.08f, 0.86f, 1.00f); // Electric Cyan
    float3 c3 = float3(0.18f, 0.96f, 0.62f); // Luminous Mint
    float3 c4 = float3(1.00f, 0.80f, 0.22f); // Treble Gold

    if (p < 0.25f) {
        return mix(c0, c1, p / 0.25f);
    } else if (p < 0.52f) {
        return mix(c1, c2, (p - 0.25f) / 0.27f);
    } else if (p < 0.78f) {
        return mix(c2, c3, (p - 0.52f) / 0.26f);
    } else {
        return mix(c3, c4, (p - 0.78f) / 0.22f);
    }
}

static inline float3 thereminPitchColor(float pitch01, bool isLead) {
    float p = clamp(pitch01, 0.0f, 1.0f);
    float3 c0 = float3(0.54f, 0.18f, 1.00f); // Deep Violet Bass
    float3 c1 = float3(0.06f, 0.88f, 1.00f); // Electric Cyan Mid
    float3 c2 = float3(1.00f, 0.22f, 0.68f); // Hot Magenta Upper-Mid
    float3 c3 = float3(1.00f, 0.82f, 0.20f); // Radiant Gold Treble

    float3 col;
    if (p < 0.38f) {
        col = mix(c0, c1, p / 0.38f);
    } else if (p < 0.72f) {
        col = mix(c1, c2, (p - 0.38f) / 0.34f);
    } else {
        col = mix(c2, c3, (p - 0.72f) / 0.28f);
    }
    return isLead ? min(float3(1.0f), col * 1.08f + float3(0.04f, 0.02f, 0.05f)) : col;
}

// Masks unpressed black-key boxes so glowing adjacent white keys leave black keys elevated & crisp.
static inline float pianoBlackKeyOcclusion(float localWhitePos, float uvy) {
    if (uvy < 0.37f || localWhitePos < 0.0f || localWhitePos > 14.0f) {
        return 0.0f;
    }
    float octPos = fract(localWhitePos / 7.0f) * 7.0f;
    float dMin = min(abs(octPos - 1.0f), abs(octPos - 2.0f));
    dMin = min(dMin, abs(octPos - 4.0f));
    dMin = min(dMin, min(abs(octPos - 5.0f), abs(octPos - 6.0f)));
    float hMask = 1.0f - smoothstep(0.285f, 0.315f, dMin);
    float vMask = smoothstep(0.370f, 0.395f, uvy);
    return hMask * vMask;
}

static inline float3 renderPiano(float2 uv, constant BarShaderUniforms& u) {
    float spanMin = u.instrumentSpan.x;
    float spanMax = u.instrumentSpan.y;
    if (spanMax <= spanMin + 0.05f) {
        spanMin = 0.281f;
        spanMax = 0.996f;
    }

    // Keep far-left toolbar pure #000000 OLED black with soft bleed boundary right before C key
    float keyboardEdgeMask = smoothstep(spanMin - 0.010f, spanMin + 0.002f, uv.x);
    if (keyboardEdgeMask <= 0.0005f) {
        return float3(0.0f);
    }

    float t = u.params0.z;
    float spanW = max(0.05f, spanMax - spanMin);
    float whiteW = spanW / 14.0f;
    float localWhitePos = ((uv.x - spanMin) / spanW) * 14.0f;
    float blackOcc = pianoBlackKeyOcclusion(localWhitePos, uv.y);

    float3 color = float3(0.0f);
    bool anyActive = false;

    for (int i = 0; i < 24; ++i) {
        float g = getPianoGlow(u, i);
        if (g <= 0.005f) {
            continue;
        }
        anyActive = true;

        bool isBlack = (kPianoKeyIsBlack[i] > 0.5f);
        float cx = spanMin + (kPianoKeyCenter[i] / 14.0f) * spanW;
        float halfW = isBlack ? (whiteW * 0.305f) : (whiteW * 0.475f);
        float minY = isBlack ? 0.383f : 0.033f;
        float maxY = 0.983f;
        float cy = 0.5f * (minY + maxY);
        float halfH = 0.5f * (maxY - minY);

        float absDx = abs(uv.x - cx);
        float absDy = abs(uv.y - cy);

        // Crisp rounded key interior mask (lo < hi for valid MSL smoothstep)
        float edgeX = 1.0f - smoothstep(max(0.0f, halfW - whiteW * 0.05f), halfW + whiteW * 0.03f, absDx);
        float edgeY = 1.0f - smoothstep(max(0.0f, halfH - 0.05f), halfH + 0.03f, absDy);
        float inKey = edgeX * edgeY;

        // Soft OLED halo bleeding gently onto adjacent #000000 pixels
        float outDx = max(0.0f, absDx - halfW) / max(1e-4f, whiteW);
        float outDy = max(0.0f, absDy - halfH) * 1.45f;
        float halo = exp(-(outDx * outDx * 3.6f + outDy * outDy * 4.4f));

        // White-hot liquid core inside active key
        float innerX = (uv.x - cx) / max(1e-4f, halfW);
        float innerY = (uv.y - cy) / max(1e-4f, halfH);
        float coreSpot = exp(-(innerX * innerX * 0.90f + innerY * innerY * 0.72f)) * inKey;
        float liquid = 0.88f + 0.12f * sin(innerY * 4.8f - t * 7.2f + float(i) * 1.15f);

        // Specular edge filament at bottom of white keys / top of black keys
        float rimY = isBlack ? 0.96f : 0.06f;
        float rimDelta = (uv.y - rimY) * 16.0f;
        float edgeFilament = exp(-(rimDelta * rimDelta)) * edgeX;

        float3 noteCol = pianoPitchColor(float(i) / 23.0f);
        float3 hotCol = min(float3(1.0f), noteCol + float3(0.50f));

        float3 keyContrib =
            noteCol * (inKey * 0.68f * liquid + halo * 0.38f) +
            hotCol * (coreSpot * 0.78f * liquid + edgeFilament * 0.42f);

        // White keys subtly yield beneath elevated black-key caps so unpressed sharps stay dark
        if (!isBlack) {
            keyContrib *= mix(1.0f, 0.14f, blackOcc);
        }

        color += keyContrib * g;
    }

    if (!anyActive) {
        return float3(0.0f);
    }

    // Filmic soft highlight compression for rich polyphonic chords; exact 0 remains #000000
    color = 1.0f - exp(-color * 1.15f);
    return color * keyboardEdgeMask;
}

static inline float3 renderDrums(float2 uv, constant BarShaderUniforms& u) {
    float spanMin = u.instrumentSpan.x;
    float spanMax = u.instrumentSpan.y;
    if (spanMax <= spanMin + 0.05f) {
        spanMin = 0.249f;
        spanMax = 0.996f;
    }

    float surfaceMask = smoothstep(spanMin - 0.008f, spanMin + 0.002f, uv.x);
    if (surfaceMask <= 0.0005f) {
        return float3(0.0f);
    }

    float2 res = max(u.params0.xy, float2(1.0f));
    float px = uv.x * res.x;
    float py = uv.y * res.y;
    float spanW = max(0.05f, spanMax - spanMin);
    float padW = spanW / 8.0f;
    float padHalfWPx = max(6.0f, padW * res.x * 0.5f - 4.0f);
    float padHalfHPx = max(6.0f, res.y * 0.5f - 4.0f);
    float cornerR = min(9.0f, min(padHalfWPx, padHalfHPx) * 0.45f);
    float halfResY = res.y * 0.5f;

    float3 color = float3(0.0f);
    bool anyActive = false;

    for (int i = 0; i < 8; ++i) {
        float g = getPianoGlow(u, i);
        if (g <= 0.005f) {
            continue;
        }
        anyActive = true;

        float shockP = getPianoGlow(u, 8 + i);
        if (shockP <= 0.001f && g < 0.995f) {
            shockP = clamp(1.0f - g, 0.0f, 1.0f);
        } else {
            shockP = clamp(shockP, 0.0f, 1.0f);
        }

        float padCenterPx = (spanMin + (float(i) + 0.5f) * padW) * res.x;
        float2 dPx = float2(px - padCenterPx, py - halfResY);

        // Exact rounded-rectangle SDF in physical pixels matching the CoreGraphics pad outline
        float2 q = abs(dPx) - float2(padHalfWPx - cornerR, padHalfHPx - cornerR);
        float sdPx = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - cornerR;

        float inPad = 1.0f - smoothstep(-1.5f, 1.5f, sdPx);
        float borderCore = exp(-(sdPx * sdPx) * 0.16f);
        float borderBloom = exp(-(sdPx * sdPx) * 0.011f);

        // Punchy elliptical shockwave ring expanding outward from pad center
        float2 shockCoord = float2(
            dPx.x / max(12.0f, padHalfWPx * 1.12f),
            dPx.y / max(8.0f, padHalfHPx * 1.08f)
        );
        float r = length(shockCoord);
        float easedP = 1.0f - pow(max(1e-5f, 1.0f - shockP), 2.30f);
        float ringR = 0.12f + easedP * 1.32f;
        float dr = abs(r - ringR);
        float ringFade = 1.0f - smoothstep(0.50f, 0.98f, shockP);
        float ringCore = exp(-dr * dr * 50.0f) * ringFade;
        float ringHalo = exp(-dr * dr * 7.5f) * ringFade;

        // Bright center impact burst + energetic bottom accent rim glow
        float impactFlash = exp(-r * r * 2.6f) * (1.0f - smoothstep(0.0f, 0.52f, shockP));
        float bottomRim = exp(-max(0.0f, py - 4.0f) * 0.22f) * inPad;

        float3 padCol = kDrumPadColors[i];
        float3 hotCol = min(float3(1.0f), padCol + float3(0.52f));

        float3 padContrib =
            padCol * (inPad * 0.34f + borderBloom * 0.54f + ringHalo * 0.56f + bottomRim * 0.38f) +
            hotCol * (borderCore * 0.88f + ringCore * 0.98f + impactFlash * 0.94f);

        color += padContrib * g;
    }

    if (!anyActive) {
        return float3(0.0f);
    }

    color = 1.0f - exp(-color * 1.18f);
    return color * surfaceMask;
}

static inline float3 renderGuitar(float2 uv, constant BarShaderUniforms& u) {
    float spanMin = u.instrumentSpan.x;
    float spanMax = u.instrumentSpan.y;
    if (spanMax <= spanMin + 0.05f) {
        spanMin = 0.249f;
        spanMax = 0.996f;
    }

    float surfaceMask = smoothstep(spanMin - 0.008f, spanMin + 0.002f, uv.x)
                      * (1.0f - smoothstep(spanMax - 0.002f, spanMax + 0.008f, uv.x));
    if (surfaceMask <= 0.0005f) {
        return float3(0.0f);
    }

    float2 res = max(u.params0.xy, float2(1.0f));
    float t = u.params0.z;
    float aspect = res.x / res.y;
    float spanW = max(0.05f, spanMax - spanMin);
    float fretW = spanW / 12.0f;
    float localX = clamp((uv.x - spanMin) / spanW, 0.0f, 1.0f);
    bool isBass = (u.params1.w > 0.5f);

    float3 lowCol  = isBass ? float3(0.66f, 0.24f, 1.00f) : float3(1.00f, 0.68f, 0.18f); // Bass Violet / Acoustic Gold
    float3 highCol = isBass ? float3(0.10f, 0.86f, 1.00f) : float3(0.18f, 0.88f, 1.00f); // Electric Cyan

    float3 color = float3(0.0f);
    float totalEnergy = 0.0f;
    float maxGlow = 0.0f;
    float weightedFret = 0.0f;

    // 1. Localized fret pluck blooms + luminous fret-wire glints across 12 frets
    for (int i = 0; i < 12; ++i) {
        float g = getPianoGlow(u, i);
        if (g <= 0.005f) {
            continue;
        }
        totalEnergy += g;
        maxGlow = max(maxGlow, g);
        weightedFret += g * ((float(i) + 0.5f) / 12.0f);

        float cx = spanMin + (float(i) + 0.5f) * fretW;
        float halfW = fretW * 0.485f;
        float absDx = abs(uv.x - cx);
        float dy = uv.y - 0.5f;

        float inFret = (1.0f - smoothstep(max(0.0f, halfW - fretW * 0.08f), halfW + fretW * 0.05f, absDx))
                     * (1.0f - smoothstep(0.41f, 0.48f, abs(dy)));

        float dxAspect = (uv.x - cx) * aspect;
        float radialPluck = exp(-(dxAspect * dxAspect * 0.62f + dy * dy * 3.8f));
        float radialCore  = exp(-(dxAspect * dxAspect * 3.40f + dy * dy * 14.0f));

        // Specular glint on the two metallic fret wires bordering the plucked fret
        float wireDist = abs(absDx - fretW * 0.5f) * res.x;
        float wireGlint = exp(-wireDist * wireDist * 0.28f) * smoothstep(0.04f, 0.22f, max(0.0f, sin(kPi * uv.y)));

        float fretFrac = float(i) / 11.0f;
        float3 fretCol = mix(lowCol, highCol, fretFrac * 0.78f);
        float3 fretHot = min(float3(1.0f), fretCol + float3(0.48f));

        color += (fretCol * (inFret * 0.26f + radialPluck * 0.58f + wireGlint * 0.46f)
               +  fretHot * (radialCore * 0.85f + wireGlint * 0.34f)) * g;
    }

    if (totalEnergy <= 0.005f) {
        return float3(0.0f);
    }

    // 2. Shimmering horizontal luminous OLED string physically vibrating along uv.y = 0.5
    float avgFret = weightedFret / max(1e-4f, totalEnergy);
    float energyAmp = clamp(totalEnergy * 0.72f + maxGlow * 0.38f, 0.0f, 1.15f);
    float stringEnv = pow(max(1e-5f, sin(kPi * localX)), 0.52f);
    float stringEndMask = smoothstep(0.0f, 0.025f, localX) * (1.0f - smoothstep(0.975f, 1.0f, localX));

    float omega = (isBass ? 24.0f : 36.0f) * (0.85f + 0.45f * avgFret);
    float mode1 = sin(localX * kPi) * sin(t * omega);
    float mode2 = sin(localX * kPi * 2.0f) * sin(t * omega * 1.98f + 0.85f) * 0.42f;
    float mode3 = sin(localX * kPi * 3.0f) * cos(t * omega * 2.94f + 1.65f) * 0.22f;

    float amp = (isBass ? 0.26f : 0.21f) * min(1.0f, energyAmp);
    float stringY = 0.5f + (mode1 + mode2 + mode3) * stringEnv * amp;
    float ghostY  = 0.5f + (-mode1 * 0.66f + mode2 * 0.50f) * stringEnv * amp;

    float d1 = abs(uv.y - stringY);
    float d2 = abs(uv.y - ghostY);

    float core1 = exp(-d1 * d1 * (isBass ? 900.0f : 1380.0f));
    float glow1 = exp(-d1 * d1 * 110.0f);
    float halo1 = exp(-d1 * d1 * 18.0f);
    float core2 = exp(-d2 * d2 * 960.0f) * 0.42f;
    float glow2 = exp(-d2 * d2 * 92.0f) * 0.28f;

    float shimmer = 0.88f + 0.12f * sin(localX * 36.0f - t * 14.0f);
    float3 strCol = mix(lowCol, highCol, clamp(localX * 0.82f + 0.08f, 0.0f, 1.0f));
    float3 strHot = min(float3(1.0f), strCol + float3(0.52f));

    color += (strCol * (halo1 * 0.30f + glow1 * 0.70f + glow2)
           +  strHot * (core1 * 1.08f + core2)) * shimmer * min(1.0f, energyAmp) * stringEndMask;

    color = 1.0f - exp(-color * 1.15f);
    return color * surfaceMask;
}

static inline float3 renderTheremin(float2 uv, constant BarShaderUniforms& u) {
    float spanMin = u.instrumentSpan.x;
    float spanMax = u.instrumentSpan.y;
    if (spanMax <= spanMin + 0.05f) {
        spanMin = 0.249f;
        spanMax = 0.996f;
    }

    float ribbonMask = smoothstep(spanMin - 0.006f, spanMin + 0.004f, uv.x)
                     * (1.0f - smoothstep(spanMax - 0.004f, spanMax + 0.006f, uv.x));
    if (ribbonMask <= 0.0005f) {
        return float3(0.0f);
    }

    float2 res = max(u.params0.xy, float2(1.0f));
    float t = u.params0.z;
    float aspect = res.x / res.y;
    float spanW = max(0.05f, spanMax - spanMin);
    float localX = clamp((uv.x - spanMin) / spanW, 0.0f, 1.0f);
    bool isLead = (u.params1.w > 0.5f);

    // Ultra-subtle faint horizontal horizon filament at rest (0.08 opacity on pure #000000 OLED)
    float dyH = abs(uv.y - 0.5f);
    float hTaper = pow(max(1e-5f, sin(kPi * localX)), 0.45f);
    float restFilament = exp(-dyH * dyH * 920.0f) * 0.08f * hTaper;
    float3 restCol = mix(u.themeColor.rgb, thereminPitchColor(localX, isLead), 0.55f);

    float3 color = float3(0.0f);
    bool anyActive = false;
    float totalInten = 0.0f;

    for (int k = 0; k < 4; ++k) {
        float4 pt = getThereminPoint(u, k);
        float inten = clamp(pt.z, 0.0f, 1.0f);
        if (inten <= 0.005f) {
            continue;
        }
        anyActive = true;
        totalInten += inten;

        float px = clamp(pt.x, 0.0f, 1.0f);
        float py = clamp(pt.y, 0.0f, 1.0f);

        float3 ptCol = thereminPitchColor(px, isLead);
        float3 hotCol = min(float3(1.0f), ptCol + float3(0.50f));
        float brightness = 0.56f + 0.58f * py;
        float shimmerSpeed = 9.0f + 16.0f * py;

        float dx = localX - px;
        float dxAspect = dx * (spanW * aspect);
        float dyPt = uv.y - clamp(py, 0.12f, 0.88f);

        // 1. Glowing vertical harmonic beacon + live finger contact orb + harmonic ripple halo
        float vBell = pow(max(1e-5f, sin(kPi * uv.y)), 0.48f);
        float beaconCore = exp(-dxAspect * dxAspect * (isLead ? 36.0f : 22.0f)) * vBell;
        float beaconHalo = exp(-dxAspect * dxAspect * 1.65f) * vBell;

        float orbCore = exp(-(dxAspect * dxAspect * 4.4f + dyPt * dyPt * 24.0f));
        float orbHalo = exp(-(dxAspect * dxAspect * 0.44f + dyPt * dyPt * 4.2f));

        float rFinger = length(float2(dxAspect * 0.42f, dyPt * 1.15f));
        float rippleOsc = 0.5f + 0.5f * sin(rFinger * 12.0f - t * (7.2f + 5.6f * py));
        float rippleHalo = exp(-rFinger * 1.60f) * rippleOsc * (0.26f + 0.46f * py);

        // 2. Horizontal plasma energy waves radiating outward from finger coordinate
        float spatialFreq = 6.0f + 14.0f * px;
        float waveDecay = exp(-abs(dx) * (isLead ? 3.1f : 2.0f));
        float wavePhase = abs(dx) * kPi * spatialFreq - t * shimmerSpeed + float(k) * 1.9f;
        float waveAmp = (0.07f + 0.21f * py) * waveDecay;

        float anchorY = mix(0.5f, clamp(py, 0.18f, 0.82f), exp(-abs(dx) * 4.5f));
        float waveY1 = anchorY + sin(wavePhase) * waveAmp;
        float waveY2 = 0.5f + sin(wavePhase * 1.65f + 1.35f) * waveAmp * 0.65f;

        float dW1 = abs(uv.y - waveY1);
        float dW2 = abs(uv.y - waveY2);

        float w1Core = exp(-dW1 * dW1 * (isLead ? 1250.0f : 740.0f)) * waveDecay;
        float w1Glow = exp(-dW1 * dW1 * 72.0f) * waveDecay;
        float w2Core = exp(-dW2 * dW2 * 860.0f) * waveDecay * (0.40f + 0.50f * py);
        float w2Glow = exp(-dW2 * dW2 * 64.0f) * waveDecay * 0.34f;

        float3 contrib =
            ptCol * (beaconHalo * 0.54f + orbHalo * 0.48f + rippleHalo * 0.42f + w1Glow * 0.64f + w2Glow) +
            hotCol * (beaconCore * 0.92f + orbCore * 1.12f + w1Core * 0.96f + w2Core * 0.62f);

        color += contrib * inten * brightness;
    }

    if (!anyActive) {
        return restCol * restFilament * ribbonMask;
    }

    // Subtle energized horizon filament underneath active laser waves
    color += restCol * (restFilament * (1.0f + min(1.5f, totalInten) * 1.2f));
    color = 1.0f - exp(-color * 1.15f);
    return color * ribbonMask;
}

static inline float3 renderDJPads(float2 uv, constant BarShaderUniforms& u) {
    float spanMin = u.instrumentSpan.x;
    float spanMax = u.instrumentSpan.y;
    if (spanMax <= spanMin + 0.05f) {
        spanMin = 0.249f;
        spanMax = 0.996f;
    }

    float surfaceMask = smoothstep(spanMin - 0.008f, spanMin + 0.002f, uv.x);
    if (surfaceMask <= 0.0005f) {
        return float3(0.0f);
    }

    float2 res = max(u.params0.xy, float2(1.0f));
    float t = u.params0.z;
    float px = uv.x * res.x;
    float py = uv.y * res.y;
    float spanW = max(0.05f, spanMax - spanMin);
    float padW = spanW / 8.0f;
    float padHalfWPx = max(6.0f, padW * res.x * 0.5f - 4.0f);
    float padHalfHPx = max(6.0f, res.y * 0.5f - 4.0f);
    float cornerR = min(9.0f, min(padHalfWPx, padHalfHPx) * 0.45f);
    float halfResY = res.y * 0.5f;

    float3 color = float3(0.0f);
    bool anyActive = false;

    for (int i = 0; i < 8; ++i) {
        float g = getPianoGlow(u, i);
        if (g <= 0.005f) {
            continue;
        }
        anyActive = true;

        float shockP = getPianoGlow(u, 8 + i);
        if (shockP <= 0.001f && g < 0.995f) {
            shockP = clamp(1.0f - g, 0.0f, 1.0f);
        } else {
            shockP = clamp(shockP, 0.0f, 1.0f);
        }
        float held = max(getPianoGlow(u, 16 + i), smoothstep(0.95f, 0.995f, g));

        float padCenterPx = (spanMin + (float(i) + 0.5f) * padW) * res.x;
        float2 dPx = float2(px - padCenterPx, py - halfResY);

        // Exact rounded-rectangle SDF in physical pixels matching the CoreGraphics DJ pad outline
        float2 q = abs(dPx) - float2(padHalfWPx - cornerR, padHalfHPx - cornerR);
        float sdPx = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - cornerR;

        float inPad = 1.0f - smoothstep(-1.5f, 1.5f, sdPx);
        float borderCore = exp(-(sdPx * sdPx) * 0.16f);
        float borderBloom = exp(-(sdPx * sdPx) * 0.011f);

        float localPadX = clamp(0.5f + dPx.x / max(1.0f, padHalfWPx * 2.0f), 0.0f, 1.0f);
        float localPadY = clamp(0.5f + dPx.y / max(1.0f, padHalfHPx * 2.0f), 0.0f, 1.0f);

        // Punchy elliptical shockwave ring expanding outward from pad center
        float2 shockCoord = float2(
            dPx.x / max(12.0f, padHalfWPx * 1.12f),
            dPx.y / max(8.0f, padHalfHPx * 1.08f)
        );
        float r = length(shockCoord);
        float easedP = 1.0f - pow(max(1e-5f, 1.0f - shockP), 2.30f);
        float maxRing = (i == 0 || i == 7) ? 1.50f : 1.32f;
        float ringR = 0.10f + easedP * maxRing;
        float dr = abs(r - ringR);
        float ringFade = 1.0f - smoothstep(0.52f, 0.98f, shockP);
        float ringCore = exp(-dr * dr * 48.0f) * ringFade;
        float ringHalo = exp(-dr * dr * 7.2f) * ringFade;

        float impactFlash = exp(-r * r * 2.5f) * (1.0f - smoothstep(0.0f, 0.56f, shockP));
        float bottomRim = exp(-max(0.0f, py - 4.0f) * 0.20f) * inPad;

        float3 padCol = kDJPadColors[i];
        float3 hotCol = min(float3(1.0f), padCol + float3(0.54f));

        // Signature live DJ performance animations (lively shimmering pulses while RISER / CHORD / ARP / ROLL / LASER held)
        float fxColBoost = 0.0f;
        float fxHotBoost = 0.0f;

        if (i == 0) {
            // 0 DROP: deep crimson sub-bass shock throb
            float subPulse = 0.65f + 0.35f * sin(t * 15.0f);
            fxColBoost += exp(-r * r * 1.6f) * inPad * 0.42f * subPulse * (0.4f + 0.6f * held);
        } else if (i == 1) {
            // 1 RISER: rising amber sweep + climbing shimmer wave while held
            float riseWave = fract(t * 1.85f);
            float sweepX = fract(t * 2.20f);
            float dRise = abs(localPadY - riseWave);
            float dSweep = abs(localPadX - sweepX);
            float riserBar = exp(-dRise * dRise * 32.0f) * inPad;
            float sweepCrest = exp(-dSweep * dSweep * 24.0f) * inPad;
            float shimmer = 0.72f + 0.28f * sin(localPadX * 18.0f - t * 24.0f);
            fxColBoost += (riserBar * 0.58f + sweepCrest * 0.44f + localPadY * inPad * 0.30f) * shimmer * held;
            fxHotBoost += (riserBar * 0.85f + sweepCrest * 0.48f) * held;
        } else if (i == 2) {
            // 2 ROLL: rapid staccato coral pulse while held
            float strobe = 0.35f + 0.65f * pow(max(1e-5f, 0.5f + 0.5f * sin(t * 34.0f)), 2.0f);
            fxColBoost += inPad * 0.44f * strobe * held;
            fxHotBoost += borderCore * 0.45f * strobe * held;
        } else if (i == 3) {
            // 3 CHORD: lush violet supersaw breathing harmonic waves while held
            float w1 = 0.5f + 0.5f * sin(localPadX * kPi * 3.0f + t * 7.5f);
            float w2 = 0.5f + 0.5f * sin(localPadX * kPi * 5.0f - t * 5.8f + 1.2f);
            float yWave = 0.5f + (w1 - 0.5f) * 0.34f;
            float dChord = abs(localPadY - yWave);
            float chordCore = exp(-dChord * dChord * 68.0f) * inPad;
            float chordBloom = (0.34f + 0.66f * w1 * w2) * inPad;
            fxColBoost += chordBloom * 0.56f * held;
            fxHotBoost += chordCore * 0.78f * held;
        } else if (i == 4) {
            // 4 ARP: cyan shimmering arpeggio wave dancing across the pad while held
            float arpStep = 0.5f + 0.38f * sin(t * 10.5f);
            float dArp = abs(localPadX - arpStep);
            float arpSpark = exp(-dArp * dArp * 34.0f) * inPad;
            float arpWaveY = 0.5f + 0.28f * sin(localPadX * 14.0f - t * 18.0f);
            float arpRipple = exp(-abs(localPadY - arpWaveY) * 10.0f) * inPad;
            float twinkle = 0.68f + 0.32f * sin(localPadX * 24.0f + t * 22.0f);
            fxColBoost += (arpSpark * 0.55f + arpRipple * 0.48f) * twinkle * held;
            fxHotBoost += (arpSpark * 0.88f + arpRipple * 0.56f) * held;
        } else if (i == 6) {
            // 6 LASER: electric blue sweeping beam
            float beamY = 1.0f - fract(t * 4.5f + shockP);
            float dBeam = abs(localPadY - beamY);
            float beamCore = exp(-dBeam * dBeam * 85.0f) * inPad;
            fxHotBoost += beamCore * 0.92f * (0.45f + 0.55f * held);
            fxColBoost += exp(-dBeam * dBeam * 14.0f) * inPad * 0.52f;
        }

        float3 padContrib =
            padCol * (inPad * 0.36f + borderBloom * 0.56f + ringHalo * 0.58f + bottomRim * 0.42f + fxColBoost) +
            hotCol * (borderCore * 0.90f + ringCore * 0.98f + impactFlash * 0.96f + fxHotBoost);

        color += padContrib * g;
    }

    if (!anyActive) {
        return float3(0.0f);
    }

    color = 1.0f - exp(-color * 1.18f);
    return color * surfaceMask;
}

// Crisp glowing 2.5px OLED beat-sync filament along the top edge (pyTop <= 3.0) across the playing surface.
// Beat 1 (isDownbeat > 0.5): bright emerald/white flash; Beats 2..4: soft cyan flash.
static inline float3 evalInstrumentBeatFilament(float2 uv, constant BarShaderUniforms& u) {
    float beatPulse = clamp(u.instrumentSpan.z, 0.0f, 1.0f);
    if (beatPulse <= 0.005f) {
        return float3(0.0f);
    }

    float2 res = max(u.params0.xy, float2(1.0f));
    float pyTop = (1.0f - uv.y) * res.y; // 0 at top OLED edge
    if (pyTop > 14.0f) {
        return float3(0.0f);
    }

    float spanMin = u.instrumentSpan.x;
    float spanMax = u.instrumentSpan.y;
    if (spanMax <= spanMin + 0.05f) {
        spanMin = 0.249f;
        spanMax = 0.996f;
    }

    float hMask = smoothstep(spanMin - 0.004f, spanMin + 0.012f, uv.x)
                * (1.0f - smoothstep(spanMax - 0.012f, spanMax + 0.004f, uv.x));
    if (hMask <= 0.0005f) {
        return float3(0.0f);
    }

    float localX = clamp((uv.x - spanMin) / max(0.05f, spanMax - spanMin), 0.0f, 1.0f);
    float centerBreath = 0.84f + 0.16f * sin(kPi * localX);
    bool isDownbeat = (u.instrumentSpan.w > 0.5f);

    // Crisp 2.5px core strictly within pyTop <= 3.0 + tight downward OLED bloom halo
    float coreLine = 1.0f - smoothstep(1.5f, 3.0f, pyTop);
    float haloGlow = exp(-max(0.0f, pyTop - 2.0f) * 0.44f) * (1.0f - smoothstep(8.0f, 14.0f, pyTop));

    float3 baseCol = isDownbeat
        ? float3(0.133f, 0.880f, 0.460f)  // Vivid emerald on Beat 1 (downbeat!)
        : float3(0.220f, 0.741f, 0.973f); // Soft cyan on Beats 2, 3, 4
    float3 hotCore = isDownbeat
        ? float3(0.88f, 1.00f, 0.94f)     // Bright emerald-white downbeat crest
        : float3(0.76f, 0.95f, 1.00f);    // Crisp icy cyan crest

    float gain = isDownbeat ? 1.08f : 0.74f;
    float3 filament = hotCore * (coreLine * gain)
                    + baseCol * (coreLine * 0.32f + haloGlow * (isDownbeat ? 0.58f : 0.36f));
    return filament * beatPulse * centerBreath * hMask;
}

static inline float3 renderInstrument(float2 uv, constant BarShaderUniforms& u) {
    float subMode = u.params1.x;
    float3 color;
    if (subMode < 0.5f) {
        color = renderPiano(uv, u);
    } else if (subMode < 1.5f) {
        color = renderDrums(uv, u);
    } else if (subMode < 2.5f) {
        color = renderGuitar(uv, u);
    } else if (subMode < 3.5f) {
        color = renderTheremin(uv, u);
    } else {
        color = renderDJPads(uv, u);
    }

    if (u.instrumentSpan.z > 0.005f) {
        color += evalInstrumentBeatFilament(uv, u);
    }
    return color;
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
    } else if (mode < 2.5f) {
        color = renderHUDSlider(in.uv, u);
    } else {
        color = renderInstrument(in.uv, u);
    }
    return float4(clamp(color, 0.0f, 1.0f), 1.0f);
}
"""#
}
