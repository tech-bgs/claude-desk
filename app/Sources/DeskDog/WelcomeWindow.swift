import AppKit
import SwiftUI

/// Shown when there is no Claude key yet: 클짱이 only answers with Claude, so the key comes first.
@MainActor
final class WelcomeWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show() {
        guard window == nil else { return }
        let host = NSHostingView(rootView: WelcomeView { [weak self] in self?.window?.close() }.tint(Brand.amber))
        host.frame.size = host.fittingSize
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "클짱이"
        w.isReleasedWhenClosed = false
        w.contentView = host
        w.delegate = self
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        print("[welcome] shown")
    }

    func windowWillClose(_ notification: Notification) { window = nil }
}

private struct WelcomeView: View {
    let close: () -> Void
    @State private var hasKey = KeyStore.load() != nil

    var body: some View {
        VStack(spacing: 14) {
            FacePicture(name: hasKey ? "happy" : "idle")
                .frame(width: 150, height: 92)
                .clipShape(RoundedRectangle(cornerRadius: 20))
            content
        }
        .padding(28)
        .frame(width: 420, height: 520)
    }

    @ViewBuilder private var content: some View {
        if hasKey {
            title("다 됐어요!")
            note("\"\(WakeListener.wakeName)\" 하고 부르거나 화면의 얼굴을 눌러서 말해 보세요.")
            Button("시작하기") { close() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        } else {
            title("클짱이에게 Claude 키를 넣어 주세요")
            VStack(alignment: .leading, spacing: 8) {
                fact("이게 뭐예요?", "클짱이는 Anthropic의 Claude Haiku가 대답해요. 내 Claude API 키가 있어야 말을 알아들어요.")
                fact("돈이 드나요?", !License.sellingOn ? "앱은 무료예요. AI 사용료는 쓴 만큼 Anthropic에 직접 내요." : "구매 확인을 한 번 해요(9,900원). AI 사용료는 쓴 만큼 Anthropic에 직접 내요.")
                fact("어디서 받아요?", "platform.claude.com에 가입하고, 충전하고, API Keys에서 키를 만들어요.")
            }
            KeySection(slot: .anthropic, title: "Claude", placeholder: "sk-ant-...") {
                hasKey = KeyStore.load() != nil
            }
            HStack {
                Link("키 만드는 법 보기", destination: URL(string: "https://tech-bgs.github.io/klzzangi/#key")!)
                Spacer()
                Button("나중에") { close() }
            }
            .font(.callout)
        }
    }

    private func fact(_ q: String, _ a: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(q).font(.callout.bold())
            Text(a).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func title(_ s: String) -> some View { Text(s).font(.title3.bold()).multilineTextAlignment(.center) }
    private func note(_ s: String) -> some View {
        Text(s).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One of the moving faces.
private struct FacePicture: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> NSImageView {
        let v = NSImageView()
        v.imageScaling = .scaleProportionallyUpOrDown
        v.animates = true
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        v.setContentHuggingPriority(.defaultLow, for: .vertical)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return v
    }
    func updateNSView(_ v: NSImageView, context: Context) {
        guard context.coordinator.shown != name else { return }
        context.coordinator.shown = name
        v.image = Bundle.main.resourceURL.flatMap { NSImage(contentsOf: $0.appendingPathComponent("faces/\(name).gif")) }
    }
    func makeCoordinator() -> Shown { Shown() }
    final class Shown { var shown = "" }
}
