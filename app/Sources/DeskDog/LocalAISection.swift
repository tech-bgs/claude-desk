import SwiftUI

/// The button that downloads the free AI, with its progress. Empty once the AI is on this Mac.
struct LocalAISection: View {
    @ObservedObject var download: ModelDownload

    private static let enoughMemory = ProcessInfo.processInfo.physicalMemory >= 8_000_000_000

    var body: some View {
        if !LocalEngine.installed && LocalEngine.serverPath != nil {
            Card {
                Text("클짱이의 AI 받기").font(.system(size: 13, weight: .semibold))
                if !Self.enoughMemory {
                    note("이 맥은 메모리가 8GB보다 적어서 쓸 수 없어요.")
                } else {
                    content
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch download.state {
        case .idle, .failed, .done:
            if case .failed(let why) = download.state {
                Text(why).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                note("말을 알아듣고 대답하게 해 주는 AI예요. 한 번만 받으면 인터넷 없이 무료로 써요.")
            }
            Button(download.received > 0 ? "이어서 받기 (\(percent))" : "받기 (4.6GB)") { download.start() }
        case .downloading:
            bar
            note("받는 중 \(percent) · \(amount)")
            Button("멈추기") { download.pause() }
        case .waiting:
            bar
            note("인터넷이 끊겨서 다시 해 보는 중이에요. \(percent)")
            Button("멈추기") { download.pause() }
        case .checking:
            bar
            note("받은 파일을 확인하는 중이에요.")
        }
    }

    private var bar: some View { ProgressView(value: download.fraction) }
    private var percent: String { "\(Int(download.fraction * 100))%" }
    private var amount: String {
        String(format: "%.1f / %.1fGB", Double(download.received) / 1e9, Double(download.source.size) / 1e9)
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
