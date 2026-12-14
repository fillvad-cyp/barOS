import Foundation
import AVFoundation
import Darwin
import os

/// Zero-dependency 5-instrument polyphonic real-time DSP engine for BarOS Musical Instruments Studio:
/// 1. Piano (16 voices: `EP` Warm Rhodes, `SYN` Neon OLED Synth, `8B` Retro 8-Bit + 28ms Autotune glide)
/// 2. Drums (12 voices: 8-pad analog TR-808 / TR-909 drum synthesizer with hi-hat choke group)
/// 3. Guitar / Bass (6 voices: Karplus-Strong physical-modeling plucked string fretboard, live key transposition)
/// 4. Theremin / Laser Ribbon (4 voices: smooth one-pole portamento XY continuous synth + live Autotune snap)
/// 5. DJ Performance Pads (10 voices: beat- & key-synced DROP, RISER, ROLL, CHORD, ARP, STAB, LASER, CLAP)
///
/// Performance invariants:
/// - **0.0% idle CPU & 0 MB audio buffers at rest:** `AVAudioEngine` is NEVER created or started
///   until `start()` is called upon entering Instrument mode, and is completely stopped/detached in `stop()`.
/// - **Real-time safe audio callback:** All voice pools and Karplus-Strong delay lines are pre-allocated
///   fixed-size raw storage guarded by an allocated `os_unfair_lock`, performing zero Swift allocations
///   or ARC/COW traffic on the audio thread.
public final class PianoSynth: @unchecked Sendable {
    private static let maxPianoVoices = 16
    private static let maxDrumVoices = 12
    private static let maxGuitarVoices = 6
    private static let guitarDelayCapacity = 2048
    private static let guitarDelayMask = 2047
    private static let maxThereminVoices = 4
    private static let maxDJVoices = 10
    private static let twoPi = 2.0 * Double.pi

    // MARK: - Real-Time Voice State (Pure POD, Zero Allocations)

    private enum EnvStage: UInt8 {
        case off = 0
        case attack = 1
        case sustain = 2
        case release = 3
        case fastRelease = 4
    }

    private struct PianoVoice {
        var active: Bool = false
        var midiNote: Int = -1
        var velocity: Float = 0
        var frequency: Double = 440.0
        var currentFreq: Double = 440.0
        var phase1: Double = 0
        var phase2: Double = 0
        var phase3: Double = 0
        var envStage: EnvStage = .off
        var envLevel: Float = 0
        var tineEnv: Float = 0
        var h2Env: Float = 0
        var h3Env: Float = 0
        var filterL: Float = 0
        var filterR: Float = 0
        var panL: Float = 0.70710678
        var panR: Float = 0.70710678
        var ageSeconds: Double = 0
        var triggerOrder: UInt64 = 0
        var patch: PianoPatch = .electricPiano
    }

    private struct DrumVoice {
        var active: Bool = false
        var padIndex: Int = 0
        var kit: DrumKit = .kit808
        var velocity: Float = 1.0
        var age: Double = 0.0
        var phase1: Double = 0.0
        var phase2: Double = 0.0
        var phase3: Double = 0.0
        var phase4: Double = 0.0
        var phase5: Double = 0.0
        var phase6: Double = 0.0
        var ampEnv: Float = 1.0
        var env2: Float = 1.0
        var env3: Float = 1.0
        var decay1: Float = 0.999
        var decay2: Float = 0.999
        var decay3: Float = 0.999
        var pitchStart: Double = 150.0
        var pitchEnd: Double = 44.0
        var hpAlpha: Float = 0.9
        var lpAlpha: Float = 0.5
        var hpState: Float = 0.0
        var hpPrevIn: Float = 0.0
        var hp2State: Float = 0.0
        var hp2PrevIn: Float = 0.0
        var lpState: Float = 0.0
        var lp2State: Float = 0.0
        var panL: Float = 0.70710678
        var panR: Float = 0.70710678
        var choking: Bool = false
        var chokeGain: Float = 1.0
        var triggerOrder: UInt64 = 0
    }

    private struct GuitarVoice {
        var active: Bool = false
        var fret: Int = 0
        var tone: GuitarTone = .acoustic
        var velocity: Float = 1.0
        var writeIndex: Int = 0
        var intDelay: Int = 100
        var fracDelay: Float = 0.0
        var damping: Float = 0.996
        var prevSample: Float = 0.0
        var bodyLP: Float = 0.0
        var energy: Float = 1.0
        var releasing: Bool = false
        var releaseGain: Float = 1.0
        var panL: Float = 0.70710678
        var panR: Float = 0.70710678
        var age: Double = 0.0
        var triggerOrder: UInt64 = 0
    }

    private struct ThereminVoice {
        var active: Bool = false
        var touchId: UInt64 = 0
        var tone: ThereminTone = .pad
        var autoTune: Bool = false
        var currentFreq: Double = 440.0
        var targetFreq: Double = 440.0
        var currentX: Float = 0.5
        var targetX: Float = 0.5
        var currentY: Float = 0.5
        var targetY: Float = 0.5
        var phase1: Double = 0.0
        var phase2: Double = 0.0
        var phase3: Double = 0.0
        var lfoPhase: Double = 0.0
        var ampEnv: Float = 0.0
        var filterL: Float = 0.0
        var filterR: Float = 0.0
        var releasing: Bool = false
        var triggerOrder: UInt64 = 0
    }

    private struct DJVoice {
        var active: Bool = false
        var padIndex: Int = 0
        var velocity: Float = 1.0
        var keyRoot: Int = 9
        var isMinor: Bool = true
        var age: Double = 0.0
        var releasing: Bool = false
        var ampEnv: Float = 1.0
        var env2: Float = 1.0
        var env3: Float = 1.0
        var releaseGain: Float = 1.0
        var decay1: Float = 0.999
        var decay2: Float = 0.999
        var decay3: Float = 0.999
        var phase1: Double = 0.0
        var phase2: Double = 0.0
        var phase3: Double = 0.0
        var phase4: Double = 0.0
        var phase5: Double = 0.0
        var phase6: Double = 0.0
        var phase7: Double = 0.0
        var phase8: Double = 0.0
        var beatPhase: Double = 0.0
        var arpStep: Int = 0
        var freq1: Double = 55.0
        var freq2: Double = 110.0
        var freq3: Double = 220.0
        var freq4: Double = 440.0
        var filterL: Float = 0.0
        var filterR: Float = 0.0
        var lp2L: Float = 0.0
        var lp2R: Float = 0.0
        var hpStateL: Float = 0.0
        var hpPrevL: Float = 0.0
        var hpStateR: Float = 0.0
        var hpPrevR: Float = 0.0
        var svfLow: Float = 0.0
        var svfBand: Float = 0.0
        var panL: Float = 0.70710678
        var panR: Float = 0.70710678
        var triggerOrder: UInt64 = 0
    }

    /// Separate render-state container captured directly by the `AVAudioSourceNode` render block
    /// so there is no retain cycle with `PianoSynth` and zero weak-reference overhead on the audio thread.
    private final class SynthRenderState: @unchecked Sendable {
        let lockPtr: os_unfair_lock_t
        let pianoVoices: UnsafeMutablePointer<PianoVoice>
        let drumVoices: UnsafeMutablePointer<DrumVoice>
        let guitarVoices: UnsafeMutablePointer<GuitarVoice>
        let guitarBuffers: UnsafeMutablePointer<Float>
        let thereminVoices: UnsafeMutablePointer<ThereminVoice>
        let djVoices: UnsafeMutablePointer<DJVoice>

        var sampleRate: Double = 48_000.0
        var currentPatch: PianoPatch = .electricPiano
        var triggerCounter: UInt64 = 0
        var rngState: UInt32 = 0x9E37_79B9

        // Live Jam Sync tempo & key (shared by CHORD sidechain and ARP 1/16th clock)
        var jamBPM: Double = 120.0
        var jamKeyRoot: Int = 9
        var jamIsMinor: Bool = true
        var jamBeatPhase: Double = 0.0

        // Precomputed per-sample envelope/filter coefficients (updated when sampleRate changes)
        var dt: Double = 1.0 / 48_000.0
        var attackIncFast: Float = 1.0 / (48_000.0 * 0.004)
        var attackIncSmooth: Float = 1.0 / (48_000.0 * 0.005)
        var pianoGlideAlpha: Double = 0.00074
        var epSustainDecay: Float = 0.999987
        var epTineDecay: Float = 0.99884
        var epH2Decay: Float = 0.999954
        var epH3Decay: Float = 0.999917
        var epReleaseDecay: Float = 0.99962
        var synthDecayAlpha: Float = 0.000095
        var synthReleaseDecay: Float = 0.99969
        var chipDecayAlpha: Float = 0.000149
        var chipReleaseDecay: Float = 0.99926
        var fastReleaseDecay: Float = 0.99740

        // Drum / Guitar / Theremin / DJ shared sample-rate coefficients
        var drumChokeDecay: Float = 0.99653
        var guitarBodyLPAlpha: Float = 0.25
        var bassBodyLPAlpha: Float = 0.08
        var guitarReleaseDecay: Float = 0.99884
        var thereminFreqGlideAlpha: Double = 0.00173
        var thereminAutoTuneGlideAlpha: Double = 0.00059
        var thereminParamGlideAlpha: Float = 0.00139
        var thereminPadAttackAlpha: Float = 0.00038
        var thereminPadReleaseDecay: Float = 0.99985
        var thereminLeadAttackAlpha: Float = 0.00149
        var thereminLeadReleaseDecay: Float = 0.99954
        var djAttackAlpha: Float = 0.0026
        var djReleaseDecayFast: Float = 0.99975
        var djReleaseDecayLush: Float = 0.99987
        var djArpEnvDecay: Float = 0.99972
        var djArpFilterDecay: Float = 0.99956
        var djRollHPAlpha: Float = 0.82
        var djRollLPAlpha: Float = 0.56
        var djClapHPAlpha: Float = 0.88
        var djClapLPAlpha: Float = 0.36

        init() {
            lockPtr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
            lockPtr.initialize(to: os_unfair_lock())

            pianoVoices = UnsafeMutablePointer<PianoVoice>.allocate(capacity: PianoSynth.maxPianoVoices)
            pianoVoices.initialize(repeating: PianoVoice(), count: PianoSynth.maxPianoVoices)

            drumVoices = UnsafeMutablePointer<DrumVoice>.allocate(capacity: PianoSynth.maxDrumVoices)
            drumVoices.initialize(repeating: DrumVoice(), count: PianoSynth.maxDrumVoices)

            guitarVoices = UnsafeMutablePointer<GuitarVoice>.allocate(capacity: PianoSynth.maxGuitarVoices)
            guitarVoices.initialize(repeating: GuitarVoice(), count: PianoSynth.maxGuitarVoices)

            let totalGuitarSamples = PianoSynth.maxGuitarVoices * PianoSynth.guitarDelayCapacity
            guitarBuffers = UnsafeMutablePointer<Float>.allocate(capacity: totalGuitarSamples)
            guitarBuffers.initialize(repeating: 0.0, count: totalGuitarSamples)

            thereminVoices = UnsafeMutablePointer<ThereminVoice>.allocate(capacity: PianoSynth.maxThereminVoices)
            thereminVoices.initialize(repeating: ThereminVoice(), count: PianoSynth.maxThereminVoices)

            djVoices = UnsafeMutablePointer<DJVoice>.allocate(capacity: PianoSynth.maxDJVoices)
            djVoices.initialize(repeating: DJVoice(), count: PianoSynth.maxDJVoices)

            recomputeCoefficientsLocked(sampleRate: 48_000.0)
        }

        deinit {
            pianoVoices.deinitialize(count: PianoSynth.maxPianoVoices)
            pianoVoices.deallocate()

            drumVoices.deinitialize(count: PianoSynth.maxDrumVoices)
            drumVoices.deallocate()

            guitarVoices.deinitialize(count: PianoSynth.maxGuitarVoices)
            guitarVoices.deallocate()

            let totalGuitarSamples = PianoSynth.maxGuitarVoices * PianoSynth.guitarDelayCapacity
            guitarBuffers.deinitialize(count: totalGuitarSamples)
            guitarBuffers.deallocate()

            thereminVoices.deinitialize(count: PianoSynth.maxThereminVoices)
            thereminVoices.deallocate()

            djVoices.deinitialize(count: PianoSynth.maxDJVoices)
            djVoices.deallocate()

            lockPtr.deinitialize(count: 1)
            lockPtr.deallocate()
        }

        // MARK: - Math & PRNG Helpers (Real-Time Safe)

        @inline(__always)
        private func nextNoiseLocked() -> Float {
            var x = rngState
            x ^= x << 13
            x ^= x >> 17
            x ^= x << 5
            rngState = x
            return Float(Int32(bitPattern: x) >> 8) * (1.0 / 8_388_608.0)
        }

        @inline(__always)
        private static func decayCoeff(tauSeconds: Double, sampleRate sr: Double) -> Float {
            Float(exp(-1.0 / max(1.0, sr * tauSeconds)))
        }

        @inline(__always)
        private static func lpCoeff(cutoffHz: Double, sampleRate sr: Double) -> Float {
            let w = PianoSynth.twoPi * cutoffHz / sr
            return Float(max(0.005, min(0.95, w / (1.0 + w))))
        }

        @inline(__always)
        private static func hpCoeff(cutoffHz: Double, sampleRate sr: Double) -> Float {
            let w = PianoSynth.twoPi * cutoffHz / sr
            return Float(max(0.02, min(0.995, 1.0 / (1.0 + w))))
        }

