import Foundation
import AppKit
import CoreGraphics

/// Service for capturing scrolling content by stitching multiple screenshots
@MainActor
class ScrollingCaptureService: ObservableObject {
    static let shared = ScrollingCaptureService()

    @Published var isCapturing = false
    @Published var capturedFrames: [NSImage] = []
    @Published var progress: CGFloat = 0

    private var scrollWindow: NSWindow?
    private var controlWindow: ScrollingCaptureWindow?
    private var targetWindow: WindowInfo?
    private var captureTimer: Timer?
    private var lastScrollPosition: CGFloat = 0
    private var scrollDirection: ScrollDirection = .down
    private var onComplete: ((NSImage?) -> Void)?
    private var keyboardMonitor: Any?

    enum ScrollDirection {
        case down
        case up
    }

    private init() {}

    // MARK: - Public Methods

    /// Start scrolling capture for a specific window
    func startScrollingCapture(for window: WindowInfo, direction: ScrollDirection = .down, completion: @escaping (NSImage?) -> Void) {
        guard !isCapturing else { return }

        self.isCapturing = true
        self.capturedFrames = []
        self.progress = 0
        self.targetWindow = window
        self.scrollDirection = direction
        self.onComplete = completion
        // Show the scrolling capture overlay first: if the session aborts while setting up,
        // no keyboard monitor is left registered behind.
        showScrollingOverlay(for: window)
    }

    /// Manual capture mode - user controls scrolling
    func captureCurrentFrame() {
        guard let window = targetWindow else { return }

        if let image = captureWindowFrame(window) {
            self.capturedFrames.append(image)
            self.progress = min(1.0, CGFloat(self.capturedFrames.count) / 10.0)
        }
    }

    /// Finish capture and stitch images
    func finishCapture() {
        isCapturing = false
        removeKeyboardMonitor()
        scrollWindow?.close()
        scrollWindow = nil
        controlWindow?.close()
        controlWindow = nil
        captureTimer?.invalidate()
        captureTimer = nil

        // Stitch captured frames
        if capturedFrames.count > 0 {
            let stitchedImage = stitchImages(capturedFrames, direction: scrollDirection)
            onComplete?(stitchedImage)
        } else {
            onComplete?(nil)
        }

        capturedFrames = []
        progress = 0
        targetWindow = nil
    }

    /// Cancel the capture
    func cancelCapture() {
        isCapturing = false
        removeKeyboardMonitor()
        scrollWindow?.close()
        scrollWindow = nil
        controlWindow?.close()
        controlWindow = nil
        captureTimer?.invalidate()
        captureTimer = nil
        capturedFrames = []
        progress = 0
        targetWindow = nil
        onComplete?(nil)
    }

    // MARK: - Private Methods

    private func removeKeyboardMonitor() {
        if let keyboardMonitor {
            NSEvent.removeMonitor(keyboardMonitor)
            self.keyboardMonitor = nil
        }
    }

