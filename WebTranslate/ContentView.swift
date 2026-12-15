import SwiftUI
import Translation
import WebKit

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var model = BrowserModel()
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            if model.isLoading {
                ProgressView().progressViewStyle(.linear)
            }
            WebViewContainer(webView: model.webView)
                .ignoresSafeArea(.container, edges: .bottom)
            statusBar
            toolBar
        }
        .translationTask(model.translationConfiguration) { session in
            await model.runActiveJob(session: session)
        }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            Button { model.loadHome() } label: {
                Image(systemName: "house")
            }
            HStack(spacing: 6) {
                Image(systemName: "globe").foregroundStyle(.secondary)
                TextField("输入网址，如 ja.wikipedia.org", text: $model.addressText)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit {
                        addressFocused = false
                        model.loadAddress()
                    }
                if !model.addressText.isEmpty {
                    Button { model.addressText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            Button("打开") {
                addressFocused = false
                model.loadAddress()
            }
            .fontWeight(.semibold)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if model.isTranslating {
                ProgressView().controlSize(.small)
            }
            Text(model.statusText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(.systemBackground))
    }

    private var toolBar: some View {
        HStack(spacing: 18) {
            Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!model.canGoBack)
            Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!model.canGoForward)
            Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }

            Spacer()

            Button {
                Task { await model.translateCurrentPage() }
            } label: {
                Label("翻译", systemImage: "character.bubble")
                    .fontWeight(.semibold)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isTranslating)

            Button(model.showingOriginal ? "看译文" : "看原文") {
                model.toggleOriginal()
            }

            Menu {
                Button("自动字幕（有字幕轨/直链视频）") {
                    Task { await model.startVideoSubtitles() }
                }
                Button("实时听译（没字幕、有声音）") {
                    Task { await model.startLiveListening(useMicrophone: false) }
                }
                Button("麦克风听译（外放声音）") {
                    Task { await model.startLiveListening(useMicrophone: true) }
                }
                if model.liveListening {
                    Divider()
                    Button("停止听译", role: .destructive) {
                        model.stopLiveListening()
                    }
                }
            } label: {
                Label(model.liveListening ? "听译中" : "视频字幕",
                      systemImage: "captions.bubble")
            }

            Menu {
                Toggle("自动翻译新页面", isOn: $model.autoTranslate)
                Divider()
                Picker("源语言", selection: $model.sourceCode) {
                    ForEach(model.sourceOptions) { option in
                        Text(option.name).tag(option.code)
                    }
                }
                Picker("目标语言", selection: $model.targetCode) {
                    ForEach(model.targetOptions) { option in
                        Text(option.name).tag(option.code)
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
    }
}
