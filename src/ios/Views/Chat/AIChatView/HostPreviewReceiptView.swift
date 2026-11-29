import SwiftUI
import WebKit

// Separate from the normal HTML viewer: this fixture has no scripts, external
// assets, arbitrary target or expand/share action. WebKit consumes the verified
// in-memory bytes, not a later reopening of the source pathname.
@MainActor
struct HostPreviewReceiptView: View {
    let presentation: MinisPreviewPresentation
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("请求 \(presentation.id)\n导航回执不等于用户视觉验收")
                    .font(.caption.monospaced()).textSelection(.enabled).padding(12)
                HostReceiptWebView(presentation: presentation)
            }
            .navigationTitle("宿主回执测试")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .onDisappear {
            Task { @MainActor in await MinisPreviewReceiptBroker.shared.dismissed(presentation.id) }
        }
    }
}

@MainActor
private final class HostReceiptAttachedWebView: WKWebView {
    var onAttached: (() -> Void)?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onAttached?() }
    }
}

@MainActor
private struct HostReceiptWebView: UIViewRepresentable {
    let presentation: MinisPreviewPresentation

    func makeCoordinator() -> Coordinator { Coordinator(presentation) }

    func makeUIView(context: Context) -> HostReceiptAttachedWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = HostReceiptAttachedWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        let coordinator = context.coordinator
        view.onAttached = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.start(view)
        }
        return view
    }

    func updateUIView(_ view: HostReceiptAttachedWebView, context: Context) {}

    static func dismantleUIView(_ view: HostReceiptAttachedWebView, coordinator: Coordinator) {
        view.onAttached = nil
        coordinator.tearDown()
        view.stopLoading()
        Task { @MainActor in
            await MinisPreviewReceiptBroker.shared.dismissed(coordinator.presentation.id)
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let presentation: MinisPreviewPresentation
        private var started = false
        private var isTornDown = false
        private var startTask: Task<Void, Never>?
        private var initialNavigation: WKNavigation?
        init(_ presentation: MinisPreviewPresentation) { self.presentation = presentation }

        func tearDown() {
            isTornDown = true
            startTask?.cancel()
            startTask = nil
        }

        func start(_ view: WKWebView) {
            guard !started, !isTornDown, view.window != nil else { return }
            started = true
            startTask = Task { @MainActor [weak self, weak view] in
                guard let self, let view else { return }
                let broker = MinisPreviewReceiptBroker.shared
                let didPersist = await broker.advance(presentation.id, to: "presented")
                guard !Task.isCancelled, !isTornDown, view.window != nil else { return }
                guard didPersist else {
                    _ = await broker.advance(
                        presentation.id, to: "failed", error: "receipt_write_failed"
                    )
                    return
                }
                initialNavigation = view.loadHTMLString(presentation.html, baseURL: nil)
                if initialNavigation == nil {
                    _ = await broker.advance(
                        presentation.id, to: "failed", error: "navigation_not_started"
                    )
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Only WebKit's initial main-frame about:blank load is permitted.
            // A navigation attempt is not sent to Safari or the legacy broker.
            decisionHandler(action.targetFrame?.isMainFrame == true
                && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let expected = initialNavigation, navigation === expected,
                  webView.window != nil else { return }
            Task { @MainActor in
                _ = await MinisPreviewReceiptBroker.shared.advance(
                    presentation.id, to: "navigation_finished"
                )
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            failed(navigation)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            failed(navigation)
        }

        private func failed(_ navigation: WKNavigation?) {
            guard let expected = initialNavigation, navigation === expected else { return }
            Task { @MainActor in
                _ = await MinisPreviewReceiptBroker.shared.advance(
                    presentation.id, to: "failed", error: "navigation_failed"
                )
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            Task { @MainActor in
                _ = await MinisPreviewReceiptBroker.shared.advance(
                    presentation.id, to: "failed", error: "web_content_process_terminated"
                )
            }
        }
    }
}
