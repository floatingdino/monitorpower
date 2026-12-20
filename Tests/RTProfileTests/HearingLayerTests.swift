import Foundation
import RTCore
import XCTest
@testable import RTProfile

/// HL1: hearing settings (lenient Codable, clamping), the half-gain rule and tapers, the fixed peaking bank's fit,
/// the tinnitus notch, and per-ear / averaged composition onto a profile with the preamp never raised.
final class HearingLayerTests: XCTestCase {
    private let fs = 48_000.0
    private let fitted = [PEQFilter(kind: .peaking, frequency: 60, gainDB: 4, q: 2),
                          PEQFilter(kind: .peaking, frequency: 300, gainDB: -5, q: 3),
                          PEQFilter(kind: .peaking, frequency: 3000, gainDB: 2, q: 1.5)]
    private var headroom: ToneTrimComposer.Headroom { ToneTrimComposer.steadyStateHeadroom(sampleRate: fs) }

    // Audiograms used by the fit tests.
    private let flatMild = Audiogram(thresholds: [250: 35, 500: 35, 1000: 35, 2000: 35, 3000: 35, 4000: 35, 6000: 35, 8000: 35])
    private let sloping = Audiogram(thresholds: [250: 10, 500: 15, 1000: 25, 2000: 40, 3000: 50, 4000: 55, 6000: 60, 8000: 65])
    private let notched4k = Audiogram(thresholds: [250: 10, 500: 10, 1000: 15, 2000: 20, 3000: 40, 4000: 55, 6000: 35, 8000: 20])
    private let leftEar = Audiogram(thresholds: [250: 15, 500: 15, 1000: 20, 2000: 30, 4000: 45, 8000: 50])
    private let rightEar = Audiogram(thresholds: [250: 30, 500: 40, 1000: 50, 2000: 55, 4000: 60, 8000: 70])

    private func fitGrid() -> [Double] { FrequencyGrid.logSpaced(fmin: 250, fmax: 8_000, pointsPerOctave: 24) }

    private func bankResponse(_ filters: [PEQFilter], _ grid: [Double]) -> [Double] {
        FilterCascade.response(filters: filters, frequencies: grid, sampleRate: fs).magnitudeDB
    }

    private func maxFitError(_ bank: [PEQFilter], target: (Double) -> Double) -> Double {
        let grid = fitGrid()
        return zip(bankResponse(bank, grid), grid.map(target)).map { abs($0 - $1) }.max() ?? 0
    }

    // MARK: Settings

    func testAudiogramClampsAndDropsBadEntries() {
        let a = Audiogram(thresholds: [1000: 130, 2000: -40, 4000: .nan, 5: 30, 30_000: 30, 500: 45])
        XCTAssertEqual(a.thresholds, [1000: 120, 2000: -10, 500: 45])
        var b = a
        b[8000] = 500
        XCTAssertEqual(b[8000], 120, "setting clamps too")
        XCTAssertTrue(Audiogram.empty.isEmpty)
    }

    func testAudiogramInterpolatesOnLogFrequencyAndHolds() throws {
        let a = Audiogram(thresholds: [1000: 20, 4000: 60])
        XCTAssertEqual(try XCTUnwrap(a.interpolatedThreshold(at: 2000)), 40, accuracy: 1e-9, "one octave of two = half way")
        XCTAssertEqual(a.interpolatedThreshold(at: 250), 20, "held below the lowest point")
        XCTAssertEqual(a.interpolatedThreshold(at: 8000), 60, "held above the highest point")
        XCTAssertNil(Audiogram.empty.interpolatedThreshold(at: 1000))
    }

