import AppKit
import ArkTraceAppSupport
import ArkTraceCore
import Foundation
import QuartzCore

/// Instruments / Xcode Scheme-style native AppKit toolbar status capsule.
///
/// Observation boundary: reads only coarse document lifecycle state (`phase`,
/// `loadingFraction`, `sourceURL`, `metadata`, `cacheHit`), never viewport
/// snapshots, hover state, range analysis, or search queries. Clicking pops up
/// a compact session menu with document summary, recent traces, and open/capture
/// actions.
@MainActor
final class DocumentStatusCapsuleControl: NSControl {
    private let controller: TraceDocumentController
    private var observation: MainActorObservation?

    private let contentStack = NSStackView()
    private let statusDot = NSView()
    private let leadingIcon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let separatorRule = NSView()
    private let detailLabel = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let chevronIcon = NSImageView()
    private let progressTrack = NSView()
    private let progressFill = NSView()
    private var progressFillWidthConstraint: NSLayoutConstraint?

    private var isHovered = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?
    private var currentDotColor: NSColor = .tertiaryLabelColor
    private var currentBadgeTone: WorkbenchTone = .neutral
    private var currentFraction: Double?

    init(controller: TraceDocumentController) {
        self.controller = controller
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        setupView()
        startObserving()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        observation?.cancel()
    }

    override var intrinsicContentSize: NSSize {
        let fitted = contentStack.fittingSize
        return NSSize(width: min(max(fitted.width + 20, 210), 420), height: 26)
    }

    override func layout() {
        super.layout()
        updateProgressBarWidth()
    }

