import Foundation

public enum ShellArgument {
    public static func quote(_ text: String) -> String {
        if !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        var encoded = "$'"
        for scalar in text.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) {
                for byte in String(scalar).utf8 { encoded += String(format: "\\x%02x", byte) }
            } else if scalar == "'" || scalar == "\\" {
                encoded += "\\" + String(scalar)
            } else {
                encoded += String(scalar)
            }
        }
        return encoded + "'"
    }
}
