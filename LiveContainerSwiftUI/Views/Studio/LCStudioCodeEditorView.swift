//
//  LCStudioCodeEditorView.swift
//  LiveContainerSwiftUI
//
//  Native UITextView-backed code editor for LiveContainer Studio IDE:
//  adaptive Dark/Light syntax highlighting, synchronized line-number gutter
//  with inline error/warning dots and line tinting, smooth jump-to-line,
//  hardware-keyboard-aware coding accessory bar with native Find & Replace,
//  and read-only lock while the AI Agent is modifying workspace files.
//

import SwiftUI
import UIKit

#if canImport(GameController)
import GameController
#endif

// MARK: - SwiftUI Wrapper

struct LCStudioCodeEditorView: View {
    @Binding var text: String
    let filePath: String
    let diagnostics: [LCStudioDiagnostic]
    @Binding var jumpToLine: Int?
    let isEditable: Bool
    var readOnlyLabel: String = "Agent Editing — Read Only"
    var onSaveShortcut: (() -> Void)? = nil
    var onBeginEditing: (() -> Void)? = nil
    var onAskAgentSelection: ((String, Int, Int) -> Void)? = nil

    var body: some View {
        LCCodeTextViewRepresentable(
            text: $text,
            filePath: filePath,
            diagnostics: diagnostics,
            jumpToLine: $jumpToLine,
            isEditable: isEditable,
            onSaveShortcut: onSaveShortcut,
            onBeginEditing: onBeginEditing,
            onAskAgentSelection: onAskAgentSelection
        )
        .overlay(alignment: .topTrailing) {
            if !isEditable {
                LCStudioReadOnlyPill(label: readOnlyLabel)
                    .padding(.top, 10)
                    .padding(.trailing, 12)
                    .transition(.opacity)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct LCStudioReadOnlyPill: View {
    let label: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "lock.fill")
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text(label)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.orange)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
        .accessibilityLabel(label)
    }
}

// MARK: - Syntax Language & Highlighter

private enum LCCodeSyntaxLanguage: Equatable {
    case swift
    case cFamily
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
        case "json":
            return .json
        case "plist", "xml", "entitlements", "storyboard", "xib", "svg":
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
private struct LCCodeSyntaxPalette {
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
private struct LCCodeSyntaxRule {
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
private enum LCCodeSyntaxRules {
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

