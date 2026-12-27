import Foundation
import MacDMModels

/// Default track choices (spec/08 sections 3.3 and 4.2). Pure.
public enum MediaDefaults {
    /// Video: the greatest height within the preferred one, then the highest bitrate, then the codec
    /// that plays in most places. Audio: the stream's own default for HLS, the system language for
    /// DASH. No subtitles.
    public static func selection(for manifest: MediaManifest, settings: Settings, locale: Locale = .current) -> MediaSelection {
        MediaSelection(videoID: video(manifest.videoOptions, maximumHeight: settings.preferredVideoHeight)?.id,
                       audioIDs: audio(manifest, locale: locale).map { [$0.id] } ?? [], container: settings.mediaContainer)
    }

    static func video(_ options: [VideoOption], maximumHeight: Int) -> VideoOption? {
        var allowed = options
        if maximumHeight > 0 {
            // An unknown height may be anything, so it does not count as within the limit if others do.
            allowed = options.filter { $0.height.map { $0 <= maximumHeight } ?? false }
            if allowed.isEmpty {
                let lowest = options.compactMap(\.height).min()
                allowed = options.filter { $0.height == lowest }
            }
        }
        // The first of equals wins, as `max(by:)` would not promise.
        return allowed.reduce(nil as VideoOption?) { best, option in
            guard let best else { return option }
            return rank(option).lexicographicallyPrecedes(rank(best)) || rank(option) == rank(best) ? best : option
        }
    }

    private static func rank(_ option: VideoOption) -> [Int] {
        [option.height ?? 0, option.bitrate ?? 0, compatibility(option.codecs)]
    }

    private static func compatibility(_ codecs: [String]) -> Int {
        let names = codecs.map { $0.lowercased() }
        if names.contains(where: { $0.hasPrefix("avc1") || $0.hasPrefix("avc3") }) { return 2 }
        return names.contains { $0.hasPrefix("hvc1") || $0.hasPrefix("hev1") } ? 1 : 0
    }

    private static func audio(_ manifest: MediaManifest, locale: Locale) -> AudioOption? {
        let options = manifest.audioOptions
        guard manifest.kind == .dash else { return options.first(where: \.isDefault) ?? options.first }
        let language = locale.language.languageCode?.identifier
        let matching = options.filter { $0.language.flatMap { Locale.Language(identifier: $0).languageCode?.identifier } == language && language != nil }
        // The manifest has several adaptation sets for some languages; the right one is marked.
        if let marked = (matching.isEmpty ? options.filter { $0.language == options.first?.language } : matching).first(where: \.isDefault) { return marked }
        let first = matching.isEmpty ? options.filter { $0.language == options.first?.language } : matching
        return first.reduce(nil as AudioOption?) { best, option in (option.bitrate ?? 0) > (best?.bitrate ?? -1) ? option : best }
    }
}
