// SnapshotFilter.swift - compact, filtered pc_snapshot output
//
// A full snapshot of a busy window can run to hundreds of lines, most of them
// layout headings and static text an agent does not need to pick its next
// click. These options trim the text pc_snapshot already built; they never
// change what the snapshot reads or what ids are handed out, so an id seen in
// a compact view is the same id the full view shows.
//
//   pc_snapshot app:"Safari" compact:true               only things with an id, flat
//   pc_snapshot app:"Safari" roles:"button,textfield"   only those roles
//   pc_snapshot app:"Safari" contains:"submit"          only lines mentioning it
//
// Rules:
// - The first line (app and window title) always stays.
// - compact keeps lines that carry an id, drops headings and static text, and
//   removes the indentation. Added / removed / changed marks (+ - ~) stay.
// - roles keeps lines that carry an id and whose role is listed (button,
//   textfield, link, ...). It implies compact.
// - contains keeps lines whose text contains the phrase, ignoring case. On its
//   own it can also match static text, so a result label can still be found.
// - Filters combine: a line has to pass all of them.
// - Footnotes in parentheses stay, and one more says how many lines were shown.

import Foundation

public struct SnapshotFilter: Equatable {
    public var compact = false
    public var contains: String?
    /// Lowercased short roles as printed in a snapshot: button, textfield, link.
    public var roles: Set<String> = []

    public init(compact: Bool = false, contains: String? = nil, roles: Set<String> = []) {
        self.compact = compact
        self.contains = contains
        self.roles = roles
    }

    /// True when any option is set. An inactive filter returns the text unchanged.
    public var isActive: Bool { compact || contains != nil || !roles.isEmpty }

    /// Read the `compact`, `contains` and `roles` arguments of pc_snapshot.
    /// Blank values count as not given. `roles` is a comma separated list.
    public init(arguments args: [String: Any]) {
        let compactValue: Bool = switch args["compact"] {
        case let flag as Bool: flag
        case let text as String: ["true", "yes", "1"].contains(text.lowercased())
        default: false
        }
        let phrase = (args["contains"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rolesValue: [String] = switch args["roles"] {
        case let list as [String]: list
        case let text as String: text.split(separator: ",").map(String.init)
        default: []
        }
        self.init(
            compact: compactValue,
            contains: (phrase?.isEmpty ?? true) ? nil : phrase,
            roles: Set(rolesValue.map { Self.normalizeRole($0) }.filter { !$0.isEmpty })
        )
    }

    /// "AXButton", " Button " and "button" all mean button.
    static func normalizeRole(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        return (trimmed.hasPrefix("AX") ? String(trimmed.dropFirst(2)) : trimmed).lowercased()
    }

    // MARK: - Applying

    /// What a line of a snapshot is, as far as filtering cares.
    struct Line: Equatable {
        /// Diff mark ("+", "-", "~") or nil.
        var mark: String?
        /// The line without indentation and mark.
        var body: String
        /// Role printed after the id, for lines that carry one.
        var role: String?
        var hasID: Bool { role != nil }
    }

    static func read(_ raw: String) -> Line {
        var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
        var mark: String?
        if let first = rest.first, "+-~".contains(first), rest.dropFirst().first == " " {
            mark = String(first)
            rest = rest.dropFirst(2)
        }
        // "[e7] button ..." : an id is "e", digits, then "]".
        var role: String?
        if rest.hasPrefix("[e"), let close = rest.firstIndex(of: "]") {
            let digits = rest[rest.index(rest.startIndex, offsetBy: 2)..<close]
            if !digits.isEmpty, digits.allSatisfy(\.isNumber) {
                let after = rest[rest.index(after: close)...].drop { $0 == " " }
                role = String(after.prefix { !$0.isWhitespace }).lowercased()
            }
        }
        return Line(mark: mark, body: String(rest), role: role)
    }

    /// Filter a finished snapshot. The first line is the header, lines wrapped
    /// in parentheses at the end are footnotes, everything between is the list.
    public func apply(to text: String) -> String {
        guard isActive else { return text }
        let all = text.components(separatedBy: "\n")
        guard let header = all.first else { return text }
        let rest = all.dropFirst()
        let notes = rest.filter { $0.hasPrefix("(") }
        let body = rest.filter { !$0.hasPrefix("(") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        // Nothing listed (for example "no change since the last snapshot"): nothing to filter.
        guard !body.isEmpty else { return text }
        let needle = contains?.lowercased()

        var kept: [String] = []
        for raw in body {
            let line = Self.read(raw)
            let wantsIDs = compact || !roles.isEmpty
            if wantsIDs, !line.hasID { continue }
            if !roles.isEmpty, let role = line.role, !roles.contains(role) { continue }
            if let needle, !line.body.lowercased().contains(needle) { continue }
            let flat = line.mark.map { "\($0) \(line.body)" } ?? line.body
            kept.append(wantsIDs ? flat : raw)
        }

        var out = [header]
        if kept.isEmpty {
            out.append("(nothing matches that filter; the window has \(body.count) lines, call again without it)")
        } else {
            out += kept
        }
        out += notes
        if !kept.isEmpty {
            out.append("(filtered: \(kept.count) of \(body.count) lines shown; leave out compact, roles and contains for everything)")
        }
        return out.joined(separator: "\n")
    }
}
