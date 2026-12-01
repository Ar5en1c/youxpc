import Testing
@testable import YouxPC

@Suite("pc_snapshot compact and filters")
struct SnapshotFilterTests {

    let snapshot = """
    Safari — "Checkout"
    toolbar
      [e1] button "Back"
      [e2] textfield "Address and search bar" = "shop.example.com"
    web "Checkout"
      "Order summary"
      [e7] textfield "Email" = "ada@example.test"
      [e8] checkbox "Gift wrap" (unchecked)
      [e9] button "Submit order"
      [e10] link "Terms and conditions"
      "Total: $42.00"
    """

    @Test("An unset filter returns the text untouched")
    func inactiveFilterChangesNothing() {
        #expect(SnapshotFilter().apply(to: snapshot) == snapshot)
        #expect(!SnapshotFilter().isActive)
    }

    @Test("compact keeps only lines with an id, flat, ids unchanged")
    func compactKeepsIdLines() {
        let out = SnapshotFilter(compact: true).apply(to: snapshot)
        let lines = out.components(separatedBy: "\n")
        #expect(lines[0] == "Safari — \"Checkout\"")
        #expect(lines.contains("[e7] textfield \"Email\" = \"ada@example.test\""))
        #expect(lines.contains("[e9] button \"Submit order\""))
        #expect(!out.contains("toolbar"))
        #expect(!out.contains("Order summary"))
        #expect(!out.contains("Total:"))
        #expect(!lines.contains { $0.hasPrefix(" ") })
        #expect(out.contains("(filtered: 6 of 10 lines shown"))
    }

    @Test("On a busy window compact is far shorter than the full list")
    func compactSavesText() {
        var lines = ["Safari — \"Busy\"", "web \"Busy\""]
        for row in 1...60 {
            lines.append("    \"Heading \(row)\"")
            lines.append("      \"Some static paragraph text for row \(row) that nobody clicks\"")
            lines.append("      [e\(row)] button \"Action \(row)\"")
        }
        let full = lines.joined(separator: "\n")
        let compact = SnapshotFilter(compact: true).apply(to: full)
        #expect(compact.components(separatedBy: "\n").filter { $0.hasPrefix("[e") }.count == 60)
        #expect(compact.count * 2 < full.count)
    }

    @Test("roles keeps one kind of control, with or without the AX prefix")
    func rolesFilter() {
        let out = SnapshotFilter(roles: ["button"]).apply(to: snapshot)
        #expect(out.contains("[e1] button \"Back\""))
        #expect(out.contains("[e9] button \"Submit order\""))
        #expect(!out.contains("[e7]"))
        #expect(!out.contains("[e10]"))
        let two = SnapshotFilter(arguments: ["roles": "AXCheckBox, Link"]).apply(to: snapshot)
        #expect(two.contains("[e8]") && two.contains("[e10]"))
        #expect(!two.contains("[e9]"))
    }

    @Test("contains matches ignoring case and can find static text")
    func containsFilter() {
        let out = SnapshotFilter(contains: "SUBMIT").apply(to: snapshot)
        #expect(out.contains("[e9] button \"Submit order\""))
        #expect(!out.contains("[e7]"))
        let total = SnapshotFilter(contains: "total").apply(to: snapshot)
        #expect(total.contains("\"Total: $42.00\""))
        #expect(!total.contains("[e9]"))
    }

    @Test("Filters combine: a line has to pass all of them")
    func filtersCombine() {
        let out = SnapshotFilter(compact: true, contains: "order", roles: ["button"]).apply(to: snapshot)
        let lines = out.components(separatedBy: "\n").filter { $0.hasPrefix("[e") }
        #expect(lines == ["[e9] button \"Submit order\""])
    }

    @Test("Diff marks stay on the lines they belong to")
    func keepsDiffMarks() {
        let diff = """
        Safari — "Checkout" (changes since the last snapshot; full:true for everything)
        + [e11] button "Pay now"
        - [e9] button "Submit order"
        ~ [e7] textfield "Email" = "grace@example.test"
        + "Payment failed"
        (41 lines unchanged)
        """
        let out = SnapshotFilter(compact: true).apply(to: diff)
        #expect(out.contains("+ [e11] button \"Pay now\""))
        #expect(out.contains("- [e9] button \"Submit order\""))
        #expect(out.contains("~ [e7] textfield"))
        #expect(!out.contains("Payment failed"))
        #expect(out.contains("(41 lines unchanged)"))
    }

    @Test("No match says so and keeps the header")
    func nothingMatches() {
        let out = SnapshotFilter(contains: "zebra").apply(to: snapshot)
        #expect(out.hasPrefix("Safari — \"Checkout\"\n(nothing matches that filter; the window has 10 lines"))
    }

    @Test("A snapshot with nothing listed is left alone")
    func emptyListIsUntouched() {
        let quiet = "Safari — \"Checkout\"\n(no change since the last snapshot)"
        #expect(SnapshotFilter(compact: true).apply(to: quiet) == quiet)
    }

    @Test("Arguments are read leniently and blanks count as not given")
    func readsArguments() {
        #expect(SnapshotFilter(arguments: [:]) == SnapshotFilter())
        #expect(SnapshotFilter(arguments: ["compact": true]).compact)
        #expect(SnapshotFilter(arguments: ["compact": "true"]).compact)
        #expect(!SnapshotFilter(arguments: ["compact": "no"]).compact)
        #expect(SnapshotFilter(arguments: ["contains": "  "]).contains == nil)
        #expect(SnapshotFilter(arguments: ["contains": " Save "]).contains == "Save")
        #expect(SnapshotFilter(arguments: ["roles": ""]).roles.isEmpty)
        #expect(SnapshotFilter(arguments: ["roles": ["AXButton", "TextField"]]).roles == ["button", "textfield"])
    }

    @Test("Only a real id counts: text that looks like one does not")
    func idDetection() {
        #expect(SnapshotFilter.read("  [e12] link \"Docs\"").role == "link")
        #expect(SnapshotFilter.read("  [e] button").role == nil)
        #expect(SnapshotFilter.read("  [exit] button").role == nil)
        #expect(SnapshotFilter.read("  \"[e5] quoted\"").role == nil)
        #expect(SnapshotFilter.read("+ [e3] button \"x\"").mark == "+")
        #expect(SnapshotFilter.read("- list item").role == nil)
    }

    @Test("Active filter flag accurately triggers full snapshots in dispatch")
    func activeFilterDetection() {
        #expect(!SnapshotFilter(arguments: [:]).isActive)
        #expect(!SnapshotFilter(arguments: ["full": true]).isActive)
        #expect(SnapshotFilter(arguments: ["compact": true]).isActive)
        #expect(SnapshotFilter(arguments: ["roles": "button"]).isActive)
        #expect(SnapshotFilter(arguments: ["contains": "Submit"]).isActive)
    }
}
