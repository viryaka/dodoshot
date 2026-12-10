import SwiftUI
import AppKit

struct WindowSelectionView: View {
    let windows: [WindowInfo]
    let screen: NSScreen
    let onSelect: (WindowInfo) -> Void
    let onCancel: () -> Void
    var title: String = L10n.WindowSelection.title + " • " + L10n.WindowSelection.escToCancel

    @State private var hoveredWindowID: CGWindowID?
    @State private var selectionListFrame: CGRect = .zero

    private var screenBounds: CGRect {
        CGRect(origin: .zero, size: screen.frame.size)
    }

    private func localFrame(for window: WindowInfo) -> CGRect {
        // CGWindowBounds is global top-down (Y increases downward), while NSScreen.frame is
        // global AppKit (Y increases upward). Convert the screen's top edge once, then subtract
        // it from the CG window Y. Negative X screen origins are handled by subtracting minX.
        let mainScreenHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 0
        let screenTopDownY = mainScreenHeight - screen.frame.maxY
        return CGRect(
            x: window.frame.minX - screen.frame.minX,
            y: window.frame.minY - screenTopDownY,
            width: window.frame.width,
            height: window.frame.height
        )
    }

    private var visibleWindows: [WindowInfo] {
        windows.filter { localFrame(for: $0).intersects(screenBounds) }
    }

    private func window(at point: CGPoint) -> WindowInfo? {
        guard !selectionListFrame.contains(point) else { return nil }

        // Use one centralized front-to-back hit test for hover and click. The interior of a
        // window is intentionally transparent to hit testing; only its 8pt border ring matches.
        for candidate in windows {
            let frame = localFrame(for: candidate).intersection(screenBounds)
            guard frame.contains(point) else { continue }
            let inner = frame.insetBy(dx: 8, dy: 8)
            if inner.isEmpty || !inner.contains(point) {
                return candidate
            }
        }
        return nil
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.4)
                .ignoresSafeArea()

            VStack {
                InstructionBadge(text: title)
                    .padding(.top, 60)
                Spacer()
            }
            .allowsHitTesting(false)

            // CGWindowList order is front-to-back. Draw back windows first so an active
            // border can be elevated without a full-window hit target blocking others.
            ForEach(visibleWindows.reversed(), id: \.windowID) { window in
                WindowHighlight(
                    window: window,
                    windowFrame: localFrame(for: window).intersection(screenBounds),
                    isHovered: hoveredWindowID == window.windowID
                )
                .zIndex(hoveredWindowID == window.windowID ? 2 : 0)
            }

            WindowSelectionList(
                windows: visibleWindows,
                hoveredWindowID: $hoveredWindowID,
                onSelect: onSelect
            )
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: WindowSelectionListFrameKey.self, value: proxy.frame(in: .named("window-selection")))
                }
            }
            .zIndex(10)
        }
        .coordinateSpace(name: "window-selection")
        .onPreferenceChange(WindowSelectionListFrameKey.self) { selectionListFrame = $0 }
        .onContinuousHover(coordinateSpace: .named("window-selection")) { phase in
            switch phase {
            case .active(let point):
                // List rows manage their own hover state. Ignore the whole list rectangle here
                // so the parent monitor cannot clear a row highlight or select a window behind it.
                if !selectionListFrame.contains(point) {
                    hoveredWindowID = window(at: point)?.windowID
                }
            case .ended:
                hoveredWindowID = nil
            }
        }
        .onTapGesture(coordinateSpace: .named("window-selection")) { point in
            if let selected = window(at: point) {
                onSelect(selected)
            }
        }
        .background(KeyEventHandler(onEscape: onCancel))
    }
}

// MARK: - Selection List Frame
private struct WindowSelectionListFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty {
            value = next
        }
    }
}

// MARK: - Window Selection List
private struct WindowSelectionList: View {
    let windows: [WindowInfo]
    @Binding var hoveredWindowID: CGWindowID?
    let onSelect: (WindowInfo) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(windows, id: \.windowID) { window in
                    Button {
                        onSelect(window)
                    } label: {
                        WindowSelectionRow(window: window)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            hoveredWindowID = window.windowID
                        } else if hoveredWindowID == window.windowID {
                            hoveredWindowID = nil
                        }
                    }
                }
            }
            .padding(8)
        }
        .frame(maxWidth: 440)
        .frame(maxHeight: 8 * 52)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.25), lineWidth: 1))
        .contentShape(Rectangle())
    }
}

private struct WindowSelectionRow: View {
    let window: WindowInfo

    var body: some View {
        HStack(spacing: 10) {
            if let bundleID = window.bundleIdentifier,
               let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                AsyncAppIcon(appURL: appURL)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: "macwindow")
                    .frame(width: 24, height: 24)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(window.ownerName ?? "Unknown")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text((window.title?.isEmpty == false ? window.title : nil) ?? "Untitled")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text("\\(Int(window.frame.width)) × \\(Int(window.frame.height))")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.001))
    }
}

// MARK: - Window Highlight
struct WindowHighlight: View {
    let window: WindowInfo
    let windowFrame: CGRect
    let isHovered: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    isHovered ?
                        LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing) :
                        LinearGradient(colors: [.white.opacity(0.3)], startPoint: .top, endPoint: .bottom),
                    lineWidth: isHovered ? 3 : 1
                )

            if isHovered {
                VStack {
                    WindowInfoBadge(window: window)
                        .padding(.top, 8)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
        .frame(width: windowFrame.width, height: windowFrame.height)
        // Drawing only: hover and click are resolved once by WindowSelectionView.window(at:)
        // so a window's interior never steals the pointer from the borders behind it.
        .allowsHitTesting(false)
        .position(x: windowFrame.midX, y: windowFrame.midY)
    }
}

// MARK: - Window Info Badge
struct WindowInfoBadge: View {
    let window: WindowInfo

    var body: some View {
        HStack(spacing: 8) {
            // App icon
            if let bundleID = window.bundleIdentifier,
               let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                AsyncAppIcon(appURL: appURL)
                    .frame(width: 20, height: 20)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(window.ownerName ?? "Unknown")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)

                if let title = window.title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.7))
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.7))
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(0.2), lineWidth: 1)
                )
        )
    }
}

// MARK: - Async App Icon
struct AsyncAppIcon: View {
    let appURL: URL

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
            .resizable()
            .aspectRatio(contentMode: .fit)
    }
}

// MARK: - Key Event Handler
struct KeyEventHandler: NSViewRepresentable {
    let onEscape: () -> Void

    func makeNSView(context: Context) -> KeyEventNSView {
        let view = KeyEventNSView()
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ nsView: KeyEventNSView, context: Context) {}
}

class KeyEventNSView: NSView {
    var onEscape: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC
            onEscape?()
        }
    }
}
