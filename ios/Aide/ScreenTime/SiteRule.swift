import Foundation

/// Websites in a lock's, a limit's or a ration's list, kept beside the Mac apps' bundle IDs as plain strings (the
/// server keeps them as they are, `docs/API.md`, "Lists"):
/// - "site:youtube.com": the whole site, its subdomains too (music.youtube.com).
/// - "site:youtube.com/shorts": only the pages under /shorts.
/// - "site:youtube.com/": only the home page (the feed).
/// - "allow:youtube.com/watch": stays open while the same list covers the site (an exception, that list's only:
///   another list covering the site still holds it).
/// - "site:youtube.com/@name": a YouTube channel, its page and (in the browser extension, which sees whose video a
///   page is) its videos; "allow:youtube.com/@name" lets them through.
/// - "mode:only" (`only`, put in by the Mac for a list with `only`): the list is an allow list, so everything but
///   its apps and sites is covered.
/// Shared by the Mac (`MacShield`, Aide's browser extension) and the phone's tests; the extension's `rules.js` reads
/// them the same way.
enum MacSites {
    static let prefix = "site:"
    static let allowPrefix = "allow:"
    /// The entries are an allow list's: what's on it stays open, everything else is covered.
    static let only = "mode:only"

    static func entry(_ site: String) -> String { prefix + site }

    /// A page as an entry to check: "site:youtube.com/shorts/abc" (no query, nil for what isn't a web page).
    static func entry(for url: URL) -> String? {
        guard let host = host(of: url) else { return nil }
        let path = url.path(percentEncoded: false)
        return prefix + host + (path.isEmpty ? "/" : path)
    }

    /// What follows "site:" ("youtube.com", "youtube.com/shorts"), nil for an app or an allow.
    static func site(of entry: String) -> String? {
        entry.hasPrefix(prefix) ? String(entry.dropFirst(prefix.count)) : nil
    }

    /// What follows "allow:", nil otherwise.
    static func allowed(of entry: String) -> String? {
        entry.hasPrefix(allowPrefix) ? String(entry.dropFirst(allowPrefix.count)) : nil
    }

    static func isWeb(_ entry: String) -> Bool { site(of: entry) != nil || allowed(of: entry) != nil }

    /// The list covers this app, or this page: one of its sites takes it in ("site:music.youtube.com/x" under
    /// "site:youtube.com"), and none of its allows lets it out. A site with no page ("site:youtube.com", as the
    /// usage counts it) is taken only by a whole-site entry.
    static func covers(_ entries: Set<String>, _ id: String) -> Bool {
        if entries.contains(only) { return !lets(entries, id) }
        guard let page = site(of: id).flatMap(Pattern.init) else { return entries.contains(id) }
        let taken = entries.contains { site(of: $0).flatMap(Pattern.init)?.takes(page) == true }
        return taken && !entries.contains { allowed(of: $0).flatMap(Pattern.init)?.takes(page) == true }
    }

    /// An allow list lets this app or page through: it's on the list (a site or an allow taking the page in). A
    /// site with no page (as the usage counts it) goes through when any entry is on that site.
    static func lets(_ entries: Set<String>, _ id: String) -> Bool {
        guard let page = site(of: id).flatMap(Pattern.init) else { return entries.contains(id) }
        let listed = entries.compactMap { site(of: $0) ?? allowed(of: $0) }.compactMap(Pattern.init)
        if page.path == nil { return listed.contains { $0.host == page.host || page.host.hasSuffix("." + $0.host) } }
        return listed.contains { $0.takes(page) }
    }

    /// A YouTube video page ("site:youtube.com/watch", "site:youtube.com/shorts/abc"): whose it is decides when a
    /// list names channels, and only the browser extension sees that.
    static func isVideo(_ entry: String) -> Bool {
        guard let page = site(of: entry).flatMap(Pattern.init), page.host == "youtube.com", let path = page.path else {
            return false
        }
        return path == "/watch" || path.hasPrefix("/watch/") || path.hasPrefix("/shorts/")
    }

    /// The entry names a YouTube channel ("site:youtube.com/@name", "allow:youtube.com/@name").
    static func namesChannel(_ entry: String) -> Bool {
        (site(of: entry) ?? allowed(of: entry))?.lowercased().hasPrefix("youtube.com/@") == true
    }

    /// The host of a web address, without "www.", "m." or "mobile.", nor a dot at its end ("youtube.com." is the same
    /// site to a browser).
    static func host(of url: URL) -> String? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var host = url.host()?.lowercased() else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        for prefix in ["www.", "m.", "mobile."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        return host.contains(".") ? host : nil
    }

    /// A site as typed: "YouTube.com", "youtube.com/shorts", "https://www.youtube.com/" (the home page), or nil.
    /// The query and anything after # go.
    static func site(typed: String) -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" "),
              let url = URL(string: text.contains("://") ? text : "https://\(text)"), let host = host(of: url) else {
            return nil
        }
        var path = url.path(percentEncoded: false)
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return host + path.lowercased()
    }

    /// How an entry reads: "youtube.com", "youtube.com/shorts", "youtube.com home page".
    static func name(_ site: String) -> String {
        site.hasSuffix("/") ? String(site.dropLast()) + " home page" : site
    }

    /// A site with its pages: the host, and nil (all of it), "/" (the home page) or "/shorts" (under it).
    struct Pattern: Equatable {
        let host: String
        let path: String?

        init?(_ text: String) {
            let text = text.lowercased()
            let slash = text.firstIndex(of: "/")
            host = String(text[..<(slash ?? text.endIndex)])
            guard !host.isEmpty else { return nil }
            if let slash {
                var path = String(text[slash...])
                if path.count > 1, path.hasSuffix("/") { path.removeLast() }
                self.path = path
            } else {
                path = nil
            }
        }

        /// The page is one of this pattern's: the same host or under it, then the same pages.
        func takes(_ page: Pattern) -> Bool {
            guard page.host == host || page.host.hasSuffix("." + host) else { return false }
            guard let path else { return true }
            guard let other = page.path else { return false }
            if path == "/" { return other == "/" }
            return other == path || other.hasPrefix(path + "/")
        }
    }
}
