//
//  LCCodeSyntaxRules.swift
//  LiveContainerSwiftUI
//
//  Syntax language detection, adaptive Dark/Light syntax palette, and regex
//  highlighting rule tables for the native UITextView code editor.
//

import UIKit

// MARK: - Syntax Language & Highlighter

enum LCCodeSyntaxLanguage: Equatable {
    case swift
    case cFamily
    case javascript
    case css
    case json
    case xml
    case markdown
    case shell
    case python
    case yaml
    case dockerfile
    case diff
    case plainText

    static func detect(from filePath: String) -> LCCodeSyntaxLanguage {
        let filename = (filePath as NSString).lastPathComponent.lowercased()
        let ext = (filePath as NSString).pathExtension.lowercased()

        if filename == "dockerfile" || filename.hasPrefix("dockerfile.") {
            return .dockerfile
        }
        if filename == ".env" || filename.hasPrefix(".env.")
            || filename == ".profile" || filename == ".bashrc"
            || filename == ".zshrc" || filename == ".ashrc"
            || filename == ".bash_profile" || filename == ".zprofile" {
            return .shell
        }

        switch ext {
        case "swift":
            return .swift
        case "m", "mm", "h", "c", "cc", "cpp", "cxx", "hpp":
            return .cFamily
        case "js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx":
            return .javascript
        case "css", "scss":
            return .css
        case "json":
            return .json
        case "plist", "xml", "entitlements", "storyboard", "xib", "svg", "html", "htm":
            return .xml
        case "md", "markdown":
            return .markdown
        case "sh", "bash", "zsh", "ash", "env", "profile":
            return .shell
        case "py":
            return .python
        case "yml", "yaml", "toml", "conf", "ini":
            return .yaml
        case "dockerfile":
            return .dockerfile
        case "diff", "patch":
            return .diff
        default:
            return .plainText
        }
    }
}

@MainActor
struct LCCodeSyntaxPalette {
    let plain: UIColor
    let keyword: UIColor
    let attribute: UIColor
    let directive: UIColor
    let typeName: UIColor
    let string: UIColor
    let comment: UIColor
    let number: UIColor
    let jsonKey: UIColor
    let markdownHeading: UIColor
    let diffAdded: UIColor
    let diffRemoved: UIColor
    let errorLineTint: UIColor
    let warningLineTint: UIColor
    let noteLineTint: UIColor
    let jumpFlashTint: UIColor
    let gutterBackground: UIColor
    let gutterSeparator: UIColor
    let gutterLineNumber: UIColor
    let gutterActiveLineNumber: UIColor