    static func rules(for language: LCCodeSyntaxLanguage) -> [LCCodeSyntaxRule] {
        switch language {
        case .swift: return swiftRules
        case .cFamily: return cFamilyRules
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

// MARK: - Line-Number & Diagnostic Gutter

@MainActor
private final class LCCodeGutterView: UIView {
    weak var textView: LCCodeTextView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let textView else { return }
        let palette = LCCodeSyntaxPalette.adaptive
        let traits = traitCollection

        palette.gutterBackground.resolvedColor(with: traits).setFill()
        UIRectFill(rect)

        // Trailing hairline separator
        let separatorWidth: CGFloat = 1.0 / max(traitCollection.displayScale, 1.0)
        palette.gutterSeparator.resolvedColor(with: traits).setFill()
        UIRectFill(CGRect(x: bounds.width - separatorWidth, y: rect.minY, width: separatorWidth, height: rect.height))

        let layoutManager = textView.layoutManager
        let textContainer = textView.textContainer
        let textInsetTop = textView.textContainerInset.top
        let contentOffsetY = textView.contentOffset.y
        let lineStarts = textView.lineStartOffsets
        let diagnosticMap = textView.highestSeverityByLine
        let activeLine = textView.currentCursorLine

        let baseFont = textView.codeFont
        let gutterFont = UIFont.monospacedDigitSystemFont(
            ofSize: max(10, baseFont.pointSize - 2),
            weight: .regular
        )
        let activeGutterFont = UIFont.monospacedDigitSystemFont(
            ofSize: max(10, baseFont.pointSize - 2),
            weight: .semibold
        )
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .right

        let normalAttrs: [NSAttributedString.Key: Any] = [
            .font: gutterFont,
            .foregroundColor: palette.gutterLineNumber.resolvedColor(with: traits),
            .paragraphStyle: paragraphStyle
        ]
        let activeAttrs: [NSAttributedString.Key: Any] = [
            .font: activeGutterFont,
            .foregroundColor: palette.gutterActiveLineNumber.resolvedColor(with: traits),
            .paragraphStyle: paragraphStyle
        ]

        let visibleTextRect = CGRect(
            x: 0,
            y: max(0, contentOffsetY - textInsetTop),
            width: textContainer.size.width,
            height: bounds.height + textInsetTop + 40
        )
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: visibleTextRect, in: textContainer)
        guard visibleGlyphRange.length > 0 else {
            // Draw line 1 for empty document
            let firstLineY = textInsetTop - contentOffsetY
            drawGutterRow(
                lineNumber: 1,
                y: firstLineY,
                height: baseFont.lineHeight,
                severity: diagnosticMap[1],
                isActive: activeLine == 1,
                normalAttrs: normalAttrs,
                activeAttrs: activeAttrs,
                palette: palette,
                traits: traits
            )
            return
        }

        var drawnLines = Set<Int>()
        var lastLineRectMaxY: CGFloat = textInsetTop - contentOffsetY
        var lastLineHeight: CGFloat = baseFont.lineHeight

        layoutManager.enumerateLineFragments(forGlyphRange: visibleGlyphRange) { lineRect, _, _, glyphRange, _ in
            let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let lineNumber = Self.lineNumber(forUTF16Offset: charRange.location, lineStarts: lineStarts)
            let y = lineRect.minY + textInsetTop - contentOffsetY
            lastLineRectMaxY = y + lineRect.height
            lastLineHeight = lineRect.height

            if !drawnLines.contains(lineNumber) {
                drawnLines.insert(lineNumber)
                self.drawGutterRow(
                    lineNumber: lineNumber,
                    y: y,
                    height: lineRect.height,
                    severity: diagnosticMap[lineNumber],
                    isActive: lineNumber == activeLine,
                    normalAttrs: normalAttrs,
                    activeAttrs: activeAttrs,
                    palette: palette,
                    traits: traits
                )
            }
        }

        // Extra trailing empty line (e.g., text ends with "\n")
        if textView.text.hasSuffix("\n") {
            let trailingLine = lineStarts.count
            if !drawnLines.contains(trailingLine) && lastLineRectMaxY < bounds.height {
                drawGutterRow(
                    lineNumber: trailingLine,
                    y: lastLineRectMaxY,
                    height: lastLineHeight,
                    severity: diagnosticMap[trailingLine],
                    isActive: trailingLine == activeLine,
                    normalAttrs: normalAttrs,
                    activeAttrs: activeAttrs,
                    palette: palette,
                    traits: traits
                )
            }
        }
    }

    private func drawGutterRow(
        lineNumber: Int,
        y: CGFloat,
        height: CGFloat,
        severity: LCStudioDiagnosticSeverity?,
        isActive: Bool,
        normalAttrs: [NSAttributedString.Key: Any],
        activeAttrs: [NSAttributedString.Key: Any],
        palette: LCCodeSyntaxPalette,
        traits: UITraitCollection
    ) {
        if let severity {
            let bgColor: UIColor
            switch severity {
            case .error: bgColor = palette.errorLineTint
            case .warning: bgColor = palette.warningLineTint
            case .note: bgColor = palette.noteLineTint
            }
            bgColor.resolvedColor(with: traits).setFill()
            UIRectFill(CGRect(x: 0, y: y, width: bounds.width - 1, height: height))

            let dotColor: UIColor
            switch severity {
            case .error: dotColor = .systemRed
            case .warning: dotColor = .systemOrange
            case .note: dotColor = .systemBlue
            }
            let dotSize: CGFloat = 7
            let dotRect = CGRect(
                x: 5,
                y: y + (height - dotSize) * 0.5,
                width: dotSize,
                height: dotSize
            )
            dotColor.resolvedColor(with: traits).setFill()
            UIBezierPath(ovalIn: dotRect).fill()
        }

        let label = "\(lineNumber)" as NSString
        let attrs = isActive ? activeAttrs : normalAttrs
        let font = (attrs[.font] as? UIFont) ?? UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let textY = y + max(0, (height - font.lineHeight) * 0.5)
        let textRect = CGRect(x: 13, y: textY, width: max(8, bounds.width - 20), height: font.lineHeight + 2)
        label.draw(in: textRect, withAttributes: attrs)
    }

    private static func lineNumber(forUTF16Offset offset: Int, lineStarts: [Int]) -> Int {
        guard !lineStarts.isEmpty else { return 1 }
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low + 1
    }
}

// MARK: - Coding Keyboard Input Accessory Bar

@MainActor
private final class LCCodeKeyboardAccessoryView: UIInputView {
    private weak var textView: LCCodeTextView?
    private var undoButton: UIButton?
    private var redoButton: UIButton?
    private var symbolButtons: [(button: UIButton, title: String)] = []
    private var iconButtons: [(button: UIButton, systemName: String)] = []

    private struct QuickSymbol {
        let title: String
        let insert: String
        let cursorBackOffset: Int
        let accessibilityName: String
    }

    private static let symbols: [QuickSymbol] = [
        QuickSymbol(title: "⇥", insert: "    ", cursorBackOffset: 0, accessibilityName: "Indent"),
        QuickSymbol(title: "{ }", insert: "{}", cursorBackOffset: 1, accessibilityName: "Curly Braces"),
        QuickSymbol(title: "( )", insert: "()", cursorBackOffset: 1, accessibilityName: "Parentheses"),
        QuickSymbol(title: "[ ]", insert: "[]", cursorBackOffset: 1, accessibilityName: "Square Brackets"),
        QuickSymbol(title: "\" \"", insert: "\"\"", cursorBackOffset: 1, accessibilityName: "Quotes"),
        QuickSymbol(title: ":", insert: ":", cursorBackOffset: 0, accessibilityName: "Colon"),
        QuickSymbol(title: "->", insert: " -> ", cursorBackOffset: 0, accessibilityName: "Arrow"),
        QuickSymbol(title: "//", insert: "// ", cursorBackOffset: 0, accessibilityName: "Comment"),
        QuickSymbol(title: ".", insert: ".", cursorBackOffset: 0, accessibilityName: "Dot"),
        QuickSymbol(title: "=", insert: " = ", cursorBackOffset: 0, accessibilityName: "Equals")
    ]

