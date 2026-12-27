//
//  LCAppBannerView.swift
//  LiveContainerSwiftUI
//

import Foundation
import UIKit

final class LCAppBannerRootView: UIView {
    static let bannerHeight: CGFloat = 88

    private struct RenderSignature: Equatable {
        let relativeBundlePath: String
        let metadataRevision: Int
        let displayName: String
        let version: String
        let bundleId: String
        let remark: String
        let selectedContainerFolderName: String?
        let selectedContainerName: String?
        let containersCount: Int
        let isShared: Bool
        let showJITBadge: Bool
        let isLocked: Bool
        let isHidden: Bool
        let is32bit: Bool
        let dynamicColors: Bool
        let darkModeIcon: Bool
        let hasUpdate: Bool
        let updateVersion: String?
        let isRunning: Bool
        let isSigningInProgress: Bool
        let signProgressBucket: Int
        let isExporting: Bool
        let exportProgressBucket: Int
        let activeDownloadId: UUID?
        let downloadState: LCDownloadTaskItem.State?
        let downloadProgressBucket: Int
        let isSecondaryLC: Bool
        let userInterfaceStyle: UIUserInterfaceStyle
        let sizeCategory: UIContentSizeCategory
    }

    let runControl = LCAppBannerRunControl()
    let updateButton: LCAppBannerActionButton = {
        let button = LCAppBannerActionButton(configuration: LCAppBannerRootView.makeBaseUpdateConfiguration())
        return button
    }()

    private let visualBackgroundView = UIView()
    private let iconImageView = UIImageView()
    private let nameLabel = UILabel()
    private let versionLabel = UILabel()
    private let remarkLabel = UILabel()
    private let containerLabel = UILabel()
    private let sharedBadge = LCAppBannerBadgeView(symbolName: "arrowshape.turn.up.left.fill")
    private let jitBadge = LCAppBannerBadgeView(symbolName: "bolt.fill")
    private let lockBadge = LCAppBannerBadgeView(symbolName: "lock.fill")
    private let bit32Badge = LCAppBannerBadgeView(text: "32")
    private let nameSpacer = UIView()
    private let nameStack = UIStackView()
    private let detailStack = UIStackView()
    private let trailingControlsStack = LCAppBannerControlsStackView()

    private var normalLayoutConstraints: [NSLayoutConstraint] = []
    private var accessibilityLayoutConstraints: [NSLayoutConstraint] = []
    private var isAccessibilityLayout = false