    func testCodableRoundTripsAndIsLenient() throws {
        let s = HearingSettings(enabled: true, left: sloping, right: notched4k, sameForBothEars: false, applyToSpeakers: true,
                                notch: TinnitusNotch(enabled: true, frequencyHz: 6000))
        let data = try JSONEncoder().encode(s)
        XCTAssertEqual(try JSONDecoder().decode(HearingSettings.self, from: data), s)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\"4000\":55"), json)

        // Empty object: all defaults.
        XCTAssertEqual(try JSONDecoder().decode(HearingSettings.self, from: Data("{}".utf8)), .off)
        // Garbage fields, bad keys and out-of-range values.
        let messy = """
        {"enabled": "yes", "left": {"thresholds": {"250": 200, "abc": 30, "1000": "loud", " 2000 ": 40}},
         "right": 7, "sameForBothEars": true, "notch": {"enabled": true, "frequencyHz": 40000}, "future": 1}
        """
        let d = try JSONDecoder().decode(HearingSettings.self, from: Data(messy.utf8))
        XCTAssertFalse(d.enabled)
        XCTAssertEqual(d.left.thresholds, [250: 120, 2000: 40])
        XCTAssertEqual(d.right, .empty)
        XCTAssertTrue(d.sameForBothEars)
        XCTAssertEqual(d.notch, TinnitusNotch(enabled: true, frequencyHz: 12_000))
        XCTAssertEqual(TinnitusNotch(frequencyHz: 200).frequencyHz, 1_000)
        XCTAssertEqual(try JSONDecoder().decode(TinnitusNotch.self, from: Data("{}".utf8)), TinnitusNotch())
        XCTAssertFalse(TinnitusNotch().enabled, "notch off by default")
    }

    func testScopeAndSameForBothEars() {
        var s = HearingSettings(enabled: true, left: sloping, right: notched4k)
        XCTAssertEqual(s.audiogram(for: .right), notched4k)
        s.sameForBothEars = true
        XCTAssertEqual(s.audiogram(for: .right), sloping)
        XCTAssertTrue(s.isActive(for: .headphones))
        XCTAssertFalse(s.isActive(for: .speakers))
        XCTAssertFalse(s.isActive(for: .other))
        s.applyToSpeakers = true
        XCTAssertTrue(s.isActive(for: .speakers))
        XCTAssertTrue(s.isActive(for: .other))
        s.enabled = false
        XCTAssertFalse(s.isActive(for: .headphones))
        XCTAssertFalse(HearingSettings(enabled: true).isActive(for: .headphones), "nothing set up")
        XCTAssertTrue(HearingSettings(enabled: true, notch: TinnitusNotch(enabled: true)).isActive(for: .headphones),
                      "the notch alone counts")
        XCTAssertFalse(HearingSettings(enabled: true, notch: TinnitusNotch(enabled: false)).isActive(for: .headphones))
    }

    // MARK: Gain rule

    func testHalfGainRule() {
        XCTAssertEqual(HearingLayer.gain(forThresholdDB: -10), 0)
        XCTAssertEqual(HearingLayer.gain(forThresholdDB: 0), 0)
        XCTAssertEqual(HearingLayer.gain(forThresholdDB: 20), 0, "≤ 20 dB HL → no gain")
        XCTAssertEqual(HearingLayer.gain(forThresholdDB: 30), 5)
        XCTAssertEqual(HearingLayer.gain(forThresholdDB: 35), 7.5)
        XCTAssertEqual(HearingLayer.gain(forThresholdDB: 40), 10)
        XCTAssertEqual(HearingLayer.gain(forThresholdDB: 90), 10, "capped at +10 dB")
        XCTAssertEqual(HearingLayer.gain(forThresholdDB: .infinity), 0)
    }

    func testTapers() {
        let a = Audiogram(thresholds: [250: 40, 1000: 40, 8000: 36])   // 10 dB at 250, 8 dB at 8k
        XCTAssertEqual(HearingLayer.gain(a, at: 100), 0)
        XCTAssertEqual(HearingLayer.gain(a, at: 125), 0)
        XCTAssertEqual(HearingLayer.gain(a, at: 125 * pow(2, 0.5)), 5, accuracy: 1e-9, "half way (log f) down the low taper")
        XCTAssertEqual(HearingLayer.gain(a, at: 250), 10, accuracy: 1e-9)
        XCTAssertEqual(HearingLayer.gain(a, at: 8000), 8, accuracy: 1e-9)
        XCTAssertEqual(HearingLayer.gain(a, at: 10_000), 8, accuracy: 1e-9, "8 kHz value held to 10 kHz")
        XCTAssertEqual(HearingLayer.gain(a, at: 10_000 * pow(1.6, 0.5)), 4, accuracy: 1e-9, "half way down the high taper")
        XCTAssertEqual(HearingLayer.gain(a, at: 16_000), 0)
        XCTAssertEqual(HearingLayer.gain(a, at: 20_000), 0)
        XCTAssertEqual(HearingLayer.gain(.empty, at: 1000), 0)
        // Never a cut, never above the cap, anywhere.
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)
        for g in HearingLayer.gainCurve(Audiogram(thresholds: [500: 120, 4000: -10]), frequencies: grid) {
            XCTAssertTrue((0...10).contains(g))
        }
    }

    func testPowerAverage() {
        XCTAssertEqual(HearingLayer.powerAverage(6, 6), 6, accuracy: 1e-12)
        XCTAssertEqual(HearingLayer.powerAverage(0, 0), 0, accuracy: 1e-12)
        XCTAssertEqual(HearingLayer.powerAverage(10, 0), 10 * log10(5.5), accuracy: 1e-12)
    }

    // MARK: Bank

    func testBankMatchesGainCurveWithinOneDB() {
        for (name, a) in [("flat mild", flatMild), ("sloping", sloping), ("notched 4 kHz", notched4k),
                          ("left", leftEar), ("right", rightEar)] {
            let bank = HearingLayer.bank(for: a, sampleRate: fs)
            XCTAssertFalse(bank.isEmpty, name)
            XCTAssertTrue(bank.allSatisfy { $0.kind == .peaking && $0.q == HearingLayer.bankQ }, name)
            XCTAssertTrue(bank.allSatisfy { HearingLayer.bankFrequencies.contains($0.frequency) }, name)
            let err = maxFitError(bank) { HearingLayer.gain(a, at: $0) }
            XCTAssertLessThanOrEqual(err, HearingLayer.bankToleranceDB, "\(name): max error \(err) dB")
        }
    }

    func testAsymmetricEarsFitSeparatelyAndAveragedCurveFits() {
        let s = HearingSettings(enabled: true, left: leftEar, right: rightEar, applyToSpeakers: true)
        let hp = HearingLayer.filters(for: s, kind: .headphones, sampleRate: fs)
        XCTAssertNotEqual(hp.left, hp.right)
        XCTAssertLessThanOrEqual(maxFitError(hp.left) { HearingLayer.gain(self.leftEar, at: $0) }, 1)
        XCTAssertLessThanOrEqual(maxFitError(hp.right) { HearingLayer.gain(self.rightEar, at: $0) }, 1)
        let sp = HearingLayer.filters(for: s, kind: .speakers, sampleRate: fs)
        XCTAssertEqual(sp.left, sp.right)
        XCTAssertLessThanOrEqual(maxFitError(sp.left) { HearingLayer.targetGain(s, ear: nil, at: $0) }, 1)
    }

    func testBankIsDeterministic() {
        XCTAssertEqual(HearingLayer.bank(for: sloping, sampleRate: fs), HearingLayer.bank(for: sloping, sampleRate: fs))
    }

    func testNearZeroBandsDropped() {
        // Loss only from 3 kHz up: the low bands have nothing to do.
        let a = Audiogram(thresholds: [250: 10, 500: 10, 1000: 10, 2000: 20, 3000: 35, 4000: 45, 6000: 55, 8000: 55])
        let bank = HearingLayer.bank(for: a, sampleRate: fs)
        XCTAssertTrue(bank.allSatisfy { abs($0.gainDB) >= HearingLayer.dropBelowDB })
        XCTAssertFalse(bank.contains { $0.frequency == 250 }, "\(bank)")
        XCTAssertFalse(bank.contains { $0.frequency == 500 }, "\(bank)")
        XCTAssertLessThanOrEqual(maxFitError(bank) { HearingLayer.gain(a, at: $0) }, 1)
        // Normal hearing: no filters at all.
        XCTAssertEqual(HearingLayer.bank(for: Audiogram(thresholds: [250: 5, 1000: 20, 4000: 15]), sampleRate: fs), [])
        XCTAssertEqual(HearingLayer.bank(for: .empty, sampleRate: fs), [])
    }

    // MARK: Notch

    func testNotchCentreDepthAndOneOctaveWidth() {
        let half = -HearingLayer.notchDepthDB / 2
        for f0 in [1_000.0, 2_500, 4_000, 6_000, 8_000, 12_000] {
            let n = HearingLayer.notchFilter(TinnitusNotch(enabled: true, frequencyHz: f0), sampleRate: fs)
            XCTAssertEqual(n.kind, .peaking)
            XCTAssertEqual(n.frequency, f0)
            let db: (Double) -> Double = { self.bankResponse([n], [$0])[0] }
            XCTAssertEqual(db(f0), -HearingLayer.notchDepthDB, accuracy: 0.01, "centre depth at \(f0)")
            // Half-depth crossings either side (bisection on log f; the cut falls monotonically towards the centre).
            func crossing(_ lo: Double, _ hi: Double) -> Double {
                var a = log(lo), b = log(hi)
                let aboveAtA = db(lo) > half
                for _ in 0..<60 {
                    let m = (a + b) / 2
                    if (db(exp(m)) > half) == aboveAtA { a = m } else { b = m }
                }
                return exp((a + b) / 2)
            }
            let f1 = crossing(f0 / 4, f0), f2 = crossing(f0, min(f0 * 4, 0.499 * fs))
            XCTAssertEqual(log2(f2 / f1), HearingLayer.notchBandwidthOctaves, accuracy: 0.05, "width at \(f0)")
            XCTAssertGreaterThan(db(f0 / 4), -2, "two octaves below is mostly untouched")
        }
    }

    // MARK: Composition onto a profile

    func testPerEarOnHeadphonesWithoutOverrides() {
        let p = Profile(name: "HD 600", kind: .headphones, filters: fitted, preampDB: -4)
        let s = HearingSettings(enabled: true, left: leftEar, right: rightEar, notch: TinnitusNotch(enabled: true, frequencyHz: 6000))
        let layer = HearingLayer.filters(for: s, kind: .headphones, sampleRate: fs)
        let e = p.applyingHearing(s, headroom: headroom)
        XCTAssertEqual(e.eq(for: .left).filters, fitted + layer.left)
        XCTAssertEqual(e.eq(for: .right).filters, fitted + layer.right)
        XCTAssertEqual(layer.left.last, HearingLayer.notchFilter(TinnitusNotch(enabled: true, frequencyHz: 6000), sampleRate: fs))
        XCTAssertEqual(layer.right.last?.gainDB, -HearingLayer.notchDepthDB, "notch on both channels")
        // Each ear's own need; both channels take the larger drop so the left/right balance never shifts.
        let need = AudioChannel.allCases.map { ToneTrimComposer.effective(p.baseEQ, shelves: layer[$0], headroom: headroom).preampDB }
        for ch in AudioChannel.allCases {
            XCTAssertLessThanOrEqual(e.eq(for: ch).preampDB, -4, "\(ch): preamp never raised")
            XCTAssertEqual(e.eq(for: ch).preampDB, need.min()!, accuracy: 1e-12, "\(ch): shared drop")
        }
        XCTAssertLessThan(need[1], need[0], "the right ear needs more headroom")
        XCTAssertEqual(e.id, p.id)
        XCTAssertEqual(e.name, p.name)
    }

    func testPerEarOnHeadphonesWithOverrides() {
        let rightFitted = [PEQFilter(kind: .peaking, frequency: 2000, gainDB: -3, q: 2)]
        var p = Profile(name: "IEM", kind: .headphones, filters: fitted, preampDB: -4)
        p.channelOverrides = ChannelOverrides(left: nil, right: EQSettings(preampDB: -2, filters: rightFitted))
        let s = HearingSettings(enabled: true, left: leftEar, right: rightEar)
        let layer = HearingLayer.filters(for: s, kind: .headphones, sampleRate: fs)
        let e = p.applyingHearing(s, headroom: headroom)
        XCTAssertEqual(e.eq(for: .left).filters, fitted + layer.left)
        XCTAssertEqual(e.eq(for: .right).filters, rightFitted + layer.right)
        XCTAssertLessThanOrEqual(e.eq(for: .right).preampDB, -2)
        XCTAssertLessThanOrEqual(e.eq(for: .left).preampDB, -4)
        XCTAssertEqual(e.eq(for: .right).preampDB - (-2), e.eq(for: .left).preampDB - (-4), accuracy: 1e-12,
                       "same drop on both channels: the stored L/R level difference is kept")

        // Same for both ears: composed in place, override structure kept.
        let same = HearingSettings(enabled: true, left: sloping, right: rightEar, sameForBothEars: true)
        let l2 = HearingLayer.filters(for: same, kind: .headphones, sampleRate: fs)
        XCTAssertEqual(l2.left, l2.right)
        let e2 = p.applyingHearing(same, headroom: headroom)
        XCTAssertEqual(e2.filters, fitted + l2.left)
        XCTAssertNil(e2.channelOverrides?.left)
        XCTAssertEqual(e2.channelOverrides?.right?.filters, rightFitted + l2.left)
    }

    func testAveragedOnSpeakers() {
        let p = Profile(name: "Desk", kind: .speakers, filters: fitted, preampDB: -3)
        let s = HearingSettings(enabled: true, left: leftEar, right: rightEar, applyToSpeakers: true)
        let e = p.applyingHearing(s, headroom: headroom)
        let layer = HearingLayer.filters(for: s, kind: .speakers, sampleRate: fs)
        XCTAssertEqual(layer.left, layer.right)
        XCTAssertTrue(e.isStereoLinked, "both channels get the same layer")
        XCTAssertEqual(e.filters, fitted + layer.left)
        XCTAssertLessThanOrEqual(e.preampDB, -3)
        // Without the speakers toggle nothing happens on speakers.
        var off = s
        off.applyToSpeakers = false
        XCTAssertEqual(p.applyingHearing(off, headroom: headroom), p)
    }

    func testPreampNeverAboveTrimsAlone() {
        var p = Profile(name: "HD 650", kind: .headphones, filters: fitted, preampDB: -4)
        p.trims = ToneTrims(bassDB: 4, trebleDB: 2)
        let trimmed = p.applyingTrims(headroom: headroom)
        for s in [HearingSettings(enabled: true, left: sloping, right: notched4k),
                  HearingSettings(enabled: true, left: flatMild, sameForBothEars: true),
                  HearingSettings(enabled: true, notch: TinnitusNotch(enabled: true, frequencyHz: 4000))] {
            let e = trimmed.applyingHearing(s, headroom: headroom)
            for ch in AudioChannel.allCases {
                XCTAssertLessThanOrEqual(e.eq(for: ch).preampDB, trimmed.eq(for: ch).preampDB)
                XCTAssertTrue(Array(e.eq(for: ch).filters.prefix(trimmed.eq(for: ch).filters.count)) == trimmed.eq(for: ch).filters,
                              "hearing goes after the trims")
            }
        }
        // A notch alone is a cut: it needs no extra headroom, so the preamp stays exactly where the trims put it.
        let notchOnly = trimmed.applyingHearing(HearingSettings(enabled: true, notch: TinnitusNotch(enabled: true)), headroom: headroom)
        XCTAssertEqual(notchOnly.preampDB, trimmed.preampDB)
    }

    func testDisabledOrEmptyReturnsProfileUnchanged() {
        var p = Profile(name: "HD 600", kind: .headphones, filters: fitted, preampDB: -4)
        p.channelOverrides = ChannelOverrides(right: EQSettings(preampDB: -5, filters: []))
        XCTAssertEqual(p.applyingHearing(.off, headroom: headroom), p)
        XCTAssertEqual(p.applyingHearing(HearingSettings(enabled: false, left: sloping, right: sloping), headroom: headroom), p)
        XCTAssertEqual(p.applyingHearing(HearingSettings(enabled: true), headroom: headroom), p)
        XCTAssertEqual(p.applyingHearing(HearingSettings(enabled: true, left: Audiogram(thresholds: [1000: 10])), headroom: headroom), p,
                       "normal hearing: no bands")
        XCTAssertEqual(p.applyingHearing(HearingFilters.none, headroom: headroom), p)
        XCTAssertEqual(HearingLayer.filters(for: .off, kind: .headphones), .none)
    }
}
