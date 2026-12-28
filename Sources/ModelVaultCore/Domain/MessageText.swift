import Foundation

/// Puts text that the app didn't write, such as a model's name or a path from an archive, into messages.
public enum MessageText {
    /// Escapes line breaks, text direction controls and other invisible characters, so that a name from the share
    /// can't change how a message reads. Backslashes are escaped too, so different names stay different.
    public static func singleLine(_ text: String) -> String {
        escape(text) { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: true
            // Some invisible characters are accents or letters to Unicode. This includes the variation selectors in emoji,
            // which can't be seen after most other characters.
            default: scalar.properties.isDefaultIgnorableCodePoint || scalar == "\\"
            }
        }
    }

    /// What an alert that lists several failures says about one of them. It's always one line, because a line break could
    /// look like the start of another model's failure.
    public static func failure(of modelName: String, error: any Error) -> String {
        // Names in the error may be escaped already, so its backslashes stay as they are.
        "\(singleLine(modelName)): \(escapingLineBreaks(in: error.localizedDescription))"
    }

    /// Puts text on one line that may already hold escaped names. Unlike `singleLine`, it leaves backslashes as they are.
    static func escapingLineBreaks(in text: String) -> String {
        escape(text) { CharacterSet.newlines.contains($0) }
    }

    private static func escape(_ text: String, where needsEscape: (Unicode.Scalar) -> Bool) -> String {
        text.unicodeScalars.map { needsEscape($0) ? $0.escaped(asASCII: true) : String($0) }.joined()
    }
}