    init(textView: LCCodeTextView) {
        self.textView = textView
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        autoresizingMask = [.flexibleWidth]
        buildBar()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: LCCodeKeyboardAccessoryView, _) in
            self.applyDynamicFonts()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refreshUndoRedoState() {
        undoButton?.isEnabled = textView?.undoManager?.canUndo ?? false
        redoButton?.isEnabled = textView?.undoManager?.canRedo ?? false
    }

    private var scaledSymbolFont: UIFont {
        let base = UIFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        return UIFontMetrics(forTextStyle: .footnote).scaledFont(for: base, maximumPointSize: 18)
    }

    private var scaledIconPointSize: CGFloat {
        min(19, max(14, UIFontMetrics(forTextStyle: .body).scaledValue(for: 15)))
    }

    private func applyDynamicFonts() {
        let symbolFont = scaledSymbolFont
        for entry in symbolButtons {
            var config = entry.button.configuration ?? UIButton.Configuration.tinted()
            var titleAttr = AttributedString(entry.title)
            titleAttr.font = symbolFont
            config.attributedTitle = titleAttr
            entry.button.configuration = config
        }

        let iconConfig = UIImage.SymbolConfiguration(pointSize: scaledIconPointSize, weight: .medium)
        for entry in iconButtons {
            var config = entry.button.configuration ?? UIButton.Configuration.plain()
            config.image = UIImage(systemName: entry.systemName, withConfiguration: iconConfig)
            entry.button.configuration = config
        }
    }

    private func buildBar() {
        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let symbolStack = UIStackView()
        symbolStack.axis = .horizontal
        symbolStack.spacing = 6
        symbolStack.alignment = .center
        symbolStack.translatesAutoresizingMaskIntoConstraints = false

        let symbolFont = scaledSymbolFont
        for symbol in Self.symbols {
            var config = UIButton.Configuration.tinted()
            config.cornerStyle = .medium
            config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10)
            var titleAttr = AttributedString(symbol.title)
            titleAttr.font = symbolFont
            config.attributedTitle = titleAttr
            config.baseForegroundColor = .label
            config.baseBackgroundColor = .tertiarySystemFill

            let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                self?.textView?.insertCodeSnippet(symbol.insert, cursorBackOffset: symbol.cursorBackOffset)
            })
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: 38),
                button.heightAnchor.constraint(greaterThanOrEqualToConstant: 38)
            ])
            button.accessibilityLabel = symbol.accessibilityName
            symbolButtons.append((button, symbol.title))
            symbolStack.addArrangedSubview(button)
        }

        scrollView.addSubview(symbolStack)

        let actionsStack = UIStackView()
        actionsStack.axis = .horizontal
        actionsStack.spacing = 2
        actionsStack.alignment = .center
        actionsStack.translatesAutoresizingMaskIntoConstraints = false

        let undo = makeIconButton(systemName: "arrow.uturn.backward", label: "Undo") { [weak self] in
            self?.textView?.undoManager?.undo()
            self?.refreshUndoRedoState()
        }
        let redo = makeIconButton(systemName: "arrow.uturn.forward", label: "Redo") { [weak self] in
            self?.textView?.undoManager?.redo()
            self?.refreshUndoRedoState()
        }
        let find = makeIconButton(systemName: "magnifyingglass", label: "Find in File") { [weak self] in
            self?.textView?.presentFindNavigator()
        }
        let done = makeIconButton(systemName: "keyboard.chevron.compact.down", label: "Dismiss Keyboard") { [weak self] in
            self?.textView?.resignFirstResponder()
        }

        self.undoButton = undo
        self.redoButton = redo

        actionsStack.addArrangedSubview(undo)
        actionsStack.addArrangedSubview(redo)
        actionsStack.addArrangedSubview(find)
        actionsStack.addArrangedSubview(done)

        let divider = UIView()
        divider.backgroundColor = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        addSubview(scrollView)
        addSubview(divider)
        addSubview(actionsStack)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.trailingAnchor.constraint(equalTo: divider.leadingAnchor, constant: -6),

            symbolStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            symbolStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            symbolStack.topAnchor.constraint(equalTo: scrollView.frameLayoutGuide.topAnchor),
            symbolStack.bottomAnchor.constraint(equalTo: scrollView.frameLayoutGuide.bottomAnchor),

            divider.widthAnchor.constraint(equalToConstant: 0.5),
            divider.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            divider.trailingAnchor.constraint(equalTo: actionsStack.leadingAnchor, constant: -4),

            actionsStack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
            actionsStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        refreshUndoRedoState()
    }

    private func makeIconButton(
        systemName: String,
        label: String,
        action: @escaping @MainActor () -> Void
    ) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(
            systemName: systemName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: scaledIconPointSize, weight: .medium)
        )
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        config.baseForegroundColor = .label
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in
            action()
        })
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 40)
        ])
        button.accessibilityLabel = label
        iconButtons.append((button, systemName))
        return button
    }
}