        @inline(__always)
        private static func polyBLEP(_ t: Double, dt: Double) -> Double {
            if dt <= 0.0 { return 0.0 }
            if t < dt {
                let x = t / dt
                return x + x - x * x - 1.0
            } else if t > 1.0 - dt {
                let x = (t - 1.0) / dt
                return x * x + x + x + 1.0
            }
            return 0.0
        }

        @inline(__always)
        private static func midiToFreq(_ midi: Double) -> Double {
            440.0 * pow(2.0, (midi - 69.0) / 12.0)
        }

        @inline(__always)
        private static func normalizeRoot(_ root: Int) -> Int {
            ((root % 12) + 12) % 12
        }

        @inline(__always)
        private static func pentatonicSemitoneOffset(forFret fret: Int, isMinor: Bool) -> Int {
            let clamped = max(0, min(11, fret))
            let octaveOffset = (clamped / 5) * 12
            let degree = clamped % 5
            let interval: Int
            if isMinor {
                switch degree {
                case 0: interval = 0
                case 1: interval = 3
                case 2: interval = 5
                case 3: interval = 7
                default: interval = 10
                }
            } else {
                switch degree {
                case 0: interval = 0
                case 1: interval = 2
                case 2: interval = 4
                case 3: interval = 7
                default: interval = 9
                }
            }
            return octaveOffset + interval
        }

        @inline(__always)
        private static func diatonicSemitone(degree: Int, isMinor: Bool) -> Int {
            let octaveOffset = (degree / 7) * 12
            let deg = ((degree % 7) + 7) % 7
            let interval: Int
            if isMinor {
                switch deg {
                case 0: interval = 0
                case 1: interval = 2
                case 2: interval = 3
                case 3: interval = 5
                case 4: interval = 7
                case 5: interval = 8
                default: interval = 10
                }
            } else {
                switch deg {
                case 0: interval = 0
                case 1: interval = 2
                case 2: interval = 4
                case 3: interval = 5
                case 4: interval = 7
                case 5: interval = 9
                default: interval = 11
                }
            }
            return octaveOffset + interval
        }

        @inline(__always)
        private static func isScalePitchClass(_ rel: Int, isMinor: Bool) -> Bool {
            if isMinor {
                switch rel {
                case 0, 2, 3, 5, 7, 8, 10: return true
                default: return false
                }
            } else {
                switch rel {
                case 0, 2, 4, 5, 7, 9, 11: return true
                default: return false
                }
            }
        }

        @inline(__always)
        private static func quantizeMidiToScale(_ midiFloat: Double, keyRoot: Int, isMinor: Bool) -> Int {
            let nearest = max(24, min(108, Int(midiFloat.rounded())))
            let root = normalizeRoot(keyRoot)
            let rel = (((nearest - root) % 12) + 12) % 12
            if isScalePitchClass(rel, isMinor: isMinor) {
                return nearest
            }
            let up = nearest + 1
            let down = nearest - 1
            let upRel = (((up - root) % 12) + 12) % 12
            let downRel = (((down - root) % 12) + 12) % 12
            let upOK = isScalePitchClass(upRel, isMinor: isMinor)
            let downOK = isScalePitchClass(downRel, isMinor: isMinor)
            if upOK && downOK {
                return (abs(Double(up) - midiFloat) <= abs(Double(down) - midiFloat)) ? up : down
            }
            if upOK { return up }
            if downOK { return down }
            return nearest
        }

        @inline(__always)
        private static func thereminFrequency(forNormX x: Float, autoTune: Bool, keyRoot: Int, isMinor: Bool) -> Double {
            let clamped = Double(max(0.0, min(1.0, x)))
            let midiFloat = 60.0 + clamped * 24.0 // C4 (261.63 Hz) .. C6 (1046.50 Hz)
            if autoTune {
                let snapped = quantizeMidiToScale(midiFloat, keyRoot: keyRoot, isMinor: isMinor)
                return midiToFreq(Double(snapped))
            }
            return midiToFreq(midiFloat)
        }

        @inline(__always)
        private static func djChordFrequencies(keyRoot: Int, isMinor: Bool) -> (Double, Double, Double, Double) {
            let root = normalizeRoot(keyRoot)
            // Keep warm mid-register supersaw chords centered around F#3..F4 (MIDI 45..56)
            let baseMidi = (root >= 9) ? (36 + root) : (48 + root)
            let third = isMinor ? 3 : 4
            let seventh = isMinor ? 10 : 11
            return (
                midiToFreq(Double(baseMidi)),
                midiToFreq(Double(baseMidi + third)),
                midiToFreq(Double(baseMidi + 7)),
                midiToFreq(Double(baseMidi + seventh))
            )
        }

        @inline(__always)
        private static func djStabFrequencies(keyRoot: Int, isMinor: Bool) -> (Double, Double, Double, Double) {
            let root = normalizeRoot(keyRoot)
            let baseMidi = (root >= 8) ? (48 + root - 12) : (48 + root)
            let third = isMinor ? 3 : 4
            return (
                midiToFreq(Double(baseMidi)),
                midiToFreq(Double(baseMidi + third)),
                midiToFreq(Double(baseMidi + 7)),
                midiToFreq(Double(baseMidi + 12))
            )
        }

        @inline(__always)
        private static func djArpStepFrequency(step: Int, keyRoot: Int, isMinor: Bool) -> Double {
            let root = normalizeRoot(keyRoot)
            let baseMidi = (root >= 9) ? (48 + root) : (60 + root)
            let degree: Int
            switch step & 7 {
            case 0: degree = 0
            case 1: degree = 2
            case 2: degree = 4
            case 3: degree = 6
            case 4: degree = 7
            case 5: degree = 4
            case 6: degree = 2
            default: degree = 4
            }
            let midi = baseMidi + diatonicSemitone(degree: degree, isMinor: isMinor)
            return midiToFreq(Double(midi))
        }

        @inline(__always)
        private static func stereoPan(_ position: Float) -> (Float, Float) {
            let clamped = max(-1.0, min(1.0, position))
            let angle = (clamped + 1.0) * (Float.pi * 0.25)
            return (cosf(angle), sinf(angle))
        }

        // MARK: - Sample Rate & Global Control

        func setSampleRate(_ sr: Double) {
            let safeSR = (sr.isFinite && sr >= 8_000.0 && sr <= 384_000.0) ? sr : 48_000.0
            os_unfair_lock_lock(lockPtr)
            recomputeCoefficientsLocked(sampleRate: safeSR)
            os_unfair_lock_unlock(lockPtr)
        }

        func setPatch(_ patch: PianoPatch) {
            os_unfair_lock_lock(lockPtr)
            currentPatch = patch
            os_unfair_lock_unlock(lockPtr)
        }

        func setThereminTone(_ tone: ThereminTone) {
            os_unfair_lock_lock(lockPtr)
            for i in 0..<PianoSynth.maxThereminVoices {
                if thereminVoices[i].active {
                    thereminVoices[i].tone = tone
                }
            }
            os_unfair_lock_unlock(lockPtr)
        }

        func updateJamTempo(bpm: Double, keyRoot: Int, isMinor: Bool) {
            let safeBPM = (bpm.isFinite && bpm > 0) ? max(65.0, min(180.0, bpm)) : 120.0
            let safeRoot = Self.normalizeRoot(keyRoot)
            let (c1, c2, c3, c4) = Self.djChordFrequencies(keyRoot: safeRoot, isMinor: isMinor)

            os_unfair_lock_lock(lockPtr)
            jamBPM = safeBPM
            jamKeyRoot = safeRoot
            jamIsMinor = isMinor

            // Keep any currently held DJ CHORD / ARP voices tuned in real time to the live song key
            for i in 0..<PianoSynth.maxDJVoices {
                if djVoices[i].active && !djVoices[i].releasing {
                    if djVoices[i].padIndex == 3 {
                        djVoices[i].keyRoot = safeRoot
                        djVoices[i].isMinor = isMinor
                        djVoices[i].freq1 = c1
                        djVoices[i].freq2 = c2
                        djVoices[i].freq3 = c3
                        djVoices[i].freq4 = c4
                    } else if djVoices[i].padIndex == 4 {
                        djVoices[i].keyRoot = safeRoot
                        djVoices[i].isMinor = isMinor
                    }
                }
            }
            os_unfair_lock_unlock(lockPtr)
        }

        func resetAllVoices() {
            os_unfair_lock_lock(lockPtr)
            for i in 0..<PianoSynth.maxPianoVoices {
                pianoVoices[i] = PianoVoice()
            }
            for i in 0..<PianoSynth.maxDrumVoices {
                drumVoices[i] = DrumVoice()
            }
            for i in 0..<PianoSynth.maxGuitarVoices {
                guitarVoices[i] = GuitarVoice()
            }
            memset(
                guitarBuffers,
                0,
                PianoSynth.maxGuitarVoices * PianoSynth.guitarDelayCapacity * MemoryLayout<Float>.size
            )
            for i in 0..<PianoSynth.maxThereminVoices {
                thereminVoices[i] = ThereminVoice()
            }
            for i in 0..<PianoSynth.maxDJVoices {
                djVoices[i] = DJVoice()
            }
            os_unfair_lock_unlock(lockPtr)
        }

        func allNotesOff() {
            os_unfair_lock_lock(lockPtr)
            for i in 0..<PianoSynth.maxPianoVoices {
                if pianoVoices[i].active && pianoVoices[i].envStage != .fastRelease {
                    pianoVoices[i].envStage = .release
                }
            }
            for i in 0..<PianoSynth.maxDrumVoices {
                if drumVoices[i].active {
                    drumVoices[i].choking = true
                }
            }
            for i in 0..<PianoSynth.maxGuitarVoices {
                if guitarVoices[i].active {
                    guitarVoices[i].releasing = true
                }
            }
            for i in 0..<PianoSynth.maxThereminVoices {
                if thereminVoices[i].active {
                    thereminVoices[i].releasing = true
                }
            }
            for i in 0..<PianoSynth.maxDJVoices {
                if djVoices[i].active {
                    djVoices[i].releasing = true
                }
            }
            os_unfair_lock_unlock(lockPtr)
        }

        private func recomputeCoefficientsLocked(sampleRate sr: Double) {
            self.sampleRate = sr
            self.dt = 1.0 / sr

            // Piano envelopes & autotune pitch glide (~28ms)
            self.attackIncFast = Float(1.0 / max(1.0, sr * 0.004))
            self.attackIncSmooth = Float(1.0 / max(1.0, sr * 0.005))
            self.pianoGlideAlpha = 1.0 - exp(-1.0 / max(1.0, sr * 0.028))
            self.epSustainDecay = Self.decayCoeff(tauSeconds: 1.65, sampleRate: sr)
            self.epTineDecay = Self.decayCoeff(tauSeconds: 0.018, sampleRate: sr)
            self.epH2Decay = Self.decayCoeff(tauSeconds: 0.45, sampleRate: sr)
            self.epH3Decay = Self.decayCoeff(tauSeconds: 0.25, sampleRate: sr)
            self.epReleaseDecay = Self.decayCoeff(tauSeconds: 0.055, sampleRate: sr)
            self.synthDecayAlpha = Float(1.0 - exp(-1.0 / (sr * 0.22)))
            self.synthReleaseDecay = Self.decayCoeff(tauSeconds: 0.068, sampleRate: sr)
            self.chipDecayAlpha = Float(1.0 - exp(-1.0 / (sr * 0.14)))
            self.chipReleaseDecay = Self.decayCoeff(tauSeconds: 0.028, sampleRate: sr)
            self.fastReleaseDecay = Self.decayCoeff(tauSeconds: 0.008, sampleRate: sr)

            // Drums / Guitar / Theremin / DJ shared coefficients
            self.drumChokeDecay = Self.decayCoeff(tauSeconds: 0.006, sampleRate: sr)
            self.guitarBodyLPAlpha = Self.lpCoeff(cutoffHz: 2_600.0, sampleRate: sr)
            self.bassBodyLPAlpha = Self.lpCoeff(cutoffHz: 680.0, sampleRate: sr)
            self.guitarReleaseDecay = Self.decayCoeff(tauSeconds: 0.018, sampleRate: sr)
            self.thereminFreqGlideAlpha = 1.0 - exp(-1.0 / max(1.0, sr * 0.012))
            self.thereminAutoTuneGlideAlpha = 1.0 - exp(-1.0 / max(1.0, sr * 0.035))
            self.thereminParamGlideAlpha = Float(1.0 - exp(-1.0 / max(1.0, sr * 0.015)))
            self.thereminPadAttackAlpha = Float(1.0 - exp(-1.0 / max(1.0, sr * 0.055)))
            self.thereminPadReleaseDecay = Self.decayCoeff(tauSeconds: 0.140, sampleRate: sr)
            self.thereminLeadAttackAlpha = Float(1.0 - exp(-1.0 / max(1.0, sr * 0.014)))
            self.thereminLeadReleaseDecay = Self.decayCoeff(tauSeconds: 0.045, sampleRate: sr)
            self.djAttackAlpha = Float(1.0 - exp(-1.0 / max(1.0, sr * 0.008)))
            self.djReleaseDecayFast = Self.decayCoeff(tauSeconds: 0.085, sampleRate: sr)
            self.djReleaseDecayLush = Self.decayCoeff(tauSeconds: 0.160, sampleRate: sr)
            self.djArpEnvDecay = Self.decayCoeff(tauSeconds: 0.075, sampleRate: sr)
            self.djArpFilterDecay = Self.decayCoeff(tauSeconds: 0.048, sampleRate: sr)
            self.djRollHPAlpha = Self.hpCoeff(cutoffHz: 1_500.0, sampleRate: sr)
            self.djRollLPAlpha = Self.lpCoeff(cutoffHz: 10_500.0, sampleRate: sr)
            self.djClapHPAlpha = Self.hpCoeff(cutoffHz: 950.0, sampleRate: sr)
            self.djClapLPAlpha = Self.lpCoeff(cutoffHz: 4_800.0, sampleRate: sr)
        }

