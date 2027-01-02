import Foundation

/// Puts text that the app didn't write, such as a model's name or a path from an archive, into messages.
public enum MessageText {
    /// Escapes line breaks, text direction controls and other invisible characters, so that a name from the share
    /// can't change how a message reads. Backslashes are escaped too, so different names stay different.
    public static func singleLine(_ text: String) -> String {
        escape(text) { isInvisible($0) || $0 == "\\" }
    }

    /// The first `maxScalars` Unicode scalars of `text`, on one line and with invisible characters escaped.
    /// Counts scalars rather than characters, because one `Character` can hold thousands of invisible ones,
    /// and each of them would be escaped.
    public static func singleLine(_ text: String, maxScalars: Int) -> String {
        singleLine(String(text.unicodeScalars.prefix(max(0, maxScalars))))
    }

    /// `paths` for a list, each as `singleLine` shows it. Two paths can differ only in how an accent is encoded, which can't be
    /// seen. In those, the letters that differ are escaped too, such as `caf\u{00E9}` and `cafe\u{0301}`.
    public static func distinctLines(_ paths: [String]) -> [String] {
        let letters = paths.map(Array.init)
        return paths.indices.map { index in
            // Equal as strings, so they have the same letters, but maybe not the same bytes.
            let lookalikes = paths.indices.filter { $0 != index && paths[$0] == paths[index] }.map { letters[$0] }
            return letters[index].enumerated().map { position, letter in
                let isEncodedAlike = lookalikes.allSatisfy {
                    $0.indices.contains(position) && $0[position].utf8.elementsEqual(letter.utf8)
                }
                return escape(String(letter)) { isInvisible($0) || $0 == "\\" || (!isEncodedAlike && !$0.isASCII) }
            }.joined()
        }
    }

    /// Like `singleLine`, but for text that may already hold escaped names, so it leaves backslashes as they are.
    static func singleLineKeepingBackslashes(_ text: String) -> String {
        escape(text, where: isInvisible)
    }

    /// What an error says, on one line and with invisible characters escaped. The app's own errors escape the names and paths
    /// in them already, but errors from macOS don't. Use this instead of `singleLine`, which would escape the backslashes
    /// of the app's own errors a second time.
    public static func message(of error: any Error) -> String {
        singleLineKeepingBackslashes(error.localizedDescription)
    }

    /// What an alert that lists several failures says about one of them. It's always one line, because a line break could
    /// look like the start of another model's failure.
    public static func failure(of modelName: String, error: any Error) -> String {
        "\(singleLine(modelName)): \(message(of: error))"
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        // Some invisible characters are accents or letters to Unicode. This includes the variation selectors in emoji,
        // which can't be seen after most other characters.
        default: scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    private static func escape(_ text: String, where needsEscape: (Unicode.Scalar) -> Bool) -> String {
        text.unicodeScalars.map { needsEscape($0) ? $0.escaped(asASCII: true) : String($0) }.joined()
    }
}