// MARK: - Custom UITextView (`LCCodeTextView`)

@MainActor
final class LCCodeTextView: UITextView {
    private let gutterView = LCCodeGutterView()
    private var codingAccessoryView: LCCodeKeyboardAccessoryView?
    private var highlightDebounceTask: Task<Void, Never>?
    private var jumpFlashClearTask: Task<Void, Never>?
    private var flashedLine: Int?
    private var pendingJumpLine: Int?
    private var isApplyingSyntaxHighlight = false
    private var lastAppliedFont: UIFont?
    private var needsFullFontPass = true
    private var cachedGutterWidth: CGFloat = 46

    fileprivate var language: LCCodeSyntaxLanguage = .swift
    private(set) var diagnostics: [LCStudioDiagnostic] = []
    var onSaveShortcut: (() -> Void)?

    private(set) var lineStartOffsets: [Int] = [0]
    private(set) var highestSeverityByLine: [Int: LCStudioDiagnosticSeverity] = [:]
    private(set) var currentCursorLine: Int = 1

    var codeFont: UIFont {
        let base = UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
        return UIFontMetrics(forTextStyle: .footnote).scaledFont(for: base)
    }

    init() {
        // Explicit TextKit 1 stack guarantees deterministic, O(visible lines) line-fragment geometry
        // for synchronized line-number gutters and instant jump-to-line across large source files.
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        super.init(frame: .zero, textContainer: textContainer)
        configureView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            highlightDebounceTask?.cancel()
            highlightDebounceTask = nil
            jumpFlashClearTask?.cancel()
            jumpFlashClearTask = nil
        }
    }

    private func configureView() {
        backgroundColor = .systemBackground
        font = codeFont
        textColor = .label
        autocorrectionType = .no
        autocapitalizationType = .none
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        spellCheckingType = .no
        keyboardDismissMode = .interactive
        alwaysBounceVertical = true
        isFindInteractionEnabled = true
        allowsEditingTextAttributes = false
        adjustsFontForContentSizeCategory = true
        textContainer.lineFragmentPadding = 6

        gutterView.textView = self
        addSubview(gutterView)

        let accessory = LCCodeKeyboardAccessoryView(textView: self)
        self.codingAccessoryView = accessory
        updateInputAccessoryVisibility()

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (self: LCCodeTextView, _) in
            self.font = self.codeFont
            self.needsFullFontPass = true
            self.updateGutterMetrics()
            self.applySyntaxHighlightingNow()
            self.gutterView.setNeedsDisplay()
        }

        #if canImport(GameController)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHardwareKeyboardChanged),
            name: .GCKeyboardDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHardwareKeyboardChanged),
            name: .GCKeyboardDidDisconnect,
            object: nil
        )
        #endif

        updateGutterMetrics()
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        let saveCmd = UIKeyCommand(
            title: "Save File",
            action: #selector(handleSaveKeyCommand),
            input: "s",
            modifierFlags: .command
        )
        commands.append(saveCmd)
        return commands
    }

    @objc private func handleSaveKeyCommand() {
        onSaveShortcut?()
    }

    @objc private func handleHardwareKeyboardChanged() {
        updateInputAccessoryVisibility()
    }

    func updateInputAccessoryVisibility() {
        let hasHardwareKeyboard: Bool
        #if canImport(GameController)
        hasHardwareKeyboard = GCKeyboard.coalesced != nil
        #else
        hasHardwareKeyboard = false
        #endif

        let desiredAccessory: UIView? = (isEditable && !hasHardwareKeyboard) ? codingAccessoryView : nil
        if inputAccessoryView !== desiredAccessory {
            inputAccessoryView = desiredAccessory
            if isFirstResponder {
                reloadInputViews()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let pending = pendingJumpLine, bounds.width > 0, bounds.height > 0 {
            pendingJumpLine = nil
            scrollToLine(pending, animated: false)
        }
        syncGutterFrame()
    }

    func markNeedsFullFontPass() {
        needsFullFontPass = true
    }

    func updateDiagnostics(_ newDiagnostics: [LCStudioDiagnostic], applyHighlight: Bool = true) {
        guard diagnostics != newDiagnostics else { return }
        diagnostics = newDiagnostics
        rebuildDiagnosticIndex()
        if applyHighlight {
            applySyntaxHighlightingNow()
        }
        gutterView.setNeedsDisplay()
    }

    func syncGutterFrame() {
        let width = cachedGutterWidth
        let frame = CGRect(
            x: 0,
            y: contentOffset.y,
            width: width,
            height: bounds.height
        )
        if gutterView.frame != frame {
            gutterView.frame = frame
        }
        bringSubviewToFront(gutterView)
        gutterView.setNeedsDisplay()
    }

    func insertCodeSnippet(_ snippet: String, cursorBackOffset: Int) {
        guard isEditable else { return }
        let selected = selectedRange
        if cursorBackOffset > 0 && selected.length > 0 && snippet.count == 2 {
            // Wrap current selection with paired delimiter (e.g., (), {}, [], "")
            let open = String(snippet.prefix(1))
            let close = String(snippet.suffix(1))
            let nsText = (text ?? "") as NSString
            if NSMaxRange(selected) <= nsText.length,
               let targetRange = selectedTextRange ?? textRange(from: beginningOfDocument, to: beginningOfDocument) {
                let inner = nsText.substring(with: selected)
                replace(targetRange, withText: open + inner + close)
                selectedRange = NSRange(location: selected.location + 1, length: selected.length)
                codingAccessoryView?.refreshUndoRedoState()
                return
            }
        }

        insertText(snippet)
        if cursorBackOffset > 0 {
            let current = selectedRange
            let target = max(0, current.location - cursorBackOffset)
            selectedRange = NSRange(location: target, length: 0)
        }
        codingAccessoryView?.refreshUndoRedoState()
    }

    func presentFindNavigator() {
        if let findInteraction {
            findInteraction.presentFindNavigator(showingReplace: isEditable)
        }
    }

    func prepareLineMetricsWithoutHighlighting() {
        rebuildLineStartIndex()
        updateGutterMetrics()
        updateCursorLine()
        codingAccessoryView?.refreshUndoRedoState()
        gutterView.setNeedsDisplay()
    }

    func refreshAfterTextMutation(immediate: Bool) {
        rebuildLineStartIndex()
        updateGutterMetrics()
        updateCursorLine()
        codingAccessoryView?.refreshUndoRedoState()

        if immediate || (text?.utf16.count ?? 0) <= 4_096 {
            highlightDebounceTask?.cancel()
            highlightDebounceTask = nil
            applySyntaxHighlightingNow()
        } else {
            highlightDebounceTask?.cancel()
            highlightDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
                self?.applySyntaxHighlightingNow()
            }
        }
        gutterView.setNeedsDisplay()
    }

    func updateCursorLine() {
        let offset = selectedRange.location
        let line = Self.lineNumber(forUTF16Offset: offset, lineStarts: lineStartOffsets)
        if line != currentCursorLine {
            currentCursorLine = line
            gutterView.setNeedsDisplay()
        }
    }

    func jumpTo(line targetLine: Int, applyHighlight: Bool = true) {
        rebuildLineStartIndex()
        guard !lineStartOffsets.isEmpty else { return }
        let clampedIndex = max(0, min(targetLine - 1, lineStartOffsets.count - 1))
        let startOffset = lineStartOffsets[clampedIndex]
        let totalLength = (text as NSString?)?.length ?? 0
        let safeLocation = min(startOffset, totalLength)

        selectedRange = NSRange(location: safeLocation, length: 0)
        updateCursorLine()

        if bounds.width > 0 && bounds.height > 0 {
            pendingJumpLine = nil
            scrollToLine(clampedIndex + 1, animated: true)
        } else {
            pendingJumpLine = clampedIndex + 1
        }

        flashedLine = clampedIndex + 1
        if applyHighlight {
            applySyntaxHighlightingNow()
        }
        jumpFlashClearTask?.cancel()
        jumpFlashClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let self else { return }
            self.flashedLine = nil
            self.applySyntaxHighlightingNow()
        }
    }

    private func scrollToLine(_ oneBasedLine: Int, animated: Bool) {
        guard !lineStartOffsets.isEmpty else { return }
        let clampedIndex = max(0, min(oneBasedLine - 1, lineStartOffsets.count - 1))
        let startOffset = lineStartOffsets[clampedIndex]
        let totalLength = (text as NSString?)?.length ?? 0
        let safeLocation = min(startOffset, totalLength)

        layoutManager.ensureLayout(for: textContainer)
        guard layoutManager.numberOfGlyphs > 0 || !layoutManager.extraLineFragmentRect.isEmpty else { return }

        let lineRect: CGRect
        if safeLocation >= totalLength && !layoutManager.extraLineFragmentRect.isEmpty {
            lineRect = layoutManager.extraLineFragmentRect
        } else if totalLength > 0 {
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: max(0, min(safeLocation, totalLength - 1)))
            lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        } else {
            return
        }

        let targetY = lineRect.minY + textContainerInset.top - bounds.height * 0.32
        let maxOffsetY = max(-adjustedContentInset.top, contentSize.height - bounds.height + adjustedContentInset.bottom)
        let clampedY = max(-adjustedContentInset.top, min(targetY, maxOffsetY))
        setContentOffset(CGPoint(x: contentOffset.x, y: clampedY), animated: animated)
    }

    // MARK: - Indexing & Highlighting

    private func rebuildLineStartIndex() {
        let nsString = (text ?? "") as NSString
        let length = nsString.length
        var starts: [Int] = [0]
        starts.reserveCapacity(max(16, length / 32))

        var index = 0
        while index < length {
            let lineRange = nsString.lineRange(for: NSRange(location: index, length: 0))
            let nextStart = NSMaxRange(lineRange)
            if nextStart < length {
                starts.append(nextStart)
            } else if nextStart == length && length > 0 && nsString.character(at: length - 1) == 0x0A {
                starts.append(length)
            }
            if nextStart <= index { break }
            index = nextStart
        }
        lineStartOffsets = starts
    }

    private func rebuildDiagnosticIndex() {
        var map: [Int: LCStudioDiagnosticSeverity] = [:]
        for diag in diagnostics {
            guard let line = diag.line, line > 0 else { continue }
            if let existing = map[line] {
                if severityRank(diag.severity) > severityRank(existing) {
                    map[line] = diag.severity
                }
            } else {
                map[line] = diag.severity
            }
        }
        highestSeverityByLine = map
    }

    private func severityRank(_ severity: LCStudioDiagnosticSeverity) -> Int {
        switch severity {
        case .error: return 3
        case .warning: return 2
        case .note: return 1
        }
    }

    private func updateGutterMetrics() {
        let digits = max(3, String(max(1, lineStartOffsets.count)).count)
        let sampleFont = UIFont.monospacedDigitSystemFont(ofSize: max(10, codeFont.pointSize - 2), weight: .semibold)
        let sample = String(repeating: "8", count: digits) as NSString
        let textWidth = ceil(sample.size(withAttributes: [.font: sampleFont]).width)
        let computed = max(44, textWidth + 24)
        if abs(computed - cachedGutterWidth) > 0.5 || abs(textContainerInset.left - (computed + 6)) > 0.5 {
            cachedGutterWidth = computed
            textContainerInset = UIEdgeInsets(top: 10, left: computed + 6, bottom: 28, right: 10)
            syncGutterFrame()
        }
    }

    func applySyntaxHighlightingNow() {
        // Never mutate attributed text during active IME composition.
        guard markedTextRange == nil, !isApplyingSyntaxHighlight else { return }

        let rawString = textStorage.string
        let totalLength = (rawString as NSString).length
        let fullRange = NSRange(location: 0, length: totalLength)
        let palette = LCCodeSyntaxPalette.adaptive
        let traits = traitCollection
        let activeFont = codeFont

        isApplyingSyntaxHighlight = true
        defer { isApplyingSyntaxHighlight = false }

        let savedSelection = selectedRange
        textStorage.beginEditing()

        if totalLength > 0 {
            let plainColor = palette.plain.resolvedColor(with: traits)
            if needsFullFontPass || lastAppliedFont != activeFont {
                textStorage.addAttributes([
                    .font: activeFont,
                    .foregroundColor: plainColor
                ], range: fullRange)
                lastAppliedFont = activeFont
                needsFullFontPass = false
            } else {
                textStorage.addAttribute(.foregroundColor, value: plainColor, range: fullRange)
            }
            textStorage.removeAttribute(.backgroundColor, range: fullRange)

            // Guard extremely huge files from blocking the main thread while still coloring full code files.
            let highlightLimit = min(totalLength, 200_000)
            let highlightRange = NSRange(location: 0, length: highlightLimit)
            let rules = LCCodeSyntaxRules.rules(for: language)

            for rule in rules {
                let color = palette[keyPath: rule.colorKeyPath].resolvedColor(with: traits)
                rule.regex.enumerateMatches(in: rawString, options: [], range: highlightRange) { match, _, _ in
                    guard let match else { return }
                    let range = rule.captureGroup < match.numberOfRanges
                        ? match.range(at: rule.captureGroup)
                        : match.range
                    if range.location != NSNotFound && range.length > 0 && NSMaxRange(range) <= totalLength {
                        textStorage.addAttribute(.foregroundColor, value: color, range: range)
                    }
                }
            }

            // Combined left-to-right pass for strings & comments so comment markers inside
            // strings never turn into comments and quotes inside comments don't leak.
            let combinedStringCommentRegex: NSRegularExpression?
            switch language {
            case .swift: combinedStringCommentRegex = LCCodeSyntaxRules.swiftStringOrCommentRegex
            case .cFamily: combinedStringCommentRegex = LCCodeSyntaxRules.cFamilyStringOrCommentRegex
            case .shell: combinedStringCommentRegex = LCCodeSyntaxRules.shellStringOrCommentRegex
            case .python: combinedStringCommentRegex = LCCodeSyntaxRules.pythonStringOrCommentRegex
            case .yaml: combinedStringCommentRegex = LCCodeSyntaxRules.yamlStringOrCommentRegex
            case .dockerfile: combinedStringCommentRegex = LCCodeSyntaxRules.dockerfileStringOrCommentRegex
            default: combinedStringCommentRegex = nil
            }
            if let combinedStringCommentRegex {
                let stringColor = palette.string.resolvedColor(with: traits)
                let commentColor = palette.comment.resolvedColor(with: traits)
                combinedStringCommentRegex.enumerateMatches(in: rawString, options: [], range: highlightRange) { match, _, _ in
                    guard let match else { return }
                    if match.numberOfRanges > 1 {
                        let stringRange = match.range(at: 1)
                        if stringRange.location != NSNotFound && stringRange.length > 0 && NSMaxRange(stringRange) <= totalLength {
                            textStorage.addAttribute(.foregroundColor, value: stringColor, range: stringRange)
                            return
                        }
                    }
                    if match.numberOfRanges > 2 {
                        let commentRange = match.range(at: 2)
                        if commentRange.location != NSNotFound && commentRange.length > 0 && NSMaxRange(commentRange) <= totalLength {
                            textStorage.addAttribute(.foregroundColor, value: commentColor, range: commentRange)
                        }
                    }
                }
            }

            // Apply line-level diagnostic tints
            for (line, severity) in highestSeverityByLine {
                guard let lineRange = utf16Range(forLine: line, totalLength: totalLength) else { continue }
                let bgColor: UIColor
                switch severity {
                case .error: bgColor = palette.errorLineTint
                case .warning: bgColor = palette.warningLineTint
                case .note: bgColor = palette.noteLineTint
                }
                textStorage.addAttribute(
                    .backgroundColor,
                    value: bgColor.resolvedColor(with: traits),
                    range: lineRange
                )
            }

            // Temporary jump-to-line flash tint
            if let flashedLine, let lineRange = utf16Range(forLine: flashedLine, totalLength: totalLength) {
                textStorage.addAttribute(
                    .backgroundColor,
                    value: palette.jumpFlashTint.resolvedColor(with: traits),
                    range: lineRange
                )
            }
        }

        textStorage.endEditing()

        // Ensure typing attributes stay consistent for freshly entered characters
        typingAttributes = [
            .font: activeFont,
            .foregroundColor: palette.plain.resolvedColor(with: traits)
        ]

        if savedSelection.location <= totalLength && NSMaxRange(savedSelection) <= totalLength {
            if selectedRange != savedSelection {
                selectedRange = savedSelection
            }
        }
    }

    private func utf16Range(forLine line: Int, totalLength: Int) -> NSRange? {
        let index = line - 1
        guard index >= 0 && index < lineStartOffsets.count else { return nil }
        let start = lineStartOffsets[index]
        guard start < totalLength else { return nil }
        let end: Int
        if index + 1 < lineStartOffsets.count {
            end = min(lineStartOffsets[index + 1], totalLength)
        } else {
            end = totalLength
        }
        let length = max(0, end - start)
        return length > 0 ? NSRange(location: start, length: length) : nil
    }

    func oneBasedLineNumber(forUTF16Offset offset: Int) -> Int {
        Self.lineNumber(forUTF16Offset: offset, lineStarts: lineStartOffsets)
    }

    private static func lineNumber(forUTF16Offset offset: Int, lineStarts: [Int]) -> Int {
        guard !lineStarts.isEmpty else { return 1 }
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low + 1
    }
}

