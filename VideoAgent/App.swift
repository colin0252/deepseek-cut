import SwiftUI
import PhotosUI
import AVFoundation
import Photos

// MARK: - 错误
struct VErr: LocalizedError {
    let msg: String
    init(_ m: String) { msg = m }
    var errorDescription: String? { msg }
}

// MARK: - 剪辑计划
struct EditAction: Codable {
    let op: String
    var start: Double?
    var end: Double?
    var rate: Double?
    var longEdge: Int?
}

struct EditPlan: Codable {
    let actions: [EditAction]
}

// MARK: - 聊天接口
struct ChatMessage: Codable {
    let role: String
    let content: String
}

struct ChatBody: Encodable {
    let model: String
    let messages: [ChatMessage]
    let temperature: Double
    let stream: Bool
}

struct ChatResp: Decodable {
    struct Choice: Decodable {
        let message: ChatMessage
    }
    let choices: [Choice]
}

enum LLM {
    static func endpoint(_ base: String) -> URL? {
        var s = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if s.isEmpty { return nil }
        if s.hasSuffix("/chat/completions") { return URL(string: s) }
        if s.hasSuffix("/v1") { return URL(string: s + "/chat/completions") }
        return URL(string: s + "/v1/chat/completions")
    }

    static func makePlan(base: String, key: String, model: String,
                         instruction: String, duration: Double) async throws -> EditPlan {
        guard !key.isEmpty else { throw VErr("还没填 API Key") }
        guard let url = endpoint(base) else { throw VErr("接口地址无效") }

        let system = """
        你是视频剪辑指令解析器。用户说一句需求，你只输出一个 JSON，不要任何解释、不要代码块标记。
        可用操作 op：
        - {"op":"trim","start":秒,"end":秒}  裁剪时间段
        - {"op":"speed","rate":0.25到4}  变速
        - {"op":"resize","longEdge":480或540或720或1080}  改分辨率
        - {"op":"mute"}  静音
        输出格式固定为：{"actions":[{...}]}
        视频总时长：\(String(format: "%.2f", duration)) 秒。
        如果用户没说裁剪，就不要加 trim。只保留用户明确要求的操作。
        """

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let body = ChatBody(
            model: model,
            messages: [
                ChatMessage(role: "system", content: system),
                ChatMessage(role: "user", content: instruction)
            ],
            temperature: 0.1,
            stream: false
        )
        req.httpBody = try JSONEncoder().encode(body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw VErr("接口返回 \(code)：\(text.prefix(160))")
        }
        let r = try JSONDecoder().decode(ChatResp.self, from: data)
        guard let content = r.choices.first?.message.content else {
            throw VErr("模型没有返回内容")
        }
        return try parse(content)
    }

    static func parse(_ raw: String) throws -> EditPlan {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let firstNewline = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNewline)...])
            }
            if let r = s.range(of: "```", options: .backwards) {
                s = String(s[..<r.lowerBound])
            }
        }
        guard let l = s.firstIndex(of: "{"), let r = s.lastIndex(of: "}") else {
            throw VErr("模型没给出 JSON：\(raw.prefix(120))")
        }
        let json = String(s[l...r])
        do {
            return try JSONDecoder().decode(EditPlan.self, from: Data(json.utf8))
        } catch {
            throw VErr("JSON 解析失败：\(json.prefix(160))")
        }
    }
}

// MARK: - 剪辑引擎（AVFoundation，无需 ffmpeg）
enum VideoEngine {
    static func preset(for longEdge: Int?) -> String {
        switch longEdge ?? 0 {
        case 480: return AVAssetExportPreset640x480
        case 540: return AVAssetExportPreset960x540
        case 720: return AVAssetExportPreset1280x720
        case 1080: return AVAssetExportPreset1920x1080
        default: return AVAssetExportPresetHighestQuality
        }
    }

    static func process(src: URL, plan: EditPlan,
                        log: @escaping (String) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: src)
        let duration = try await asset.load(.duration).seconds
        guard duration > 0 else { throw VErr("视频读取失败") }

        var start = 0.0
        var end = duration
        var speed = 1.0
        var muted = false
        var preset = AVAssetExportPresetHighestQuality

        for a in plan.actions {
            switch a.op {
            case "trim":
                start = max(0, min(a.start ?? 0, duration))
                end = max(start, min(a.end ?? duration, duration))
                log("裁剪：\(String(format: "%.1f", start))s → \(String(format: "%.1f", end))s")
            case "speed":
                speed = min(4, max(0.25, a.rate ?? 1))
                log("变速：\(speed)x")
            case "resize":
                preset = preset(for: a.longEdge)
                log("分辨率：长边 \(a.longEdge ?? 0)")
            case "mute":
                muted = true
                log("静音")
            default:
                log("忽略未知操作：\(a.op)")
            }
        }
        guard end - start > 0.1 else { throw VErr("裁剪区间太短") }