    private func setupView() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),
        ])

        leadingIcon.translatesAutoresizingMaskIntoConstraints = false
        leadingIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        leadingIcon.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: nil)
        leadingIcon.contentTintColor = .secondaryLabelColor
        NSLayoutConstraint.activate([
            leadingIcon.widthAnchor.constraint(equalToConstant: 13),
            leadingIcon.heightAnchor.constraint(equalToConstant: 13),
        ])

        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        separatorRule.translatesAutoresizingMaskIntoConstraints = false
        separatorRule.wantsLayer = true
        NSLayoutConstraint.activate([
            separatorRule.widthAnchor.constraint(equalToConstant: 1),
            separatorRule.heightAnchor.constraint(equalToConstant: 12),
        ])

        detailLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byClipping
        detailLabel.maximumNumberOfLines = 1
        detailLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 4
        badgeContainer.layer?.borderWidth = 1

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        badgeLabel.alignment = .center
        badgeLabel.lineBreakMode = .byClipping
        badgeLabel.maximumNumberOfLines = 1
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeContainer.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 5),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -5),
            badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 1.5),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -1.5),
        ])

        chevronIcon.translatesAutoresizingMaskIntoConstraints = false
        chevronIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevronIcon.image = NSImage(
            systemSymbolName: "chevron.up.chevron.down",
            accessibilityDescription: nil
        )
        chevronIcon.contentTintColor = .tertiaryLabelColor
        NSLayoutConstraint.activate([
            chevronIcon.widthAnchor.constraint(equalToConstant: 10),
            chevronIcon.heightAnchor.constraint(equalToConstant: 12),
        ])

        contentStack.orientation = .horizontal
        contentStack.alignment = .centerY
        contentStack.spacing = 6
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(statusDot)
        contentStack.addArrangedSubview(leadingIcon)
        contentStack.addArrangedSubview(titleLabel)
        contentStack.addArrangedSubview(separatorRule)
        contentStack.addArrangedSubview(detailLabel)
        contentStack.addArrangedSubview(badgeContainer)
        contentStack.addArrangedSubview(chevronIcon)

        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.wantsLayer = true
        progressTrack.isHidden = true

        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressFill.wantsLayer = true
        progressTrack.addSubview(progressFill)
        let widthConstraint = progressFill.widthAnchor.constraint(equalToConstant: 0)
        progressFillWidthConstraint = widthConstraint
        NSLayoutConstraint.activate([
            progressFill.leadingAnchor.constraint(equalTo: progressTrack.leadingAnchor),
            progressFill.topAnchor.constraint(equalTo: progressTrack.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressTrack.bottomAnchor),
            widthConstraint,
        ])

        addSubview(contentStack)
        addSubview(progressTrack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            progressTrack.leadingAnchor.constraint(equalTo: leadingAnchor),
            progressTrack.trailingAnchor.constraint(equalTo: trailingAnchor),
            progressTrack.bottomAnchor.constraint(equalTo: bottomAnchor),
            progressTrack.heightAnchor.constraint(equalToConstant: 2),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        setAccessibilityIdentifier("arktrace.toolbar.statusCapsule")
        setAccessibilityLabel(String(localized: "Trace Document Status"))
        updateChromeColors()
    }

    private func startObserving() {
        observation = MainActorObservation { [weak self] in
            self?.refreshContent()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChromeColors()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateChromeColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateChromeColors()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateChromeColors()
        presentMenu()
        isPressed = false
        updateChromeColors()
    }

    override func accessibilityPerformPress() -> Bool {
        presentMenu()
        return true
    }

    private func updateChromeColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill: NSColor
            if isPressed {
                fill = NSColor.controlAccentColor.withAlphaComponent(0.14)
            } else if isHovered {
                fill = NSColor.labelColor.withAlphaComponent(0.07)
            } else {
                fill = NSColor.controlBackgroundColor.withAlphaComponent(0.68)
            }
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
            separatorRule.layer?.backgroundColor = NSColor.separatorColor.cgColor
            statusDot.layer?.backgroundColor = currentDotColor.cgColor
            progressTrack.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
            progressFill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor

            let badgeTint = currentBadgeTone.nsColor
            badgeLabel.textColor = currentBadgeTone == .neutral ? .secondaryLabelColor : badgeTint
            badgeContainer.layer?.backgroundColor =
                (currentBadgeTone == .neutral
                ? NSColor.quaternaryLabelColor.withAlphaComponent(0.32)
                : badgeTint.withAlphaComponent(0.12)).cgColor
            badgeContainer.layer?.borderColor =
                (currentBadgeTone == .neutral
                ? NSColor.separatorColor
                : badgeTint.withAlphaComponent(0.38)).cgColor
        }
    }

    private func updateProgressBarWidth() {
        guard let fraction = currentFraction else {
            progressFillWidthConstraint?.constant = 0
            return
        }
        let clamped = min(max(0, fraction), 1)
        progressFillWidthConstraint?.constant = bounds.width * CGFloat(clamped)
    }

    private func refreshContent() {
        let phase = controller.phase
        let fraction = controller.loadingFraction
        let fileName = controller.sourceURL?.lastPathComponent
        let metadata = controller.metadata
        let cacheHit = controller.cacheHit

        let primaryText: String
        let detailText: String
        let badgeText: String?
        let iconName: String

        switch phase {
        case .idle:
            primaryText = String(localized: "No Trace Open")
            detailText = String(localized: "Open or Capture")
            badgeText = nil
            currentDotColor = .tertiaryLabelColor
            currentBadgeTone = .neutral
            iconName = "waveform.path.ecg"
            currentFraction = nil
            progressTrack.isHidden = true

        case .loading(let stage):
            primaryText = fileName ?? String(localized: "Opening Trace")
            let label =
                stage == .cacheLookup && fraction != nil
                ? String(localized: "Copying trace…")
                : stageLabel(stage)
            if let fraction {
                detailText = "\(label) \(Int(fraction * 100))%"
                currentFraction = fraction
                progressTrack.isHidden = false
            } else {
                detailText = label
                currentFraction = nil
                progressTrack.isHidden = true
            }
            badgeText = nil
            currentDotColor = stage == .cancelled ? .secondaryLabelColor : .controlAccentColor
            currentBadgeTone = .accent
            iconName = stage == .cancelled ? "xmark.circle" : "waveform.path.ecg"

        case .ready:
            primaryText = fileName ?? String(localized: "Trace")
            if let metadata {
                detailText = time(metadata.durationNs)
            } else {
                detailText = ""
            }
            badgeText =
                cacheHit
                ? String(localized: "Cache Hit")
                : String(localized: "Parsed")
            currentDotColor = .systemGreen
            currentBadgeTone = cacheHit ? .ok : .neutral
            iconName = "waveform.path.ecg"
            currentFraction = nil
            progressTrack.isHidden = true

        case .failed:
            primaryText = fileName ?? String(localized: "Trace Unavailable")
            detailText = String(localized: "Failed")
            badgeText = nil
            currentDotColor = .systemOrange
            currentBadgeTone = .warning
            iconName = "exclamationmark.triangle"
            currentFraction = nil
            progressTrack.isHidden = true
        }

        titleLabel.stringValue = primaryText
        titleLabel.textColor = phase == .idle ? .secondaryLabelColor : .labelColor
        detailLabel.stringValue = detailText
        detailLabel.isHidden = detailText.isEmpty
        separatorRule.isHidden = detailText.isEmpty && badgeText == nil

        if let badgeText {
            badgeLabel.stringValue = badgeText
            badgeContainer.isHidden = false
        } else {
            badgeContainer.isHidden = true
        }

        leadingIcon.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)
        updateChromeColors()
        updateProgressBarWidth()

        let axParts = [primaryText, detailText, badgeText ?? ""].filter { !$0.isEmpty }
        setAccessibilityValue(axParts.joined(separator: " · "))
        toolTip = axParts.joined(separator: " — ")
        invalidateIntrinsicContentSize()
    }

    // MARK: - Pop-Up Session Menu

    private func presentMenu() {
        let menu = NSMenu(title: String(localized: "Trace Document Status"))

        if let url = controller.sourceURL {
            let fileItem = NSMenuItem(title: url.lastPathComponent, action: nil, keyEquivalent: "")
            fileItem.isEnabled = false
            menu.addItem(fileItem)

            if let metadata = controller.metadata {
                let cacheText =
                    controller.cacheHit
                    ? String(localized: "Cache Hit")
                    : String(localized: "Cache Miss")
                let summary = "\(time(metadata.durationNs)) · \(bytes(metadata.sourceByteCount)) · \(cacheText)"
                let infoItem = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
                infoItem.isEnabled = false
                menu.addItem(infoItem)
            }
            menu.addItem(.separator())

            let reloadItem = NSMenuItem(
                title: String(localized: "Reload Trace"),
                action: #selector(reloadFromMenu),
                keyEquivalent: ""
            )
            reloadItem.target = self
            reloadItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            menu.addItem(reloadItem)

            let revealItem = NSMenuItem(
                title: String(localized: "Show in Finder"),
                action: #selector(revealCurrentInFinder),
                keyEquivalent: ""
            )
            revealItem.target = self
            revealItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            revealItem.isEnabled = FileManager.default.fileExists(atPath: url.path)
            menu.addItem(revealItem)
            menu.addItem(.separator())
        }

        let openItem = NSMenuItem(
            title: String(localized: "Open Trace…"),
            action: #selector(openTraceFromMenu),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
        menu.addItem(openItem)

        let captureItem = NSMenuItem(
            title: String(localized: "Capture Trace…"),
            action: #selector(captureTraceFromMenu),
            keyEquivalent: ""
        )
        captureItem.target = self
        captureItem.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
        menu.addItem(captureItem)

        let recents = Array(controller.recentDocuments.prefix(8))
        if !recents.isEmpty {
            menu.addItem(.separator())
            let header = NSMenuItem(title: String(localized: "Recent"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            for recent in recents {
                let title =
                    recent.isMissing
                    ? "\(recent.url.lastPathComponent) (\(String(localized: "Missing")))"
                    : recent.url.lastPathComponent
                let item = NSMenuItem(
                    title: title,
                    action: recent.isMissing ? nil : #selector(openRecentFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = recent.url
                item.isEnabled = !recent.isMissing
                item.image = NSImage(
                    systemSymbolName: recent.isMissing ? "clock.badge.xmark" : "clock",
                    accessibilityDescription: nil
                )
                if controller.sourceURL == recent.url {
                    item.state = .on
                }
                menu.addItem(item)
            }
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
    }

    @objc private func reloadFromMenu() {
        controller.reload()
    }

    @objc private func revealCurrentInFinder() {
        guard let url = controller.sourceURL, FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func openTraceFromMenu() {
        ArkTraceWindowRouter.shared.presentOpenPanel()
    }

    @objc private func captureTraceFromMenu() {
        ArkTraceWindowRouter.shared.openCapture()
    }

    @objc private func openRecentFromMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        controller.open(url)
    }
}
