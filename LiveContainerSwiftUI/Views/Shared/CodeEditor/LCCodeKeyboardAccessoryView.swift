//
//  LCCodeKeyboardAccessoryView.swift
//  LiveContainerSwiftUI
//
//  Coding keyboard input accessory bar with quick-insert symbol snippets,
//  undo/redo controls, native Find navigator trigger, and keyboard dismiss.
//

import UIKit

// MARK: - Coding Keyboard Input Accessory Bar

@MainActor
final class LCCodeKeyboardAccessoryView: UIInputView {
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
