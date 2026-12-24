import Foundation

/// The sky behind a Set card's name (above the pile of record spines), chosen per set in Edit Cover
/// and saved in the playlist record as `setBackground` (the raw value). Shared by the Mac and the
/// iPhone so a set looks the same on both; each app draws it with its own SwiftUI view.
///
/// The skies are sampled from dusk / blue-hour photos: each runs from the top of the card down to
/// the "horizon", where the pile starts, so the records read as the dark ground under the sky.
public enum SetBackdrop: String, CaseIterable, Identifiable, Sendable {
    case dusk, blueHour, lastLight, coast, nightDrive, auto, graphite

    /// What a set shows until you pick something else.
    public static let standard: SetBackdrop = .dusk

    /// A saved choice (nil or unknown = the standard sky).
    public static func resolve(_ raw: String?) -> SetBackdrop {
        raw.flatMap(SetBackdrop.init(rawValue:)) ?? .standard
    }

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .dusk: "Dusk"
        case .blueHour: "Blue hour"
        case .lastLight: "Last light"
        case .coast: "Coast"
        case .nightDrive: "Night drive"
        case .auto: "Auto"
        case .graphite: "Graphite"
        }
    }

    /// An sRGB colour, 0…1.
    public struct RGB: Equatable, Sendable {
        public let r: Double, g: Double, b: Double
        public init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
        /// From 0…255 components.
        public init(_ r: Int, _ g: Int, _ b: Int) { self.init(Double(r) / 255, Double(g) / 255, Double(b) / 255) }

        var luminance: Double {
            let lin = { (c: Double) in c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
        }
        var saturation: Double {
            let hi = max(r, g, b), lo = min(r, g, b)
            return hi == 0 ? 0 : (hi - lo) / hi
        }
        func scaled(_ k: Double) -> RGB { RGB(r * k, g * k, b * k) }
    }

    /// A colour at a point of the sky: `at` 0 = the top of the card, 1 = the horizon.
    public struct Stop: Sendable {
        public let color: RGB
        public let at: Double
    }

    /// A soft elliptical light: centred at `x` across the card (0…1) and `dy` above the horizon (a
    /// share of the card's height), `width`/`height` as shares of the card.
    public struct Glow: Sendable {
        public let color: RGB
        public let opacity: Double
        public let x: Double
        public let dy: Double
        public let width: Double
        public let height: Double
    }

    /// The sky, top to horizon (empty for Auto, which is made from the set's own spines).
    public var sky: [Stop] {
        switch self {
        case .dusk:          // deep navy → indigo → a thin pink-orange horizon
            return [.init(color: RGB(14, 19, 64), at: 0), .init(color: RGB(28, 39, 102), at: 0.45),
                    .init(color: RGB(47, 53, 134), at: 0.72), .init(color: RGB(106, 67, 128), at: 0.88),
                    .init(color: RGB(200, 106, 104), at: 0.96), .init(color: RGB(236, 154, 108), at: 1)]
        case .blueHour:      // royal blue → violet → a magenta glow low down
            return [.init(color: RGB(34, 54, 200), at: 0), .init(color: RGB(47, 57, 207), at: 0.5),
                    .init(color: RGB(82, 54, 194), at: 0.76), .init(color: RGB(155, 67, 182), at: 0.92),
                    .init(color: RGB(217, 85, 164), at: 1)]
        case .lastLight:     // slate teal sky with thin cloud → dusty blue → a peach horizon
            return [.init(color: RGB(32, 46, 60), at: 0), .init(color: RGB(50, 78, 100), at: 0.45),
                    .init(color: RGB(82, 116, 134), at: 0.72), .init(color: RGB(124, 146, 148), at: 0.86),
                    .init(color: RGB(190, 136, 94), at: 0.96), .init(color: RGB(212, 124, 78), at: 1)]
        case .coast:         // a bright day by the sea: blue sky → haze → turquoise water
            return [.init(color: RGB(34, 88, 146), at: 0), .init(color: RGB(62, 126, 180), at: 0.42),
                    .init(color: RGB(112, 166, 198), at: 0.7), .init(color: RGB(156, 196, 208), at: 0.84),
                    .init(color: RGB(58, 168, 168), at: 0.94), .init(color: RGB(36, 138, 142), at: 1)]
        case .nightDrive:    // navy road sky → slate → a teal glow and a faint amber edge
            return [.init(color: RGB(14, 22, 44), at: 0), .init(color: RGB(24, 40, 72), at: 0.5),
                    .init(color: RGB(38, 62, 92), at: 0.78), .init(color: RGB(70, 106, 112), at: 0.92),
                    .init(color: RGB(142, 140, 96), at: 1)]
        case .graphite:      // the old neutral look, as a soft grey fall
            return [.init(color: RGB(96, 96, 100), at: 0), .init(color: RGB(66, 66, 70), at: 0.6),
                    .init(color: RGB(44, 44, 47), at: 1)]
        case .auto:
            return []
        }
    }

    /// Behind the spines, below the horizon (shows between them and when the pile is short).
    public var ground: RGB {
        switch self {
        case .dusk: RGB(18, 14, 12)
        case .blueHour: RGB(13, 16, 48)
        case .lastLight: RGB(14, 16, 12)
        case .coast: RGB(16, 40, 44)
        case .nightDrive: RGB(10, 12, 14)
        case .graphite: RGB(30, 30, 32)
        case .auto: RGB(12, 12, 16)
        }
    }

    /// Lights over the sky: a broad glow along the horizon and/or a small street light.
    public var glows: [Glow] {
        switch self {
        case .blueHour:
            return [Glow(color: RGB(236, 92, 168), opacity: 0.55, x: 0.3, dy: 0, width: 1.3, height: 0.4),
                    Glow(color: RGB(255, 176, 80), opacity: 0.8, x: 0.82, dy: 0.025, width: 0.1, height: 0.06)]
        case .nightDrive:
            return [Glow(color: RGB(255, 184, 92), opacity: 0.7, x: 0.64, dy: 0.03, width: 0.08, height: 0.05)]
        case .coast:
            return [Glow(color: RGB(255, 255, 255), opacity: 0.22, x: 0.75, dy: 0.45, width: 0.9, height: 0.35)]
        default:
            return []
        }
    }

    /// How strong the film grain is over the backdrop.
    public var grain: Double { self == .auto ? 0.22 : 0.08 }

    /// Auto: the set's most colourful spine tones (up to three), darkened so the white name stays
    /// readable; a neutral trio when the spines are all greys.
    public static func autoPalette(_ tones: [RGB]) -> [RGB] {
        let vivid = tones.filter { $0.saturation > 0.18 }.sorted { $0.saturation > $1.saturation }
        var picks = Array(vivid.prefix(3))
        if picks.isEmpty { picks = [RGB(70, 70, 78), RGB(48, 48, 56), RGB(90, 86, 84)] }
        while picks.count < 3 { picks.append(picks[picks.count % max(1, picks.count)]) }
        return picks.map { c in
            let l = c.luminance
            return l > 0.12 ? c.scaled(pow(0.12 / l, 1 / 2.2)) : c
        }
    }
}
