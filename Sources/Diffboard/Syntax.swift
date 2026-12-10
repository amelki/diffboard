import AppKit
import SwiftUI

enum TokenKind {
    case keyword, string, comment, number, type, function, key, decorator, variable
}

/// IntelliJ-like colors (Darcula in dark mode, IntelliJ Light otherwise).
enum SyntaxTheme {
    private static func dynamic(dark: UInt32, light: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }

    static let keyword = dynamic(dark: 0xCF8E6D, light: 0x0033B3)
    static let string = dynamic(dark: 0x6AAB73, light: 0x067D17)
    static let comment = dynamic(dark: 0x7A7E85, light: 0x8C8C8C)
    static let number = dynamic(dark: 0x2AACB8, light: 0x1750EB)
    static let type = dynamic(dark: 0xC77DBB, light: 0x871094)
    static let function = dynamic(dark: 0x56A8F5, light: 0x00627A)
    static let key = dynamic(dark: 0xC77DBB, light: 0x871094)
    static let decorator = dynamic(dark: 0xB3AE60, light: 0x9E880D)
    static let variable = dynamic(dark: 0xC77DBB, light: 0x871094)

    static func color(_ kind: TokenKind) -> NSColor {
        switch kind {
        case .keyword: keyword
        case .string: string
        case .comment: comment
        case .number: number
        case .type: type
        case .function: function
        case .key: key
        case .decorator: decorator
        case .variable: variable
        }
    }
}

/// A language is one regex made of alternatives, tried left to right at each position, so a `#`
/// inside a string stays a string. Rules must not contain capturing groups (use `(?:…)`).
final class Language {
    let name: String
    private let regex: NSRegularExpression
    private let kinds: [TokenKind]

    init(_ name: String, caseInsensitive: Bool = false, _ rules: [(String, TokenKind)]) {
        self.name = name
        kinds = rules.map(\.1)
        let pattern = rules.map { "(\($0.0))" }.joined(separator: "|")
        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        if caseInsensitive { options.insert(.caseInsensitive) }
        regex = try! NSRegularExpression(pattern: pattern, options: options)
    }

    func tokens(in string: NSString, range: NSRange, _ body: (NSRange, TokenKind) -> Void) {
        regex.enumerateMatches(in: string as String, options: [], range: range) { match, _, _ in
            guard let match else { return }
            for i in 1..<match.numberOfRanges {
                let r = match.range(at: i)
                if r.location != NSNotFound {
                    body(r, kinds[i - 1])
                    return
                }
            }
        }
    }

    // MARK: Building blocks

    private static func words(_ list: String) -> String {
        #"\b(?:"# + list.split(separator: " ").joined(separator: "|") + #")\b"#
    }

