import Foundation
import MPCurves
import MPProfile

/// T80: the short explainer behind the ⓘ button next to every target picker — what a target is, why a good speaker
/// doesn't measure flat in a room, and why "flat" isn't flat for headphones (ear gain, diffuse field). Pure content
/// plus the data for its one chart, so it is testable and the same everywhere it appears.
public enum TargetPrimer {
    /// Which part leads: the picker's context decides.
    public enum Topic: String, CaseIterable, Sendable {
        case speakers, headphones, all

        /// The topic for a profile kind.
        public init(kind: Profile.Kind?) {
            switch kind {
            case .speakers: self = .speakers
            case .headphones: self = .headphones
            case .other, nil: self = .all
            }
        }

        /// The topic for a target's category.
        public init(category: TargetCategory?) {
            switch category {
            case .room, .cinema: self = .speakers
            case .headphoneOverEar, .headphoneInEar: self = .headphones
            case .custom, nil: self = .all
            }
        }
    }

    /// One titled block of the explainer.
    public struct Section: Identifiable, Equatable, Sendable {
        public enum ID: String, Sendable { case whatIsATarget, speakers, earGain, neutral, preference, choosing }
        public let id: ID
        public let title: String
        public let paragraphs: [String]
        /// True for the section that carries the ear-gain chart.
        public var showsEarGainChart: Bool { id == .earGain }
    }

    public static let title = "About targets"

    /// The sections for `topic`, in reading order: the general one first, then the topic's own, then the rest.
    public static func sections(for topic: Topic) -> [Section] {
        let speakers: [Section] = [speakerSection]
        let headphones: [Section] = [earGainSection, neutralSection, preferenceSection]
        switch topic {
        case .speakers: return [whatIsATarget] + speakers + headphones + [choosing]
        case .headphones: return [whatIsATarget] + headphones + speakers + [choosing]
        case .all: return [whatIsATarget] + speakers + headphones + [choosing]
        }
    }

    static let whatIsATarget = Section(
        id: .whatIsATarget, title: "What a target is",
        paragraphs: [
            "A target is the response MonitorPower corrects towards, as the measuring microphone sees it. Only its "
                + "shape matters: it is level-matched to your measurement, so a target that rises in the bass means "
                + "\"more bass than the mids\", not \"louder\".",
            "A good target is not \"flat\". It is what a neutral system measures where the microphone is: in your "
                + "room for speakers, at the eardrum for headphones.",
        ])

    static let speakerSection = Section(
        id: .speakers, title: "Speakers: why the room isn't flat",
        paragraphs: [
            "At your seat you hear the speaker's direct sound plus its reflections from the room. A good speaker is "
                + "flat straight ahead, but it spreads sound in every direction in the bass and beams it forwards in "
                + "the treble. The room therefore returns more bass than treble, and a well-behaved speaker measures "
                + "with a gentle downward tilt, plus some extra bass from nearby walls and floor.",
            "The further away you sit, the more of what you hear is room: near-field monitors on a desk measure almost "
                + "flat, speakers across a living room tilt more. Correcting a tilted room to dead flat makes it sound "
                + "thin and bright.",
        ])

    static let earGainSection = Section(
        id: .earGain, title: "Headphones: why flat isn't flat",
        paragraphs: [
            "Before sound reaches your eardrum, your head, outer ear and ear canal reshape it. The head adds up to 3 dB "
                + "of treble as sound bounces off it. The bowl of the outer ear (the concha) resonates around 5 kHz. "
                + "The ear canal is a 25 mm tube closed by the eardrum: it resonates like a bottle around 2.7 kHz and "
                + "adds about 10 dB there. Together this \"ear gain\" lifts 2–5 kHz by 12–15 dB at the eardrum.",
            "You hear through this every day, so your brain treats it as neutral. Headphone measurements are taken at "
                + "an artificial eardrum, so they include it. A headphone that measured flat there would skip the "
                + "boost your ears normally add and sound dull and distant. A neutral headphone measures with the "
                + "same 3 kHz bump your ears would give real sound.",
        ])