    private var lastRenderSignature: RenderSignature?
    private var lastSizeModelKey: String?
    private var lastSizeSnapshot: LCAppSizeSnapshot?
    private var lastDisplayedDownloadPct: Int = -1

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    private func setupView() {
        isOpaque = false
        backgroundColor = .clear
        layer.cornerRadius = 22
        layer.cornerCurve = .continuous
        clipsToBounds = true

        visualBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        visualBackgroundView.isOpaque = false
        visualBackgroundView.isUserInteractionEnabled = false

        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.contentMode = .scaleAspectFit
        iconImageView.layer.cornerRadius = 16
        iconImageView.layer.cornerCurve = .continuous
        iconImageView.clipsToBounds = true
        iconImageView.isAccessibilityElement = false

        configureLabel(
            nameLabel,
            font: UIFontMetrics(forTextStyle: .headline).scaledFont(
                for: .systemFont(ofSize: 16, weight: .bold),
                maximumPointSize: 22
            )
        )
        configureLabel(
            versionLabel,
            font: UIFontMetrics(forTextStyle: .caption1).scaledFont(
                for: .systemFont(ofSize: 12),
                maximumPointSize: 16
            )
        )
        configureLabel(
            remarkLabel,
            font: UIFontMetrics(forTextStyle: .caption2).scaledFont(
                for: .systemFont(ofSize: 11),
                maximumPointSize: 15
            )
        )
        configureLabel(
            containerLabel,
            font: UIFontMetrics(forTextStyle: .caption2).scaledFont(
                for: .monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                maximumPointSize: 15
            )
        )

        nameLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        nameLabel.setContentHuggingPriority(.required, for: .horizontal)
        versionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        remarkLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        containerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        nameStack.translatesAutoresizingMaskIntoConstraints = false
        nameStack.axis = .horizontal
        nameStack.alignment = .center
        nameStack.spacing = 6
        nameStack.addArrangedSubview(nameLabel)
        nameStack.addArrangedSubview(sharedBadge)
        nameStack.addArrangedSubview(jitBadge)
        nameStack.addArrangedSubview(bit32Badge)
        nameStack.addArrangedSubview(lockBadge)
        nameStack.addArrangedSubview(nameSpacer)

        detailStack.translatesAutoresizingMaskIntoConstraints = false
        detailStack.axis = .vertical
        detailStack.alignment = .fill
        detailStack.distribution = .fill
        detailStack.spacing = 2
        detailStack.addArrangedSubview(nameStack)
        detailStack.addArrangedSubview(versionLabel)
        detailStack.addArrangedSubview(remarkLabel)
        detailStack.addArrangedSubview(containerLabel)
        detailStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailStack.isAccessibilityElement = true
        detailStack.accessibilityHint = "Double-tap to open app settings, or long-press for actions"

        runControl.translatesAutoresizingMaskIntoConstraints = false
        runControl.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        runControl.setContentCompressionResistancePriority(.required, for: .horizontal)

        updateButton.translatesAutoresizingMaskIntoConstraints = false
        updateButton.maximumContentSizeCategory = .extraLarge
        updateButton.configurationUpdateHandler = { button in
            button.titleLabel?.numberOfLines = 1
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.8
        }
        updateButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        updateButton.setContentCompressionResistancePriority(UILayoutPriority(999), for: .horizontal)
        updateButton.isHidden = true

        trailingControlsStack.translatesAutoresizingMaskIntoConstraints = false
        trailingControlsStack.axis = .vertical
        trailingControlsStack.alignment = .fill
        trailingControlsStack.distribution = .fill
        trailingControlsStack.spacing = 8
        trailingControlsStack.addArrangedSubview(updateButton)
        trailingControlsStack.addArrangedSubview(runControl)

        addSubview(visualBackgroundView)
        addSubview(iconImageView)
        addSubview(detailStack)
        addSubview(trailingControlsStack)

        let minHeightConstraint = heightAnchor.constraint(greaterThanOrEqualToConstant: Self.bannerHeight)
        minHeightConstraint.priority = UILayoutPriority(999)

        NSLayoutConstraint.activate([
            minHeightConstraint,

            visualBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            visualBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            visualBackgroundView.topAnchor.constraint(equalTo: topAnchor),
            visualBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            iconImageView.widthAnchor.constraint(equalToConstant: 60),
            iconImageView.heightAnchor.constraint(equalToConstant: 60),

            detailStack.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 10),

            runControl.widthAnchor.constraint(greaterThanOrEqualToConstant: 70),
            runControl.heightAnchor.constraint(equalToConstant: 32),
            updateButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 70),
            updateButton.heightAnchor.constraint(equalToConstant: 32)
        ])

        let detailCenterY = detailStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        detailCenterY.priority = .defaultHigh
        let controlsCenterY = trailingControlsStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        controlsCenterY.priority = .defaultHigh

        normalLayoutConstraints = [
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 12),
            iconImageView.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -12),

            detailStack.trailingAnchor.constraint(equalTo: trailingControlsStack.leadingAnchor, constant: -10),
            detailCenterY,
            detailStack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),
            detailStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),

            trailingControlsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            controlsCenterY,
            trailingControlsStack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 8),
            trailingControlsStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8),
            trailingControlsStack.widthAnchor.constraint(lessThanOrEqualToConstant: 124)
        ]

        let controlsFollowDetail = trailingControlsStack.topAnchor.constraint(equalTo: detailStack.bottomAnchor, constant: 12)
        controlsFollowDetail.priority = .defaultHigh

        accessibilityLayoutConstraints = [
            iconImageView.topAnchor.constraint(equalTo: topAnchor, constant: 14),

            detailStack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            detailStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),

            trailingControlsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            trailingControlsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            trailingControlsStack.topAnchor.constraint(greaterThanOrEqualTo: iconImageView.bottomAnchor, constant: 12),
            trailingControlsStack.topAnchor.constraint(greaterThanOrEqualTo: detailStack.bottomAnchor, constant: 12),
            controlsFollowDetail,
            trailingControlsStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ]

        NSLayoutConstraint.activate(normalLayoutConstraints)
        applyLayoutMode(isAccessibility: traitCollection.preferredContentSizeCategory.isAccessibilityCategory, force: true)
        updateHitTargetExpansions()
    }

    private func configureLabel(_ label: UILabel, font: UIFont) {
        label.font = font
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.isAccessibilityElement = false
    }

    private func applyLayoutMode(isAccessibility: Bool, force: Bool = false) {
        guard force || isAccessibility != isAccessibilityLayout else {
            return
        }
        isAccessibilityLayout = isAccessibility
        if isAccessibility {
            NSLayoutConstraint.deactivate(normalLayoutConstraints)
            trailingControlsStack.axis = .horizontal
            trailingControlsStack.distribution = .fillEqually
            trailingControlsStack.spacing = 8
            nameLabel.numberOfLines = 2
            containerLabel.numberOfLines = 2
            NSLayoutConstraint.activate(accessibilityLayoutConstraints)
        } else {
            NSLayoutConstraint.deactivate(accessibilityLayoutConstraints)
            trailingControlsStack.axis = .vertical
            trailingControlsStack.distribution = .fill
            trailingControlsStack.spacing = 8
            nameLabel.numberOfLines = 1
            containerLabel.numberOfLines = 1
            NSLayoutConstraint.activate(normalLayoutConstraints)
        }
        updateHitTargetExpansions()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private func updateHitTargetExpansions() {
        if isAccessibilityLayout || updateButton.isHidden {
            runControl.verticalHitExpansion = 6
            updateButton.verticalHitExpansion = 6
        } else {
            runControl.verticalHitExpansion = 4
            updateButton.verticalHitExpansion = 4
        }
    }

    func update(
        model: LCAppModel,
        appInfo: LCAppInfo,
        dynamicColors: Bool,
        darkModeIcon: Bool,
        updateCandidate: LCAppUpdateCandidate?,
        activeDownload: LCDownloadTaskItem?,
        traitCollection: UITraitCollection
    ) {
        let modelKey = appInfo.relativeBundlePath ?? model.bundleIdentifier
        let isSecondaryLC = DataManager.shared.model.multiLCStatus == 2
        let showJITBadge = !model.uiIs32bit && (
            model.uiIsJITNeeded
                || (JITEnablerType.resolved(from: LCUtils.appGroupUserDefault) == .builtIn && model.appInfo.dontSign)
        )
        let signature = RenderSignature(
            relativeBundlePath: modelKey,
            metadataRevision: model.metadataRevision,
            displayName: model.displayName,
            version: model.version,
            bundleId: model.bundleIdentifier,
            remark: model.uiRemark,
            selectedContainerFolderName: model.uiSelectedContainer?.folderName,
            selectedContainerName: model.uiSelectedContainer?.name,
            containersCount: model.uiContainers.count,
            isShared: model.uiIsShared,
            showJITBadge: showJITBadge,
            isLocked: model.uiIsLocked,
            isHidden: model.uiIsHidden,
            is32bit: model.uiIs32bit,
            dynamicColors: dynamicColors,
            darkModeIcon: darkModeIcon,
            hasUpdate: updateCandidate != nil,
            updateVersion: updateCandidate?.latestDisplayVersion,
            isRunning: model.isAppRunning,
            isSigningInProgress: model.isSigningInProgress,
            signProgressBucket: Int((model.signProgress * 100).rounded()),
            isExporting: model.isExporting,
            exportProgressBucket: Int((model.exportProgress * 100).rounded()),
            activeDownloadId: activeDownload?.id,
            downloadState: activeDownload?.state,
            downloadProgressBucket: Int(((activeDownload?.progress ?? 0) * 100).rounded()),
            isSecondaryLC: isSecondaryLC,
            userInterfaceStyle: traitCollection.userInterfaceStyle,
            sizeCategory: traitCollection.preferredContentSizeCategory
        )

        if signature == lastRenderSignature {
            return
        }
        let previousSizeCategory = lastRenderSignature?.sizeCategory
        lastRenderSignature = signature

        applyLayoutMode(isAccessibility: traitCollection.preferredContentSizeCategory.isAccessibilityCategory)
        if previousSizeCategory != nil && previousSizeCategory != signature.sizeCategory {
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }

        if lastSizeModelKey != modelKey {
            lastSizeModelKey = modelKey
            lastSizeSnapshot = LCAppStorageSizeStore.shared.snapshot(for: model)
        }

        let icon = appInfo.iconIsDarkIcon(darkModeIcon) ?? UIImage()
        let mainColor = Self.extractMainHueColor(appInfo: appInfo, icon: icon, darkModeIcon: darkModeIcon)
        let accentColor = dynamicColors ? mainColor : (UIColor(named: "FontColor") ?? .systemBlue)
        let textColor = Self.readableTextColor(for: accentColor, traitCollection: traitCollection)

        iconImageView.image = icon
        nameLabel.text = model.displayName
        nameLabel.textColor = .label
        versionLabel.text = "\(model.version) - \(model.bundleIdentifier)"
        versionLabel.textColor = textColor
        remarkLabel.text = model.uiRemark
        remarkLabel.textColor = textColor.withAlphaComponent(0.8)
        remarkLabel.isHidden = model.uiRemark.isEmpty

        let effectiveSnapshot = lastSizeSnapshot ?? LCAppStorageSizeStore.shared.snapshot(for: model)
        let sizeLine = Self.formattedStorageAndContainerLine(snapshot: effectiveSnapshot, model: model)
        containerLabel.text = sizeLine
        containerLabel.textColor = textColor

        sharedBadge.isHidden = !model.uiIsShared
        sharedBadge.backgroundColor = UIColor(named: "BadgeColor") ?? .systemOrange
        jitBadge.isHidden = !showJITBadge
        jitBadge.backgroundColor = UIColor(named: "JITBadgeColor") ?? .systemPurple
        lockBadge.isHidden = !model.uiIsLocked || model.uiIsHidden
        lockBadge.backgroundColor = UIColor(named: "BadgeColor") ?? .systemOrange
        bit32Badge.isHidden = !model.uiIs32bit
        bit32Badge.backgroundColor = UIColor(named: "32BitBadgeColor") ?? .systemBlue

        visualBackgroundView.backgroundColor = dynamicColors
            ? mainColor.withAlphaComponent(0.5)
            : (UIColor(named: "AppBannerBG") ?? .secondarySystemBackground)
        runControl.update(
            color: accentColor,
            isSigning: model.isSigningInProgress || model.isExporting,
            progress: model.isExporting ? model.exportProgress : model.signProgress,
            isEnabled: !model.isAppRunning && !model.isExporting,
            status: model.isExporting ? "Exporting" : nil
        )

        if let activeDownload {
            let liveProgress = LCDownloadManager.shared.progressStore.progress(for: activeDownload.id)
            let effectiveProgress = liveProgress > 0 ? liveProgress : activeDownload.progress
            let pct = Int((min(max(effectiveProgress, 0), 1) * 100).rounded())
            lastDisplayedDownloadPct = pct

            var config = updateButton.configuration ?? Self.makeBaseUpdateConfiguration()
            config.baseBackgroundColor = accentColor
            config.baseForegroundColor = .white
            config.image = UIImage(
                systemName: "arrow.down",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)
            )
            config.imagePadding = 4
            config.title = pct > 0 ? "\(pct)%" : "…"
            config.titleTextAttributesTransformer = Self.progressTitleTransformer()
            updateButton.configuration = config
            updateButton.accessibilityLabel = pct > 0
                ? "\("lc.appBanner.update".loc), \(pct)%"
                : "lc.appBanner.update".loc
            updateButton.isHidden = false
        } else if updateCandidate != nil {
            lastDisplayedDownloadPct = -1
            var config = updateButton.configuration ?? Self.makeBaseUpdateConfiguration()
            config.baseBackgroundColor = .systemBlue
            config.baseForegroundColor = .white
            config.image = nil
            config.imagePadding = 0
            config.title = "lc.appBanner.update".loc
            config.titleTextAttributesTransformer = Self.updateTitleTransformer()
            updateButton.configuration = config
            updateButton.accessibilityLabel = "lc.appBanner.update".loc
            updateButton.isHidden = false
        } else {
            lastDisplayedDownloadPct = -1
            updateButton.isHidden = true
        }

        updateHitTargetExpansions()
        rebuildAccessibility(model: model, sizeLine: sizeLine)
    }

    func updateStorageSize(_ snapshot: LCAppSizeSnapshot?, model: LCAppModel) {
        let modelKey = model.appInfo.relativeBundlePath ?? model.bundleIdentifier
        lastSizeModelKey = modelKey
        lastSizeSnapshot = snapshot

        let sizeLine = Self.formattedStorageAndContainerLine(snapshot: snapshot, model: model)
        if containerLabel.text != sizeLine {
            containerLabel.text = sizeLine
            if isAccessibilityLayout {
                invalidateIntrinsicContentSize()
                setNeedsLayout()
            }
        }
        rebuildAccessibility(model: model, sizeLine: sizeLine)
    }

    func updateDownloadProgress(_ progress: Double) {
        guard !updateButton.isHidden else {
            return
        }
        let clamped = min(max(progress, 0), 1)
        let pct = Int((clamped * 100).rounded())
        guard pct != lastDisplayedDownloadPct else {
            return
        }
        lastDisplayedDownloadPct = pct

        var config = updateButton.configuration ?? Self.makeBaseUpdateConfiguration()
        config.title = pct > 0 ? "\(pct)%" : "…"
        updateButton.configuration = config
        updateButton.accessibilityLabel = pct > 0
            ? "\("lc.appBanner.update".loc), \(pct)%"
            : "lc.appBanner.update".loc
    }

    private func rebuildAccessibility(model: LCAppModel, sizeLine: String) {
        var accessibilityParts = [model.displayName, "\(model.version) - \(model.bundleIdentifier)"]
        if !model.uiRemark.isEmpty {
            accessibilityParts.append(model.uiRemark)
        }
        let spokenSize = sizeLine.replacingOccurrences(of: " · ", with: ", ")
        accessibilityParts.append(spokenSize)
        detailStack.accessibilityLabel = accessibilityParts.joined(separator: ", ")
        detailStack.accessibilityHint = "Double-tap to open app settings, or long-press for actions"
    }

    static func displayContainerInfo(for container: LCContainer, in containers: [LCContainer]) -> (name: String, isDefaultUnnamed: Bool) {
        let isUUIDName = (container.name == container.folderName) && (UUID(uuidString: container.folderName) != nil)
        if isUUIDName {
            if containers.count <= 1 {
                return ("Default", true)
            }
            let index = containers.firstIndex(where: { $0.folderName == container.folderName }) ?? 0
            return ("Container \(index + 1)", false)
        }
        let trimmed = container.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if containers.count <= 1 {
                return ("Default", true)
            }
            let index = containers.firstIndex(where: { $0.folderName == container.folderName }) ?? 0
            return ("Container \(index + 1)", false)
        }
        return (container.name, false)
    }

    static func formattedStorageAndContainerLine(snapshot: LCAppSizeSnapshot?, model: LCAppModel) -> String {
        if model.appInfo is BuiltInSideStoreAppInfo {
            if let snapshot {
                let dataBytes: Int64
                if let selected = model.uiSelectedContainer {
                    dataBytes = snapshot.dataBytesByContainer[selected.folderName] ?? snapshot.totalDataBytes
                } else {
                    dataBytes = snapshot.totalDataBytes
                }
                return "Built-in · Data \(LCAppStorageSizeStore.formatBytes(dataBytes))"
            }
            return "Built-in"
        }

        if let snapshot {
            let appStr = LCAppStorageSizeStore.formatBytes(snapshot.appBytes)
            guard let selected = model.uiSelectedContainer else {
                return "App \(appStr) · No Data"
            }
            let dataBytes = snapshot.dataBytesByContainer[selected.folderName] ?? snapshot.totalDataBytes
            let dataStr = LCAppStorageSizeStore.formatBytes(dataBytes)
            let containerInfo = displayContainerInfo(for: selected, in: model.uiContainers)
            if model.uiContainers.count <= 1 && containerInfo.isDefaultUnnamed {
                return "App \(appStr) · Data \(dataStr)"
            }
            return "\(containerInfo.name) · App \(appStr) · Data \(dataStr)"
        }

        if let selected = model.uiSelectedContainer {
            return displayContainerInfo(for: selected, in: model.uiContainers).name
        }
        return "lc.appBanner.noDataFolder".loc
    }

    private static func makeBaseUpdateConfiguration() -> UIButton.Configuration {
        var config = UIButton.Configuration.prominentGlass()
        config.cornerStyle = .capsule
        config.buttonSize = .small
        config.titleLineBreakMode = .byTruncatingTail
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        config.titleTextAttributesTransformer = Self.updateTitleTransformer()
        return config
    }

    private static func updateTitleTransformer() -> UIConfigurationTextAttributesTransformer {
        UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
                for: .systemFont(ofSize: 13, weight: .bold),
                maximumPointSize: 15
            )
            return outgoing
        }
    }

    private static func progressTitleTransformer() -> UIConfigurationTextAttributesTransformer {
        UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
            return outgoing
        }
    }

    private static func extractMainHueColor(appInfo: LCAppInfo, icon: UIImage, darkModeIcon: Bool) -> UIColor {
        if darkModeIcon, let cachedColor = appInfo.cachedColorDark {
            return cachedColor
        }
        if !darkModeIcon, let cachedColor = appInfo.cachedColor {
            return cachedColor
        }

        guard let cgImage = icon.cgImage else {
            return .clear
        }

        var pixelData = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &pixelData,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return .clear
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        let averageColor = UIColor(
            red: CGFloat(pixelData[0]) / 255,
            green: CGFloat(pixelData[1]) / 255,
            blue: CGFloat(pixelData[2]) / 255,
            alpha: 1
        )
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        averageColor.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        let color: UIColor
        if brightness < 0.1 && saturation < 0.1 {
            color = .systemRed
        } else {
            color = UIColor(hue: hue, saturation: saturation, brightness: max(brightness, 0.3), alpha: 1)
        }

        if darkModeIcon {
            appInfo.cachedColorDark = color
        } else {
            appInfo.cachedColor = color
        }
        return color
    }

    private static func readableTextColor(for color: UIColor, traitCollection: UITraitCollection) -> UIColor {
        let resolvedColor = color.resolvedColor(with: traitCollection)
        let systemBackground = UIColor.systemBackground.resolvedColor(with: traitCollection)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        var backgroundRed: CGFloat = 0
        var backgroundGreen: CGFloat = 0
        var backgroundBlue: CGFloat = 0
        var backgroundAlpha: CGFloat = 0
        resolvedColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        systemBackground.getRed(
            &backgroundRed,
            green: &backgroundGreen,
            blue: &backgroundBlue,
            alpha: &backgroundAlpha
        )

        red = 0.5 * red + 0.5 * backgroundRed
        green = 0.5 * green + 0.5 * backgroundGreen
        blue = 0.5 * blue + 0.5 * backgroundBlue
        let brightness = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let offset: CGFloat = brightness < 0.5 ? 0.4 : -0.4
        return UIColor(
            red: min(max(red + offset, 0), 1),
            green: min(max(green + offset, 0), 1),
            blue: min(max(blue + offset, 0), 1),
            alpha: 1
        )
    }
}