    static let adaptive = LCCodeSyntaxPalette(
        plain: .label,
        keyword: dynamic(
            light: UIColor(red: 0.61, green: 0.14, blue: 0.58, alpha: 1.0),
            dark: UIColor(red: 0.99, green: 0.37, blue: 0.64, alpha: 1.0)
        ),
        attribute: dynamic(
            light: UIColor(red: 0.43, green: 0.25, blue: 0.66, alpha: 1.0),
            dark: UIColor(red: 0.80, green: 0.58, blue: 1.00, alpha: 1.0)
        ),
        directive: dynamic(
            light: UIColor(red: 0.45, green: 0.25, blue: 0.13, alpha: 1.0),
            dark: UIColor(red: 0.99, green: 0.56, blue: 0.25, alpha: 1.0)
        ),
        typeName: dynamic(
            light: UIColor(red: 0.11, green: 0.40, blue: 0.50, alpha: 1.0),
            dark: UIColor(red: 0.36, green: 0.85, blue: 0.99, alpha: 1.0)
        ),
        string: dynamic(
            light: UIColor(red: 0.77, green: 0.10, blue: 0.09, alpha: 1.0),
            dark: UIColor(red: 0.99, green: 0.42, blue: 0.36, alpha: 1.0)
        ),
        comment: dynamic(
            light: UIColor(red: 0.36, green: 0.42, blue: 0.47, alpha: 1.0),
            dark: UIColor(red: 0.48, green: 0.55, blue: 0.60, alpha: 1.0)
        ),
        number: dynamic(
            light: UIColor(red: 0.11, green: 0.00, blue: 0.81, alpha: 1.0),
            dark: UIColor(red: 0.82, green: 0.75, blue: 0.41, alpha: 1.0)
        ),
        jsonKey: dynamic(
            light: UIColor(red: 0.13, green: 0.36, blue: 0.68, alpha: 1.0),
            dark: UIColor(red: 0.49, green: 0.76, blue: 1.00, alpha: 1.0)
        ),
        markdownHeading: dynamic(
            light: UIColor(red: 0.08, green: 0.34, blue: 0.68, alpha: 1.0),
            dark: UIColor(red: 0.45, green: 0.76, blue: 1.00, alpha: 1.0)
        ),
        diffAdded: dynamic(
            light: UIColor(red: 0.09, green: 0.48, blue: 0.21, alpha: 1.0),
            dark: UIColor(red: 0.38, green: 0.87, blue: 0.50, alpha: 1.0)
        ),
        diffRemoved: dynamic(
            light: UIColor(red: 0.75, green: 0.12, blue: 0.14, alpha: 1.0),
            dark: UIColor(red: 0.99, green: 0.44, blue: 0.42, alpha: 1.0)
        ),
        errorLineTint: dynamic(
            light: UIColor.systemRed.withAlphaComponent(0.11),
            dark: UIColor.systemRed.withAlphaComponent(0.18)
        ),
        warningLineTint: dynamic(
            light: UIColor.systemOrange.withAlphaComponent(0.12),
            dark: UIColor.systemYellow.withAlphaComponent(0.16)
        ),
        noteLineTint: dynamic(
            light: UIColor.systemBlue.withAlphaComponent(0.08),
            dark: UIColor.systemBlue.withAlphaComponent(0.14)
        ),
        jumpFlashTint: dynamic(
            light: UIColor.tintColor.withAlphaComponent(0.20),
            dark: UIColor.tintColor.withAlphaComponent(0.28)
        ),
        gutterBackground: .secondarySystemBackground,
        gutterSeparator: .separator,
        gutterLineNumber: .secondaryLabel,
        gutterActiveLineNumber: .label
    )

    private static func dynamic(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        }
    }
}

@MainActor
struct LCCodeSyntaxRule {
    let regex: NSRegularExpression
    let colorKeyPath: KeyPath<LCCodeSyntaxPalette, UIColor>
    let captureGroup: Int

    init(
        _ pattern: String,
        options: NSRegularExpression.Options = [],
        color: KeyPath<LCCodeSyntaxPalette, UIColor>,
        group: Int = 0
    ) {
        self.regex = (try? NSRegularExpression(pattern: pattern, options: options)) ?? NSRegularExpression()
        self.colorKeyPath = color
        self.captureGroup = group
    }
}

