//
//  LCLinuxTerminalAccessoryBar.swift
//  LiveContainerSwiftUI
//
//  Hardware-keyboard-aware Liquid Glass terminal accessory bar with sticky
//  modifier buttons and leak-free press-and-hold auto-repeat arrow keys.
//

import GhosttyTerminal
import UIKit

@MainActor
final class LCLinuxTerminalAccessoryBar: UIView {
    private static let barHeight: CGFloat = 50
    private static let buttonSize: CGFloat = 34
    private static let preferredHeight: CGFloat = 58

    private weak var terminalView: LCLinuxGhosttyView?
    private let glassView: UIVisualEffectView
    private let scrollView = UIScrollView()
    private let stackView = UIStackView()
    private var modifierButtons: [(TerminalPublicStickyModifier, UIButton)] = []
    private var repeatingButtons: [LCLinuxRepeatingAccessoryButton] = []

    init(terminalView: LCLinuxGhosttyView) {
        self.terminalView = terminalView
        let glassEffect = UIGlassEffect(style: .regular)
        glassEffect.isInteractive = true
        self.glassView = UIVisualEffectView(effect: glassEffect)

        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: Self.preferredHeight))
        autoresizingMask = .flexibleWidth
        setupLayout()
        buildButtons()

        terminalView.setStickyModifierChangeHandler { [weak self] in
            self?.refreshModifierStyles()
        }
        refreshModifierStyles()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.preferredHeight)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopAllRepeating()
        }
    }

    func stopAllRepeating() {
        for button in repeatingButtons {
            button.stopRepeating()
        }
    }

    private func setupLayout() {
        backgroundColor = .clear

        glassView.translatesAutoresizingMaskIntoConstraints = false
        glassView.clipsToBounds = true
        glassView.layer.cornerCurve = .continuous
        glassView.layer.cornerRadius = Self.barHeight / 2
        addSubview(glassView)

        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.heightAnchor.constraint(equalToConstant: Self.barHeight)
        ])

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        glassView.contentView.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: glassView.contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: glassView.contentView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: glassView.contentView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: glassView.contentView.bottomAnchor)
        ])

        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 6
        scrollView.addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 10),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -10),
            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stackView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])
    }

    private func buildButtons() {
        // Primary control keys
        stackView.addArrangedSubview(makeKeyButton(title: "Esc", symbol: nil, accessibility: "Escape") { [weak self] in
            _ = self?.terminalView?.sendKey(.escape)
        })
        stackView.addArrangedSubview(makeKeyButton(title: nil, symbol: "arrow.right.to.line", accessibility: "Tab") { [weak self] in
            _ = self?.terminalView?.sendKey(.tab)
        })
        stackView.addArrangedSubview(makeModifierButton(title: "Ctrl", modifier: .ctrl))
        stackView.addArrangedSubview(makeModifierButton(title: "Alt", modifier: .alt))
        stackView.addArrangedSubview(makeModifierButton(title: "Cmd", modifier: .command))

        stackView.addArrangedSubview(makeDivider())

        // Press-and-hold auto-repeat arrow keys
        stackView.addArrangedSubview(makeRepeatingArrowButton(symbol: "chevron.left", accessibility: "Left Arrow", key: .arrowLeft))
        stackView.addArrangedSubview(makeRepeatingArrowButton(symbol: "chevron.up", accessibility: "Up Arrow", key: .arrowUp))
        stackView.addArrangedSubview(makeRepeatingArrowButton(symbol: "chevron.down", accessibility: "Down Arrow", key: .arrowDown))
        stackView.addArrangedSubview(makeRepeatingArrowButton(symbol: "chevron.right", accessibility: "Right Arrow", key: .arrowRight))

        stackView.addArrangedSubview(makeDivider())

        // Quick shell punctuation
        for symbol in ["|", "/", "-", "~", "_", ":", "$"] {
            stackView.addArrangedSubview(makeKeyButton(title: symbol, symbol: nil, accessibility: symbol) { [weak self] in
                self?.terminalView?.insertText(symbol)
            })
        }

        stackView.addArrangedSubview(makeDivider())

        // Guarded paste + dismiss keyboard
        stackView.addArrangedSubview(makeKeyButton(title: nil, symbol: "doc.on.clipboard", accessibility: "Paste") { [weak self] in
            self?.terminalView?.performGuardedPaste()
        })
        stackView.addArrangedSubview(makeKeyButton(title: nil, symbol: "keyboard.chevron.compact.down", accessibility: "Dismiss Keyboard") { [weak self] in
            self?.terminalView?.resignFirstResponder()
        })
    }

    private func makeDivider() -> UIView {
        let dot = UIView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.backgroundColor = .secondaryLabel.withAlphaComponent(0.35)
        dot.layer.cornerRadius = 2.5
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5)
        ])
        return dot
    }

    private func makeKeyButton(
        title: String?,
        symbol: String?,
        accessibility: String,
        action: @escaping () -> Void
    ) -> UIButton {
        let button = UIButton(type: .system)
        configurePillButton(button, title: title, symbol: symbol, accessibility: accessibility)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func makeModifierButton(
        title: String,
        modifier: TerminalPublicStickyModifier
    ) -> UIButton {
        let button = UIButton(type: .system)
        configurePillButton(button, title: title, symbol: nil, accessibility: title)
        button.addAction(UIAction { [weak self] _ in
            self?.terminalView?.toggleStickyModifier(modifier)
            self?.refreshModifierStyles()
        }, for: .touchUpInside)
        modifierButtons.append((modifier, button))
        return button
    }

    private func makeRepeatingArrowButton(
        symbol: String,
        accessibility: String,
        key: TerminalKey
    ) -> UIButton {
        let button = LCLinuxRepeatingAccessoryButton { [weak self] in
            _ = self?.terminalView?.sendKey(key)
        }
        configurePillButton(button, title: nil, symbol: symbol, accessibility: accessibility)
        repeatingButtons.append(button)
        return button
    }

    private func configurePillButton(
        _ button: UIButton,
        title: String?,
        symbol: String?,
        accessibility: String
    ) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.layer.cornerRadius = Self.buttonSize / 2
        button.layer.cornerCurve = .continuous
        button.clipsToBounds = true
        button.tintColor = .label
        button.backgroundColor = UIColor.secondarySystemFill
        button.accessibilityLabel = accessibility

        if let symbol {
            let config = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            button.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: Self.buttonSize),
                button.heightAnchor.constraint(equalToConstant: Self.buttonSize)
            ])
        } else if let title {
            var config = UIButton.Configuration.plain()
            config.baseForegroundColor = .label
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 9, bottom: 0, trailing: 9)
            config.attributedTitle = AttributedString(
                title,
                attributes: AttributeContainer([
                    .font: UIFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
                ])
            )
            button.configuration = config
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.buttonSize),
                button.heightAnchor.constraint(equalToConstant: Self.buttonSize)
            ])
        }
    }

    private func refreshModifierStyles() {
        for (modifier, button) in modifierButtons {
            let state = terminalView?.stickyActivation(for: modifier) ?? .inactive
            switch state {
            case .inactive:
                button.backgroundColor = UIColor.secondarySystemFill
                button.tintColor = .label
                button.configuration?.baseForegroundColor = .label
                button.layer.borderWidth = 0
            case .armed:
                button.backgroundColor = UIColor.tintColor
                button.tintColor = .white
                button.configuration?.baseForegroundColor = .white
                button.layer.borderWidth = 0
            case .locked:
                button.backgroundColor = UIColor.tintColor
                button.tintColor = .white
                button.configuration?.baseForegroundColor = .white
                button.layer.borderWidth = 2
                button.layer.borderColor = UIColor.white.withAlphaComponent(0.75).cgColor
            }
        }
    }
}

/// UIButton subclass supporting press-and-hold auto-repeat for terminal arrows
/// using a structured cancellation-safe `Task` loop (no zombie `Timer`).
@MainActor
private final class LCLinuxRepeatingAccessoryButton: UIButton {
    private let onFire: () -> Void
    nonisolated(unsafe) private var repeatTask: Task<Void, Never>?

    init(onFire: @escaping () -> Void) {
        self.onFire = onFire
        super.init(frame: .zero)
        addTarget(self, action: #selector(handleTouchDown), for: .touchDown)
        addTarget(
            self,
            action: #selector(handleTouchEnd),
            for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit]
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        repeatTask?.cancel()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopRepeating()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopRepeating()
        }
    }

    @objc private func handleTouchDown() {
        stopRepeating()
        onFire()
        repeatTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(340))
            while !Task.isCancelled {
                guard let self, self.isHighlighted, self.window != nil else {
                    self?.stopRepeating()
                    return
                }
                self.onFire()
                try? await Task.sleep(for: .milliseconds(65))
            }
        }
    }

    @objc private func handleTouchEnd() {
        stopRepeating()
    }

    func stopRepeating() {
        repeatTask?.cancel()
        repeatTask = nil
    }
}
