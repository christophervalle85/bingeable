import SwiftUI

/// Open-source work built into the app, a package or something inside one, with its licence.
nonisolated struct Acknowledgement: Decodable, Hashable, Identifiable, Sendable {
    let name: String
    let license: String

    var id: String { name }

    /// The bundled list, in the order it is shown. Empty if the file is missing or unreadable.
    static func load(from bundle: Bundle = .main) -> [Acknowledgement] {
        guard let url = bundle.url(forResource: "Acknowledgements", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([Acknowledgement].self, from: data) else {
            return []
        }
        return list
    }

    /// The licence with its fixed-width line breaks removed, so paragraphs wrap to the screen.
    /// Blank lines still separate paragraphs and no words change. Licences kept inside `/* ... */` or
    /// `//` comments lose the comment markers, which would otherwise land in the middle of sentences.
    /// So do lines drawn under a heading and boxes drawn with `*`.
    static func reflowed(_ text: String) -> String {
        withoutCommentMarkers(text)
            .split(whereSeparator: \.isEmpty)
            .map { $0.joined(separator: " ") }
            .joined(separator: "\n\n")
    }

    /// The trimmed lines of `text`, without the `//` that starts a line, the markers of any
    /// `/* ... */` block and the `====` rules drawn inside one, heading underlines, and the edges of
    /// boxes. Bullets outside a block or box keep their `*`.
    private static func withoutCommentMarkers(_ text: String) -> [String] {
        var isInComment = false
        var isInBox = false
        var previous = ""
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { rawLine in
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            defer { previous = line }
            if !isInComment {
                if isRule(line, of: "*") {
                    isInBox.toggle()
                    return ""
                }
                if isInBox {
                    line = line.trimmingCharacters(in: CharacterSet(charactersIn: "* "))
                } else if line.hasPrefix("//") {
                    line = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
                }
                // A rule on its own separates two licences, so it stays.
                if !previous.isEmpty, isRule(line, of: "-") || isRule(line, of: "=") { return "" }
                guard line.hasPrefix("/*") else { return line }
                isInComment = true
                line.removeFirst(2)
            } else if line.hasPrefix("*"), !line.hasPrefix("*/") {
                line.removeFirst()
            }
            if line.hasSuffix("*/") {
                isInComment = false
                line.removeLast(2)
            }
            line = line.trimmingCharacters(in: .whitespaces)
            return line.allSatisfy { $0 == "=" } ? "" : line
        }
    }

    private static func isRule(_ line: String, of mark: Character) -> Bool {
        line.count > 3 && line.allSatisfy { $0 == mark }
    }
}

/// The open-source packages the app is built with. Each row opens that package's licence.
struct AcknowledgementsView: View {
    let acknowledgements: [Acknowledgement]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "Bingeable is built with these open-source packages.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
                ForEach(acknowledgements) { item in
                    NavigationLink(value: SettingsRoute.license(item.name)) {
                        SettingsRow(title: item.name, icon: "shippingbox")
                    }
                    .accessibilityIdentifier("acknowledgement-\(item.name)")
                    if item.id != acknowledgements.last?.id { Divider() }
                }
            }
            .buttonStyle(.plain)
            .frame(maxWidth: 500, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "Acknowledgements"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
    }
}

/// One package's licence text.
struct LicenseView: View {
    let acknowledgement: Acknowledgement

    var body: some View {
        ScrollView {
            Text(verbatim: Acknowledgement.reflowed(acknowledgement.license))
                .font(.footnote)
                .textSelection(.enabled)
                .frame(maxWidth: 500, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("license-text")
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .navigationTitle(Text(verbatim: acknowledgement.name))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
    }
}
