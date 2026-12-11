import AppKit
import SwiftUI

/// The yes/no question on the Mac screen, used when no board is plugged in.
/// No answer counts as no. There are no keyboard shortcuts on purpose: keys typed into another
/// app must never approve something by accident.
@MainActor
final class MacApproval {
    private var panel: NSPanel?
    private var pending: CheckedContinuation<Bool, Never>?
    private var timeout: DispatchWorkItem?

    func ask(_ question: String, seconds: TimeInterval = 20) async -> Bool {
        guard pending == nil else { return false }
        return await withCheckedContinuation { cont in
            pending = cont
            show(question)
            let t = DispatchWorkItem { [weak self] in self?.finish(false) }
            timeout = t
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: t)
        }
    }

    private func finish(_ answer: Bool) {
        guard let cont = pending else { return }
        print("[approval] mac answer=\(answer)")
        pending = nil
        timeout?.cancel()
        timeout = nil
        panel?.orderOut(nil)
        panel = nil
        cont.resume(returning: answer)
    }

    private func show(_ question: String) {
        let view = ApprovalView(question: question) { [weak self] in self?.finish($0) }
        let host = NSHostingView(rootView: view.tint(Brand.amber))
        host.safeAreaRegions = []   // no empty strip for the hidden title bar
        host.frame.size = host.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                        styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isReleasedWhenClosed = false
        p.level = .floating
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = host
        if let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            // Upper right, near the menu bar icon.
            p.setFrameOrigin(NSPoint(x: area.maxX - p.frame.width - 16, y: area.maxY - p.frame.height - 12))
        }
        p.orderFrontRegardless()
        panel = p
        print("[approval] mac asked")
    }
}

private struct ApprovalView: View {
    let question: String
    let answer: (Bool) -> Void
    /// Buttons work only after a moment, so a click already under way when the window pops up
    /// cannot approve anything.
    @State private var ready = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("클짱이가 허락을 기다려요").font(.headline)
            Text(question).font(.body).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("아니") { answer(false) }
                Button("해도 돼") { answer(true) }
            }
            .controlSize(.large)
            .disabled(!ready)
            Text("20초 안에 누르지 않으면 안 해요.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 320)
        .ignoresSafeArea()
        .task {
            try? await Task.sleep(for: .seconds(1))
            ready = true
        }
    }
}
