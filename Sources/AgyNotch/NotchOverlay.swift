import AppKit
import SwiftUI

struct NotchGeometry {
    let screenFrame: CGRect
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let hasHardwareNotch: Bool

    static func current() -> NotchGeometry {
        let screens = NSScreen.screens
        if let notched = screens.first(where: { $0.safeAreaInsets.top > 0 }),
           let left = notched.auxiliaryTopLeftArea,
           let right = notched.auxiliaryTopRightArea {
            let width = max(140, right.minX - left.maxX)
            let height = max(28, notched.safeAreaInsets.top)
            return NotchGeometry(
                screenFrame: notched.frame,
                notchWidth: width,
                notchHeight: height,
                hasHardwareNotch: true
            )
        }
        let main = NSScreen.main ?? screens.first
        let frame = main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return NotchGeometry(
            screenFrame: frame,
            notchWidth: 150,
            notchHeight: 32,
            hasHardwareNotch: false
        )
    }
}

final class NotchViewModel: ObservableObject {
    @Published var snapshot: NotchSnapshot = NotchSnapshot(mode: .hidden, activeCount: 0, waitingCount: 0)
    @Published var geometry: NotchGeometry = NotchGeometry.current()
}

struct NotchEarsShape: Shape {
    var topConcave: CGFloat = 10
    var bottomCorner: CGFloat = 11

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let rTop = min(topConcave, w * 0.15, h * 0.45)
        let rBot = min(bottomCorner, (w - 2 * rTop) * 0.4, h * 0.5)

        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(
            to: CGPoint(x: rTop, y: rTop),
            control: CGPoint(x: rTop, y: 0)
        )
        p.addLine(to: CGPoint(x: rTop, y: h - rBot))
        p.addQuadCurve(
            to: CGPoint(x: rTop + rBot, y: h),
            control: CGPoint(x: rTop, y: h)
        )
        p.addLine(to: CGPoint(x: w - rTop - rBot, y: h))
        p.addQuadCurve(
            to: CGPoint(x: w - rTop, y: h - rBot),
            control: CGPoint(x: w - rTop, y: h)
        )
        p.addLine(to: CGPoint(x: w - rTop, y: rTop))
        p.addQuadCurve(
            to: CGPoint(x: w, y: 0),
            control: CGPoint(x: w - rTop, y: 0)
        )
        p.closeSubpath()
        return p
    }
}

struct ActivitySpinner: View {
    @State private var angle: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color(red: 0.54, green: 0.71, blue: 0.97).opacity(0.25), lineWidth: 2)
            Circle()
                .trim(from: 0, to: 0.34)
                .stroke(
                    Color(red: 0.54, green: 0.71, blue: 0.97),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round)
                )
                .rotationEffect(.degrees(angle))
        }
        .frame(width: 12, height: 12)
        .onAppear {
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                angle = 360
            }
        }
    }
}

struct WaitingPulseIcon: View {
    let kind: WaitingKind
    @State private var pulsing = false

    private static let amber = Color(red: 0.992, green: 0.839, blue: 0.388)