// MARK: - UIViewRepresentable Bridge

private struct LCCodeTextViewRepresentable: UIViewRepresentable {
    @Binding var text: String
    let filePath: String
    let diagnostics: [LCStudioDiagnostic]
    @Binding var jumpToLine: Int?
    let isEditable: Bool
    let onSaveShortcut: (() -> Void)?
    let onBeginEditing: (() -> Void)?
    let onAskAgentSelection: ((String, Int, Int) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> LCCodeTextView {
        let textView = LCCodeTextView()
        textView.delegate = context.coordinator
        textView.language = LCCodeSyntaxLanguage.detect(from: filePath)
        textView.isEditable = isEditable
        textView.onSaveShortcut = onSaveShortcut
        textView.text = text
        textView.markNeedsFullFontPass()
        textView.updateDiagnostics(diagnostics, applyHighlight: false)
        textView.accessibilityLabel = "Code editor for \((filePath as NSString).lastPathComponent)"
        textView.prepareLineMetricsWithoutHighlighting()
        if let initialJumpLine = jumpToLine {
            textView.jumpTo(line: initialJumpLine, applyHighlight: false)
            let coordinator = context.coordinator
            Task { @MainActor in
                coordinator.clearJumpToLineIfMatching(initialJumpLine)
            }
        }
        textView.applySyntaxHighlightingNow()
        textView.updateInputAccessoryVisibility()
        return textView
    }

    func updateUIView(_ uiView: LCCodeTextView, context: Context) {
        context.coordinator.parent = self
        uiView.onSaveShortcut = onSaveShortcut

        let detectedLanguage = LCCodeSyntaxLanguage.detect(from: filePath)
        let languageChanged = uiView.language != detectedLanguage
        if languageChanged {
            uiView.language = detectedLanguage
        }

        if uiView.isEditable != isEditable {
            uiView.isEditable = isEditable
            if !isEditable && uiView.isFirstResponder {
                uiView.resignFirstResponder()
            }
            uiView.updateInputAccessoryVisibility()
        }

        let diagnosticsChanged = uiView.diagnostics != diagnostics
        if diagnosticsChanged {
            uiView.updateDiagnostics(diagnostics, applyHighlight: false)
        }

        let isFileSwitch = context.coordinator.lastFilePath != filePath
        context.coordinator.lastFilePath = filePath
        uiView.accessibilityLabel = "Code editor for \((filePath as NSString).lastPathComponent)\(isEditable ? "" : ", read only")"

        var needsHighlightPass = languageChanged || diagnosticsChanged

        if uiView.text != text && uiView.markedTextRange == nil {
            context.coordinator.isUpdatingFromSwiftUI = true
            let previousSelection = uiView.selectedRange
            let previousOffset = uiView.contentOffset
            uiView.text = text
            uiView.markNeedsFullFontPass()
            uiView.prepareLineMetricsWithoutHighlighting()

            if isFileSwitch {
                uiView.selectedRange = NSRange(location: 0, length: 0)
                uiView.setContentOffset(CGPoint(x: 0, y: -uiView.adjustedContentInset.top), animated: false)
            } else {
                let maxLen = (text as NSString).length
                let safeLoc = min(previousSelection.location, maxLen)
                let safeLen = min(previousSelection.length, max(0, maxLen - safeLoc))
                uiView.selectedRange = NSRange(location: safeLoc, length: safeLen)
                uiView.setContentOffset(previousOffset, animated: false)
            }
            context.coordinator.isUpdatingFromSwiftUI = false
            needsHighlightPass = true
        }

        if let targetLine = jumpToLine {
            uiView.jumpTo(line: targetLine, applyHighlight: false)
            needsHighlightPass = true
            let coordinator = context.coordinator
            Task { @MainActor in
                coordinator.clearJumpToLineIfMatching(targetLine)
            }
        }

        if needsHighlightPass {
            uiView.applySyntaxHighlightingNow()
            uiView.syncGutterFrame()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: LCCodeTextViewRepresentable
        var isUpdatingFromSwiftUI = false
        var lastFilePath: String = ""

        init(parent: LCCodeTextViewRepresentable) {
            self.parent = parent
            self.lastFilePath = parent.filePath
        }

        func clearJumpToLineIfMatching(_ line: Int) {
            if parent.jumpToLine == line {
                parent.jumpToLine = nil
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onBeginEditing?()
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isUpdatingFromSwiftUI, let codeView = textView as? LCCodeTextView else { return }
            let updatedText = codeView.text ?? ""
            if parent.text != updatedText {
                parent.text = updatedText
            }
            // Wait until IME composition commits before mutating textStorage attributes.
            if codeView.markedTextRange == nil {
                codeView.refreshAfterTextMutation(immediate: false)
            } else {
                codeView.syncGutterFrame()
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard let codeView = textView as? LCCodeTextView else { return }
            codeView.updateCursorLine()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let codeView = scrollView as? LCCodeTextView else { return }
            codeView.syncGutterFrame()
        }

        private static let autoClosingPairs: [String: String] = [
            "(": ")",
            "{": "}",
            "[": "]",
            "\"": "\""
        ]

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            guard textView.markedTextRange == nil,
                  let codeView = textView as? LCCodeTextView else {
                return true
            }

            // Character-pair auto-closing for `(`, `{`, `[`, `"` when typing a single opening char.
            if codeView.isEditable, text.count == 1, let closing = Self.autoClosingPairs[text] {
                let nsString = (codeView.text ?? "") as NSString
                // Avoid auto-closing escaped quotes (`\"`).
                if text == "\"", range.location > 0, range.location <= nsString.length,
                   nsString.character(at: range.location - 1) == 0x5C {
                    return true
                }
                if range.length > 0, NSMaxRange(range) <= nsString.length,
                   let targetRange = codeView.selectedTextRange {
                    let inner = nsString.substring(with: range)
                    codeView.replace(targetRange, withText: text + inner + closing)
                    codeView.selectedRange = NSRange(location: range.location + 1, length: range.length)
                    return false
                } else if range.length == 0 {
                    codeView.insertText(text + closing)
                    codeView.selectedRange = NSRange(location: range.location + 1, length: 0)
                    return false
                }
            }

            guard text == "\n" else {
                return true
            }

            // Preserve leading whitespace indentation on Return, plus extra indent after `{`.
            let nsString = (codeView.text ?? "") as NSString
            guard range.location <= nsString.length else { return true }
            let lineRange = nsString.lineRange(for: NSRange(location: range.location, length: 0))
            let currentLine = nsString.substring(with: lineRange)
            var indent = ""
            for ch in currentLine {
                if ch == " " || ch == "\t" {
                    indent.append(ch)
                } else {
                    break
                }
            }

            let prefixBeforeCursor = nsString.substring(
                with: NSRange(location: lineRange.location, length: max(0, range.location - lineRange.location))
            ).trimmingCharacters(in: .whitespaces)
            if prefixBeforeCursor.hasSuffix("{") || prefixBeforeCursor.hasSuffix(":") {
                indent += "    "
            }

            if !indent.isEmpty {
                codeView.insertText("\n" + indent)
                return false
            }
            return true
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0,
                  let onAskAgentSelection = parent.onAskAgentSelection,
                  let codeView = textView as? LCCodeTextView else {
                return UIMenu(children: suggestedActions)
            }
            let nsString = (codeView.text ?? "") as NSString
            guard NSMaxRange(range) <= nsString.length else {
                return UIMenu(children: suggestedActions)
            }
            let selectedText = nsString.substring(with: range)
            let startLine = codeView.oneBasedLineNumber(forUTF16Offset: range.location)
            let endOffset = max(range.location, NSMaxRange(range) - 1)
            let endLine = codeView.oneBasedLineNumber(forUTF16Offset: endOffset)

            let askAction = UIAction(
                title: "Ask Agent",
                image: UIImage(systemName: "sparkles")
            ) { _ in
                onAskAgentSelection(selectedText, startLine, endLine)
            }
            return UIMenu(children: [askAction] + suggestedActions)
        }
    }
}
