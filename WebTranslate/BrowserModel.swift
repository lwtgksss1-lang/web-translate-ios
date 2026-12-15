import AVFoundation
import CoreMedia
import Foundation
import NaturalLanguage
import ReplayKit
import Speech
import Translation
import WebKit

struct NodeText: Codable, Identifiable {
    let id: String
    let text: String
}

struct LanguageOption: Identifiable, Hashable {
    let code: String
    let name: String
    var id: String { code }
}

/// Weak proxy so WKUserContentController does not retain the model.
final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: BrowserModel?
    init(target: BrowserModel?) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        Task { @MainActor in target?.handleScriptMessage(message.body) }
    }
}

@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate {
    // MARK: Published UI state
    @Published var addressText: String = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var statusText: String = "打开网页后点「翻译」，或开启自动翻译"
    @Published var autoTranslate = true
    @Published var showingOriginal = false
    @Published var isTranslating = false
    @Published var sourceCode: String = "auto"   // auto = detect
    @Published var targetCode: String = "zh-Hans"
    @Published var translationConfiguration: TranslationSession.Configuration?

    let sourceOptions: [LanguageOption] = [
        .init(code: "auto", name: "自动检测"),
        .init(code: "ja", name: "日语"),
        .init(code: "en", name: "英语"),
        .init(code: "ko", name: "韩语"),
        .init(code: "fr", name: "法语"),
        .init(code: "de", name: "德语"),
        .init(code: "es", name: "西班牙语"),
        .init(code: "ru", name: "俄语"),
        .init(code: "pt", name: "葡萄牙语"),
        .init(code: "it", name: "意大利语"),
        .init(code: "ar", name: "阿拉伯语"),
        .init(code: "th", name: "泰语"),
        .init(code: "vi", name: "越南语"),
        .init(code: "id", name: "印尼语"),
        .init(code: "uk", name: "乌克兰语"),
        .init(code: "nl", name: "荷兰语"),
        .init(code: "tr", name: "土耳其语"),
        .init(code: "hi", name: "印地语"),
        .init(code: "zh-Hant", name: "繁体中文"),
    ]
    let targetOptions: [LanguageOption] = [
        .init(code: "zh-Hans", name: "简体中文"),
        .init(code: "zh-Hant", name: "繁体中文"),
        .init(code: "en", name: "英语"),
        .init(code: "ja", name: "日语"),
        .init(code: "ko", name: "韩语"),
    ]

    let webView: WKWebView

    // MARK: Translation queue
    private struct Job {
        let source: String
        let target: String
        let nodes: [NodeText]
        var applyToPage: Bool = true
        var onComplete: (([String: String]) async -> Void)? = nil
    }
    private var queue: [Job] = []
    private var activeJob: Job?
    private var lastPair: String = ""
    private var cache: [String: String] = [:]
    private var translatedCount = 0
    private var extractInFlight = false

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        if let url = Bundle.main.url(forResource: "PageTranslator", withExtension: "js"),
           let js = try? String(contentsOf: url, encoding: .utf8) {
            let script = WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            config.userContentController.addUserScript(script)
        }
        let handler = WeakScriptHandler(target: nil)
        config.userContentController.add(handler, name: "wt")
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        handler.target = self
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        loadHome()
    }

    // MARK: Navigation
    func loadHome() {
        let html = """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>body{font-family:-apple-system,sans-serif;margin:28px;line-height:1.7;color:#111}
        h1{font-size:26px}a{display:block;margin:14px 0;padding:16px;background:#eef4ff;border-radius:14px;
        color:#1559c7;text-decoration:none;font-size:18px}p{color:#555}</style></head><body>
        <h1>译页浏览器</h1>
        <p>在上方输入网址打开外语网页，开启自动翻译后，页面文字会实时转换成中文。点底部按钮可切换原文 / 译文。</p>
        <a href="https://ja.wikipedia.org/wiki/%E6%97%A5%E6%9C%AC">打开日语示例：日本 - ウィキペディア</a>
        <a href="https://www3.nhk.or.jp/news/">打开 NHK 新闻（日语）</a>
        <a href="https://en.wikipedia.org/wiki/Translation">打开英语示例：Translation</a>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
        addressText = ""
    }

    func loadAddress() {
        let raw = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let url: URL?
        if raw.contains(" ") || !raw.contains(".") {
            let q = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
            url = URL(string: "https://www.bing.com/search?q=\(q)")
        } else if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            url = URL(string: raw)
        } else {
            url = URL(string: "https://" + raw)
        }
        if let url { webView.load(URLRequest(url: url)) }
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }

    // MARK: WKNavigationDelegate
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        translatedCount = 0
        showingOriginal = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if let url = webView.url, url.scheme == "http" || url.scheme == "https" {
            addressText = url.absoluteString
        }
        if autoTranslate {
            Task {
                try? await Task.sleep(nanoseconds: 700_000_000)
                await translateCurrentPage()
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        statusText = "页面加载失败：\(error.localizedDescription)"
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        statusText = "页面加载失败：\(error.localizedDescription)"
    }

    func handleScriptMessage(_ body: Any) {
        if let dict = body as? [String: Any], let type = dict["type"] as? String {
            if type == "cue", let text = dict["text"] as? String {
                handleCue(text)
                return
            }
            if type != "newContent" { return }
        }
        guard autoTranslate, !showingOriginal else { return }
        Task { await translateCurrentPage() }
    }

    // MARK: Translation
    func translateCurrentPage() async {
        guard !extractInFlight else { return }
        extractInFlight = true
        defer { extractInFlight = false }

        let nodes: [NodeText]
        do {
            let result = try await webView.evaluateJavaScript(
                "JSON.stringify(window.__wtExtract ? window.__wtExtract(400) : [])")
            nodes = Self.decodeNodes(result)
        } catch {
            statusText = "读取页面文字失败"
            return
        }
        guard !nodes.isEmpty else {
            if translatedCount == 0 { statusText = "这一页没有需要翻译的文字" }
            return
        }

        let source = sourceCode == "auto" ? detectLanguage(from: nodes) : sourceCode
        guard let source else {
            statusText = "没识别出页面语言，请在菜单里手动选择源语言"
            return
        }
        if source == targetCode || (source.hasPrefix("zh") && targetCode == "zh-Hans" && source != "zh-Hant") {
            statusText = "页面已经是目标语言"
            return
        }

        // Apply cached translations immediately, queue the rest.
        var cachedMap: [String: String] = [:]
        var pending: [NodeText] = []
        for node in nodes {
            let key = "\(source)|\(targetCode)|\(node.text)"
            if let hit = cache[key] {
                cachedMap[node.id] = hit
            } else {
                pending.append(node)
            }
        }
        if !cachedMap.isEmpty { await apply(cachedMap) }
        guard !pending.isEmpty else {
            statusText = "已翻译 \(translatedCount) 处"
            return
        }
        enqueue(Job(source: source, target: targetCode, nodes: pending))
    }

    private func enqueue(_ job: Job) {
        queue.append(job)
        startNextJobIfNeeded()
    }

    private func startNextJobIfNeeded() {
        guard activeJob == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        activeJob = job
        isTranslating = true
        statusText = "正在翻译…（首次使用某语言时系统会提示下载语言包）"
        let pair = "\(job.source)|\(job.target)"
        if translationConfiguration != nil && lastPair == pair {
            translationConfiguration?.invalidate()
        } else {
            lastPair = pair
            translationConfiguration = TranslationSession.Configuration(
                source: Locale.Language(identifier: job.source),
                target: Locale.Language(identifier: job.target)
            )
        }
    }

    /// Called from SwiftUI's `.translationTask`.
    func runActiveJob(session: TranslationSession) async {
        guard let job = activeJob else { return }
        defer {
            activeJob = nil
            isTranslating = false
            startNextJobIfNeeded()
        }
        do {
            try await session.prepareTranslation()
            var allTranslated: [String: String] = [:]
            // Chunk to keep each batch responsive; apply as we go (real-time feel).
            for chunk in job.nodes.chunked(into: 60) {
                let requests = chunk.map {
                    TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id)
                }
                let responses = try await session.translations(from: requests)
                var map: [String: String] = [:]
                let byId = Dictionary(uniqueKeysWithValues: chunk.map { ($0.id, $0.text) })
                for response in responses {
                    guard let id = response.clientIdentifier else { continue }
                    map[id] = response.targetText
                    if let original = byId[id] {
                        cache["\(job.source)|\(job.target)|\(original)"] = response.targetText
                    }
                }
                allTranslated.merge(map) { _, new in new }
                if job.applyToPage {
                    await apply(map)
                    statusText = "已翻译 \(translatedCount) 处"
                }
            }
            if let onComplete = job.onComplete {
                await onComplete(allTranslated)
            }
            // Page may have added more content while translating.
            if job.applyToPage && autoTranslate && !showingOriginal {
                Task {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await translateCurrentPage()
                }
            }
        } catch {
            statusText = "翻译失败：\(error.localizedDescription)。请确认语言包已下载，或换源语言重试。"
        }
    }

    func toggleOriginal() {
        showingOriginal.toggle()
        let js = "window.__wtSetMode && window.__wtSetMode(\(showingOriginal ? "false" : "true"))"
        webView.evaluateJavaScript(js, completionHandler: nil)
        statusText = showingOriginal ? "正在显示原文" : "正在显示译文"
    }

    private func apply(_ map: [String: String]) async {
        guard !map.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: map),
              let json = String(data: data, encoding: .utf8) else { return }
        do {
            let result = try await webView.evaluateJavaScript("window.__wtApply ? window.__wtApply(\(json)) : 0")
            if let count = result as? Int { translatedCount += count }
            else if let count = result as? NSNumber { translatedCount += count.intValue }
        } catch {
            // Page navigated away mid-translation; ignore.
        }
    }

    private func detectLanguage(from nodes: [NodeText]) -> String? {
        detectLanguage(fromText: nodes.prefix(40).map(\.text).joined(separator: " "))
    }

    private func detectLanguage(fromText sample: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(sample.prefix(2000)))
        guard let lang = recognizer.dominantLanguage else { return nil }
        switch lang {
        case .japanese: return "ja"
        case .english: return "en"
        case .korean: return "ko"
        case .french: return "fr"
        case .german: return "de"
        case .spanish: return "es"
        case .russian: return "ru"
        case .portuguese: return "pt"
        case .italian: return "it"
        case .arabic: return "ar"
        case .thai: return "th"
        case .vietnamese: return "vi"
        case .indonesian: return "id"
        case .ukrainian: return "uk"
        case .dutch: return "nl"
        case .turkish: return "tr"
        case .hindi: return "hi"
        case .simplifiedChinese: return "zh-Hans"
        case .traditionalChinese: return "zh-Hant"
        default: return lang.rawValue
        }
    }

    // MARK: Video subtitles
    private enum SubtitleMode { case none, cue, timeline }
    private var subtitleMode: SubtitleMode = .none
    private var lastCueHandled = ""
    private var speechTask: SFSpeechRecognitionTask?
    @Published var videoSubtitleActive = false

    private struct VideoInfo: Codable {
        let hasVideo: Bool
        let hasCaptions: Bool
        let src: String
        let duration: Double
        let pageLang: String
    }

    private struct SubtitleSegment: Codable {
        let start: Double
        let end: Double
        let text: String
    }

    func startVideoSubtitles() async {
        let info: VideoInfo?
        do {
            let result = try await webView.evaluateJavaScript(
                "JSON.stringify(window.__wtStartVideoCaptions ? window.__wtStartVideoCaptions() : {hasVideo:false,hasCaptions:false,src:'',duration:0,pageLang:''})")
            if let json = result as? String, let data = json.data(using: .utf8) {
                info = try? JSONDecoder().decode(VideoInfo.self, from: data)
            } else { info = nil }
        } catch { info = nil }

        guard let info, info.hasVideo else {
            statusText = "这一页没找到视频。先打开有视频的页面，并让视频开始播放。"
            return
        }
        videoSubtitleActive = true

        if info.hasCaptions {
            subtitleMode = .cue
            statusText = "视频字幕已开启：正在把字幕实时翻成中文"
            return
        }
        if info.src.hasPrefix("http://") || info.src.hasPrefix("https://") {
            subtitleMode = .timeline
            statusText = "视频没有字幕轨，正在提取音频做语音识别，稍等…"
            await processMediaForSubtitles(src: info.src, pageLang: info.pageLang)
            return
        }
        // blob: / DRM-protected stream, no captions: listen to the app's own
        // audio in real time (ReplayKit) and translate speech as it plays.
        subtitleMode = .cue
        statusText = "视频没有字幕，正在开启实时听译：识别声音并翻成中文…"
        await startLiveListening(useMicrophone: false)
    }

    private func handleCue(_ text: String) {
        guard subtitleMode == .cue else { return }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != lastCueHandled else { return }
        lastCueHandled = cleaned

        let source = sourceCode == "auto" ? (detectLanguage(fromText: cleaned) ?? "ja") : sourceCode
        if source == targetCode || source.hasPrefix("zh") {
            showSubtitle(cleaned)
            return
        }
        let key = "\(source)|\(targetCode)|\(cleaned)"
        if let hit = cache[key] {
            showSubtitle(hit)
            return
        }
        // Show original immediately, replace with translation when ready.
        showSubtitle(cleaned)
        enqueue(Job(
            source: source,
            target: targetCode,
            nodes: [NodeText(id: "cue", text: cleaned)],
            applyToPage: false,
            onComplete: { [weak self] map in
                guard let self, let translated = map["cue"] else { return }
                self.cache[key] = translated
                if self.lastCueHandled == cleaned {
                    self.showSubtitle(translated)
                }
            }
        ))
    }

    private func showSubtitle(_ text: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let json = String(data: data, encoding: .utf8) else { return }
        // json is ["text"]; pass element 0 to JS.
        webView.evaluateJavaScript(
            "window.__wtShowSubtitle && window.__wtShowSubtitle(\(json)[0])",
            completionHandler: nil)
    }

    // MARK: Live listening (no captions, but there is sound)
    @Published var liveListening = false
    private var liveRequest: SFSpeechAudioBufferRecognitionRequest?
    private var liveTask: SFSpeechRecognitionTask?
    private var liveRecognizer: SFSpeechRecognizer?
    private var audioEngine: AVAudioEngine?
    private var committedText = ""
    private var lastPartialText = ""
    private var lastPartialChange = Date()
    private var silenceTimer: Timer?
    private var liveSourceCode = "ja"

    /// Real-time speech-to-Chinese for videos without captions.
    /// useMicrophone=false: capture this app's own audio via ReplayKit (cleanest).
    /// useMicrophone=true: listen through the mic (speaker playback / external source).
    func startLiveListening(useMicrophone: Bool) async {
        if liveListening { stopLiveListening() }
        let auth = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard auth == .authorized else {
            statusText = "需要语音识别权限才能实时听译，请在系统设置里允许。"
            return
        }
        liveSourceCode = sourceCode == "auto" ? "ja" : sourceCode
        let localeId = Self.speechLocale(for: liveSourceCode)
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
              recognizer.isAvailable else {
            statusText = "当前语言的语音识别不可用，请在菜单里手动选择源语言。"
            return
        }
        liveRecognizer = recognizer
        subtitleMode = .cue
        videoSubtitleActive = true
        beginRecognitionSession()

        if useMicrophone {
            startMicrophoneCapture()
        } else {
            let recorder = RPScreenRecorder.shared()
            recorder.isMicrophoneEnabled = false
            recorder.startCapture(handler: { [weak self] sampleBuffer, type, _ in
                guard type == .audioApp,
                      let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }
                self?.liveRequest?.append(pcm)
            }, completionHandler: { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error {
                        self.statusText = "录屏采集声音失败（\(error.localizedDescription)），改用麦克风听译，请调大音量"
                        self.startMicrophoneCapture()
                    } else {
                        self.liveListening = true
                        self.statusText = "实时听译中：识别视频声音并翻成中文（源语言可在菜单里改）"
                    }
                }
            })
        }
        liveListening = true
        startSilenceTimer()
    }

    func stopLiveListening() {
        RPScreenRecorder.shared().stopCapture { _ in }
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil
        liveRequest?.endAudio()
        liveTask?.cancel()
        liveRequest = nil
        liveTask = nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        liveListening = false
        statusText = "实时听译已停止"
    }

    private func beginRecognitionSession() {
        guard let recognizer = liveRecognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        liveRequest = request
        committedText = ""
        lastPartialText = ""
        lastPartialChange = Date()
        liveTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.handlePartial(result.bestTranscription.formattedString,
                                       isFinal: result.isFinal)
                } else if error != nil, self.liveListening {
                    // Session ended (time limit etc.): restart to keep listening.
                    self.beginRecognitionSession()
                }
            }
        }
    }

    private func handlePartial(_ fullText: String, isFinal: Bool) {
        if fullText != lastPartialText {
            lastPartialText = fullText
            lastPartialChange = Date()
        }
        var tail = fullText
        if fullText.hasPrefix(committedText) {
            tail = String(fullText.dropFirst(committedText.count))
        }
        // Flush complete sentences as soon as punctuation appears.
        let terminators: [Character] = ["。", "！", "？", ".", "!", "?"]
        while let idx = tail.firstIndex(where: { terminators.contains($0) }) {
            let sentence = String(tail[...idx]).trimmingCharacters(in: .whitespacesAndNewlines)
            committedText += String(tail[...idx])
            tail = String(tail[tail.index(after: idx)...])
            if sentence.count >= 2 { handleCue(sentence) }
        }
        if isFinal {
            let rest = tail.trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.count >= 2 { handleCue(rest) }
            if liveListening { beginRecognitionSession() }
        } else if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Show the in-progress original; translation replaces it per sentence.
            showSubtitle(tail.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func startSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.liveListening else { return }
                var tail = self.lastPartialText
                if tail.hasPrefix(self.committedText) {
                    tail = String(tail.dropFirst(self.committedText.count))
                }
                let cleaned = tail.trimmingCharacters(in: .whitespacesAndNewlines)
                // Pause in speech: flush the sentence and restart the session
                // so the next sentence starts clean.
                if cleaned.count >= 2,
                   Date().timeIntervalSince(self.lastPartialChange) > 1.6 {
                    self.handleCue(cleaned)
                    self.liveRequest?.endAudio()
                    self.liveTask?.cancel()
                    self.beginRecognitionSession()
                }
            }
        }
    }

    private func startMicrophoneCapture() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.liveRequest?.append(buffer)
            }
            engine.prepare()
            try engine.start()
            audioEngine = engine
            liveListening = true
            statusText = "麦克风听译中：请调大视频音量，环境尽量安静"
        } catch {
            statusText = "麦克风启动失败：\(error.localizedDescription)"
            liveListening = false
        }
    }

    /// Convert a ReplayKit audio CMSampleBuffer into an AVAudioPCMBuffer.
    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
        else { return nil }
        var asbd = asbdPointer.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: format,
                                         frameCapacity: AVAudioFrameCount(frameCount))
        else { return nil }
        pcm.frameLength = AVAudioFrameCount(frameCount)

        var blockBuffer: CMBlockBuffer?
        var bufferListSize = 0
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: &blockBuffer)
        guard status == noErr, bufferListSize > 0 else { return nil }
        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPointer.deallocate() }
        let bufferListPointer = rawPointer.assumingMemoryBound(to: AudioBufferList.self)
        status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil,
            bufferListOut: bufferListPointer, bufferListSize: bufferListSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: &blockBuffer)
        guard status == noErr else { return nil }

        let sourceBuffers = UnsafeMutableAudioBufferListPointer(bufferListPointer)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for (source, destination) in zip(sourceBuffers, destinationBuffers) {
            guard let sourceData = source.mData, let destinationData = destination.mData else { continue }
            let capacity = frameCount * Int(asbd.mBytesPerFrame)
            let byteCount = min(Int(source.mDataByteSize), capacity)
            memcpy(destinationData, sourceData, byteCount)
        }
        return pcm
    }

    /// No caption track but a direct media URL: extract audio, transcribe, translate, sync.
    private func processMediaForSubtitles(src: String, pageLang: String) async {
        guard let mediaURL = URL(string: src) else {
            statusText = "视频地址无效"
            return
        }
        // Speech recognition permission.
        let auth = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard auth == .authorized else {
            statusText = "需要语音识别权限才能给无字幕视频生成字幕，请在系统设置里允许。"
            return
        }

        let source = sourceCode == "auto"
            ? (pageLang.isEmpty ? "ja" : String(pageLang.prefix(2)))
            : sourceCode
        let localeId = Self.speechLocale(for: source)
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
              recognizer.isAvailable else {
            statusText = "当前语言的语音识别不可用，请在菜单里手动选择源语言。"
            return
        }

        do {
            statusText = "正在提取视频音频…"
            let audioURL = try await extractAudio(from: mediaURL)
            statusText = "正在识别语音（\(localeId)）…长视频需要一些时间"
            let segments = try await transcribe(audioURL: audioURL, recognizer: recognizer)
            guard !segments.isEmpty else {
                statusText = "没识别出语音，可能是视频没有人声或音频受保护。"
                return
            }
            statusText = "识别到 \(segments.count) 句，正在翻译…"
            let nodes = segments.enumerated().map { NodeText(id: String($0.offset), text: $0.element.text) }
            enqueue(Job(
                source: source,
                target: targetCode,
                nodes: nodes,
                applyToPage: false,
                onComplete: { [weak self] map in
                    guard let self else { return }
                    let translated = segments.enumerated().map { index, seg in
                        SubtitleSegment(start: seg.start, end: seg.end,
                                        text: map[String(index)] ?? seg.text)
                    }
                    await self.injectTimeline(translated)
                    self.statusText = "中文字幕已生成，共 \(translated.count) 句，播放时自动同步"
                }
            ))
        } catch {
            statusText = "生成字幕失败：\(error.localizedDescription)。受 DRM 保护的视频无法提取音频，可改用播放器 CC 字幕。"
        }
    }

    private func injectTimeline(_ segments: [SubtitleSegment]) async {
        guard let data = try? JSONEncoder().encode(segments),
              let json = String(data: data, encoding: .utf8) else { return }
        _ = try? await webView.evaluateJavaScript(
            "window.__wtSetSubtitleTimeline && window.__wtSetSubtitleTimeline(\(json))")
    }

    private func extractAudio(from mediaURL: URL) async throws -> URL {
        var headers: [String: String] = [:]
        if let pageURL = webView.url {
            headers["Referer"] = pageURL.absoluteString
            let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            let relevant = cookies.filter { cookie in
                guard let host = mediaURL.host else { return false }
                return host.hasSuffix(cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            }
            if !relevant.isEmpty {
                headers["Cookie"] = relevant.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            }
        }
        let asset = AVURLAsset(url: mediaURL,
                               options: [AVURLAssetHTTPHeaderFieldsKey: headers])
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else {
            throw NSError(domain: "WebTranslate", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "视频里没有可提取的音轨"])
        }
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "WebTranslate", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建音频导出"])
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("wt-audio-\(UUID().uuidString).m4a")
        try await session.export(to: output, as: .m4a)
        return output
    }

    private func transcribe(audioURL: URL, recognizer: SFSpeechRecognizer) async throws -> [SubtitleSegment] {
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        let transcription: SFTranscription = try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            speechTask = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    if !resumed { resumed = true; continuation.resume(throwing: error) }
                    return
                }
                if let result, result.isFinal {
                    if !resumed { resumed = true; continuation.resume(returning: result.bestTranscription) }
                }
            }
        }
        // Group word segments into sentences by pause / length.
        var segments: [SubtitleSegment] = []
        var currentText = ""
        var currentStart: Double = 0
        var lastEnd: Double = 0
        for segment in transcription.segments {
            if currentText.isEmpty { currentStart = segment.timestamp }
            let gap = segment.timestamp - lastEnd
            if !currentText.isEmpty && (gap > 0.9 || currentText.count > 42) {
                segments.append(SubtitleSegment(start: currentStart, end: lastEnd, text: currentText))
                currentText = ""
                currentStart = segment.timestamp
            }
            currentText += segment.substring
            lastEnd = segment.timestamp + segment.duration
        }
        if !currentText.isEmpty {
            segments.append(SubtitleSegment(start: currentStart, end: lastEnd, text: currentText))
        }
        return segments
    }

    private static func speechLocale(for code: String) -> String {
        switch code {
        case "ja": return "ja-JP"
        case "en": return "en-US"
        case "ko": return "ko-KR"
        case "fr": return "fr-FR"
        case "de": return "de-DE"
        case "es": return "es-ES"
        case "ru": return "ru-RU"
        case "pt": return "pt-BR"
        case "it": return "it-IT"
        case "ar": return "ar-SA"
        case "th": return "th-TH"
        case "vi": return "vi-VN"
        case "id": return "id-ID"
        case "uk": return "uk-UA"
        case "nl": return "nl-NL"
        case "tr": return "tr-TR"
        case "hi": return "hi-IN"
        case "zh-Hant": return "zh-TW"
        case "zh-Hans": return "zh-CN"
        default: return code
        }
    }

    private static func decodeNodes(_ result: Any?) -> [NodeText] {
        guard let json = result as? String,
              let data = json.data(using: .utf8),
              let nodes = try? JSONDecoder().decode([NodeText].self, from: data) else { return [] }
        return nodes
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