        // MARK: - Instrument 1: Piano Control

        func noteOn(midiNote: Int, velocity: Float, glideFromMidi: Int? = nil) {
            let clampedNote = max(0, min(127, midiNote))
            let clampedVel = max(0.05, min(1.0, velocity.isFinite ? velocity : 0.9))
            let targetFreq = Self.midiToFreq(Double(clampedNote))
            let startFreq: Double
            if let fromMidi = glideFromMidi {
                let clampedFrom = max(0, min(127, fromMidi))
                startFreq = (clampedFrom != clampedNote) ? Self.midiToFreq(Double(clampedFrom)) : targetFreq
            } else {
                startFreq = targetFreq
            }

            let normPos = max(-1.0, min(1.0, Float(clampedNote - 60) / 24.0))
            let (panL, panR) = Self.stereoPan(normPos * 0.30)

            os_unfair_lock_lock(lockPtr)

            // Smoothly fade any currently sounding instance of the same note to avoid phase clicks
            for i in 0..<PianoSynth.maxPianoVoices {
                if pianoVoices[i].active &&
                   pianoVoices[i].midiNote == clampedNote &&
                   pianoVoices[i].envStage != .fastRelease {
                    pianoVoices[i].envStage = .fastRelease
                }
            }

            // Voice allocation: 1) free slot, 2) quietest releasing voice, 3) oldest voice
            var targetIdx = -1
            for i in 0..<PianoSynth.maxPianoVoices {
                if !pianoVoices[i].active {
                    targetIdx = i
                    break
                }
            }

            if targetIdx < 0 {
                var lowestRelLevel: Float = Float.greatestFiniteMagnitude
                for i in 0..<PianoSynth.maxPianoVoices {
                    let stage = pianoVoices[i].envStage
                    if (stage == .release || stage == .fastRelease) && pianoVoices[i].envLevel < lowestRelLevel {
                        lowestRelLevel = pianoVoices[i].envLevel
                        targetIdx = i
                    }
                }
            }

            if targetIdx < 0 {
                var oldestOrder = UInt64.max
                targetIdx = 0
                for i in 0..<PianoSynth.maxPianoVoices {
                    if pianoVoices[i].triggerOrder < oldestOrder {
                        oldestOrder = pianoVoices[i].triggerOrder
                        targetIdx = i
                    }
                }
            }

            triggerCounter &+= 1
            var v = PianoVoice()
            v.active = true
            v.midiNote = clampedNote
            v.velocity = clampedVel
            v.frequency = targetFreq
            v.currentFreq = startFreq
            v.envStage = .attack
            v.envLevel = 0.0
            v.tineEnv = 1.0
            v.h2Env = 1.0
            v.h3Env = 1.0
            v.filterL = 0.0
            v.filterR = 0.0
            v.panL = panL
            v.panR = panR
            v.ageSeconds = 0.0
            v.triggerOrder = triggerCounter
            v.patch = currentPatch
            pianoVoices[targetIdx] = v

            os_unfair_lock_unlock(lockPtr)
        }

        func noteOff(midiNote: Int) {
            let clampedNote = max(0, min(127, midiNote))
            os_unfair_lock_lock(lockPtr)
            for i in 0..<PianoSynth.maxPianoVoices {
                if pianoVoices[i].active &&
                   pianoVoices[i].midiNote == clampedNote &&
                   pianoVoices[i].envStage != .release &&
                   pianoVoices[i].envStage != .fastRelease {
                    pianoVoices[i].envStage = .release
                }
            }
            os_unfair_lock_unlock(lockPtr)
        }

        // MARK: - Instrument 2: Drums Control

        func drumHit(index: Int, velocity: Float, kit: DrumKit) {
            let pad = max(0, min(7, index))
            let vel = max(0.05, min(1.0, velocity.isFinite ? velocity : 0.95))

            os_unfair_lock_lock(lockPtr)
            let sr = sampleRate

            // Hi-hat choke group: Closed Hi-Hat (3) cleanly chokes any ringing Open Hi-Hat (4).
            if pad == 3 {
                for i in 0..<PianoSynth.maxDrumVoices {
                    if drumVoices[i].active && drumVoices[i].padIndex == 4 {
                        drumVoices[i].choking = true
                    }
                }
            } else if pad == 7 && kit == .kit808 {
                // Keep 808 sub-bass boom mono-clean without sub phase cancellation on rapid hits
                for i in 0..<PianoSynth.maxDrumVoices {
                    if drumVoices[i].active && drumVoices[i].padIndex == 7 && drumVoices[i].kit == .kit808 {
                        drumVoices[i].choking = true
                    }
                }
            }

            // Voice allocation: 1) free slot, 2) choking voice, 3) oldest voice
            var targetIdx = -1
            for i in 0..<PianoSynth.maxDrumVoices {
                if !drumVoices[i].active {
                    targetIdx = i
                    break
                }
            }
            if targetIdx < 0 {
                for i in 0..<PianoSynth.maxDrumVoices {
                    if drumVoices[i].choking {
                        targetIdx = i
                        break
                    }
                }
            }
            if targetIdx < 0 {
                var oldestOrder = UInt64.max
                targetIdx = 0
                for i in 0..<PianoSynth.maxDrumVoices {
                    if drumVoices[i].triggerOrder < oldestOrder {
                        oldestOrder = drumVoices[i].triggerOrder
                        targetIdx = i
                    }
                }
            }

            triggerCounter &+= 1
            var v = DrumVoice()
            v.active = true
            v.padIndex = pad
            v.kit = kit
            v.velocity = vel
            v.age = 0.0
            v.ampEnv = 1.0
            v.env2 = 1.0
            v.env3 = 1.0
            v.choking = false
            v.chokeGain = 1.0
            v.triggerOrder = triggerCounter

            switch pad {
            case 0: // KICK
                let (pL, pR) = Self.stereoPan(0.0)
                v.panL = pL
                v.panR = pR
                if kit == .kit808 {
                    v.pitchStart = 150.0
                    v.pitchEnd = 44.0
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.34, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.004, sampleRate: sr)
                    v.decay3 = Self.decayCoeff(tauSeconds: 0.032, sampleRate: sr)
                } else {
                    v.pitchStart = 170.0
                    v.pitchEnd = 52.0
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.16, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.0035, sampleRate: sr)
                    v.decay3 = Self.decayCoeff(tauSeconds: 0.022, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 1_250.0, sampleRate: sr)
                }