    static let neutralSection = Section(
        id: .neutral, title: "Two meanings of neutral",
        paragraphs: [
            "Ear gain depends on where sound comes from, so \"neutral\" needs a reference sound field. Diffuse field "
                + "means sound arriving equally from every direction: the classic reference for an uncoloured "
                + "headphone. Speakers in a room means a calibrated stereo pair in a typical room: the headphone then "
                + "sounds like those speakers, including the room's natural bass.",
            "MP Over-Ear Flat (Diffuse) and MP Over-Ear Flat (Room) are these two references with nothing added; MP In-Ear "
                + "Flat is the room one for in-ear monitors.",
        ])

    static let preferenceSection = Section(
        id: .preference, title: "Taste: extra bass",
        paragraphs: [
            "Listening tests find most people like a little more bass from headphones than a neutral reference gives, "
                + "and more again from sealed in-ear monitors. MP Over-Ear and MP In-Ear add a bass shelf for that; the "
                + "Flat ones don't. About a fifth of listeners prefer less bass, so "
                + "trust your ears.",
            "Above about 8 kHz, ears and measurement rigs differ the most, from person to person and rig to rig. "
                + "Treat the top octave of any headphone target as approximate.",
        ])

    static let choosing = Section(
        id: .choosing, title: "Choosing",
        paragraphs: [
            "Speakers: MP Near-Field for a desk or small studio, MP Far-Field for a living room. Headphones: start "
                + "with MP Over-Ear or MP In-Ear; choose a Flat one for mixing or if the bass feels heavy. You can switch targets at any time without measuring again.",
        ])

    // MARK: Ear-gain chart

    /// One line of the ear-gain chart.
    public struct Series: Identifiable, Sendable {
        public enum ID: String, Sendable { case head, outerEar, eardrum }
        public let id: ID
        public let name: String
        /// (frequency Hz, level dB relative to the free field), 20 Hz–20 kHz.
        public let points: [(frequency: Double, db: Double)]
    }

    /// How a diffuse sound field builds up on the way to the eardrum: the head alone, plus the outer ear, plus the
    /// ear canal (computed from MonitorPower's ear model, so it matches the headphone targets).
    public static let earGainSeries: [Series] = {
        let model = EardrumModel(field: .diffuse)
        let fs = (0..<97).map { 20 * pow(1_000.0, Double($0) / 96) }
        let stages = fs.map { model.buildUp(frequency: $0) }
        let smooth = { (values: [Double]) -> [Double] in
            // A light 3-point smoothing: the chart illustrates, it isn't a measurement.
            values.indices.map { i in
                let lo = max(0, i - 1), hi = min(values.count - 1, i + 1)
                return values[lo...hi].reduce(0, +) / Double(hi - lo + 1)
            }
        }
        let series = { (id: Series.ID, name: String, values: [Double]) in
            Series(id: id, name: name, points: Array(zip(fs, smooth(values))).map { (frequency: $0.0, db: $0.1) })
        }
        return [
            series(.head, "Head", stages.map(\.head)),
            series(.outerEar, "+ outer ear", stages.map(\.outerEar)),
            series(.eardrum, "+ ear canal = at the eardrum", stages.map(\.eardrum)),
        ]
    }()

    /// The chart's level range, dB.
    public static let earGainRange: ClosedRange<Double> = -5...20

    /// A one-line description of the chart for VoiceOver.
    public static var earGainSummary: String {
        guard let drum = earGainSeries.last?.points, let peak = drum.max(by: { $0.db < $1.db }) else { return "" }
        let khz = (peak.frequency / 100).rounded() / 10
        return "Diffuse sound at the eardrum: flat in the bass, rising to +\(Int(peak.db.rounded())) dB near "
            + "\(khz.formatted()) kHz, mostly from the ear canal's resonance."
    }
}