    private func showScrollingOverlay(for window: WindowInfo) {
        let windowFrame = window.frame

        // Both screen and CGWindow frames must use CG's top-down global coordinates here.
        guard let screen = NSScreen.screens.max(by: { lhs, rhs in
            let lhsIntersection = ScreenCaptureService.cgFrame(for: lhs).intersection(windowFrame)
            let rhsIntersection = ScreenCaptureService.cgFrame(for: rhs).intersection(windowFrame)
            let lhsArea = max(0, lhsIntersection.width) * max(0, lhsIntersection.height)
            let rhsArea = max(0, rhsIntersection.width) * max(0, rhsIntersection.height)
            return lhsArea < rhsArea
        }) else {
            cancelCapture()
            return
        }
        let cgScreenFrame = ScreenCaptureService.cgFrame(for: screen)
        let targetScreenFrame = windowFrame.intersection(cgScreenFrame)
        guard !targetScreenFrame.isNull, !targetScreenFrame.isEmpty else {
            cancelCapture()
            return
        }

        // Convert the on-screen portion from CG top-down into AppKit bottom-up coordinates.
        let topDownY = ScreenCaptureService.primaryScreenHeight - screen.frame.maxY
        let localY = targetScreenFrame.minY - topDownY
        let overlayFrame = CGRect(
            x: targetScreenFrame.minX,
            y: screen.frame.maxY - localY - targetScreenFrame.height,
            width: targetScreenFrame.width,
            height: targetScreenFrame.height
        )

        let overlayWindow = ScrollingCaptureWindow(
                contentRect: overlayFrame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )

            overlayWindow.level = .floating
            overlayWindow.hidesOnDeactivate = false
            overlayWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            overlayWindow.backgroundColor = .clear
            overlayWindow.isOpaque = false
            overlayWindow.hasShadow = false
            overlayWindow.ignoresMouseEvents = true
            overlayWindow.isReleasedWhenClosed = false
            overlayWindow.contentView = NSHostingView(rootView: ScrollingCaptureOverlayView())
            overlayWindow.orderFront(nil)

            let controlsView = ScrollingCaptureControlsView(service: self)
            let controlsHost = NSHostingView(rootView: controlsView)
            controlsHost.layoutSubtreeIfNeeded()
            let fittingSize = controlsHost.fittingSize
            let visibleFrame = screen.visibleFrame
            let minimumWidth = ScrollingCaptureControlsView.contentWidth + 40
            let desiredSize = NSSize(
                width: fittingSize.width > 0 ? max(fittingSize.width, minimumWidth) : minimumWidth,
                height: fittingSize.height > 0 ? fittingSize.height : 320
            )
            let controlSize = NSSize(
                width: min(desiredSize.width, visibleFrame.width),
                height: min(desiredSize.height, visibleFrame.height)
            )
            let controlX = min(max(overlayFrame.midX - controlSize.width / 2, visibleFrame.minX), visibleFrame.maxX - controlSize.width)
            let controlY = min(max(overlayFrame.minY + 20, visibleFrame.minY), visibleFrame.maxY - controlSize.height)
            let controlFrame = CGRect(origin: CGPoint(x: controlX, y: controlY), size: controlSize)
            let controlWindow = ScrollingCaptureWindow(
                contentRect: controlFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            controlWindow.level = .floating
            controlWindow.hidesOnDeactivate = false
            controlWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            controlWindow.becomesKeyOnlyIfNeeded = false
            controlWindow.backgroundColor = .clear
            controlWindow.isOpaque = false
            controlWindow.hasShadow = false
            controlWindow.isReleasedWhenClosed = false
            // Let the user drag the control panel out of the way of the content being captured.
            controlWindow.isMovableByWindowBackground = true
            controlWindow.onEscape = { [weak self] in self?.cancelCapture() }
            controlWindow.onEnter = { [weak self] in self?.finishCapture() }
            controlWindow.contentView = controlsHost
            controlWindow.makeKeyAndOrderFront(nil)
            controlWindow.makeKey()

            self.scrollWindow = overlayWindow
            self.controlWindow = controlWindow

            // Local monitors only see events delivered to DodoShot, so this is a convenience for
            // the focused control panel; the panel buttons remain the primary path.
            removeKeyboardMonitor()
            keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                // Assume the main actor and report a plain Bool so no AppKit object (NSEvent is
                // not Sendable) crosses the isolation boundary of this closure's result.
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard event.window?.windowNumber == self.controlWindow?.windowNumber,
                          self.isCapturing else { return false }
                    switch event.keyCode {
                    case 53:
                        self.cancelCapture()
                        return true
                    case 36:
                        // Mirrors the Done button, which stays disabled without frames.
                        guard !self.capturedFrames.isEmpty else { return true }
                        self.finishCapture()
                        return true
                    default:
                        return false
                    }
                }
                return handled ? nil : event
            }