private final class LCAppBannerControlsStackView: UIStackView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -6, dy: -6).contains(point)
    }
}

final class LCAppBannerActionButton: UIButton {
    var verticalHitExpansion: CGFloat = 4

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -4, dy: -verticalHitExpansion).contains(point)
    }
}

private final class LCAppBannerBadgeView: UIView {
    private let contentView: UIView

    convenience init(symbolName: String) {
        let imageView = UIImageView(image: UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 8)
        ))
        imageView.tintColor = .white
        imageView.contentMode = .center
        self.init(contentView: imageView)
    }

    convenience init(text: String) {
        let label = UILabel()
        label.text = text
        label.textColor = .white
        label.font = .systemFont(ofSize: 8)
        label.textAlignment = .center
        self.init(contentView: label)
    }

    private init(contentView: UIView) {
        self.contentView = contentView
        super.init(frame: .zero)
        setupView()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    private func setupView() {
        translatesAutoresizingMaskIntoConstraints = false
        layer.cornerRadius = 8
        clipsToBounds = true
        isAccessibilityElement = false

        contentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentView)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 16),
            heightAnchor.constraint(equalToConstant: 16),
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentView.topAnchor.constraint(equalTo: topAnchor),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
}

final class LCAppBannerRunControl: UIControl {
    var verticalHitExpansion: CGFloat = 6

