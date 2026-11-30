import Foundation

/// Turns a display name into a `RemoteID` (01 §3.0: `^[a-z][a-z0-9_]{0,31}$`), unique among `existing`.
/// The id is also the rclone remote name, the config file stem and the VFS cache key, so it is made once in
/// `RemoteStore.add` and never changes, even when the display name does (01 §3.3, §4.3).
public enum RemoteIDSlugger {
    public static let maxLength = 32
    /// Used when nothing usable is left of the display name.
    public static let fallback = "remote"

    public static func slug(for displayName: String, existing: Set<RemoteID>) -> RemoteID {
        let base = baseSlug(displayName)
        guard existing.contains(base) else { return base }
        var counter = 2
        while true {
            let suffix = "_\(counter)"
            let candidate = trimUnderscores(String(base.prefix(maxLength - suffix.count))) + suffix
            if !existing.contains(candidate) { return candidate }
            counter += 1
        }
    }

    public static func isValid(_ id: RemoteID) -> Bool {
        guard let first = id.unicodeScalars.first, (1...maxLength).contains(id.unicodeScalars.count),
              ("a"..."z").contains(first) else { return false }
        return id.unicodeScalars.allSatisfy(isAllowed)
    }

    // MARK: - Internals

    private static func baseSlug(_ name: String) -> RemoteID {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var slug = ""
        for scalar in folded.unicodeScalars {
            if isAllowed(scalar), scalar != "_" {
                slug.unicodeScalars.append(scalar)
            } else if !slug.hasSuffix("_") {
                slug += "_"
            }
        }
        slug = trimUnderscores(slug)
        if slug.isEmpty { return fallback }
        if let first = slug.unicodeScalars.first, ("0"..."9").contains(first) { slug = "r_" + slug }
        return trimUnderscores(String(slug.prefix(maxLength)))
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "_"
    }

    private static func trimUnderscores(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }
}