            // The capture API targets the selected window ID, so the overlay is not included.
            captureCurrentFrame()
    }

    private func captureWindowFrame(_ window: WindowInfo) -> NSImage? {
        guard let cgImage = CGWindowListCreateImage(
            window.frame,
            .optionIncludingWindow,
            window.windowID,
            [.bestResolution, .boundsIgnoreFraming]
        ) else {
            print("Failed to capture window frame")
            return nil
        }

        return NSImage(cgImage: cgImage, size: NSSize(
            width: window.frame.width,
            height: window.frame.height
        ))
    }

    /// Stitch multiple images together vertically
    private func stitchImages(_ images: [NSImage], direction: ScrollDirection) -> NSImage? {
        guard !images.isEmpty else { return nil }
        guard images.count > 1 else { return images.first }

        // Find overlapping regions and stitch
        var stitchedImages: [NSImage] = [images[0]]

        for i in 1..<images.count {
            let previousImage = stitchedImages.last!
            let currentImage = images[i]

            // Find overlap between consecutive images
            if let stitched = stitchTwoImages(previousImage, currentImage, direction: direction) {
                stitchedImages[stitchedImages.count - 1] = stitched
            } else {
                // If no overlap found, just append vertically
                if let combined = combineVertically(stitchedImages.last!, currentImage, direction: direction) {
                    stitchedImages[stitchedImages.count - 1] = combined
                }
            }
        }

        return stitchedImages.last
    }

    /// Stitch two images by finding overlapping region
    private func stitchTwoImages(_ top: NSImage, _ bottom: NSImage, direction: ScrollDirection) -> NSImage? {
        guard let topCG = top.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let bottomCG = bottom.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        // Find overlap using image comparison
        let overlapHeight = findOverlap(topImage: topCG, bottomImage: bottomCG)

        if overlapHeight > 0 {
            // Create combined image
            let totalHeight = top.size.height + bottom.size.height - CGFloat(overlapHeight)
            let width = max(top.size.width, bottom.size.width)

            let newImage = NSImage(size: NSSize(width: width, height: totalHeight))
            newImage.lockFocus()

            if direction == .down {
                // Draw top image at top
                top.draw(in: NSRect(x: 0, y: totalHeight - top.size.height, width: top.size.width, height: top.size.height))
                // Draw bottom image below, accounting for overlap
                bottom.draw(in: NSRect(x: 0, y: 0, width: bottom.size.width, height: bottom.size.height))
            } else {
                // For upward scrolling, reverse order
                bottom.draw(in: NSRect(x: 0, y: totalHeight - bottom.size.height, width: bottom.size.width, height: bottom.size.height))
                top.draw(in: NSRect(x: 0, y: 0, width: top.size.width, height: top.size.height))
            }

            newImage.unlockFocus()
            return newImage
        }

        return nil
    }

    /// Find vertical overlap between two images
    private func findOverlap(topImage: CGImage, bottomImage: CGImage) -> Int {
        let maxOverlap = min(topImage.height, bottomImage.height) / 2
        let stripHeight = 20 // Compare 20-pixel strips

        guard let topData = topImage.dataProvider?.data,
              let bottomData = bottomImage.dataProvider?.data else {
            return 0
        }

        let topPtr = CFDataGetBytePtr(topData)
        let bottomPtr = CFDataGetBytePtr(bottomData)

        let bytesPerRow = topImage.bytesPerRow
        let width = min(topImage.width, bottomImage.width)

        // Search for matching rows
        for overlap in stride(from: stripHeight, to: maxOverlap, by: stripHeight) {
            var matches = 0
            let samplesNeeded = 5

            for sample in 0..<samplesNeeded {
                let topRow = topImage.height - overlap + (sample * stripHeight / samplesNeeded)
                let bottomRow = sample * stripHeight / samplesNeeded

                if compareRows(topPtr, bottomPtr, topRow: topRow, bottomRow: bottomRow, bytesPerRow: bytesPerRow, width: width) {
                    matches += 1
                }
            }

            if matches >= samplesNeeded - 1 {
                return overlap
            }
        }

        return 0
    }

    /// Compare two rows of pixels
    private func compareRows(_ topPtr: UnsafePointer<UInt8>?, _ bottomPtr: UnsafePointer<UInt8>?, topRow: Int, bottomRow: Int, bytesPerRow: Int, width: Int) -> Bool {
        guard let topPtr = topPtr, let bottomPtr = bottomPtr else { return false }

        let topOffset = topRow * bytesPerRow
        let bottomOffset = bottomRow * bytesPerRow

        var differences = 0
        let tolerance = 10 // Allow some color difference
        let sampleInterval = max(1, width / 100) // Sample 100 pixels across width

        for x in stride(from: 0, to: width * 4, by: sampleInterval * 4) {
            for channel in 0..<3 { // RGB
                let topValue = Int(topPtr[topOffset + x + channel])
                let bottomValue = Int(bottomPtr[bottomOffset + x + channel])
                if abs(topValue - bottomValue) > tolerance {
                    differences += 1
                }
            }
        }

        return differences < 10
    }

    /// Combine two images vertically without overlap detection
    private func combineVertically(_ top: NSImage, _ bottom: NSImage, direction: ScrollDirection) -> NSImage? {
        let totalHeight = top.size.height + bottom.size.height
        let width = max(top.size.width, bottom.size.width)

        let newImage = NSImage(size: NSSize(width: width, height: totalHeight))
        newImage.lockFocus()

        if direction == .down {
            top.draw(in: NSRect(x: 0, y: bottom.size.height, width: top.size.width, height: top.size.height))
            bottom.draw(in: NSRect(x: 0, y: 0, width: bottom.size.width, height: bottom.size.height))
        } else {
            bottom.draw(in: NSRect(x: 0, y: top.size.height, width: bottom.size.width, height: bottom.size.height))
            top.draw(in: NSRect(x: 0, y: 0, width: top.size.width, height: top.size.height))
        }

        newImage.unlockFocus()
        return newImage
    }
}

