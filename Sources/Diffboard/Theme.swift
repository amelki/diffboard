import AppKit
import SwiftUI

/// All of Diffboard's colors, soft and readable in both appearances (close to IntelliJ's new UI).
enum Theme {
    static func dynamic(dark: UInt32, light: UInt32, alpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
        })
    }

    // File status
    static let modified = dynamic(dark: 0x5C9EF2, light: 0x2463D1)
    static let added = dynamic(dark: 0x5FC46A, light: 0x23963A)
    static let deleted = dynamic(dark: 0xDE7F78, light: 0xC2463F)
    static let renamed = dynamic(dark: 0xB59AD6, light: 0x7E57B5)
    static let conflict = dynamic(dark: 0xE39A57, light: 0xC2691D)
    static let untracked = dynamic(dark: 0xD2A273, light: 0xA2652C)

    // Accents
    static let ahead = added
    static let warning = dynamic(dark: 0xE5B567, light: 0xB7791F)
    static let folder = dynamic(dark: 0x8FA4BF, light: 0x6E83A0)

    // Diff
    static let addBackground = dynamic(dark: 0x2B3D2E, light: 0xE6F4E4)
    static let delBackground = dynamic(dark: 0x452E2E, light: 0xFBE7E5)
    static let addGutter = dynamic(dark: 0x33493A, light: 0xD3ECCF)
    static let delGutter = dynamic(dark: 0x553838, light: 0xF6D5D1)
    static let hunkBackground = dynamic(dark: 0x2A2F3A, light: 0xEEF1F8)
    static let hunkText = dynamic(dark: 0x8C9BB5, light: 0x5D6F92)
    static let gutterBackground = dynamic(dark: 0x262729, light: 0xF6F6F7)
    static let editorBackground = dynamic(dark: 0x1E1F22, light: 0xFFFFFF)
    static let cardBackground = dynamic(dark: 0x2B2D30, light: 0xF4F5F7)
    static let hairline = dynamic(dark: 0x3A3C40, light: 0xE2E3E6)

    // Sidebar
    static let pillSelected = dynamic(dark: 0x45484D, light: 0xFFFFFF)
    static let selection = Color.accentColor.opacity(0.2)
    static let hover = Color.primary.opacity(0.06)

    static func status(_ code: Character) -> Color {
        switch code {
        case "M", "T": modified
        case "A": added
        case "D": deleted
        case "R", "C": renamed
        case "U": conflict
        case "?": untracked
        default: .primary
        }
    }

    static func statusName(_ code: Character) -> String {
        switch code {
        case "M", "T": "Modified"
        case "A": "Added"
        case "D": "Deleted"
        case "R": "Renamed"
        case "C": "Copied"
        case "U": "Conflict"
        case "?": "Unversioned"
        default: String(code)
        }
    }

    /// An SF Symbol and a tint for a file, by its type.
    static func fileIcon(_ name: String) -> (symbol: String, color: Color) {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "py", "pyi": return ("chevron.left.forwardslash.chevron.right", dynamic(dark: 0x6FA8DC, light: 0x2F6DB5))
        case "ts", "tsx", "mts", "cts": return ("chevron.left.forwardslash.chevron.right", dynamic(dark: 0x5DA9E9, light: 0x2D79C7))
        case "js", "jsx", "mjs", "cjs": return ("chevron.left.forwardslash.chevron.right", dynamic(dark: 0xD9C26A, light: 0xA88A10))
        case "swift": return ("swift", dynamic(dark: 0xEE8A5A, light: 0xD95F2B))
        case "go": return ("chevron.left.forwardslash.chevron.right", dynamic(dark: 0x6CC3D5, light: 0x1D8BA3))
        case "json", "jsonc", "jsonl": return ("curlybraces", dynamic(dark: 0xC9A86B, light: 0x9C7A2E))
        case "md", "markdown", "mdx", "txt", "rst": return ("doc.text", dynamic(dark: 0x9AA4B2, light: 0x6B7685))
        case "yml", "yaml", "toml", "ini", "cfg", "conf", "env", "lock": return ("gearshape", dynamic(dark: 0x9AA4B2, light: 0x6B7685))
        case "html", "htm", "xml", "vue": return ("chevron.left.slash.chevron.right", dynamic(dark: 0xE08C6B, light: 0xC2562E))
        case "css", "scss", "sass", "less": return ("paintbrush", dynamic(dark: 0xB48EDB, light: 0x8253B8))
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "avif": return ("photo", dynamic(dark: 0x8DBF8B, light: 0x4C8A49))
        case "mp4", "mov", "webm": return ("film", dynamic(dark: 0x8DBF8B, light: 0x4C8A49))
        case "sh", "bash", "zsh", "command": return ("terminal", dynamic(dark: 0x9AA4B2, light: 0x6B7685))
        case "sql": return ("cylinder", dynamic(dark: 0xC9A86B, light: 0x9C7A2E))
        case "pdf": return ("doc.richtext", dynamic(dark: 0xE0877D, light: 0xC2453A))
        default:
            if name.lowercased().hasPrefix("dockerfile") { return ("shippingbox", dynamic(dark: 0x5DA9E9, light: 0x2D79C7)) }
            return ("doc", dynamic(dark: 0x9AA4B2, light: 0x6B7685))
        }
    }
}

/// A small rounded count, tinted.
struct Badge: View {
    let text: String
    let color: Color
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 2) {
            if let symbol { Image(systemName: symbol).font(.system(size: 8, weight: .bold)) }
            Text(text)
        }
        .font(.system(size: 10, weight: .semibold).monospacedDigit())
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(color.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.22), lineWidth: 0.5))
    }
}

/// The rounded panel used for headers.
struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(10)
            .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
    }
}