@MainActor
enum LCCodeSyntaxRules {
    static let swiftRules: [LCCodeSyntaxRule] = [
        // Capitalized type names
        LCCodeSyntaxRule(#"\b[A-Z][A-Za-z0-9_]*\b"#, color: \.typeName),
        // Numeric literals (hex, binary, octal, decimal, float)
        LCCodeSyntaxRule(#"\b(?:0x[0-9A-Fa-f_]+|0b[01_]+|0o[0-7_]+|\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?[\d_]+)?)\b"#, color: \.number),
        // Swift keywords
        LCCodeSyntaxRule(
            #"\b(?:actor|any|as|associatedtype|async|await|borrowing|break|case|catch|class|consuming|continue|default|defer|deinit|didSet|do|else|enum|extension|fallthrough|false|fileprivate|final|for|func|get|guard|if|import|in|indirect|infix|init|inout|internal|is|isolated|lazy|let|macro|mutating|nil|nonisolated|nonmutating|open|operator|optional|override|package|postfix|precedencegroup|prefix|private|protocol|public|repeat|required|rethrows|return|Self|self|sending|set|some|static|struct|subscript|super|switch|throw|throws|true|try|typealias|unowned|var|weak|where|while|willSet)\b"#,
            color: \.keyword
        ),
        // Attributes (@MainActor, @State, @Observable, ...)
        LCCodeSyntaxRule(#"@[A-Za-z_][A-Za-z0-9_]*"#, color: \.attribute),
        // Compiler directives & macros (#if, #available, #Preview, ...)
        LCCodeSyntaxRule(#"#[A-Za-z_][A-Za-z0-9_]*"#, color: \.directive)
    ]

    /// Combined left-to-right scanner for Swift strings and comments so `//` inside
    /// `"https://..."` is not miscolored as a comment and quotes inside comments do not leak.
    static let swiftStringOrCommentRegex: NSRegularExpression = {
        (try? NSRegularExpression(
            pattern: #"(\"\"\"[\s\S]*?\"\"\"|\"(?:\\.|[^\"\\\n])*\")|(/\*[\s\S]*?\*/|//[^\n]*)"#,
            options: []
        )) ?? NSRegularExpression()
    }()

    static let cFamilyRules: [LCCodeSyntaxRule] = [
        // Types & common ObjC/C primitives
        LCCodeSyntaxRule(#"\b(?:NS[A-Za-z0-9_]+|UI[A-Za-z0-9_]+|CG[A-Za-z0-9_]+|CF[A-Za-z0-9_]+|BOOL|YES|NO|NSInteger|NSUInteger|size_t|uint8_t|uint16_t|uint32_t|uint64_t|int32_t|int64_t|instancetype|id|SEL|IMP|Class)\b"#, color: \.typeName),
        // Numbers
        LCCodeSyntaxRule(#"\b(?:0x[0-9A-Fa-f]+|\d+(?:\.\d+)?[uUlLfF]*)\b"#, color: \.number),
        // Keywords
        LCCodeSyntaxRule(
            #"\b(?:auto|bool|break|case|catch|char|class|const|constexpr|continue|default|delete|do|double|else|enum|extern|false|float|for|goto|if|inline|int|long|namespace|new|nil|Nil|NULL|nullptr|operator|private|protected|public|return|short|signed|sizeof|static|struct|switch|template|this|throw|true|try|typedef|typename|union|unsigned|using|virtual|void|volatile|while)\b"#,
            color: \.keyword
        ),
        // Objective-C @keywords
        LCCodeSyntaxRule(#"@[A-Za-z_][A-Za-z0-9_]*"#, color: \.attribute),
        // Preprocessor directives
        LCCodeSyntaxRule(#"^[ \t]*#[ \t]*[A-Za-z_][A-Za-z0-9_]*"#, options: [.anchorsMatchLines], color: \.directive)
    ]

    static let cFamilyStringOrCommentRegex: NSRegularExpression = {
        (try? NSRegularExpression(
            pattern: #"(@?\"(?:\\.|[^\"\\\n])*\"|'(?:\\.|[^'\\\n])*')|(/\*[\s\S]*?\*/|//[^\n]*)"#,
            options: []
        )) ?? NSRegularExpression()
    }()

    static let jsonRules: [LCCodeSyntaxRule] = [
        LCCodeSyntaxRule(#"\b(?:true|false|null)\b"#, color: \.keyword),
        LCCodeSyntaxRule(#"-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#, color: \.number),
        LCCodeSyntaxRule(#"\"(?:\\.|[^\"\\\n])*\""#, color: \.string),
        // Property keys followed by colon win over generic string tint
        LCCodeSyntaxRule(#"(\"(?:\\.|[^\"\\\n])*\")\s*:"#, color: \.jsonKey, group: 1)
    ]

    static let xmlRules: [LCCodeSyntaxRule] = [
        LCCodeSyntaxRule(#"</?[A-Za-z_][A-Za-z0-9_:.-]*"#, color: \.keyword),
        LCCodeSyntaxRule(#"/?>"#, color: \.keyword),
        LCCodeSyntaxRule(#"\b[A-Za-z_][A-Za-z0-9_:.-]*(?=\s*=)"#, color: \.attribute),
        LCCodeSyntaxRule(#"\"(?:\\.|[^\"\\\n])*\""#, color: \.string),
        LCCodeSyntaxRule(#"<!--[\s\S]*?-->"#, color: \.comment)
    ]

    static let markdownRules: [LCCodeSyntaxRule] = [
        LCCodeSyntaxRule(#"^#{1,6}[ \t]+[^\n]*"#, options: [.anchorsMatchLines], color: \.markdownHeading),
        LCCodeSyntaxRule(#"\*\*[^*\n]+\*\*"#, color: \.keyword),
        LCCodeSyntaxRule(#"`[^`\n]+`"#, color: \.string),
        LCCodeSyntaxRule(#"```[\s\S]*?```"#, color: \.comment),
        LCCodeSyntaxRule(#"^[ \t]*(?:[-*+]|\d+\.)[ \t]+"#, options: [.anchorsMatchLines], color: \.directive),
        LCCodeSyntaxRule(#"\[[^\]\n]+\]\([^\)\n]+\)"#, color: \.typeName)
    ]

    static let shellRules: [LCCodeSyntaxRule] = [
        // Numeric literals
        LCCodeSyntaxRule(#"\b\d+(?:\.\d+)?\b"#, color: \.number),
        // Variables ($VAR, ${VAR}, $1, $@, $?)
        LCCodeSyntaxRule(#"\$(?:\{[A-Za-z0-9_@#?*!.:-]+\}|[A-Za-z_][A-Za-z0-9_]*|[0-9@#?*!$])"#, color: \.typeName),
        // Variable assignments / .env keys
        LCCodeSyntaxRule(#"^[ \t]*(?:(?:export|local|readonly|declare)[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)(?==)"#, options: [.anchorsMatchLines], color: \.jsonKey, group: 1),
        // CLI flags (-f, --verbose)
        LCCodeSyntaxRule(#"(?:^|[ \t])(--?[A-Za-z0-9][A-Za-z0-9_-]*)"#, options: [.anchorsMatchLines], color: \.attribute, group: 1),
        // Shell keywords & builtins
        LCCodeSyntaxRule(
            #"\b(?:if|then|else|elif|fi|for|in|do|done|while|until|case|esac|function|select|return|exit|break|continue|export|local|readonly|declare|typeset|unset|shift|source|eval|exec|trap|set|shopt|true|false)\b"#,
            color: \.keyword
        ),
        // Shebang line
        LCCodeSyntaxRule(#"^#![^\n]*"#, options: [.anchorsMatchLines], color: \.directive)
    ]

    static let shellStringOrCommentRegex: NSRegularExpression = {
        (try? NSRegularExpression(
            pattern: #"(\"(?:\\.|[^\"\\\n])*\"|'[^'\n]*')|((?:^|[ \t])#(?!!)[^\n]*)"#,
            options: [.anchorsMatchLines]
        )) ?? NSRegularExpression()
    }()

    static let pythonRules: [LCCodeSyntaxRule] = [
        // Class / type names
        LCCodeSyntaxRule(#"\b[A-Z][A-Za-z0-9_]*\b"#, color: \.typeName),
        // Numeric literals
        LCCodeSyntaxRule(#"\b(?:0[xX][0-9A-Fa-f_]+|0[bB][01_]+|0[oO][0-7_]+|\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?[\d_]+)?[jJ]?)\b"#, color: \.number),
        // Python keywords
        LCCodeSyntaxRule(
            #"\b(?:False|None|True|and|as|assert|async|await|break|case|class|continue|def|del|elif|else|except|finally|for|from|global|if|import|in|is|lambda|match|nonlocal|not|or|pass|raise|return|try|while|with|yield|self|cls)\b"#,
            color: \.keyword
        ),
        // Builtins & dunder identifiers
        LCCodeSyntaxRule(
            #"\b(?:__[A-Za-z0-9_]+__|print|len|range|int|str|float|bool|list|dict|set|tuple|open|type|isinstance|issubclass|enumerate|zip|map|filter|sorted|reversed|sum|min|max|abs|any|all|super|property|staticmethod|classmethod)\b"#,
            color: \.directive
        ),
        // Decorators (@dataclass, @property)
        LCCodeSyntaxRule(#"^[ \t]*@[A-Za-z_][A-Za-z0-9_.]*"#, options: [.anchorsMatchLines], color: \.attribute)
    ]

    static let pythonStringOrCommentRegex: NSRegularExpression = {
        (try? NSRegularExpression(
            pattern: #"([rRuUbBfF]{0,2}(?:\"\"\"[\s\S]*?\"\"\"|'''[\s\S]*?'''|\"(?:\\.|[^\"\\\n])*\"|'(?:\\.|[^'\\\n])*'))|(#[^\n]*)"#,
            options: []
        )) ?? NSRegularExpression()
    }()

    static let yamlRules: [LCCodeSyntaxRule] = [
        // TOML / INI section headers ([section], [[table]])
        LCCodeSyntaxRule(#"^[ \t]*\[{1,2}[^\]\n]+\]{1,2}"#, options: [.anchorsMatchLines], color: \.markdownHeading),
        // YAML document markers (---, ...)
        LCCodeSyntaxRule(#"^(?:---|\.\.\.)[ \t]*$"#, options: [.anchorsMatchLines], color: \.directive),
        // YAML anchors & aliases (&anchor, *alias)
        LCCodeSyntaxRule(#"(?:^|[ \t])([&*][A-Za-z0-9_-]+)"#, options: [.anchorsMatchLines], color: \.attribute, group: 1),
        // Booleans & null literals
        LCCodeSyntaxRule(#"\b(?:true|false|yes|no|null|on|off)\b"#, options: [.caseInsensitive], color: \.keyword),
        // Numeric values
        LCCodeSyntaxRule(#"(?:^|[:=\s\[,])(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#, options: [.anchorsMatchLines], color: \.number, group: 1),
        // YAML mapping keys (key:)
        LCCodeSyntaxRule(#"^[ \t]*(?:-[ \t]+)?([A-Za-z0-9_.-]+)(?=[ \t]*:(?:[ \t]|$))"#, options: [.anchorsMatchLines], color: \.jsonKey, group: 1),
        // TOML / INI / conf assignment keys (key =)
        LCCodeSyntaxRule(#"^[ \t]*([A-Za-z0-9_.-]+)(?=[ \t]*=)"#, options: [.anchorsMatchLines], color: \.jsonKey, group: 1)
    ]

    static let yamlStringOrCommentRegex: NSRegularExpression = {
        (try? NSRegularExpression(
            pattern: #"(\"(?:\\.|[^\"\\\n])*\"|'[^'\n]*')|((?:^|[ \t])(?:#|;)[^\n]*)"#,
            options: [.anchorsMatchLines]
        )) ?? NSRegularExpression()
    }()

    static let dockerfileRules: [LCCodeSyntaxRule] = [
        // Dockerfile instructions
        LCCodeSyntaxRule(
            #"^[ \t]*(?:FROM|RUN|CMD|LABEL|EXPOSE|ENV|ADD|COPY|ENTRYPOINT|VOLUME|USER|WORKDIR|ARG|ONBUILD|STOPSIGNAL|HEALTHCHECK|SHELL|MAINTAINER)\b"#,
            options: [.anchorsMatchLines, .caseInsensitive],
            color: \.keyword
        ),
        // Multi-stage build alias keyword
        LCCodeSyntaxRule(#"\bAS\b"#, color: \.directive),
        // Flags (--from=, --chown=, --platform=)
        LCCodeSyntaxRule(#"(?:^|[ \t])(--[A-Za-z0-9_-]+=?)"#, options: [.anchorsMatchLines], color: \.attribute, group: 1),
        // Build args & env vars ($VAR, ${VAR})
        LCCodeSyntaxRule(#"\$(?:\{[A-Za-z0-9_:-]+\}|[A-Za-z_][A-Za-z0-9_]*)"#, color: \.typeName),
        // Port numbers & numeric literals
        LCCodeSyntaxRule(#"\b\d+\b"#, color: \.number)
    ]

    static let dockerfileStringOrCommentRegex: NSRegularExpression = {
        (try? NSRegularExpression(
            pattern: #"(\"(?:\\.|[^\"\\\n])*\"|'[^'\n]*')|(^[ \t]*#[^\n]*)"#,
            options: [.anchorsMatchLines]
        )) ?? NSRegularExpression()
    }()

    static let diffRules: [LCCodeSyntaxRule] = [
        // Patch metadata headers
        LCCodeSyntaxRule(#"^(?:diff --git|index |new file mode|deleted file mode|similarity index|rename from|rename to)[^\n]*"#, options: [.anchorsMatchLines], color: \.directive),
        // File headers (--- a/..., +++ b/...)
        LCCodeSyntaxRule(#"^(?:---|\+\+\+)[ \t][^\n]*"#, options: [.anchorsMatchLines], color: \.markdownHeading),
        // Hunk headers (@@ -1,5 +1,6 @@)
        LCCodeSyntaxRule(#"^@@[^\n]*@@[^\n]*"#, options: [.anchorsMatchLines], color: \.attribute),
        // Added lines (+)
        LCCodeSyntaxRule(#"^\+(?!\+\+ )[^\n]*"#, options: [.anchorsMatchLines], color: \.diffAdded),
        // Removed lines (-)
        LCCodeSyntaxRule(#"^-(?!-- )[^\n]*"#, options: [.anchorsMatchLines], color: \.diffRemoved)
    ]

    static let javascriptRules: [LCCodeSyntaxRule] = [
        // Capitalized type / component names
        LCCodeSyntaxRule(#"\b[A-Z][A-Za-z0-9_]*\b"#, color: \.typeName),
        // Numeric literals
        LCCodeSyntaxRule(#"\b(?:0[xX][0-9A-Fa-f_]+|0[bB][01_]+|0[oO][0-7_]+|\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?[\d_]+)?n?)\b"#, color: \.number),
        // JS / TS keywords
        LCCodeSyntaxRule(
            #"\b(?:abstract|any|as|async|await|boolean|break|case|catch|class|const|continue|debugger|declare|default|delete|do|else|enum|export|extends|false|finally|for|from|function|get|if|implements|import|in|infer|instanceof|interface|is|keyof|let|module|namespace|never|new|null|number|object|of|override|package|private|protected|public|readonly|return|satisfies|set|static|string|super|switch|symbol|this|throw|true|try|type|typeof|undefined|unique|unknown|var|void|while|with|yield)\b"#,
            color: \.keyword
        ),
        // Decorators (@Component, @Injectable)
        LCCodeSyntaxRule(#"@[A-Za-z_][A-Za-z0-9_]*"#, color: \.attribute),
        // JSX opening/closing tags
        LCCodeSyntaxRule(#"</?[A-Za-z][A-Za-z0-9_.-]*"#, color: \.directive)
    ]

    static let javascriptStringOrCommentRegex: NSRegularExpression = {
        (try? NSRegularExpression(
            pattern: #"(`(?:\\.|[^`\\])*`|\"(?:\\.|[^\"\\\n])*\"|'(?:\\.|[^'\\\n])*')|(/\*[\s\S]*?\*/|//[^\n]*)"#,
            options: []
        )) ?? NSRegularExpression()
    }()

    static let cssRules: [LCCodeSyntaxRule] = [
        // At-rules (@media, @import, @keyframes, @layer)
        LCCodeSyntaxRule(#"@[A-Za-z-]+"#, color: \.directive),
        // Hex colors & numeric units
        LCCodeSyntaxRule(#"#[0-9A-Fa-f]{3,8}\b|\b\d+(?:\.\d+)?(?:px|rem|em|vh|vw|vmin|vmax|%|deg|s|ms|fr)?\b"#, color: \.number),
        // CSS property names
        LCCodeSyntaxRule(#"^[ \t]*([A-Za-z-][A-Za-z0-9-]*)(?=[ \t]*:)"#, options: [.anchorsMatchLines], color: \.jsonKey, group: 1),
        // Pseudo-classes & pseudo-elements
        LCCodeSyntaxRule(#"::?[A-Za-z-]+"#, color: \.attribute),
        // Class & ID selectors
        LCCodeSyntaxRule(#"[.#][A-Za-z_-][A-Za-z0-9_-]*"#, color: \.typeName),
        // Common CSS value keywords & !important
        LCCodeSyntaxRule(
            #"!important|\b(?:none|auto|inherit|initial|unset|block|inline|inline-block|flex|grid|absolute|relative|fixed|sticky|solid|dashed|dotted|hidden|visible|transparent|currentColor)\b"#,
            color: \.keyword
        )
    ]

    static let cssStringOrCommentRegex: NSRegularExpression = {
        (try? NSRegularExpression(
            pattern: #"(\"(?:\\.|[^\"\\\n])*\"|'(?:\\.|[^'\\\n])*')|(/\*[\s\S]*?\*/|//[^\n]*)"#,
            options: []
        )) ?? NSRegularExpression()
    }()

    static func rules(for language: LCCodeSyntaxLanguage) -> [LCCodeSyntaxRule] {
        switch language {
        case .swift: return swiftRules
        case .cFamily: return cFamilyRules
        case .javascript: return javascriptRules
        case .css: return cssRules
        case .json: return jsonRules
        case .xml: return xmlRules
        case .markdown: return markdownRules
        case .shell: return shellRules
        case .python: return pythonRules
        case .yaml: return yamlRules
        case .dockerfile: return dockerfileRules
        case .diff: return diffRules
        case .plainText: return []
        }
    }
}