// MARK: - SwiftUI Overlay View
import SwiftUI

struct ScrollingCaptureOverlayView: View {
    var body: some View {
        Color.black.opacity(0.3)
    }
}

struct ScrollingCaptureControlsView: View {
    @ObservedObject var service: ScrollingCaptureService

    /// Fixed content width. The panel is sized to this width so nothing is compressed.
    static let contentWidth: CGFloat = 520

    var body: some View {
        VStack(spacing: 14) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "scroll")
                    .font(.system(size: 20))
                Text(L10n.Scrolling.title)
                    .font(.headline)
                    .lineLimit(1)
            }
            .foregroundColor(.white)

            Text(L10n.Scrolling.instruction)
                .font(.caption)
                .foregroundColor(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                Text(L10n.Scrolling.framesCaptured(service.capturedFrames.count))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white)
                    .lineLimit(1)

                ProgressView(value: service.progress)
                    .progressViewStyle(LinearProgressViewStyle(tint: .orange))
                    .frame(width: 200)
            }

            // Action buttons. A fixed width per button keeps short labels (Cancel) and
            // long labels from being squeezed into an ellipsis by the HStack layout.
            HStack(spacing: 12) {
                ControlButton(title: L10n.Scrolling.capture, icon: "camera.fill", color: .orange) {
                    service.captureCurrentFrame()
                }

                ControlButton(title: L10n.Scrolling.done, icon: "checkmark", color: .green) {
                    service.finishCapture()
                }
                .disabled(service.capturedFrames.isEmpty)

                ControlButton(title: L10n.Scrolling.cancel, icon: "xmark", color: .red.opacity(0.8)) {
                    service.cancelCapture()
                }
            }

            Text(L10n.Scrolling.pressEscEnter)
                .font(.caption2)
                .foregroundColor(.white.opacity(0.6))
                .lineLimit(1)
        }
        .frame(width: Self.contentWidth)
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.black.opacity(0.8))
                .shadow(radius: 10)
        )
    }
}

private struct ControlButton: View {
    let title: String
    let icon: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .frame(minWidth: 130)
            .background(color)
            .foregroundColor(.white)
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

// MARK: - Scrolling Capture Window (handles ESC key properly)
class ScrollingCaptureWindow: NSPanel {
    var onEscape: (() -> Void)?
    var onEnter: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC key
            onEscape?()
        } else if event.keyCode == 36 { // Enter key
            onEnter?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        // Handle ESC/Cmd+. - don't propagate to prevent app termination
        onEscape?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { // ESC key
            onEscape?()
            return true
        }
        if event.keyCode == 36 { // Enter key
            onEnter?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