            case 1: // SNARE
                let (pL, pR) = Self.stereoPan(-0.06)
                v.panL = pL
                v.panR = pR
                if kit == .kit808 {
                    v.pitchStart = 235.0
                    v.pitchEnd = 185.0
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.130, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.088, sampleRate: sr)
                    v.decay3 = Self.decayCoeff(tauSeconds: 0.018, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 1_100.0, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 7_800.0, sampleRate: sr)
                } else {
                    v.pitchStart = 250.0
                    v.pitchEnd = 182.0
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.155, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.072, sampleRate: sr)
                    v.decay3 = Self.decayCoeff(tauSeconds: 0.014, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 1_400.0, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 9_800.0, sampleRate: sr)
                }

            case 2: // CLAP (3 micro-bursts: 0ms, 11ms, 22ms + decaying reverb tail)
                let (pL, pR) = Self.stereoPan(0.08)
                v.panL = pL
                v.panR = pR
                v.env2 = 0.88
                if kit == .kit808 {
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.125, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.0050, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 900.0, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 3_600.0, sampleRate: sr)
                } else {
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.155, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.0045, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 1_050.0, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 5_400.0, sampleRate: sr)
                }

            case 3: // CH (Closed Hi-Hat — 45ms crisp tight decay)
                let (pL, pR) = Self.stereoPan(-0.14)
                v.panL = pL
                v.panR = pR
                if kit == .kit808 {
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.019, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 6_800.0, sampleRate: sr)
                } else {
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.016, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 7_600.0, sampleRate: sr)
                }

            case 4: // OH (Open Hi-Hat — 260ms shimmer decay, choked by CH)
                let (pL, pR) = Self.stereoPan(-0.14)
                v.panL = pL
                v.panR = pR
                if kit == .kit808 {
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.120, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 5_800.0, sampleRate: sr)
                } else {
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.135, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 6_600.0, sampleRate: sr)
                }

            case 5: // TOM (warm resonant sine sweep 140Hz -> 78Hz)
                let (pL, pR) = Self.stereoPan(0.16)
                v.panL = pL
                v.panR = pR
                if kit == .kit808 {
                    v.pitchStart = 140.0
                    v.pitchEnd = 78.0
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.190, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.005, sampleRate: sr)
                    v.decay3 = Self.decayCoeff(tauSeconds: 0.055, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 2_200.0, sampleRate: sr)
                } else {
                    v.pitchStart = 165.0
                    v.pitchEnd = 86.0
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.145, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.004, sampleRate: sr)
                    v.decay3 = Self.decayCoeff(tauSeconds: 0.042, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 2_800.0, sampleRate: sr)
                }

            case 6: // RIM (woody resonant rimshot/clave click 820Hz + 1650Hz)
                let (pL, pR) = Self.stereoPan(0.20)
                v.panL = pL
                v.panR = pR
                if kit == .kit808 {
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.025, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.0025, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 1_200.0, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 4_600.0, sampleRate: sr)
                } else {
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.020, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.0030, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 1_450.0, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 6_400.0, sampleRate: sr)
                }

            default: // 7: 808 SUB BASS BOOM (.kit808) or CRASH CYMBAL (.kit909)
                if kit == .kit808 {
                    let (pL, pR) = Self.stereoPan(0.0)
                    v.panL = pL
                    v.panR = pR
                    v.pitchStart = 55.0
                    v.pitchEnd = 36.0
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.72, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.048, sampleRate: sr)
                    v.decay3 = Self.decayCoeff(tauSeconds: 0.065, sampleRate: sr)
                } else {
                    let (pL, pR) = Self.stereoPan(-0.18)
                    v.panL = pL
                    v.panR = pR
                    v.decay1 = Self.decayCoeff(tauSeconds: 0.48, sampleRate: sr)
                    v.decay2 = Self.decayCoeff(tauSeconds: 0.055, sampleRate: sr)
                    v.hpAlpha = Self.hpCoeff(cutoffHz: 3_800.0, sampleRate: sr)
                    v.lpAlpha = Self.lpCoeff(cutoffHz: 13_500.0, sampleRate: sr)
                }
            }

            drumVoices[targetIdx] = v
            os_unfair_lock_unlock(lockPtr)
        }

        // MARK: - Instrument 3: Guitar / Bass Control (Karplus-Strong)

        func guitarPluck(fret: Int, velocity: Float, tone: GuitarTone, keyRoot: Int = 9, isMinor: Bool = true) {
            let clampedFret = max(0, min(11, fret))
            let clampedVel = max(0.05, min(1.0, velocity.isFinite ? velocity : 0.92))
            let root = Self.normalizeRoot(keyRoot)
            // Keep guitar in warm E2..D#3 (MIDI 40..51; C->C3, A->A2, E->E2) and bass in E1..D#2 (MIDI 28..39)
            let rootOffsetFromE = ((root - 4) % 12 + 12) % 12
            let baseMidi = ((tone == .acoustic) ? 40 : 28) + rootOffsetFromE
            let midiNote = baseMidi + Self.pentatonicSemitoneOffset(forFret: clampedFret, isMinor: isMinor)
            let freq = Self.midiToFreq(Double(midiNote))

            let normPos = (Float(clampedFret) / 11.0) * 2.0 - 1.0
            let panSpread: Float = (tone == .acoustic) ? 0.26 : 0.10
            let (panL, panR) = Self.stereoPan(normPos * panSpread)

            os_unfair_lock_lock(lockPtr)
            let sr = sampleRate

            // Smoothly release any previous active voice on the same fret
            for i in 0..<PianoSynth.maxGuitarVoices {
                if guitarVoices[i].active && guitarVoices[i].fret == clampedFret && !guitarVoices[i].releasing {
                    guitarVoices[i].releasing = true
                }
            }

            // Voice allocation: 1) free slot, 2) quietest releasing voice, 3) lowest energy / oldest voice
            var targetIdx = -1
            for i in 0..<PianoSynth.maxGuitarVoices {
                if !guitarVoices[i].active {
                    targetIdx = i
                    break
                }
            }
            if targetIdx < 0 {
                var lowestGain: Float = Float.greatestFiniteMagnitude
                for i in 0..<PianoSynth.maxGuitarVoices {
                    if guitarVoices[i].releasing && guitarVoices[i].releaseGain < lowestGain {
                        lowestGain = guitarVoices[i].releaseGain
                        targetIdx = i
                    }
                }
            }
            if targetIdx < 0 {
                var oldestOrder = UInt64.max
                targetIdx = 0
                for i in 0..<PianoSynth.maxGuitarVoices {
                    if guitarVoices[i].triggerOrder < oldestOrder {
                        oldestOrder = guitarVoices[i].triggerOrder
                        targetIdx = i
                    }
                }
            }

            // Compensate 0.5-sample group delay of the 2-point averaging lowpass filter
            let maxDelay = Double(PianoSynth.guitarDelayCapacity - 3)
            let totalDelay = max(4.0, min(maxDelay, sr / freq - 0.5))
            let intDelay = Int(floor(totalDelay))
            let fracDelay = Float(totalDelay - Double(intDelay))
            let burstLen = intDelay + 2

            let buf = guitarBuffers.advanced(by: targetIdx * PianoSynth.guitarDelayCapacity)
            memset(buf, 0, PianoSynth.guitarDelayCapacity * MemoryLayout<Float>.size)

            // Generate filtered excitation burst directly into the pre-allocated delay line
            let exciteLPAlpha = (tone == .acoustic)
                ? Self.lpCoeff(cutoffHz: 5_400.0, sampleRate: sr)
                : Self.lpCoeff(cutoffHz: 920.0, sampleRate: sr)
            var lp: Float = 0.0
            var lp2: Float = 0.0
            var prevPick: Float = 0.0
            var sum: Float = 0.0

            for k in 0..<burstLen {
                let n = nextNoiseLocked()
                lp += exciteLPAlpha * (n - lp)
                var sample: Float
                if tone == .acoustic {
                    // Subtle pick-position comb notch for authentic plucked acoustic shimmer
                    sample = lp - 0.32 * prevPick
                    prevPick = lp
                } else {
                    // Warm 2-pole lowpass + fundamental seed so low bass strings carry instant punch
                    lp2 += exciteLPAlpha * (lp - lp2)
                    let fund = Float(sin(PianoSynth.twoPi * Double(k) / totalDelay))
                    sample = lp2 * 0.80 + fund * 0.28
                }
                buf[k] = sample
                sum += sample
            }

            // Remove DC offset and normalize peak amplitude across frets
            let mean = sum / Float(burstLen)
            var peak: Float = 0.0001
            for k in 0..<burstLen {
                let centered = buf[k] - mean
                buf[k] = centered
                let a = abs(centered)
                if a > peak { peak = a }
            }

            let scale = (0.88 * clampedVel) / peak
            let fadeSamples = min(10, burstLen)
            for k in 0..<burstLen {
                let ramp: Float = (k < fadeSamples) ? (Float(k) / Float(fadeSamples)) : 1.0
                buf[k] *= scale * ramp
            }

            triggerCounter &+= 1
            var v = GuitarVoice()
            v.active = true
            v.fret = clampedFret
            v.tone = tone
            v.velocity = clampedVel
            v.writeIndex = burstLen & PianoSynth.guitarDelayMask
            v.intDelay = intDelay
            v.fracDelay = fracDelay
            v.damping = (tone == .acoustic) ? 0.996 : 0.9935
            v.prevSample = 0.0
            v.bodyLP = 0.0
            v.energy = clampedVel
            v.releasing = false
            v.releaseGain = 1.0
            v.panL = panL
            v.panR = panR
            v.age = 0.0
            v.triggerOrder = triggerCounter
            guitarVoices[targetIdx] = v

            os_unfair_lock_unlock(lockPtr)
        }

        // MARK: - Instrument 4: Theremin / Laser Ribbon Control

        func thereminBegan(
            id: UInt64,
            normX: Float,
            normY: Float,
            tone: ThereminTone,
            autoTune: Bool = false,
            keyRoot: Int = 9,
            isMinor: Bool = true
        ) {
            let x = max(0.0, min(1.0, normX.isFinite ? normX : 0.5))
            let y = max(0.0, min(1.0, normY.isFinite ? normY : 0.5))
            let freq = Self.thereminFrequency(forNormX: x, autoTune: autoTune, keyRoot: keyRoot, isMinor: isMinor)

            os_unfair_lock_lock(lockPtr)

            // If this touch ID already owns an active slot, smoothly re-engage it
            for i in 0..<PianoSynth.maxThereminVoices {
                if thereminVoices[i].active && thereminVoices[i].touchId == id {
                    thereminVoices[i].tone = tone
                    thereminVoices[i].autoTune = autoTune
                    thereminVoices[i].targetFreq = freq
                    thereminVoices[i].targetX = x
                    thereminVoices[i].targetY = y
                    thereminVoices[i].releasing = false
                    os_unfair_lock_unlock(lockPtr)
                    return
                }
            }

            // Voice allocation: 1) free slot, 2) quietest releasing voice, 3) oldest voice
            var targetIdx = -1
            for i in 0..<PianoSynth.maxThereminVoices {
                if !thereminVoices[i].active {
                    targetIdx = i
                    break
                }
            }
            if targetIdx < 0 {
                var lowestEnv: Float = Float.greatestFiniteMagnitude
                for i in 0..<PianoSynth.maxThereminVoices {
                    if thereminVoices[i].releasing && thereminVoices[i].ampEnv < lowestEnv {
                        lowestEnv = thereminVoices[i].ampEnv
                        targetIdx = i
                    }
                }
            }
            if targetIdx < 0 {
                var oldestOrder = UInt64.max
                targetIdx = 0
                for i in 0..<PianoSynth.maxThereminVoices {
                    if thereminVoices[i].triggerOrder < oldestOrder {
                        oldestOrder = thereminVoices[i].triggerOrder
                        targetIdx = i
                    }
                }
            }

            triggerCounter &+= 1
            var v = ThereminVoice()
            v.active = true
            v.touchId = id
            v.tone = tone
            v.autoTune = autoTune
            v.currentFreq = freq
            v.targetFreq = freq
            v.currentX = x
            v.targetX = x
            v.currentY = y
            v.targetY = y
            v.phase1 = 0.0
            v.phase2 = 0.0
            v.phase3 = 0.0
            v.lfoPhase = 0.0
            v.ampEnv = 0.0
            v.filterL = 0.0
            v.filterR = 0.0
            v.releasing = false
            v.triggerOrder = triggerCounter
            thereminVoices[targetIdx] = v

            os_unfair_lock_unlock(lockPtr)
        }

        func thereminMoved(
            id: UInt64,
            normX: Float,
            normY: Float,
            autoTune: Bool = false,
            keyRoot: Int = 9,
            isMinor: Bool = true
        ) {
            let x = max(0.0, min(1.0, normX.isFinite ? normX : 0.5))
            let y = max(0.0, min(1.0, normY.isFinite ? normY : 0.5))
            let freq = Self.thereminFrequency(forNormX: x, autoTune: autoTune, keyRoot: keyRoot, isMinor: isMinor)

            os_unfair_lock_lock(lockPtr)
            for i in 0..<PianoSynth.maxThereminVoices {
                if thereminVoices[i].active && thereminVoices[i].touchId == id && !thereminVoices[i].releasing {
                    thereminVoices[i].autoTune = autoTune
                    thereminVoices[i].targetFreq = freq
                    thereminVoices[i].targetX = x
                    thereminVoices[i].targetY = y
                    break
                }
            }
            os_unfair_lock_unlock(lockPtr)
        }

        func thereminEnded(id: UInt64) {
            os_unfair_lock_lock(lockPtr)
            for i in 0..<PianoSynth.maxThereminVoices {
                if thereminVoices[i].active && thereminVoices[i].touchId == id {
                    thereminVoices[i].releasing = true
                }
            }
            os_unfair_lock_unlock(lockPtr)
        }

        // MARK: - Instrument 5: DJ Performance Pads (8 Beat- & Key-Synced Live FX)

        func djPadPress(index: Int, velocity: Float, keyRoot: Int, isMinor: Bool, bpm: Double) {
            let pad = max(0, min(7, index))
            let vel = max(0.05, min(1.0, velocity.isFinite ? velocity : 0.95))
            let root = Self.normalizeRoot(keyRoot)
            let safeBPM = (bpm.isFinite && bpm > 0) ? max(65.0, min(180.0, bpm)) : 120.0

            os_unfair_lock_lock(lockPtr)
            let sr = sampleRate
            jamBPM = safeBPM
            jamKeyRoot = root
            jamIsMinor = isMinor

            // Keep monophonic sub-drop (0) and held pads (1 RISER, 3 CHORD, 4 ARP) clean on retrigger
            if pad == 0 || pad == 1 || pad == 3 || pad == 4 {
                for i in 0..<PianoSynth.maxDJVoices {
                    if djVoices[i].active && djVoices[i].padIndex == pad && !djVoices[i].releasing {
                        djVoices[i].releasing = true
                    }
                }
            }

            // Voice allocation: 1) free slot, 2) quietest releasing voice, 3) oldest voice
            var targetIdx = -1
            for i in 0..<PianoSynth.maxDJVoices {
                if !djVoices[i].active {
                    targetIdx = i
                    break
                }
            }
            if targetIdx < 0 {
                var lowestRel: Float = Float.greatestFiniteMagnitude
                for i in 0..<PianoSynth.maxDJVoices {
                    if djVoices[i].releasing && djVoices[i].releaseGain < lowestRel {
                        lowestRel = djVoices[i].releaseGain
                        targetIdx = i
                    }
                }
            }
            if targetIdx < 0 {
                var oldestOrder = UInt64.max
                targetIdx = 0
                for i in 0..<PianoSynth.maxDJVoices {
                    if djVoices[i].triggerOrder < oldestOrder {
                        oldestOrder = djVoices[i].triggerOrder
                        targetIdx = i
                    }
                }
            }

            triggerCounter &+= 1
            var v = DJVoice()
            v.active = true
            v.padIndex = pad
            v.velocity = vel
            v.keyRoot = root
            v.isMinor = isMinor
            v.age = 0.0
            v.releasing = false
            v.ampEnv = 1.0
            v.env2 = 1.0
            v.env3 = 1.0
            v.releaseGain = 1.0
            v.triggerOrder = triggerCounter

            switch pad {
            case 0: // DROP — Thunderous tuned 808 sub-bass drop pitched to keyRoot octave 1 (~36..69 Hz)
                let subMidi = (root <= 1) ? (36 + root) : (24 + root)
                let subFreq = Self.midiToFreq(Double(subMidi))
                v.freq1 = subFreq              // target sub fundamental
                v.freq2 = subFreq * 3.15       // dramatic initial sub-dive start frequency
                v.decay1 = Self.decayCoeff(tauSeconds: 0.88, sampleRate: sr)
                v.decay2 = Self.decayCoeff(tauSeconds: 0.015, sampleRate: sr)
                v.decay3 = Self.decayCoeff(tauSeconds: 0.085, sampleRate: sr)
                let (pL, pR) = Self.stereoPan(0.0)
                v.panL = pL
                v.panR = pR

            case 1: // RISER (hold) — Sweeping tension noise + pitch-climbing supersaw tuned to keyRoot
                v.freq1 = Self.midiToFreq(Double(48 + root)) // starting harmonic root (C3..B3)
                v.ampEnv = 0.0
                let (pL, pR) = Self.stereoPan(0.0)
                v.panL = pL
                v.panR = pR

            case 2: // ROLL — Snappy high-energy buildup snare/rim hit (driven in 1/8->1/16->1/32 by LayerController)
                let pitchLift = Double(vel) * 90.0
                v.freq1 = 230.0 + pitchLift
                v.freq2 = 175.0 + pitchLift * 0.45
                v.decay1 = Self.decayCoeff(tauSeconds: 0.068, sampleRate: sr)
                v.decay2 = Self.decayCoeff(tauSeconds: 0.036, sampleRate: sr)
                v.decay3 = Self.decayCoeff(tauSeconds: 0.014, sampleRate: sr)
                let (pL, pR) = Self.stereoPan(-0.05)
                v.panL = pL
                v.panR = pR

            case 3: // CHORD (hold) — Lush 4-voice supersaw chord with live BPM-synced sidechain pump
                let (f1, f2, f3, f4) = Self.djChordFrequencies(keyRoot: root, isMinor: isMinor)
                v.freq1 = f1
                v.freq2 = f2
                v.freq3 = f3
                v.freq4 = f4
                v.ampEnv = 0.0
                v.env2 = 1.0 // brief initial presence so instant press sounds lush before next kick duck
                v.decay2 = Self.decayCoeff(tauSeconds: 0.095, sampleRate: sr)
                v.beatPhase = jamBeatPhase
                let (pL, pR) = Self.stereoPan(0.0)
                v.panL = pL
                v.panR = pR

            case 4: // ARP (hold) — Hypnotic BPM-synced 1/16th scale arpeggio
                v.arpStep = 0
                v.beatPhase = 0.0
                v.freq1 = Self.djArpStepFrequency(step: 0, keyRoot: root, isMinor: isMinor)
                v.ampEnv = 1.0
                v.env2 = 1.0
                let (pL, pR) = Self.stereoPan(-0.30)
                v.panL = pL
                v.panR = pR

            case 5: // STAB — Punchy house/trap brassy chord stab in (keyRoot, isMinor)
                let (f1, f2, f3, f4) = Self.djStabFrequencies(keyRoot: root, isMinor: isMinor)
                v.freq1 = f1
                v.freq2 = f2
                v.freq3 = f3
                v.freq4 = f4
                v.decay1 = Self.decayCoeff(tauSeconds: 0.165, sampleRate: sr)
                v.decay2 = Self.decayCoeff(tauSeconds: 0.072, sampleRate: sr)
                let (pL, pR) = Self.stereoPan(0.0)
                v.panL = pL
                v.panR = pR

            case 6: // LASER — Iconic club DJ downward pitch-swept FM laser zap
                v.freq1 = 2_850.0
                v.freq2 = 125.0
                v.decay1 = Self.decayCoeff(tauSeconds: 0.210, sampleRate: sr)
                v.decay2 = Self.decayCoeff(tauSeconds: 0.075, sampleRate: sr)
                v.decay3 = Self.decayCoeff(tauSeconds: 0.090, sampleRate: sr)
                let (pL, pR) = Self.stereoPan(0.12)
                v.panL = pL
                v.panR = pR

            default: // 7: CLAP — Big stadium stereo reverb handclap
                v.env2 = 0.94
                v.decay1 = Self.decayCoeff(tauSeconds: 0.270, sampleRate: sr) // lush stadium reverb tail
                v.decay2 = Self.decayCoeff(tauSeconds: 0.0042, sampleRate: sr) // crisp micro-burst envelope
                v.decay3 = Self.decayCoeff(tauSeconds: 0.310, sampleRate: sr) // slightly wider right channel decay
                let (pL, pR) = Self.stereoPan(0.0)
                v.panL = pL
                v.panR = pR
            }

            djVoices[targetIdx] = v
            os_unfair_lock_unlock(lockPtr)
        }

        func djPadRelease(index: Int) {
            let pad = max(0, min(7, index))
            // Only sustained hold pads (1 RISER, 3 CHORD, 4 ARP) release on finger lift;
            // one-shot impacts (DROP, ROLL, STAB, LASER, CLAP) naturally finish their musical decay tails.
            guard pad == 1 || pad == 3 || pad == 4 else { return }

            os_unfair_lock_lock(lockPtr)
            for i in 0..<PianoSynth.maxDJVoices {
                if djVoices[i].active && djVoices[i].padIndex == pad {
                    djVoices[i].releasing = true
                }
            }
            os_unfair_lock_unlock(lockPtr)
        }

        // MARK: - Unified Real-Time Render Callback (Zero Allocations)

        func render(
            isSilence: UnsafeMutablePointer<ObjCBool>,
            frameCount: Int,
            outputData: UnsafeMutablePointer<AudioBufferList>
        ) -> OSStatus {
            let abl = UnsafeMutableAudioBufferListPointer(outputData)
            guard frameCount > 0, !abl.isEmpty else {
                isSilence.pointee = true
                return noErr
            }

            os_unfair_lock_lock(lockPtr)

            // Fast silence path: check all 5 instrument voice pools before touching DSP loops
            var anyPiano = false
            for i in 0..<PianoSynth.maxPianoVoices {
                if pianoVoices[i].active { anyPiano = true; break }
            }
            var anyDrum = false
            for i in 0..<PianoSynth.maxDrumVoices {
                if drumVoices[i].active { anyDrum = true; break }
            }
            var anyGuitar = false
            for i in 0..<PianoSynth.maxGuitarVoices {
                if guitarVoices[i].active { anyGuitar = true; break }
            }
            var anyTheremin = false
            for i in 0..<PianoSynth.maxThereminVoices {
                if thereminVoices[i].active { anyTheremin = true; break }
            }
            var anyDJ = false
            for i in 0..<PianoSynth.maxDJVoices {
                if djVoices[i].active { anyDJ = true; break }
            }

            if !anyPiano && !anyDrum && !anyGuitar && !anyTheremin && !anyDJ {
                // Keep internal beat clock phase advancing smoothly even during silent frames
                jamBeatPhase += (jamBPM / 60.0) * dt * Double(frameCount)
                if jamBeatPhase >= 1.0 { jamBeatPhase -= floor(jamBeatPhase) }
                os_unfair_lock_unlock(lockPtr)
                for buf in abl {
                    if let mData = buf.mData {
                        memset(mData, 0, Int(buf.mDataByteSize))
                    }
                }
                isSilence.pointee = true
                return noErr
            }

            isSilence.pointee = false

            // Resolve output channel pointers (non-interleaved stereo, interleaved stereo, or mono)
            let isNonInterleavedStereo = (abl.count >= 2 && abl[0].mNumberChannels == 1 && abl[1].mNumberChannels == 1)
            let isInterleavedStereo = (abl.count == 1 && abl[0].mNumberChannels >= 2)
            let leftPtr: UnsafeMutablePointer<Float>? = abl[0].mData?.assumingMemoryBound(to: Float.self)
            let rightPtr: UnsafeMutablePointer<Float>? = isNonInterleavedStereo
                ? abl[1].mData?.assumingMemoryBound(to: Float.self)
                : nil
            let interleavedChannels = Int(abl[0].mNumberChannels)

            let sr = sampleRate
            let nyquistGuard = sr * 0.44
            let stepDt = dt
            let twoPi = PianoSynth.twoPi
            let pianoVoiceGain: Float = 0.28
            let drumMasterGain: Float = 0.86
            let guitarVoiceGain: Float = 0.58
            let djMasterGain: Float = 0.88
            let beatPhaseInc = (jamBPM / 60.0) * stepDt

            for frame in 0..<frameCount {
                var mixL: Float = 0.0
                var mixR: Float = 0.0

                jamBeatPhase += beatPhaseInc
                if jamBeatPhase >= 1.0 { jamBeatPhase -= floor(jamBeatPhase) }

                // ------------------------------------------------------------
                // 1. Piano Voices (16-voice EP / SYN / 8B)
                // ------------------------------------------------------------
                if anyPiano {
                    for i in 0..<PianoSynth.maxPianoVoices {
                        if !pianoVoices[i].active { continue }

                        var v = pianoVoices[i]
                        let patch = v.patch

                        switch v.envStage {
                        case .off:
                            v.active = false
                            pianoVoices[i] = v
                            continue

                        case .attack:
                            let inc = (patch == .neonSynth) ? attackIncSmooth : attackIncFast
                            v.envLevel += inc
                            if v.envLevel >= 1.0 {
                                v.envLevel = 1.0
                                v.envStage = .sustain
                            }

                        case .sustain:
                            switch patch {
                            case .electricPiano:
                                v.envLevel *= epSustainDecay
                                if v.envLevel < 0.00035 {
                                    v.envLevel = 0.0
                                    v.envStage = .off
                                    v.active = false
                                    pianoVoices[i] = v
                                    continue
                                }
                            case .neonSynth:
                                v.envLevel += (0.68 - v.envLevel) * synthDecayAlpha
                            case .chiptune:
                                v.envLevel += (0.30 - v.envLevel) * chipDecayAlpha
                            }

                        case .release:
                            switch patch {
                            case .electricPiano:
                                v.envLevel *= epReleaseDecay
                            case .neonSynth:
                                v.envLevel *= synthReleaseDecay
                            case .chiptune:
                                v.envLevel *= chipReleaseDecay
                            }
                            if v.envLevel < 0.00035 {
                                v.envLevel = 0.0
                                v.envStage = .off
                                v.active = false
                                pianoVoices[i] = v
                                continue
                            }

                        case .fastRelease:
                            v.envLevel *= fastReleaseDecay
                            if v.envLevel < 0.00035 {
                                v.envLevel = 0.0
                                v.envStage = .off
                                v.active = false
                                pianoVoices[i] = v
                                continue
                            }
                        }

                        var sampleL: Float = 0.0
                        var sampleR: Float = 0.0
                        if abs(v.frequency - v.currentFreq) > 0.01 {
                            v.currentFreq += (v.frequency - v.currentFreq) * pianoGlideAlpha
                        } else {
                            v.currentFreq = v.frequency
                        }
                        let freq = v.currentFreq

                        switch patch {
                        case .electricPiano:
                            let p1 = v.phase1
                            let p2 = v.phase2
                            let p3 = v.phase3

                            let fundamental = sin(twoPi * p1)
                            let h2 = (freq * 2.0 < nyquistGuard) ? (sin(twoPi * 2.0 * p1) * Double(v.h2Env)) : 0.0
                            let h3 = (freq * 3.0 < nyquistGuard) ? (sin(twoPi * 3.0 * p1) * Double(v.h3Env)) : 0.0
                            let tineFreq = freq * 7.015
                            let tine = (tineFreq < nyquistGuard) ? (sin(twoPi * p2) * Double(v.tineEnv)) : 0.0

                            let raw = fundamental
                                + 0.24 * h2
                                + 0.09 * h3
                                + (0.18 * Double(v.velocity)) * tine

                            let warm = Float(tanh(raw * 1.15) * 0.88)
                            let trem = Float(0.055 * sin(twoPi * p3))
                            sampleL = warm * (1.0 + trem) * v.panL
                            sampleR = warm * (1.0 - trem) * v.panR

                            v.phase1 += freq * stepDt
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            if tineFreq < nyquistGuard {
                                v.phase2 += tineFreq * stepDt
                                if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            }
                            v.phase3 += 4.2 * stepDt
                            if v.phase3 >= 1.0 { v.phase3 -= 1.0 }

                            v.tineEnv *= epTineDecay
                            v.h2Env *= epH2Decay
                            v.h3Env *= epH3Decay

                        case .neonSynth:
                            let f1 = freq * 0.995965
                            let f2 = freq * 1.004051
                            let dt1 = f1 * stepDt
                            let dt2 = f2 * stepDt
                            let p1 = v.phase1
                            let p2 = v.phase2
                            let p3 = v.phase3

                            let saw1 = (2.0 * p1 - 1.0) - SynthRenderState.polyBLEP(p1, dt: dt1)
                            let tri1 = 1.0 - 4.0 * abs(p1 - 0.5)
                            let osc1 = Float(0.50 * saw1 + 0.50 * tri1)

                            let saw2 = (2.0 * p2 - 1.0) - SynthRenderState.polyBLEP(p2, dt: dt2)
                            let tri2 = 1.0 - 4.0 * abs(p2 - 0.5)
                            let osc2 = Float(0.50 * saw2 + 0.50 * tri2)

                            let sub = Float(0.20 * sin(twoPi * p3))

                            let rawL = 0.68 * osc1 + 0.32 * osc2 + sub
                            let rawR = 0.32 * osc1 + 0.68 * osc2 + sub

                            let cutoff = min(sr * 0.36, freq * (2.2 + 3.4 * Double(v.h2Env) * Double(v.velocity)))
                            let alpha = Float(max(0.02, min(0.82, (twoPi * cutoff * stepDt) / (1.0 + twoPi * cutoff * stepDt))))
                            v.filterL += alpha * (rawL - v.filterL)
                            v.filterR += alpha * (rawR - v.filterR)

                            sampleL = v.filterL * v.panL
                            sampleR = v.filterR * v.panR

                            v.phase1 += dt1
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.phase2 += dt2
                            if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            v.phase3 += (freq * 0.5) * stepDt
                            if v.phase3 >= 1.0 { v.phase3 -= floor(v.phase3) }
                            v.h2Env *= epH2Decay

                        case .chiptune:
                            let vibDepth = (v.ageSeconds > 0.16) ? 0.0028 : 0.0
                            let vibMod = 1.0 + vibDepth * sin(twoPi * v.phase2)
                            let instFreq = freq * vibMod
                            let dt1 = instFreq * stepDt
                            let p1 = v.phase1

                            var pulse = (p1 < 0.25) ? 1.0 : -1.0
                            pulse += SynthRenderState.polyBLEP(p1, dt: dt1)
                            let pFall = (p1 >= 0.25) ? (p1 - 0.25) : (p1 + 0.75)
                            pulse -= SynthRenderState.polyBLEP(pFall, dt: dt1)

                            let raw = Float(pulse * 0.78)
                            v.filterL += 0.55 * (raw - v.filterL)

                            sampleL = v.filterL * v.panL
                            sampleR = v.filterL * v.panR

                            v.phase1 += dt1
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.phase2 += 5.5 * stepDt
                            if v.phase2 >= 1.0 { v.phase2 -= 1.0 }
                        }

                        let amp = v.envLevel * v.velocity * pianoVoiceGain
                        mixL += sampleL * amp
                        mixR += sampleR * amp

                        v.ageSeconds += stepDt
                        pianoVoices[i] = v
                    }
                }

                // ------------------------------------------------------------
                // 2. Drum Voices (12-voice TR-808 / TR-909 Analog Synthesis)
                // ------------------------------------------------------------
                if anyDrum {
                    for i in 0..<PianoSynth.maxDrumVoices {
                        if !drumVoices[i].active { continue }

                        var v = drumVoices[i]
                        var out: Float = 0.0
                        var finished = false

                        switch v.padIndex {
                        case 0: // KICK
                            let freq = v.pitchEnd + (v.pitchStart - v.pitchEnd) * Double(v.env3)
                            let body = Float(sin(twoPi * v.phase1))
                            let ramp = min(1.0, Float(v.age * 2_200.0))

                            if v.kit == .kit808 {
                                let click = Float(sin(twoPi * v.phase2)) * v.env2 * 0.24
                                out = tanhf((body * v.ampEnv + click) * 1.48) * ramp * 0.84
                                v.phase2 += 480.0 * stepDt
                                if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            } else {
                                let n = nextNoiseLocked()
                                let hp = v.hpAlpha * (v.hpState + n - v.hpPrevIn)
                                v.hpPrevIn = n
                                v.hpState = hp
                                let click = (Float(sin(twoPi * v.phase2)) * 0.36 + hp * 0.28) * v.env2
                                out = tanhf((body * v.ampEnv + click) * 1.65) * ramp * 0.84
                                v.phase2 += 1_450.0 * stepDt
                                if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            }

                            v.phase1 += freq * stepDt
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.ampEnv *= v.decay1
                            v.env2 *= v.decay2
                            v.env3 *= v.decay3
                            if v.ampEnv < 0.0004 { finished = true }

                        case 1: // SNARE
                            let freq = v.pitchEnd + (v.pitchStart - v.pitchEnd) * Double(v.env3)
                            let body1 = Float(sin(twoPi * v.phase1))
                            let body2 = Float(sin(twoPi * v.phase2))
                            let body = (body1 * 0.74 + body2 * 0.28) * v.env2

                            let n = nextNoiseLocked()
                            let hp = v.hpAlpha * (v.hpState + n - v.hpPrevIn)
                            v.hpPrevIn = n
                            v.hpState = hp
                            v.lpState += v.lpAlpha * (hp - v.lpState)
                            let snareNoise = v.lpState * v.ampEnv

                            if v.kit == .kit808 {
                                out = tanhf((body * 0.64 + snareNoise * 0.86) * 1.25) * 0.72
                                v.phase2 += 330.0 * stepDt
                            } else {
                                out = tanhf((body * 0.56 + snareNoise * 1.02) * 1.38) * 0.72
                                v.phase2 += 344.0 * stepDt
                            }

                            v.phase1 += freq * stepDt
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            v.ampEnv *= v.decay1
                            v.env2 *= v.decay2
                            v.env3 *= v.decay3
                            if v.ampEnv < 0.0004 && v.env2 < 0.0004 { finished = true }

                        case 2: // CLAP (3 micro-bursts at 0ms, 11ms, 22ms + reverb tail)
                            let prevAge = v.age
                            let nextAge = prevAge + stepDt
                            if prevAge < 0.011 && nextAge >= 0.011 {
                                v.env2 = 0.94
                            } else if prevAge < 0.022 && nextAge >= 0.022 {
                                v.env2 = 1.0
                            }

                            let n = nextNoiseLocked()
                            let hp = v.hpAlpha * (v.hpState + n - v.hpPrevIn)
                            v.hpPrevIn = n
                            v.hpState = hp
                            v.lpState += v.lpAlpha * (hp - v.lpState)
                            v.lp2State += v.lpAlpha * (v.lpState - v.lp2State)

                            let tail: Float = (v.age >= 0.022) ? (v.ampEnv * 0.60) : 0.0
                            let env = max(v.env2, tail)
                            out = tanhf(v.lp2State * env * 2.05) * 0.72

                            v.env2 *= v.decay2
                            if v.age >= 0.022 {
                                v.ampEnv *= v.decay1
                            }
                            if v.age >= 0.035 && v.ampEnv < 0.0004 && v.env2 < 0.0004 { finished = true }

                        case 3, 4: // CH (Closed Hi-Hat) & OH (Open Hi-Hat)
                            let m1 = sin(twoPi * v.phase1 + 2.6 * sin(twoPi * v.phase2))
                            let m2 = sin(twoPi * v.phase3 + 2.4 * sin(twoPi * v.phase4))
                            let sq1: Float = (m1 >= 0.0) ? 0.5 : -0.5
                            let sq2: Float = (m2 >= 0.0) ? 0.5 : -0.5
                            let metal = (sq1 + sq2) * 0.52 + Float(m1 * m2) * 0.48
                            let n = nextNoiseLocked()

                            let raw: Float
                            if v.kit == .kit808 {
                                raw = metal * 0.68 + n * 0.44
                                v.phase1 += 296.0 * stepDt
                                v.phase2 += 421.0 * stepDt
                                v.phase3 += 614.0 * stepDt
                                v.phase4 += 845.0 * stepDt
                            } else {
                                raw = metal * 0.48 + n * 0.74
                                v.phase1 += 337.0 * stepDt
                                v.phase2 += 509.0 * stepDt
                                v.phase3 += 743.0 * stepDt
                                v.phase4 += 1_091.0 * stepDt
                            }

                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            if v.phase3 >= 1.0 { v.phase3 -= floor(v.phase3) }
                            if v.phase4 >= 1.0 { v.phase4 -= floor(v.phase4) }

                            // 2-stage highpass keeps hats crisp and free of low-mid mud
                            let hp1 = v.hpAlpha * (v.hpState + raw - v.hpPrevIn)
                            v.hpPrevIn = raw
                            v.hpState = hp1
                            let hp2 = v.hpAlpha * (v.hp2State + hp1 - v.hp2PrevIn)
                            v.hp2PrevIn = hp1
                            v.hp2State = hp2

                            out = hp2 * v.ampEnv * 0.58
                            v.ampEnv *= v.decay1
                            if v.ampEnv < 0.0005 { finished = true }

                        case 5: // TOM (resonant sine pitch sweep 140Hz -> 78Hz)
                            let freq = v.pitchEnd + (v.pitchStart - v.pitchEnd) * Double(v.env3)
                            let tone = Float(sin(twoPi * v.phase1))
                            let n = nextNoiseLocked()
                            v.lpState += v.lpAlpha * (n - v.lpState)
                            let stick = v.lpState * v.env2 * 0.22
                            let ramp = min(1.0, Float(v.age * 1_600.0))

                            out = tanhf((tone * v.ampEnv + stick) * 1.24) * ramp * 0.76

                            v.phase1 += freq * stepDt
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.ampEnv *= v.decay1
                            v.env2 *= v.decay2
                            v.env3 *= v.decay3
                            if v.ampEnv < 0.0004 { finished = true }

                        case 6: // RIM (woody resonant rimshot/clave 820Hz + 1650Hz)
                            let r1 = Float(sin(twoPi * v.phase1))
                            let r2 = Float(sin(twoPi * v.phase2))
                            let n = nextNoiseLocked()
                            let hp = v.hpAlpha * (v.hpState + n - v.hpPrevIn)
                            v.hpPrevIn = n
                            v.hpState = hp
                            v.lpState += v.lpAlpha * (hp - v.lpState)

                            if v.kit == .kit808 {
                                let wood = (r1 * 0.72 + r2 * 0.42) * v.ampEnv
                                let click = v.lpState * v.env2 * 0.58
                                out = tanhf((wood + click) * 1.35) * 0.64
                                v.phase1 += 820.0 * stepDt
                                v.phase2 += 1_650.0 * stepDt
                            } else {
                                let wood = (r1 * 0.60 + r2 * 0.48) * v.ampEnv
                                let click = v.lpState * v.env2 * 0.80
                                out = tanhf((wood + click) * 1.45) * 0.64
                                v.phase1 += 780.0 * stepDt
                                v.phase2 += 1_620.0 * stepDt
                            }

                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            v.ampEnv *= v.decay1
                            v.env2 *= v.decay2
                            if v.ampEnv < 0.0004 && v.env2 < 0.0004 { finished = true }

                        default: // 7: 808 SUB BASS BOOM (.kit808) or 909 CRASH CYMBAL (.kit909)
                            if v.kit == .kit808 {
                                let freq = v.pitchEnd + (v.pitchStart - v.pitchEnd) * Double(v.env3)
                                let sub = Float(sin(twoPi * v.phase1))
                                let harm2 = Float(sin(twoPi * 2.0 * v.phase1)) * (0.14 + 0.16 * v.env2)
                                let ramp = min(1.0, Float(v.age * 400.0))

                                out = tanhf((sub + harm2) * v.ampEnv * 1.58) * ramp * 0.84

                                v.phase1 += freq * stepDt
                                if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                                v.ampEnv *= v.decay1
                                v.env2 *= v.decay2
                                v.env3 *= v.decay3
                                if v.ampEnv < 0.0004 { finished = true }
                            } else {
                                // 909 shimmering metallic crash cymbal
                                let c1 = sin(twoPi * v.phase1 + 2.2 * sin(twoPi * v.phase2))
                                let c2 = sin(twoPi * v.phase3 + 2.2 * sin(twoPi * v.phase4))
                                let c3 = sin(twoPi * v.phase5 + 2.0 * sin(twoPi * v.phase6))
                                let metal = Float(c1 * 0.38 + c2 * 0.34 + c3 * 0.28)
                                let n = nextNoiseLocked()
                                let raw = metal * 0.62 + n * (0.45 + 0.42 * v.env2)

                                let hp = v.hpAlpha * (v.hpState + raw - v.hpPrevIn)
                                v.hpPrevIn = raw
                                v.hpState = hp
                                v.lpState += v.lpAlpha * (hp - v.lpState)

                                let ramp = min(1.0, Float(v.age * 500.0))
                                out = v.lpState * (v.ampEnv * 0.78 + v.env2 * 0.28) * ramp * 0.58

                                v.phase1 += 311.0 * stepDt
                                v.phase2 += 443.0 * stepDt
                                v.phase3 += 619.0 * stepDt
                                v.phase4 += 887.0 * stepDt
                                v.phase5 += 1_237.0 * stepDt
                                v.phase6 += 1_747.0 * stepDt
                                if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                                if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                                if v.phase3 >= 1.0 { v.phase3 -= floor(v.phase3) }
                                if v.phase4 >= 1.0 { v.phase4 -= floor(v.phase4) }
                                if v.phase5 >= 1.0 { v.phase5 -= floor(v.phase5) }
                                if v.phase6 >= 1.0 { v.phase6 -= floor(v.phase6) }

                                v.ampEnv *= v.decay1
                                v.env2 *= v.decay2
                                if v.ampEnv < 0.0004 { finished = true }
                            }
                        }

                        if v.choking {
                            v.chokeGain *= drumChokeDecay
                            if v.chokeGain < 0.0005 {
                                finished = true
                            }
                            out *= v.chokeGain
                        }

                        let scaled = out * v.velocity * drumMasterGain
                        mixL += scaled * v.panL
                        mixR += scaled * v.panR

                        v.age += stepDt
                        if finished {
                            v.active = false
                        }
                        drumVoices[i] = v
                    }
                }

                // ------------------------------------------------------------
                // 3. Guitar / Bass Voices (6-voice Karplus-Strong Physical Model)
                // ------------------------------------------------------------
                if anyGuitar {
                    let mask = PianoSynth.guitarDelayMask
                    for i in 0..<PianoSynth.maxGuitarVoices {
                        if !guitarVoices[i].active { continue }

                        var v = guitarVoices[i]
                        let buf = guitarBuffers.advanced(by: i * PianoSynth.guitarDelayCapacity)

                        let idxA = (v.writeIndex - v.intDelay) & mask
                        let idxB = (v.writeIndex - v.intDelay - 1) & mask
                        let delayed = buf[idxA] * (1.0 - v.fracDelay) + buf[idxB] * v.fracDelay

                        // 2-point averaging lowpass damping loop (classic Karplus-Strong)
                        var next = 0.5 * (delayed + v.prevSample) * v.damping
                        if abs(next) < 1e-12 { next = 0.0 }
                        v.prevSample = delayed
                        buf[v.writeIndex] = next
                        v.writeIndex = (v.writeIndex + 1) & mask

                        var sample: Float
                        if v.tone == .acoustic {
                            v.bodyLP += guitarBodyLPAlpha * (next - v.bodyLP)
                            sample = next * 0.78 + v.bodyLP * 0.34
                        } else {
                            v.bodyLP += bassBodyLPAlpha * (next - v.bodyLP)
                            sample = tanhf((next * 0.65 + v.bodyLP * 0.68) * 1.72) * 0.80
                        }

                        var finished = false
                        if v.releasing {
                            v.releaseGain *= guitarReleaseDecay
                            if v.releaseGain < 0.0005 {
                                finished = true
                            }
                            sample *= v.releaseGain
                        }

                        v.energy = v.energy * 0.998 + abs(next) * 0.002
                        v.age += stepDt
                        if (v.age > 0.09 && v.energy < 0.00025) || v.age > 5.0 {
                            finished = true
                        }

                        let amp = sample * guitarVoiceGain
                        mixL += amp * v.panL
                        mixR += amp * v.panR

                        if finished {
                            v.active = false
                        }
                        guitarVoices[i] = v
                    }
                }

                // ------------------------------------------------------------
                // 4. Theremin / Laser Ribbon Voices (4-voice Smooth XY Synth)
                // ------------------------------------------------------------
                if anyTheremin {
                    for i in 0..<PianoSynth.maxThereminVoices {
                        if !thereminVoices[i].active { continue }

                        var v = thereminVoices[i]

                        // Smooth one-pole frequency & parameter gliding (35ms liquid glide when Autotune is active)
                        let freqGlideA = v.autoTune ? thereminAutoTuneGlideAlpha : thereminFreqGlideAlpha
                        v.currentFreq += (v.targetFreq - v.currentFreq) * freqGlideA
                        v.currentX += (v.targetX - v.currentX) * thereminParamGlideAlpha
                        v.currentY += (v.targetY - v.currentY) * thereminParamGlideAlpha

                        if v.releasing {
                            let relDecay = (v.tone == .pad) ? thereminPadReleaseDecay : thereminLeadReleaseDecay
                            v.ampEnv *= relDecay
                            if v.ampEnv < 0.00035 {
                                v.ampEnv = 0.0
                                v.active = false
                                thereminVoices[i] = v
                                continue
                            }
                        } else {
                            let atkAlpha = (v.tone == .pad) ? thereminPadAttackAlpha : thereminLeadAttackAlpha
                            v.ampEnv += (1.0 - v.ampEnv) * atkAlpha
                        }

                        let lfo = sin(twoPi * v.lfoPhase)
                        v.lfoPhase += 5.5 * stepDt
                        if v.lfoPhase >= 1.0 { v.lfoPhase -= 1.0 }

                        let panAngle = ((v.currentX * 2.0 - 1.0) * 0.42 + 1.0) * (Float.pi * 0.25)
                        let panL = cosf(panAngle)
                        let panR = sinf(panAngle)

                        var sampleL: Float
                        var sampleR: Float
                        let y = Double(v.currentY)

                        if v.tone == .pad {
                            // Dreamy lush detuned stereo sci-fi pad
                            let vibDepth = 0.002 + y * 0.010
                            let modFreq = v.currentFreq * (1.0 + vibDepth * lfo)
                            let f1 = modFreq * 0.9948 // -9 cents
                            let f2 = modFreq * 1.0052 // +9 cents
                            let dt1 = f1 * stepDt
                            let dt2 = f2 * stepDt

                            let saw1 = (2.0 * v.phase1 - 1.0) - SynthRenderState.polyBLEP(v.phase1, dt: dt1)
                            let tri1 = 1.0 - 4.0 * abs(v.phase1 - 0.5)
                            let osc1 = Float(0.45 * saw1 + 0.55 * tri1)

                            let saw2 = (2.0 * v.phase2 - 1.0) - SynthRenderState.polyBLEP(v.phase2, dt: dt2)
                            let tri2 = 1.0 - 4.0 * abs(v.phase2 - 0.5)
                            let osc2 = Float(0.45 * saw2 + 0.55 * tri2)

                            let sub = Float(0.30 * sin(twoPi * v.phase3))
                            let shimmer = Float(0.12 * y * sin(twoPi * 3.0 * v.phase3))

                            let rawL = 0.68 * osc1 + 0.32 * osc2 + sub + shimmer
                            let rawR = 0.32 * osc1 + 0.68 * osc2 + sub - shimmer * 0.5

                            let cutoff = min(sr * 0.38, modFreq * (1.3 + 5.2 * y))
                            let lpA = Float(max(0.015, min(0.85, (twoPi * cutoff * stepDt) / (1.0 + twoPi * cutoff * stepDt))))
                            v.filterL += lpA * (rawL - v.filterL)
                            v.filterR += lpA * (rawR - v.filterR)

                            sampleL = v.filterL * panL * 0.30
                            sampleR = v.filterR * panR * 0.30

                            v.phase1 += dt1
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.phase2 += dt2
                            if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            v.phase3 += (modFreq * 0.5) * stepDt
                            if v.phase3 >= 1.0 { v.phase3 -= floor(v.phase3) }
                        } else {
                            // Singing resonant theremin sine+triangle lead
                            let vibDepth = 0.003 + y * 0.018
                            let modFreq = v.currentFreq * (1.0 + vibDepth * lfo)
                            let dt1 = modFreq * stepDt

                            let sineOsc = sin(twoPi * v.phase1)
                            let triOsc = 1.0 - 4.0 * abs(v.phase1 - 0.5)
                            let h2 = (modFreq * 2.0 < nyquistGuard) ? sin(twoPi * 2.0 * v.phase1) : 0.0
                            let h3 = (modFreq * 3.0 < nyquistGuard) ? sin(twoPi * 3.0 * v.phase1) : 0.0

                            let raw = Float(
                                sineOsc * 0.72 +
                                triOsc * (0.24 + 0.36 * y) +
                                h2 * (0.14 * y) +
                                h3 * (0.06 * y * y)
                            )

                            let cutoff = min(sr * 0.40, modFreq * (1.8 + 6.5 * y))
                            let lpA = Float(max(0.02, min(0.88, (twoPi * cutoff * stepDt) / (1.0 + twoPi * cutoff * stepDt))))
                            v.filterL += lpA * (raw - v.filterL)
                            let warm = tanhf(v.filterL * 1.18) * 0.88

                            sampleL = warm * panL * 0.34
                            sampleR = warm * panR * 0.34

                            v.phase1 += dt1
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                        }

                        mixL += sampleL * v.ampEnv
                        mixR += sampleR * v.ampEnv

                        thereminVoices[i] = v
                    }
                }

                // ------------------------------------------------------------
                // 5. DJ Performance Pads (10-voice Beat- & Key-Synced Live FX)
                // ------------------------------------------------------------
                if anyDJ {
                    for i in 0..<PianoSynth.maxDJVoices {
                        if !djVoices[i].active { continue }

                        var v = djVoices[i]
                        var sampleL: Float = 0.0
                        var sampleR: Float = 0.0
                        var finished = false

                        switch v.padIndex {
                        case 0: // DROP — Thunderous tuned 808 sub-bass drop + impact transient
                            let freq = v.freq1 + (v.freq2 - v.freq1) * Double(v.env3)
                            let sub = Float(sin(twoPi * v.phase1))
                            let harm2 = Float(sin(twoPi * 2.0 * v.phase1)) * (0.16 + 0.24 * v.env2)
                            let harm3 = Float(sin(twoPi * 3.0 * v.phase1)) * (0.08 * v.env3)
                            let n = nextNoiseLocked()
                            v.filterL += 0.28 * (n - v.filterL)
                            let impact = v.filterL * v.env2 * 0.42
                            let ramp = min(1.0, Float(v.age * 1_600.0))

                            let mono = tanhf(((sub + harm2 + harm3) * v.ampEnv + impact) * 1.65) * ramp * 0.86
                            sampleL = mono * v.panL
                            sampleR = mono * v.panR

                            v.phase1 += freq * stepDt
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.ampEnv *= v.decay1
                            v.env2 *= v.decay2
                            v.env3 *= v.decay3
                            if v.ampEnv < 0.0004 { finished = true }

                        case 1: // RISER (hold) — Sweeping resonant bandpassed noise + climbing supersaw
                            let progress = min(1.0, v.age / 5.2)
                            let curved = progress * progress * (1.25 - 0.25 * progress)

                            // 1) Resonant SVF bandpassed white noise sweeping 280 Hz -> 8200 Hz
                            let n = nextNoiseLocked()
                            let noiseCutoff = min(sr * 0.34, 280.0 * pow(29.0, curved))
                            let svfF = Float(min(0.70, max(0.02, 2.0 * sin(Double.pi * noiseCutoff / sr))))
                            let svfQ: Float = 0.42
                            let svfHigh = n - v.svfLow - svfQ * v.svfBand
                            v.svfBand = max(-2.5, min(2.5, v.svfBand + svfF * svfHigh))
                            v.svfLow = max(-2.5, min(2.5, v.svfLow + svfF * v.svfBand))
                            let noiseBand = v.svfBand * Float(0.32 + 0.56 * progress)

                            // 2) Pitch-climbing detuned supersaw tuned to keyRoot (+24 semitones climb)
                            let climbFreq = min(nyquistGuard * 0.65, v.freq1 * pow(2.0, curved * 2.0))
                            let fL = climbFreq * 0.9952
                            let fR = climbFreq * 1.0048
                            let dtL = fL * stepDt
                            let dtR = fR * stepDt
                            let sawL = Float((2.0 * v.phase1 - 1.0) - SynthRenderState.polyBLEP(v.phase1, dt: dtL))
                            let sawR = Float((2.0 * v.phase2 - 1.0) - SynthRenderState.polyBLEP(v.phase2, dt: dtR))
                            let sawMixL = (0.72 * sawL + 0.28 * sawR) * Float(0.24 + 0.34 * progress)
                            let sawMixR = (0.28 * sawL + 0.72 * sawR) * Float(0.24 + 0.34 * progress)

                            let lpCut = min(sr * 0.38, 600.0 + 7_500.0 * curved)
                            let lpA = Float(max(0.02, min(0.88, (twoPi * lpCut * stepDt) / (1.0 + twoPi * lpCut * stepDt))))
                            v.filterL += lpA * (sawMixL - v.filterL)
                            v.filterR += lpA * (sawMixR - v.filterR)

                            v.ampEnv += (1.0 - v.ampEnv) * djAttackAlpha
                            sampleL = (v.filterL + noiseBand * 0.62) * v.ampEnv * 0.66
                            sampleR = (v.filterR + noiseBand * 0.58) * v.ampEnv * 0.66

                            v.phase1 += dtL
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.phase2 += dtR
                            if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }

                        case 2: // ROLL — Snappy tight buildup snare/rim hit
                            let freq = v.freq2 + (v.freq1 - v.freq2) * Double(v.env3)
                            let body = Float(sin(twoPi * v.phase1)) * v.env2 * 0.62

                            let n = nextNoiseLocked()
                            let hp = djRollHPAlpha * (v.hpStateL + n - v.hpPrevL)
                            v.hpPrevL = n
                            v.hpStateL = hp
                            v.filterL += djRollLPAlpha * (hp - v.filterL)
                            let snap = v.filterL * v.ampEnv * 0.96

                            let mono = tanhf((body + snap) * 1.45) * 0.72
                            sampleL = mono * v.panL
                            sampleR = mono * v.panR

                            v.phase1 += freq * stepDt
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.ampEnv *= v.decay1
                            v.env2 *= v.decay2
                            v.env3 *= v.decay3
                            if v.ampEnv < 0.0004 && v.env2 < 0.0004 { finished = true }

                        case 3: // CHORD (hold) — Lush 4-voice supersaw chord + live BPM-synced sidechain pump
                            v.beatPhase += beatPhaseInc
                            if v.beatPhase >= 1.0 { v.beatPhase -= floor(v.beatPhase) }
                            let rawPump = 0.14 + 0.86 * powf(Float(v.beatPhase), 1.8)
                            let pump = max(rawPump, v.env2 * 0.68)
                            v.env2 *= v.decay2

                            let d1a = v.freq1 * 0.9960 * stepDt
                            let d1b = v.freq1 * 1.0040 * stepDt
                            let d2a = v.freq2 * 0.9956 * stepDt
                            let d2b = v.freq2 * 1.0044 * stepDt
                            let d3a = v.freq3 * 0.9958 * stepDt
                            let d3b = v.freq3 * 1.0042 * stepDt
                            let d4a = v.freq4 * 0.9954 * stepDt
                            let d4b = v.freq4 * 1.0046 * stepDt

                            let s1a = Float((2.0 * v.phase1 - 1.0) - SynthRenderState.polyBLEP(v.phase1, dt: d1a))
                            let s1b = Float((2.0 * v.phase2 - 1.0) - SynthRenderState.polyBLEP(v.phase2, dt: d1b))
                            let s2a = Float((2.0 * v.phase3 - 1.0) - SynthRenderState.polyBLEP(v.phase3, dt: d2a))
                            let s2b = Float((2.0 * v.phase4 - 1.0) - SynthRenderState.polyBLEP(v.phase4, dt: d2b))
                            let s3a = Float((2.0 * v.phase5 - 1.0) - SynthRenderState.polyBLEP(v.phase5, dt: d3a))
                            let s3b = Float((2.0 * v.phase6 - 1.0) - SynthRenderState.polyBLEP(v.phase6, dt: d3b))
                            let s4a = Float((2.0 * v.phase7 - 1.0) - SynthRenderState.polyBLEP(v.phase7, dt: d4a))
                            let s4b = Float((2.0 * v.phase8 - 1.0) - SynthRenderState.polyBLEP(v.phase8, dt: d4b))

                            let lowL: Float = s1a * 0.70 + s1b * 0.30 + s2a * 0.65 + s2b * 0.35
                            let highL: Float = s3a * 0.35 + s3b * 0.65 + s4a * 0.60 + s4b * 0.40
                            let lowR: Float = s1a * 0.30 + s1b * 0.70 + s2a * 0.35 + s2b * 0.65
                            let highR: Float = s3a * 0.65 + s3b * 0.35 + s4a * 0.40 + s4b * 0.60
                            let rawL: Float = (lowL + highL) * 0.24
                            let rawR: Float = (lowR + highR) * 0.24

                            let cut = min(sr * 0.36, 850.0 + 4_200.0 * Double(pump))
                            let lpA = Float(max(0.02, min(0.84, (twoPi * cut * stepDt) / (1.0 + twoPi * cut * stepDt))))
                            v.filterL += lpA * (rawL - v.filterL)
                            v.filterR += lpA * (rawR - v.filterR)

                            v.ampEnv += (1.0 - v.ampEnv) * djAttackAlpha
                            let gain = v.ampEnv * pump * 0.66
                            sampleL = v.filterL * gain
                            sampleR = v.filterR * gain

                            v.phase1 += d1a; if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.phase2 += d1b; if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            v.phase3 += d2a; if v.phase3 >= 1.0 { v.phase3 -= floor(v.phase3) }
                            v.phase4 += d2b; if v.phase4 >= 1.0 { v.phase4 -= floor(v.phase4) }
                            v.phase5 += d3a; if v.phase5 >= 1.0 { v.phase5 -= floor(v.phase5) }
                            v.phase6 += d3b; if v.phase6 >= 1.0 { v.phase6 -= floor(v.phase6) }
                            v.phase7 += d4a; if v.phase7 >= 1.0 { v.phase7 -= floor(v.phase7) }
                            v.phase8 += d4b; if v.phase8 >= 1.0 { v.phase8 -= floor(v.phase8) }

                        case 4: // ARP (hold) — Hypnotic BPM-synced 1/16th synth arpeggio
                            v.beatPhase += beatPhaseInc * 4.0
                            if v.beatPhase >= 1.0 {
                                v.beatPhase -= floor(v.beatPhase)
                                v.arpStep = (v.arpStep + 1) & 7
                                v.freq1 = SynthRenderState.djArpStepFrequency(
                                    step: v.arpStep,
                                    keyRoot: jamKeyRoot,
                                    isMinor: jamIsMinor
                                )
                                v.ampEnv = 1.0
                                v.env2 = 1.0
                                let panPos: Float = ((v.arpStep & 1) == 0) ? -0.30 : 0.30
                                let (pL, pR) = SynthRenderState.stereoPan(panPos)
                                v.panL = pL
                                v.panR = pR
                            }

                            let dt1 = v.freq1 * stepDt
                            let dt2 = (v.freq1 * 1.0055) * stepDt
                            let saw1 = Float((2.0 * v.phase1 - 1.0) - SynthRenderState.polyBLEP(v.phase1, dt: dt1))
                            let saw2 = Float((2.0 * v.phase2 - 1.0) - SynthRenderState.polyBLEP(v.phase2, dt: dt2))
                            let subTri = Float(1.0 - 4.0 * abs(v.phase3 - 0.5))
                            let raw = (saw1 * 0.45 + saw2 * 0.35 + subTri * 0.28)

                            let cut = min(sr * 0.38, v.freq1 * (1.7 + 6.2 * Double(v.env2)))
                            let lpA = Float(max(0.02, min(0.86, (twoPi * cut * stepDt) / (1.0 + twoPi * cut * stepDt))))
                            v.filterL += lpA * (raw - v.filterL)

                            let arpOut = tanhf(v.filterL * 1.25) * v.ampEnv * 0.44
                            sampleL = arpOut * v.panL
                            sampleR = arpOut * v.panR

                            v.phase1 += dt1; if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.phase2 += dt2; if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            v.phase3 += (v.freq1 * 0.5) * stepDt; if v.phase3 >= 1.0 { v.phase3 -= floor(v.phase3) }
                            v.ampEnv *= djArpEnvDecay
                            v.env2 *= djArpFilterDecay

                        case 5: // STAB — Punchy house/trap brassy chord stab in (keyRoot, isMinor)
                            let d1 = v.freq1 * stepDt
                            let d2 = v.freq2 * stepDt
                            let d3 = v.freq3 * stepDt
                            let d4 = v.freq4 * stepDt

                            let o1 = Float((2.0 * v.phase1 - 1.0) - SynthRenderState.polyBLEP(v.phase1, dt: d1))
                            let o2 = Float((2.0 * v.phase2 - 1.0) - SynthRenderState.polyBLEP(v.phase2, dt: d2))
                            let o3 = Float((2.0 * v.phase3 - 1.0) - SynthRenderState.polyBLEP(v.phase3, dt: d3))
                            let o4 = Float((2.0 * v.phase4 - 1.0) - SynthRenderState.polyBLEP(v.phase4, dt: d4))
                            let sq1: Float = (v.phase1 < 0.5) ? 0.35 : -0.35

                            let rawL = (o1 * 0.34 + o2 * 0.28 + o3 * 0.24 + o4 * 0.22 + sq1 * 0.20)
                            let rawR = (o1 * 0.30 + o2 * 0.24 + o3 * 0.28 + o4 * 0.26 + sq1 * 0.20)

                            let cut = min(sr * 0.40, 480.0 + 6_200.0 * Double(v.env2))
                            let lpA = Float(max(0.02, min(0.88, (twoPi * cut * stepDt) / (1.0 + twoPi * cut * stepDt))))
                            v.filterL += lpA * (rawL - v.filterL)
                            v.filterR += lpA * (rawR - v.filterR)

                            let ramp = min(1.0, Float(v.age * 1_400.0))
                            sampleL = tanhf(v.filterL * 1.45) * v.ampEnv * ramp * 0.62
                            sampleR = tanhf(v.filterR * 1.45) * v.ampEnv * ramp * 0.62

                            v.phase1 += d1; if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.phase2 += d2; if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            v.phase3 += d3; if v.phase3 >= 1.0 { v.phase3 -= floor(v.phase3) }
                            v.phase4 += d4; if v.phase4 >= 1.0 { v.phase4 -= floor(v.phase4) }
                            v.ampEnv *= v.decay1
                            v.env2 *= v.decay2
                            if v.ampEnv < 0.0004 { finished = true }

                        case 6: // LASER — Club DJ downward pitch-swept FM laser zap
                            let carrierFreq = v.freq2 + (v.freq1 - v.freq2) * Double(v.env2)
                            let modIndex = 0.45 + 4.2 * Double(v.env3)
                            let modSig = sin(twoPi * v.phase2)
                            let carrier = Float(sin(twoPi * v.phase1 + modIndex * modSig))
                            let shimmer = Float(sin(twoPi * v.phase1 * 2.0)) * 0.16 * v.env3

                            let zap = tanhf((carrier + shimmer) * 1.35) * v.ampEnv * 0.66
                            sampleL = zap * v.panL
                            sampleR = zap * v.panR

                            v.phase1 += carrierFreq * stepDt
                            if v.phase1 >= 1.0 { v.phase1 -= floor(v.phase1) }
                            v.phase2 += (carrierFreq * 1.5) * stepDt
                            if v.phase2 >= 1.0 { v.phase2 -= floor(v.phase2) }
                            v.ampEnv *= v.decay1
                            v.env2 *= v.decay2
                            v.env3 *= v.decay3
                            if v.ampEnv < 0.0004 { finished = true }

                        default: // 7: CLAP — Big stadium stereo reverb handclap
                            let prevAge = v.age
                            let nextAge = prevAge + stepDt
                            if prevAge < 0.009 && nextAge >= 0.009 {
                                v.env2 = 0.90
                            } else if prevAge < 0.018 && nextAge >= 0.018 {
                                v.env2 = 0.96
                            } else if prevAge < 0.028 && nextAge >= 0.028 {
                                v.env2 = 1.00
                            }

                            let nL = nextNoiseLocked()
                            let nR = nextNoiseLocked()

                            let hpL = djClapHPAlpha * (v.hpStateL + nL - v.hpPrevL)
                            v.hpPrevL = nL
                            v.hpStateL = hpL
                            v.filterL += djClapLPAlpha * (hpL - v.filterL)
                            v.lp2L += djClapLPAlpha * (v.filterL - v.lp2L)

                            let hpR = djClapHPAlpha * (v.hpStateR + nR - v.hpPrevR)
                            v.hpPrevR = nR
                            v.hpStateR = hpR
                            v.filterR += djClapLPAlpha * (hpR - v.filterR)
                            v.lp2R += djClapLPAlpha * (v.filterR - v.lp2R)

                            let tailL: Float = (v.age >= 0.024) ? (v.ampEnv * 0.62) : 0.0
                            let tailR: Float = (v.age >= 0.028) ? (v.env3 * 0.64) : 0.0
                            let envL = max(v.env2, tailL)
                            let envR = max(v.env2 * 0.96, tailR)

                            sampleL = tanhf(v.lp2L * envL * 2.15) * 0.72
                            sampleR = tanhf(v.lp2R * envR * 2.15) * 0.72

                            v.env2 *= v.decay2
                            if v.age >= 0.024 {
                                v.ampEnv *= v.decay1
                                v.env3 *= v.decay3
                            }
                            if v.age >= 0.040 && v.ampEnv < 0.0004 && v.env3 < 0.0004 && v.env2 < 0.0004 {
                                finished = true
                            }
                        }

                        if v.releasing {
                            let relDecay = (v.padIndex == 3 || v.padIndex == 1) ? djReleaseDecayLush : djReleaseDecayFast
                            v.releaseGain *= relDecay
                            if v.releaseGain < 0.0004 {
                                finished = true
                            }
                            sampleL *= v.releaseGain
                            sampleR *= v.releaseGain
                        }

                        let gain = v.velocity * djMasterGain
                        mixL += sampleL * gain
                        mixR += sampleR * gain

                        v.age += stepDt
                        if finished {
                            v.active = false
                        }
                        djVoices[i] = v
                    }
                }

                // 6. Gentle master tanh soft-limiter so multi-instrument chords & drums never clip
                let outL = tanhf(mixL * 0.95) * 0.92
                let outR = tanhf(mixR * 0.95) * 0.92

                if isNonInterleavedStereo {
                    leftPtr?[frame] = outL
                    rightPtr?[frame] = outR
                } else if isInterleavedStereo, let base = leftPtr {
                    let offset = frame * interleavedChannels
                    base[offset] = outL
                    base[offset + 1] = outR
                    if interleavedChannels > 2 {
                        for ch in 2..<interleavedChannels {
                            base[offset + ch] = 0.0
                        }
                    }
                } else if let base = leftPtr {
                    base[frame] = 0.5 * (outL + outR)
                }
            }

            os_unfair_lock_unlock(lockPtr)
            return noErr
        }
    }

    // MARK: - Engine Lifecycle State (Lazy — Zero Overhead When Stopped)

    private let engineLock = NSLock()
    private let renderState = SynthRenderState()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configChangeObserver: NSObjectProtocol?
    private var isStarted: Bool = false

    public init() {}

    deinit {
        stop()
    }

    // MARK: - Public API

    /// Lazily constructs and starts `AVAudioEngine` when entering Musical Instruments mode.
    public func start() {
        engineLock.lock()
        defer { engineLock.unlock() }
        guard !isStarted else { return }

        if startEngineLocked() {
            isStarted = true
        }
    }

    /// Immediately stops, detaches, and releases `AVAudioEngine` so idle CPU returns to 0.0%.
    public func stop() {
        engineLock.lock()
        defer { engineLock.unlock() }

        isStarted = false
        tearDownEngineLocked()
        renderState.resetAllVoices()
    }

    // Live DJ Jam Sync tempo & key clock
    public func updateJamTempo(bpm: Double, keyRoot: Int, isMinor: Bool) {
        renderState.updateJamTempo(bpm: bpm, keyRoot: keyRoot, isMinor: isMinor)
    }

    // Instrument 1: Piano
    public func setPatch(_ patch: PianoPatch) {
        renderState.setPatch(patch)
    }

    public func noteOn(midiNote: Int, velocity: Float = 0.9, glideFromMidi: Int? = nil) {
        renderState.noteOn(midiNote: midiNote, velocity: velocity, glideFromMidi: glideFromMidi)
    }

    public func noteOff(midiNote: Int) {
        renderState.noteOff(midiNote: midiNote)
    }

    // Instrument 2: Drums
    public func drumHit(index: Int, velocity: Float = 0.95, kit: DrumKit = .kit808) {
        renderState.drumHit(index: index, velocity: velocity, kit: kit)
    }

    // Instrument 3: Guitar / Bass
    public func guitarPluck(
        fret: Int,
        velocity: Float = 0.92,
        tone: GuitarTone = .acoustic,
        keyRoot: Int = 9,
        isMinor: Bool = true
    ) {
        renderState.guitarPluck(fret: fret, velocity: velocity, tone: tone, keyRoot: keyRoot, isMinor: isMinor)
    }

    // Instrument 4: Theremin / Laser Ribbon
    public func setThereminTone(_ tone: ThereminTone) {
        renderState.setThereminTone(tone)
    }

    public func thereminBegan(
        id: UInt64,
        normX: Float,
        normY: Float,
        tone: ThereminTone = .pad,
        autoTune: Bool = false,
        keyRoot: Int = 9,
        isMinor: Bool = true
    ) {
        renderState.thereminBegan(
            id: id,
            normX: normX,
            normY: normY,
            tone: tone,
            autoTune: autoTune,
            keyRoot: keyRoot,
            isMinor: isMinor
        )
    }

    public func thereminMoved(
        id: UInt64,
        normX: Float,
        normY: Float,
        autoTune: Bool = false,
        keyRoot: Int = 9,
        isMinor: Bool = true
    ) {
        renderState.thereminMoved(
            id: id,
            normX: normX,
            normY: normY,
            autoTune: autoTune,
            keyRoot: keyRoot,
            isMinor: isMinor
        )
    }

    public func thereminEnded(id: UInt64) {
        renderState.thereminEnded(id: id)
    }

    // Instrument 5: DJ Performance Pads
    public func djPadPress(
        index: Int,
        velocity: Float = 0.95,
        keyRoot: Int = 9,
        isMinor: Bool = true,
        bpm: Double = 120.0
    ) {
        renderState.djPadPress(index: index, velocity: velocity, keyRoot: keyRoot, isMinor: isMinor, bpm: bpm)
    }

    public func djPadRelease(index: Int) {
        renderState.djPadRelease(index: index)
    }

    /// Smoothly silences all active Piano, Drum, Guitar, Theremin, and DJ voices.
    public func allNotesOff() {
        renderState.allNotesOff()
    }

    // MARK: - Internal Engine Management (Protected by `engineLock`)

    @discardableResult
    private func startEngineLocked() -> Bool {
        tearDownEngineLocked()

        let audioEngine = AVAudioEngine()
        let hwFormat = audioEngine.outputNode.outputFormat(forBus: 0)
        let sampleRate = (hwFormat.sampleRate.isFinite && hwFormat.sampleRate >= 8_000.0)
            ? hwFormat.sampleRate
            : 48_000.0

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            return false
        }

        renderState.setSampleRate(sampleRate)
        let state = renderState

        let node = AVAudioSourceNode(format: format) { isSilence, _, frameCount, audioBufferList -> OSStatus in
            state.render(
                isSilence: isSilence,
                frameCount: Int(frameCount),
                outputData: audioBufferList
            )
        }

        audioEngine.attach(node)
        audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
        audioEngine.mainMixerNode.outputVolume = 1.0
        audioEngine.prepare()

        do {
            try audioEngine.start()
        } catch {
            audioEngine.detach(node)
            audioEngine.reset()
            return false
        }

        self.engine = audioEngine
        self.sourceNode = node

        // Gracefully recover if the user switches AirPods / audio outputs while Instrument mode is active
        self.configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            DispatchQueue.global(qos: .userInitiated).async {
                self?.handleEngineConfigurationChange()
            }
        }

        return true
    }

    private func tearDownEngineLocked() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let audioEngine = engine {
            audioEngine.stop()
            if let node = sourceNode {
                audioEngine.detach(node)
            }
            audioEngine.reset()
        }
        sourceNode = nil
        engine = nil
    }

    private func handleEngineConfigurationChange() {
        engineLock.lock()
        defer { engineLock.unlock() }
        guard isStarted else { return }
        _ = startEngineLocked()
    }
}