    private let baseLayer = CALayer()
    private let progressCircleLayer = CALayer()
    private let titleLabel = UILabel()
    private let activityIndicator = UIActivityIndicatorView(style: .medium)
    private var progress = 0.0

    override var intrinsicContentSize: CGSize {
        CGSize(width: 70, height: 32)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    private func setupView() {
        clipsToBounds = true
        layer.addSublayer(baseLayer)
        layer.addSublayer(progressCircleLayer)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = "lc.appBanner.run".loc
        titleLabel.textColor = .white
        titleLabel.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .systemFont(ofSize: 15, weight: .bold),
            maximumPointSize: 18
        )
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.6
        titleLabel.isUserInteractionEnabled = false

        activityIndicator.translatesAutoresizingMaskIntoConstraints = false
        activityIndicator.color = .white
        activityIndicator.hidesWhenStopped = true
        activityIndicator.isUserInteractionEnabled = false

        addSubview(titleLabel)
        addSubview(activityIndicator)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor),
            titleLabel.bottomAnchor.constraint(equalTo: bottomAnchor),
            activityIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            activityIndicator.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "lc.appBanner.run".loc
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        baseLayer.frame = bounds

        let width = bounds.width
        progressCircleLayer.frame = CGRect(
            x: (CGFloat(progress) - 2) * width,
            y: bounds.height / 2 - width,
            width: width * 2,
            height: width * 2
        )
        progressCircleLayer.cornerRadius = width
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -4, dy: -verticalHitExpansion).contains(point)
    }

    func update(color: UIColor, isSigning: Bool, progress: Double, isEnabled: Bool, status: String? = nil) {
        self.progress = min(max(progress, 0), 1)
        self.isEnabled = isEnabled

        baseLayer.backgroundColor = color.withAlphaComponent(isSigning ? 0.2 : 1).cgColor
        progressCircleLayer.backgroundColor = color.cgColor
        progressCircleLayer.isHidden = !isSigning
        titleLabel.isHidden = isSigning
        if isSigning {
            activityIndicator.startAnimating()
            let percent = NumberFormatter.localizedString(from: NSNumber(value: self.progress), number: .percent)
            accessibilityValue = status.map { "\($0), \(percent)" } ?? percent
        } else {
            activityIndicator.stopAnimating()
            accessibilityValue = nil
        }
        accessibilityTraits = isEnabled ? .button : [.button, .notEnabled]
        setNeedsLayout()
    }
}