    private var symbolName: String {
        switch kind {
        case .question:
            return "questionmark.circle.fill"
        case .permission:
            return "exclamationmark.circle.fill"
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(Self.amber.opacity(pulsing ? 0.28 : 0.06))
                .frame(width: 20, height: 20)
                .scaleEffect(pulsing ? 1.12 : 0.82)

            Image(systemName: symbolName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(Self.amber)
                .scaleEffect(pulsing ? 1.06 : 0.94)
                .opacity(pulsing ? 1.0 : 0.72)
        }
        .frame(width: 20, height: 20)
        .onAppear {
            pulsing = false
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }
}

struct NotchIndicatorView: View {
    @ObservedObject var model: NotchViewModel
    let onTap: () -> Void

    private let earWidth: CGFloat = 44
    private let topConcave: CGFloat = 10

    private var isVisible: Bool {
        model.snapshot.mode != .hidden
    }

    private var expandedWidth: CGFloat {
        model.geometry.notchWidth + 2 * (earWidth + topConcave)
    }

    private var collapsedWidth: CGFloat {
        model.geometry.notchWidth + 2 * topConcave
    }

    private var currentWidth: CGFloat {
        isVisible ? expandedWidth : collapsedWidth
    }

    var body: some View {
        let h = model.geometry.notchHeight
        ZStack {
            NotchEarsShape(topConcave: topConcave, bottomCorner: 11)
                .fill(Color.black)
                .frame(width: currentWidth, height: h)
                .opacity(isVisible ? 1 : 0)

            HStack(spacing: 0) {
                leftEar
                    .frame(width: earWidth, height: h)
                Spacer()
                    .frame(width: model.geometry.notchWidth)
                rightEar
                    .frame(width: earWidth, height: h)
            }
            .padding(.horizontal, topConcave)
            .opacity(isVisible ? 1 : 0)
        }
        .frame(width: expandedWidth, height: h, alignment: .top)
        .contentShape(NotchEarsShape(topConcave: topConcave, bottomCorner: 11))
        .onTapGesture {
            guard isVisible else { return }
            onTap()
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: model.snapshot)
    }

    @ViewBuilder
    private var leftEar: some View {
        switch model.snapshot.mode {
        case .hidden:
            EmptyView()
        case .active(_, let recentSuccess, let waiting):
            ZStack {
                if let waiting {
                    WaitingPulseIcon(kind: waiting)
                        .transition(.scale.combined(with: .opacity))
                } else if recentSuccess {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Color(red: 0.43, green: 0.84, blue: 0.55))
                        .transition(.scale.combined(with: .opacity))
                } else {
                    ActivitySpinner()
                        .transition(.opacity)
                }
            }
            .padding(.leading, 4)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(Color(red: 0.43, green: 0.84, blue: 0.55))
                .padding(.leading, 4)
                .transition(.scale.combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var rightEar: some View {
        switch model.snapshot.mode {
        case .hidden:
            EmptyView()
        case .active(let count, _, let waiting):
            Text("\(count)")
                .font(.system(size: 12.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundColor(
                    waiting != nil
                        ? Color(red: 0.992, green: 0.839, blue: 0.388)
                        : Color(red: 0.93, green: 0.92, blue: 0.94)
                )
                .padding(.trailing, 4)
                .contentTransition(.numericText())
        case .success:
            Text("Done")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundColor(Color(red: 0.43, green: 0.84, blue: 0.55))
                .padding(.trailing, 4)
                .transition(.opacity)
        }
    }
}

final class NotchWindowController {
    private let viewModel = NotchViewModel()
    private var panel: NSPanel?
    private let earWidth: CGFloat = 44
    private let topConcave: CGFloat = 10

    func start() {
        createOrUpdatePanel()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reposition()
        }
    }

    func update(_ snapshot: NotchSnapshot) {
        viewModel.snapshot = snapshot
        let visible = snapshot.mode != .hidden
        panel?.ignoresMouseEvents = !visible
        if visible {
            panel?.orderFrontRegardless()
        }
    }

    private func focusAntigravity() {
        let bundleID = "com.google.antigravity"
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let url = app.bundleURL {
            app.unhide()
            NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
            return
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
        }
    }

    private func createOrUpdatePanel() {
        let geom = NotchGeometry.current()
        viewModel.geometry = geom

        let frame = panelFrame(for: geom)
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 3)
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary,
        ]
        panel.hidesOnDeactivate = false

        let hosting = NSHostingView(rootView: NotchIndicatorView(model: viewModel) { [weak self] in
            self?.focusAntigravity()
        })
        hosting.frame = CGRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func reposition() {
        let geom = NotchGeometry.current()
        viewModel.geometry = geom
        panel?.setFrame(panelFrame(for: geom), display: true)
    }

    private func panelFrame(for geom: NotchGeometry) -> CGRect {
        let totalWidth = geom.notchWidth + 2 * (earWidth + topConcave)
        let x = geom.screenFrame.midX - totalWidth / 2.0
        let y = geom.screenFrame.maxY - geom.notchHeight
        return CGRect(x: x, y: y, width: totalWidth, height: geom.notchHeight)
    }
}