        let comp = AVMutableComposition()
        let range = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            end: CMTime(seconds: end, preferredTimescale: 600)
        )

        if let v = try await asset.loadTracks(withMediaType: .video).first,
           let cv = comp.addMutableTrack(withMediaType: .video,
                                         preferredTrackID: kCMPersistentTrackID_Invalid) {
            try cv.insertTimeRange(range, of: v, at: .zero)
        } else {
            throw VErr("没有视频轨道")
        }

        if !muted,
           let a = try await asset.loadTracks(withMediaType: .audio).first,
           let ca = comp.addMutableTrack(withMediaType: .audio,
                                         preferredTrackID: kCMPersistentTrackID_Invalid) {
            try ca.insertTimeRange(range, of: a, at: .zero)
        }

        if speed != 1 {
            let newDur = CMTime(seconds: (end - start) / speed, preferredTimescale: 600)
            comp.scaleTimeRange(CMTimeRange(start: .zero, duration: comp.duration),
                                toDuration: newDur)
        }

        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("out-\(Int(Date().timeIntervalSince1970)).mp4")

        guard let session = AVAssetExportSession(asset: comp, presetName: preset) else {
            throw VErr("导出器创建失败")
        }
        session.outputURL = out
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { c.resume() }
        }
        if session.status != .completed {
            throw VErr(session.error?.localizedDescription ?? "导出失败")
        }
        return out
    }

    static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw VErr("没有相册写入权限")
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, err in
                if ok {
                    c.resume()
                } else {
                    c.resume(throwing: err ?? VErr("保存到相册失败"))
                }
            }
        }
    }
}

// MARK: - 主界面
struct ContentView: View {
    @AppStorage("baseURL") private var baseURL = "https://api.deepseek.com"
    @AppStorage("apiKey") private var apiKey = ""
    @AppStorage("model") private var model = "deepseek-chat"

    @State private var pickerItem: PhotosPickerItem?
    @State private var sourceURL: URL?
    @State private var duration: Double = 0
    @State private var instruction = "帮我把开头 3 秒去掉，压到 720p"
    @State private var logs: [String] = []
    @State private var busy = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            Form {
                Section("素材") {
                    PhotosPicker(selection: $pickerItem, matching: .videos) {
                        Label(sourceURL == nil ? "选择视频" : "重新选择", systemImage: "video.badge.plus")
                    }
                    if sourceURL != nil {
                        Text("时长 \(String(format: "%.1f", duration)) 秒")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("要求（用一句话说）") {
                    TextEditor(text: $instruction)
                        .frame(minHeight: 80)
                }

                Section {
                    Button {
                        Task { await run() }
                    } label: {
                        HStack {
                            Spacer()
                            if busy {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("处理中…")
                            } else {
                                Text("开始剪辑")
                            }
                            Spacer()
                        }
                    }
                    .disabled(busy || sourceURL == nil || instruction.isEmpty)
                }

                if !logs.isEmpty {
                    Section("日志") {
                        ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.footnote.monospaced())
                        }
                    }
                }

                Section("说明") {
                    Text("剪辑在本机用 AVFoundation 完成，视频不上传。只有你那句文字需求会发给模型，而且必须填 Chat Completions 兼容接口。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("剪辑助手")
            .toolbar {
                Button("设置") { showSettings = true }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(baseURL: $baseURL, apiKey: $apiKey, model: $model)
            }
            .onChange(of: pickerItem) { item in
                Task { await load(item) }
            }
        }
    }

    private func load(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw VErr("读取不到视频数据")
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("in-\(UUID().uuidString).mov")
            try data.write(to: url)
            let asset = AVURLAsset(url: url)
            let d = try await asset.load(.duration).seconds
            await MainActor.run {
                sourceURL = url
                duration = d
                logs = ["已加载视频，时长 \(String(format: "%.1f", d)) 秒"]
            }
        } catch {
            await MainActor.run { logs = ["❌ \(error.localizedDescription)"] }
        }
    }

    private func run() async {
        guard let src = sourceURL else { return }
        await MainActor.run {
            busy = true
            logs = ["正在让模型生成剪辑计划…"]
        }
        do {
            let plan = try await LLM.makePlan(
                base: baseURL, key: apiKey, model: model,
                instruction: instruction, duration: duration
            )
            await MainActor.run {
                let desc = plan.actions.map { $0.op }.joined(separator: " + ")
                logs.append("计划：\(desc.isEmpty ? "无操作" : desc)")
                logs.append("开始渲染…")
            }
            let out = try await VideoEngine.process(src: src, plan: plan) { line in
                Task { @MainActor in logs.append(line) }
            }
            try await VideoEngine.saveToPhotos(out)
            await MainActor.run {
                logs.append("✅ 完成，已保存到相册")
                busy = false
            }
        } catch {
            await MainActor.run {
                logs.append("❌ \(error.localizedDescription)")
                busy = false
            }
        }
    }
}

// MARK: - 设置
struct SettingsView: View {
    @Binding var baseURL: String
    @Binding var apiKey: String
    @Binding var model: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("接口") {
                    TextField("Base URL", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("API Key", text: $apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("模型名", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("常用配置") {
                    Button("DeepSeek") {
                        baseURL = "https://api.deepseek.com"
                        model = "deepseek-chat"
                    }
                    Button("国家超算互联网（OpenAI 兼容）") {
                        baseURL = "https://api.scnet.cn/api/llm/v1"
                        model = "DeepSeek-V3"
                    }
                    Button("硅基流动") {
                        baseURL = "https://api.siliconflow.cn"
                        model = "deepseek-ai/DeepSeek-V3"
                    }
                }
                Section {
                    Text("地址会自动补 /v1/chat/completions；如果你的地址已经带 /v1 也没关系。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar {
                Button("完成") { dismiss() }
            }
        }
    }
}

@main
struct VideoAgentApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