    private static let dq = #""(?:\\.|[^"\\\n])*""#
    private static let sq = #"'(?:\\.|[^'\\\n])*'"#
    private static let number = #"\b(?:0[xX][0-9a-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d+)?)\b"#
    private static let slashComments: [(String, TokenKind)] = [(#"//[^\n]*"#, .comment), (#"/\*[\s\S]*?\*/"#, .comment)]
    private static let call = (#"\b[a-zA-Z_]\w*(?=\s*\()"#, TokenKind.function)
    private static let capitalized = (#"\b[A-Z][a-zA-Z0-9_]*\b"#, TokenKind.type)

    // MARK: Languages

    static let python = Language("Python", [
        (#"#[^\n]*"#, .comment),
        (#"[rRbBuUfF]{0,2}"""[\s\S]*?""""#, .string),
        (#"[rRbBuUfF]{0,2}'''[\s\S]*?'''"#, .string),
        (#"[rRbBuUfF]{0,2}"# + dq, .string),
        (#"[rRbBuUfF]{0,2}"# + sq, .string),
        (#"^\s*@[\w.]+"#, .decorator),
        (words("and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield match case True False None self cls"), .keyword),
        (#"(?<=\bdef )\w+|(?<=\bclass )\w+"#, .function),
        (number, .number),
        call,
        capitalized,
    ])

    static let typescript = Language("TypeScript", slashComments + [
        (#"`(?:\\.|[^`\\])*`"#, .string),
        (dq, .string),
        (sq, .string),
        (#"@\w+"#, .decorator),
        (words("abstract any as async await boolean break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function get if implements import in infer instanceof interface is keyof let module namespace never new null number object of private protected public readonly return satisfies set static string super switch symbol this throw true try type typeof undefined unknown var void while with yield"), .keyword),
        (number, .number),
        (#"</?[A-Za-z][\w.]*"#, .type),
        call,
        capitalized,
    ])

    static let json = Language("JSON", [
        (dq + #"(?=\s*:)"#, .key),
        (dq, .string),
        (words("true false null"), .keyword),
        (#"-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#, .number),
    ])

    static let yaml = Language("YAML", [
        (#"#[^\n]*"#, .comment),
        (#"^[ \t]*(?:- )?[\w.\-/]+(?=\s*:(?:\s|$))"#, .key),
        (dq, .string),
        (sq, .string),
        (words("true false null yes no on off"), .keyword),
        (#"[&*][\w-]+"#, .variable),
        (#"(?<![\w.])-?\d+(?:\.\d+)?\b"#, .number),
    ])

    static let markdown = Language("Markdown", [
        (#"^```[\s\S]*?^```"#, .string),
        (#"`[^`\n]+`"#, .string),
        (#"^#{1,6} [^\n]*"#, .keyword),
        (#"\*\*[^*\n]+\*\*|__[^_\n]+__"#, .type),
        (#"\[[^\]\n]+\]\([^)\n]+\)"#, .function),
        (#"^\s*(?:[-*+]|\d+\.) "#, .keyword),
        (#"^>[^\n]*"#, .comment),
    ])

    static let go = Language("Go", slashComments + [
        (#"`[^`]*`"#, .string),
        (dq, .string),
        (sq, .string),
        (words("break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var true false nil iota"), .keyword),
        (words("bool byte complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr any"), .type),
        (number, .number),
        call,
        capitalized,
    ])

    static let swift = Language("Swift", slashComments + [
        (#""""[\s\S]*?""""#, .string),
        (dq, .string),
        (#"@\w+"#, .decorator),
        (words("actor as associatedtype async await break case catch class continue default defer deinit do else enum extension fallthrough false fileprivate final for func guard if import in init inout internal is let mutating nil nonisolated open operator override private protocol public repeat rethrows return self Self some static struct subscript super switch throw throws true try typealias var weak where while any"), .keyword),
        (number, .number),
        call,
        capitalized,
    ])

    static let shell = Language("Shell", [
        (#"(?<![\w$])#[^\n]*"#, .comment),
        (dq, .string),
        (sq, .string),
        (#"\$\{[^}\n]*\}|\$[\w@#?*!$-]"#, .variable),
        (words("if then else elif fi for while until do done case esac in function return local export readonly set unset source exit"), .keyword),
        (#"(?<=\s)--?[\w-]+"#, .decorator),
        (number, .number),
    ])

    static let css = Language("CSS", slashComments + [
        (dq, .string),
        (sq, .string),
        (#"#[0-9a-fA-F]{3,8}\b"#, .number),
        (#"[\w-]+(?=\s*:[^:{]*[;}\n])"#, .key),
        (#"-?\b\d+(?:\.\d+)?(?:px|em|rem|%|vh|vw|s|ms|deg|fr)?\b"#, .number),
        (#"@[\w-]+|!important"#, .keyword),
        (#"[.#][\w-]+"#, .type),
        (#"\$[\w-]+|--[\w-]+"#, .variable),
    ])

    static let html = Language("HTML", [
        (#"<!--[\s\S]*?-->"#, .comment),
        (#"</?[\w:-]+|/?>"#, .keyword),
        (#"\b[\w:-]+(?==)"#, .key),
        (dq, .string),
        (sq, .string),
        (#"&\w+;"#, .number),
    ])

    static let sql = Language("SQL", caseInsensitive: true, [
        (#"--[^\n]*"#, .comment),
        (#"/\*[\s\S]*?\*/"#, .comment),
        (sq, .string),
        (dq, .key),
        (words("select from where and or not in is null as join left right inner outer full on group by order having limit offset insert into values update set delete create table alter drop index view with union all distinct case when then else end exists between like asc desc primary key references default"), .keyword),
        (number, .number),
        call,
    ])

    static let toml = Language("TOML", [
        (#"[#;][^\n]*"#, .comment),
        (#"^\s*\[[^\]\n]*\]"#, .type),
        (#"^\s*[\w.\-"]+(?=\s*=)"#, .key),
        (#""""[\s\S]*?""""#, .string),
        (dq, .string),
        (sq, .string),
        (words("true false"), .keyword),
        (number, .number),
    ])

    static let dockerfile = Language("Dockerfile", [
        (#"#[^\n]*"#, .comment),
        (#"^\s*(?:FROM|RUN|CMD|LABEL|EXPOSE|ENV|ADD|COPY|ENTRYPOINT|VOLUME|USER|WORKDIR|ARG|ONBUILD|STOPSIGNAL|HEALTHCHECK|SHELL)\b"#, .keyword),
        (dq, .string),
        (sq, .string),
        (#"\$\{[^}\n]*\}|\$\w+"#, .variable),
    ])

    static func forPath(_ path: String) -> Language? {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name == "dockerfile" || name.hasPrefix("dockerfile.") || name.hasSuffix(".dockerfile") { return dockerfile }
        if name == "makefile" || name.hasSuffix(".env") || name.hasPrefix(".env") { return shell }
        switch (name as NSString).pathExtension {
        case "py", "pyi", "pyw": return python
        case "ts", "tsx", "js", "jsx", "mjs", "cjs", "mts", "cts": return typescript
        case "json", "jsonc", "jsonl", "geojson", "webmanifest": return json
        case "yml", "yaml": return yaml
        case "md", "markdown", "mdx": return markdown
        case "go": return go
        case "swift": return swift
        case "sh", "bash", "zsh", "fish", "command": return shell
        case "css", "scss", "sass", "less": return css
        case "html", "htm", "xml", "svg", "plist", "vue": return html
        case "sql": return sql
        case "toml", "ini", "cfg", "conf": return toml
        default: return nil
        }
    }
}

extension Language {
    /// `Diffboard --test-syntax`: every language compiles and colors a sample as expected.
    static func selfTest() {
        let samples: [(String, String, [(String, TokenKind)])] = [
            ("a.py", "@app.route\ndef hello(x):\n    # note \"q\"\n    s = f\"a # b\"\n    return None if x > 1.5 else '''t'''\n",
             [("@app.route", .decorator), ("def", .keyword), ("hello", .function), ("# note \"q\"", .comment), ("f\"a # b\"", .string), ("1.5", .number)]),
            ("a.tsx", "// c\nconst x: Foo = `t ${y}`; /* b */ export function f() { return <Modal open /> }\n",
             [("// c", .comment), ("const", .keyword), ("Foo", .type), ("`t ${y}`", .string), ("/* b */", .comment), ("<Modal", .type)]),
            ("a.json", "{\"key\": \"value\", \"n\": 12, \"b\": true}", [("\"key\"", .key), ("\"value\"", .string), ("12", .number), ("true", .keyword)]),
            ("a.yaml", "# c\nname: web\nreplicas: 3\nenabled: true\n", [("# c", .comment), ("name", .key), ("3", .number), ("true", .keyword)]),
            ("a.md", "# Title\nSome `code` and **bold** [l](u)\n", [("# Title", .keyword), ("`code`", .string), ("**bold**", .type), ("[l](u)", .function)]),
            ("a.go", "package main\nfunc main() { var s string = \"x\" }\n", [("package", .keyword), ("string", .type), ("\"x\"", .string)]),
            ("a.swift", "@MainActor final class A { let x = 1 }\n", [("@MainActor", .decorator), ("final", .keyword), ("A", .type)]),
            ("a.sh", "#!/bin/bash\nif [ -n \"$X\" ]; then echo ${Y}; fi\n", [("#!/bin/bash", .comment), ("if", .keyword), ("${Y}", .variable)]),
            ("a.css", ".btn { color: #fff; margin: 4px; }\n", [(".btn", .type), ("color", .key), ("#fff", .number), ("4px", .number)]),
            ("a.html", "<!-- c --><div class=\"x\">&amp;</div>", [("<!-- c -->", .comment), ("<div", .keyword), ("class", .key), ("\"x\"", .string)]),
            ("a.sql", "SELECT id FROM users -- c\n", [("SELECT", .keyword), ("FROM", .keyword), ("-- c", .comment)]),
            ("a.toml", "[tool]\nname = \"x\"\n", [("[tool]", .type), ("name", .key), ("\"x\"", .string)]),
            ("Dockerfile", "FROM python:3.13\nRUN pip install $PKG\n", [("FROM", .keyword), ("RUN", .keyword), ("$PKG", .variable)]),
        ]
        var failures = 0
        for (file, code, expected) in samples {
            guard let language = forPath(file) else { print("FAIL \(file): no language"); failures += 1; continue }
            let ns = code as NSString
            var found: [String: TokenKind] = [:]
            language.tokens(in: ns, range: NSRange(location: 0, length: ns.length)) { r, kind in found[ns.substring(with: r)] = kind }
            for (token, kind) in expected where found[token] != kind {
                print("FAIL \(language.name): \(token) is \(found[token].map { "\($0)" } ?? "uncolored"), expected \(kind)")
                failures += 1
            }
        }
        // In a diff, a docstring or a block comment that spans lines is one string or comment.
        let diffs: [(String, String, [(String, TokenKind)])] = [
            ("a.py", "@@ -1,2 +1,6 @@\n def f():\n+    \"\"\"A dev stack's name.\n+\n+    From a phone, localhost is the phone at 5301.\n+    \"\"\"\n     return None\n",
             [("    From a phone, localhost is the phone at 5301.", .string), ("    return None", .keyword)]),
            ("a.ts", "@@ -1,3 +1,3 @@\n /* start\n-  if old 1\n+  if new 2\n */ const x = 1\n",
             [("  if old 1", .comment), ("  if new 2", .comment)]),
        ]
        for (file, diff, expected) in diffs {
            guard let language = forPath(file) else { continue }
            let lines = DiffLine.parse(diff)
            let tokens = DiffLine.tokens(lines, language: language)
            for (text, kind) in expected {
                guard let line = lines.first(where: { $0.body == text }) else {
                    print("FAIL \(language.name) diff: no line \(text)"); failures += 1; continue
                }
                // The line's first token (whole line for a string or comment, the keyword otherwise).
                let first = tokens[line.id]?.first
                let whole = first.map { $0.0.location <= 4 && NSMaxRange($0.0) == (text as NSString).length } ?? false
                if first?.1 != kind || (kind != .keyword && !whole) {
                    print("FAIL \(language.name) diff: \(text) is \(first.map { "\($0.1)" } ?? "uncolored"), expected \(kind)")
                    failures += 1
                }
            }
        }
        // A big file must stay fast.
        let big = String(repeating: "def f(x):\n    return \"s\" + str(x)  # c\n", count: 10_000) as NSString
        let start = Date()
        var count = 0
        python.tokens(in: big, range: NSRange(location: 0, length: big.length)) { _, _ in count += 1 }
        print(String(format: "%d languages, %d failures; 400 KB of Python in %.0f ms (%d tokens)",
                     samples.count, failures, Date().timeIntervalSince(start) * 1000, count))
    }

    /// One line of code, colored in SwiftUI with tokens found beforehand (ranges relative to `text`).
    static func attributed(_ text: String, tokens: [(NSRange, TokenKind)]) -> AttributedString {
        var result = AttributedString(text)
        guard (text as NSString).length < 4000 else { return result }
        for (range, kind) in tokens {
            if let r = Range(range, in: result) {
                result[r].foregroundColor = Color(nsColor: SyntaxTheme.color(kind))
            }
        }
        return result
    }
}
