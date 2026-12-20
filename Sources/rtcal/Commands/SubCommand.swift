import ArgumentParser
import Foundation
import RTCore
import RTFit
import RTProfile

extension Crossover.Slope: ExpressibleByArgument {}

/// `rtcal sub` (SB6): subwoofers and crossover of a stored profile (`docs/subwoofers.md`).
struct SubCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sub",
        abstract: "Subwoofers of a profile: crossover, output channel, level, delay, polarity, alignment.",
        discussion: """
        A profile's main pair plus up to \(BassManagement.maxSubwoofers) subwoofers on other output channels of \
        the same device. The subs get the mean of left and right through the crossover low-pass; the mains are \
        high-passed unless --full-range-mains. The crossover and the subs' level, delay and polarity stay on while \
        correction is bypassed.

        Aligning: measure the mains and the sub separately at the listening position, full range, each with the \
        loopback timing reference (`measure --out-channel <ch> --loopback-channel <ch>`), then \
        `rtcal sub align Desk --mains mains.json --sub sub.json --apply`.
        """,
        subcommands: [Show.self, Set.self, Remove.self, Align.self],
        defaultSubcommand: Show.self)

    struct SubInfo: Encodable {
        var index: Int
        var name: String
        var outputChannel: Int
        var levelDB: Double
        var delayMS: Double
        var inverted: Bool
        var filterCount: Int
        var preampDB: Double
    }

    struct Info: Encodable {
        var profile: String
        var active: Bool
        var crossoverHz: Double?
        var slope: String?
        var highPassMains: Bool?
        var subwoofers: [SubInfo]
        var mainsDelayMS: [Double]
        var summary: String
    }

    static func info(_ p: Profile) -> Info {
        let bm = p.bassManagement
        return Info(profile: p.name, active: bm?.isActive ?? false, crossoverHz: bm?.crossover.frequency,
                    slope: bm?.crossover.slope.rawValue, highPassMains: bm?.highPassMains,
                    subwoofers: (bm?.subwoofers ?? []).enumerated().map { i, s in
                        SubInfo(index: i, name: s.name, outputChannel: s.outputChannel, levelDB: s.levelDB, delayMS: s.delayMS,
                                inverted: s.inverted, filterCount: s.eq.filters.count, preampDB: s.eq.preampDB)
                    },
                    mainsDelayMS: [p.alignment.left.delayMS, p.alignment.right.delayMS],
                    summary: bm?.summary ?? "None")
    }

    static func human(_ i: Info) -> String {
        guard i.active else { return "\"\(i.profile)\": no subwoofers" }
        var lines = ["\"\(i.profile)\": \(i.summary)"]
        for s in i.subwoofers {
            lines.append("  [\(s.index)] \(s.name) on output \(s.outputChannel + 1): level \(Fmt.db(s.levelDB, 1)) dB, "
                         + "delay \(String(format: "%.2f", s.delayMS)) ms\(s.inverted ? ", inverted" : ""), "
                         + "EQ \(s.filterCount) filters, preamp \(Fmt.db(s.preampDB, 1)) dB")
        }
        lines.append("  Mains delay: L \(String(format: "%.2f", i.mainsDelayMS[0])) ms, R \(String(format: "%.2f", i.mainsDelayMS[1])) ms")
        return lines.joined(separator: "\n")
    }

    static func save(_ p: Profile, in store: ProfileStore) throws -> Profile {
        do { return try store.save(p) } catch {
            throw CLIError.failure("Cannot save profile: \(error.localizedDescription)", code: "io-error")
        }
    }

    // MARK: show

    struct Show: CalCommand {
        static let configuration = CommandConfiguration(commandName: "show", abstract: "Show a profile's subwoofers and crossover.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String

        func execute(_ io: CommandIO) throws {
            let p = try ProfileSupport.resolve(profile, in: context.profileStore)
            let i = SubCommand.info(p)
            try io.emit(i) { SubCommand.human(i) }
        }
    }

    // MARK: set

    struct Set: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Add a subwoofer or change one, and the crossover.",
            discussion: """
            --index picks the sub (default 0); an index one past the last adds a sub and needs --channel. \
            Options not given keep their value.
            """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @Option(help: "Which subwoofer (0-based).") var index = 0
        @Option(help: "0-based output channel of the device the sub is connected to.") var channel: Int?
        @Option(help: "Display name of the sub.") var name: String?
        @Option(help: "Crossover frequency, Hz (\(Int(Crossover.frequencyRange.lowerBound))–\(Int(Crossover.frequencyRange.upperBound))).") var crossover: Double?
        @Option(help: "Crossover slope.") var slope: Crossover.Slope?
        @Flag(inversion: .prefixedNo, help: "High-pass the mains at the crossover (--no-high-pass-mains: full-range mains).") var highPassMains: Bool?
        @Option(help: "Sub level, dB (\(Int(Subwoofer.levelRange.lowerBound))…+\(Int(Subwoofer.levelRange.upperBound))).") var level: Double?
        @Option(help: "Sub delay, ms (0–10).") var delay: Double?
        @Flag(inversion: .prefixedNo, help: "Invert the sub's polarity.") var invert: Bool?

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            var p = try ProfileSupport.resolve(profile, in: store)
            var bm = p.bassManagement ?? BassManagement()
            guard index >= 0, index <= bm.subwoofers.count else {
                throw CLIError.usage("--index \(index): the profile has \(bm.subwoofers.count) subwoofer(s); use 0…\(bm.subwoofers.count)")
            }
            if index == bm.subwoofers.count {
                guard let channel else { throw CLIError.usage("Adding a subwoofer needs --channel") }
                guard bm.subwoofers.count < BassManagement.maxSubwoofers else {
                    throw CLIError.usage("A profile holds at most \(BassManagement.maxSubwoofers) subwoofers")
                }
                bm.subwoofers.append(Subwoofer(outputChannel: channel))
            }
            var s = bm.subwoofers[index]
            if let channel {
                guard channel >= 0 else { throw CLIError.usage("--channel must be ≥ 0") }
                s.outputChannel = channel
            }
            if let name { s.name = name }
            if let level { s.levelDB = level }
            if let delay { s.delayMS = delay }
            if let invert { s.inverted = invert }
            bm.subwoofers[index] = s
            if let crossover { bm.crossover.frequency = crossover }
            if let slope { bm.crossover.slope = slope }
            if let highPassMains { bm.highPassMains = highPassMains }
            if bm.subwoofers.filter({ $0.outputChannel == s.outputChannel }).count > 1 {
                throw CLIError.usage("Output \(s.outputChannel + 1) is already used by another subwoofer of this profile")
            }
            p.bassManagement = bm
            p = try SubCommand.save(p, in: store)
            let i = SubCommand.info(p)
            try io.emit(i) { SubCommand.human(i) }
        }
    }

    // MARK: remove

    struct Remove: CalCommand {
        static let configuration = CommandConfiguration(commandName: "remove", abstract: "Remove one subwoofer, or all of them.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @Option(help: "Which subwoofer (0-based).") var index: Int?
        @Flag(help: "Remove every subwoofer and the crossover.") var all = false

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            var p = try ProfileSupport.resolve(profile, in: store)
            guard all || index != nil else { throw CLIError.usage("Give --index or --all") }
            if all {
                p.bassManagement = nil
            } else if let index {
                guard var bm = p.bassManagement, bm.subwoofers.indices.contains(index) else {
                    throw CLIError.usage("The profile has no subwoofer \(index)")
                }
                bm.subwoofers.remove(at: index)
                p.bassManagement = bm.isActive ? bm : nil
            }
            p = try SubCommand.save(p, in: store)
            let i = SubCommand.info(p)
            try io.emit(i) { SubCommand.human(i) }
        }
    }

    // MARK: align

    struct Align: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "align",
            abstract: "Find a sub's level, delay and polarity from two measurements.",
            discussion: """
            Both measurements must be full range (no crossover), at the listening position, with the loopback \
            timing reference (their files carry the acoustic delay; their phase is referenced to it). Every \
            delay within ±10 ms and both polarities are tried; the one whose predicted sum loses least against a \
            perfect sum over an octave either side of the crossover wins. A late sub delays the mains instead \
            (both channels, keeping their own left/right offset). --apply stores the result in the profile.
            """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @Option(help: "Measurement of the main speakers (both playing, or one of them).") var mains: String
        @Option(help: "Measurement of the subwoofer alone.") var sub: String
        @Option(help: "Which subwoofer of the profile (0-based).") var index = 0
        @Flag(help: "Store the level, delay and polarity in the profile.") var apply = false

        struct Output: Encodable {
            var levelDB: Double
            var relativeDelayMS: Double
            var subDelayMS: Double
            var mainsDelayMS: Double
            var inverted: Bool
            var lossDB: Double
            var worstLossDB: Double
            var worstLossHz: Double
            var otherPolarityLossDB: Double
            var predictedSum: FrequencyResponse
            var warnings: [String]
            var applied: Bool
            var profile: Info
        }

        /// The measurement's response with its phase referenced to the loopback arrival (the file's phase is relative
        /// to its own impulse peak; the acoustic delay restores the shared time base).
        static func timeReferenced(_ doc: MeasurementDocument, path: String) throws -> FrequencyResponse {
            guard let ph = doc.response.phaseDeg else {
                throw CLIError.failure("\(path) has no phase (a moving-mic or imported magnitude-only measurement); "
                                       + "measure with a sweep", code: "no-phase")
            }
            guard let delay = doc.acousticDelaySeconds else {
                throw CLIError.failure("\(path) has no acoustic delay: measure with the loopback timing reference "
                                       + "(--loopback-channel)", code: "no-timing-reference")
            }
            let r = doc.response
            let shifted = zip(r.frequencies, ph).map { FrequencyResponse.wrapPhase($1 - 360 * $0 * delay) }
            return FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB, phaseDeg: shifted)
        }

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            var p = try ProfileSupport.resolve(profile, in: store)
            guard var bm = p.bassManagement, bm.subwoofers.indices.contains(index) else {
                throw CLIError.usage("\"\(p.name)\" has no subwoofer \(index): add one with `rtcal sub set \(profile) --channel <ch>`")
            }
            let m = try Self.timeReferenced(MeasurementDocument.load(mains), path: mains)
            let s = try Self.timeReferenced(MeasurementDocument.load(sub), path: sub)
            let r: SubwooferAlignment
            do {
                r = try SubwooferAlignment.solve(mains: m, sub: s, options: .init(
                    crossover: bm.crossover, highPassMains: bm.highPassMains, levelRange: Subwoofer.levelRange))
            } catch let e as SubwooferAlignment.SolveError {
                throw CLIError.failure(e.description, code: "cannot-align")
            }
            var warnings = r.warnings
            if apply {
                bm.subwoofers[index].levelDB = r.levelDB
                bm.subwoofers[index].delayMS = r.subDelayMS
                bm.subwoofers[index].inverted = r.inverted
                p.bassManagement = bm
                // Mains: the earlier of the two gets `mainsDelayMS`, their left/right offset is kept.
                let a = p.alignment
                let shift = r.mainsDelayMS - min(a.left.delayMS, a.right.delayMS)
                let wantL = a.left.delayMS + shift, wantR = a.right.delayMS + shift
                p.alignment.left.delayMS = wantL
                p.alignment.right.delayMS = wantR
                if p.alignment.left.delayMS != wantL || p.alignment.right.delayMS != wantR {
                    warnings.append("the mains' delay was clamped to 10 ms; the sub is not fully aligned")
                }
                p = try SubCommand.save(p, in: store)
            }
            warnings.forEach { io.warn($0) }
            let out = Output(levelDB: r.levelDB, relativeDelayMS: r.relativeDelayMS, subDelayMS: r.subDelayMS,
                             mainsDelayMS: r.mainsDelayMS, inverted: r.inverted, lossDB: r.lossDB, worstLossDB: r.worstLossDB,
                             worstLossHz: r.worstLossFrequency, otherPolarityLossDB: r.otherPolarityLossDB,
                             predictedSum: r.predictedSum, warnings: warnings, applied: apply, profile: SubCommand.info(p))
            try io.emit(out) {
                var lines = [String(format: "Sub level %@ dB, %@, polarity %@", Fmt.db(r.levelDB, 1),
                                    r.relativeDelayMS >= 0 ? String(format: "sub delayed %.2f ms", r.subDelayMS)
                                                          : String(format: "mains delayed %.2f ms (the sub is farther)", r.mainsDelayMS),
                                    r.inverted ? "inverted" : "normal")]
                lines.append(String(format: "Summation loss around %.0f Hz: %.2f dB mean, worst %.1f dB at %.0f Hz (other polarity: %.2f dB)",
                                    bm.crossover.frequency, r.lossDB, r.worstLossDB, r.worstLossFrequency, r.otherPolarityLossDB))
                for w in warnings { lines.append("warning: \(w)") }
                lines.append(apply ? "Saved to \"\(p.name)\"." : "Not saved (--apply to store it in the profile).")
                return lines.joined(separator: "\n")
            }
        }
    }
}
