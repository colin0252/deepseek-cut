import SwiftUI
import PhotosUI
import AVFoundation
import Photos
import Speech
import UIKit
import QuartzCore

// MARK: - 错误
struct VErr: LocalizedError {
    let msg: String
    init(_ m: String) { msg = m }
    var errorDescription: String? { msg }
}

// MARK: - 剪辑计划协议
// 支持：拼接 concat / 裁剪 trim / 变速 speed / 分辨率 resize / 静音 mute / 字幕 subtitle
struct ConcatClip: Codable {
    let source: Int
    let start: Double?
    let end: Double?
}

struct EditAction: Codable {
    let op: String
    var start: Double?
    var end: Double?
    var rate: Double?
    var longEdge: Int?
    var clips: [ConcatClip]?
}

struct EditPlan: Codable {
    let actions: [EditAction]
}

// MARK: - 聊天接口（OpenAI 兼容）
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
    struct Choice: Decodable { let message: ChatMessage }
    let choices: [Choice]
}

enum LLM {
    /// 地址拼接：没写 http 补 https，没写 /v1 自动补，已带 /v1 或 /chat/completions 可识别。
    static func endpoint(_ base: String) -> URL? {
        var s = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/chat/completions") { return URL(string: s) }
        if s.hasSuffix("/v1") { return URL(string: s + "/chat/completions") }
        return URL(string: s + "/v1/chat/completions")
    }

    static func makePlan(base: String, key: String, model: String,
                         instruction: String, duration: Double, count: Int) async throws -> EditPlan {
        guard !key.isEmpty else { throw VErr("还没填 API Key") }
        guard let url = endpoint(base) else { throw VErr("接口地址无效") }

        let system = """
        你是视频剪辑指令解析器。用户说一句需求，你只输出一个 JSON，不要任何解释、不要代码块标记。
        可用操作 op：
        - {"op":"concat","clips":[{"source":素材序号,"start":秒,"end":秒}, ...]}
          按顺序拼接多段素材。source 从 0 开始；start/end 单位秒，可省略表示整段。
          仅在需要自定义拼接顺序/片段时才用；不写 concat 则默认按所选顺序整段拼接。
        - {"op":"trim","start":秒,"end":秒}  在【拼接后的总时间轴】上保留该区间
        - {"op":"speed","rate":0.25到4}  变速
        - {"op":"resize","longEdge":480或540或720或1080}  改输出长边分辨率
        - {"op":"mute"}  静音
        - {"op":"subtitle"}  自动加字幕（本机语音识别，无需额外接口）
        输出格式固定为：{"actions":[{...}]}
        当前共 \(count) 段素材，拼接后总时长约 \(String(format: "%.2f", duration)) 秒。
        如果用户没说裁剪，就不要加 trim。如果用户要求加字幕/自动字幕/识别语音，就加 {"op":"subtitle"}。
        只保留用户明确要求的操作。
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

// MARK: - 本地语音识别（SFSpeechRecognizer，带时间戳，无需额外 API）
struct SubtitleLine {
    let text: String
    let start: Double
    let end: Double
}

enum Subtitler {
    static func requestAuth() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { s in c.resume(returning: s) }
        }
    }

    /// 对一段音频做本地识别，返回按条聚合好的字幕（每条带起止秒）。
    static func recognize(audioURL: URL) async throws -> [SubtitleLine] {
        let status = await requestAuth()
        guard status == .authorized else {
            throw VErr("没有语音识别权限，请在 设置 > 隐私 > 语音识别 里允许")
        }
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer()
        guard let recognizer = recognizer else { throw VErr("语音识别不可用") }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let raw: [(String, Double, Double)] = try await withCheckedThrowingContinuation {
            (c: CheckedContinuation<[(String, Double, Double)], Error>) in
            var finished = false
            recognizer.recognitionTask(with: request) { result, error in
                if let error = error {
                    if !finished { finished = true; c.resume(throwing: error) }
                    return
                }
                guard let result = result, result.isFinal else { return }
                var segs: [(String, Double, Double)] = []
                for seg in result.bestTranscription.segments {
                    let t = seg.substring.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty {
                        segs.append((t, seg.timestamp, seg.duration))
                    }
                }
                if !finished { finished = true; c.resume(returning: segs) }
            }
        }
        return group(raw)
    }

    /// 把逐字/逐词的 segments 聚合成一条条字幕（约 16 字或 3 秒一条）。
    static func group(_ segs: [(String, Double, Double)]) -> [SubtitleLine] {
        var lines: [SubtitleLine] = []
        var buf = ""
        var start = 0.0
        var end = 0.0
        for (text, ts, dur) in segs {
            if buf.isEmpty { start = ts }
            buf += text
            end = ts + dur
            if buf.count >= 16 || (end - start) >= 3.0 {
                lines.append(SubtitleLine(text: buf, start: start, end: end))
                buf = ""
            }
        }
        if !buf.isEmpty {
            lines.append(SubtitleLine(text: buf, start: start, end: end))
        }
        return lines
    }
}

// MARK: - 剪辑引擎（AVFoundation + CoreAnimation，无需 ffmpeg）
enum VideoEngine {

    struct Segment {
        let url: URL
        let start: Double   // 相对该素材的起点（秒）
        let end: Double     // 相对该素材的终点（秒）
    }

    private struct Placed {
        let start: CMTime
        let dur: CMTime
        let natural: CGSize
        let transform: CGAffineTransform
    }

    /// 根据 concat 或默认顺序，得到「拼接后」片段列表。
    static func segments(sources: [URL], durations: [Double], plan: EditPlan) -> [Segment] {
        let concat = plan.actions.first(where: { $0.op == "concat" })?.clips
        var raw: [(Int, Double?, Double?)] = []
        if let c = concat, !c.isEmpty {
            for x in c { raw.append((x.source, x.start, x.end)) }
        } else {
            for i in sources.indices { raw.append((i, nil, nil)) }
        }
        var out: [Segment] = []
        for (idx, st, en) in raw {
            guard idx >= 0, idx < sources.count else { continue }
            let total = durations[idx]
            let a = max(0, st ?? 0)
            let b = min(total, en ?? total)
            if b - a > 0.01 { out.append(Segment(url: sources[idx], start: a, end: b)) }
        }
        return out
    }

    /// 在「拼接后的总时间轴」上保留 [start, end]，换算回各素材区间。
    static func applyTrim(_ segs: [Segment], start: Double?, end: Double?) -> [Segment] {
        let ts = max(0, start ?? 0)
        let te = end ?? Double.greatestFiniteMagnitude
        var out: [Segment] = []
        var cursor = 0.0
        for s in segs {
            let len = s.end - s.start
            let segStart = cursor
            let segEnd = cursor + len
            let ist = max(segStart, ts)
            let ien = min(segEnd, te)
            if ien - ist > 0.01 {
                let a = s.start + (ist - segStart)
                let b = s.start + (ien - segStart)
                out.append(Segment(url: s.url, start: a, end: b))
            }
            cursor = segEnd
        }
        return out
    }

    static func orientedSize(natural: CGSize, transform: CGAffineTransform) -> CGSize {
        let r = CGRect(origin: .zero, size: natural).applying(transform)
        return CGSize(width: abs(r.width), height: abs(r.height))
    }

    /// 输出尺寸：给了 longEdge 就按长边缩放；没给则保持原分辨率。
    static func renderSize(longEdge: Int?, source: CGSize) -> CGSize {
        func even(_ v: CGFloat) -> CGFloat {
            let r = max(2, v.rounded())
            return r.truncatingRemainder(dividingBy: 2) == 0 ? r : r + 1
        }
        guard source.width > 0, source.height > 0 else {
            return CGSize(width: 720, height: 1280)
        }
        let srcLong = max(source.width, source.height)
        let long: CGFloat = longEdge.map { CGFloat($0) } ?? srcLong
        if source.width >= source.height {
            return CGSize(width: even(long), height: even(long * source.height / source.width))
        } else {
            return CGSize(width: even(long * source.width / source.height), height: even(long))
        }
    }

    /// 等比缩放 + 居中（黑边补全），并应用原视频方向。
    static func fitTransform(natural: CGSize, transform: CGAffineTransform, render: CGSize) -> CGAffineTransform {
        let rect = CGRect(origin: .zero, size: natural).applying(transform)
        let osize = CGSize(width: abs(rect.width), height: abs(rect.height))
        guard osize.width > 0, osize.height > 0 else { return transform }
        let scale = min(render.width / osize.width, render.height / osize.height)
        var t = transform
        t = t.concatenating(CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y))
        t = t.concatenating(CGAffineTransform(scaleX: scale, y: scale))
        let ox = (render.width - osize.width * scale) / 2
        let oy = (render.height - osize.height * scale) / 2
        t = t.concatenating(CGAffineTransform(translationX: ox, y: oy))
        return t
    }

    /// 为识别单独导出一段「纯音频」，时间轴与最终视频一致（含变速），保证字幕对齐。
    static func exportAudio(segs: [Segment], rate: Double) async throws -> URL? {
        let comp = AVMutableComposition()
        guard let aTrack = comp.addMutableTrack(withMediaType: .audio,
                                                preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return nil
        }
        var cursor = CMTime.zero
        var anyAudio = false
        for seg in segs {
            let asset = AVURLAsset(url: seg.url)
            let range = CMTimeRange(
                start: CMTime(seconds: seg.start, preferredTimescale: 600),
                duration: CMTime(seconds: seg.end - seg.start, preferredTimescale: 600)
            )
            if let a = try await asset.loadTracks(withMediaType: .audio).first {
                try aTrack.insertTimeRange(range, of: a, at: cursor)
                anyAudio = true
            } else {
                // 没音轨的片段也要占位，保持时间轴对齐
                aTrack.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: range.duration))
            }
            cursor = cursor + range.duration
        }
        guard anyAudio else { return nil }
        if abs(rate - 1.0) > 0.001 {
            let newDur = CMTime(seconds: CMTimeGetSeconds(comp.duration) / rate, preferredTimescale: 600)
            aTrack.scaleTimeRange(CMTimeRange(start: .zero, duration: comp.duration), toDuration: newDur)
        }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-\(UUID().uuidString).m4a")
        try? FileManager.default.removeItem(at: out)
        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetAppleM4A) else {
            return nil
        }
        session.outputURL = out
        session.outputFileType = .m4a
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                if session.status == .completed {
                    c.resume()
                } else {
                    c.resume(throwing: VErr(session.error?.localizedDescription ?? "音频导出失败"))
                }
            }
        }
        return out
    }

    /// 生成带字幕的 CoreAnimation 工具层（字幕烧进视频）。
    static func makeAnimationTool(subs: [SubtitleLine], render: CGSize) -> AVVideoCompositionCoreAnimationTool {
        let parent = CALayer()
        parent.frame = CGRect(origin: .zero, size: render)
        let videoLayer = CALayer()
        videoLayer.frame = CGRect(origin: .zero, size: render)
        parent.addSublayer(videoLayer)

        for line in subs {
            let sub = subtitleLayer(line, render: render)
            parent.addSublayer(sub)
        }
        return AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: videoLayer, in: parent)
    }

    private static func subtitleLayer(_ line: SubtitleLine, render: CGSize) -> CALayer {
        let fontSize = max(18, render.height * 0.045)
        let lineH = fontSize * 1.3
        let boxH = lineH * 2 + fontSize * 0.5
        let boxW = render.width * 0.92

        let container = CALayer()
        container.frame = CGRect(x: (render.width - boxW) / 2,
                                 y: render.height * 0.06,
                                 width: boxW, height: boxH)
        container.backgroundColor = UIColor.black.withAlphaComponent(0.45).cgColor
        container.cornerRadius = fontSize * 0.35
        container.opacity = 0

        let textLayer = CATextLayer()
        textLayer.string = line.text
        textLayer.font = "PingFangSC-Semibold" as CFString
        textLayer.fontSize = fontSize
        textLayer.foregroundColor = UIColor.white.cgColor
        textLayer.alignmentMode = .center
        textLayer.contentsScale = 3
        textLayer.isWrapped = true
        textLayer.frame = CGRect(x: fontSize * 0.4, y: fontSize * 0.28,
                                 width: boxW - fontSize * 0.8, height: boxH - fontSize * 0.5)
        container.addSublayer(textLayer)

        let fade = 0.15
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0
        appear.toValue = 1
        appear.beginTime = AVCoreAnimationBeginTimeAtZero + line.start
        appear.duration = fade
        appear.fillMode = .forwards
        appear.isRemovedOnCompletion = false
        container.add(appear, forKey: "appear")

        let disappear = CABasicAnimation(keyPath: "opacity")
        disappear.fromValue = 1
        disappear.toValue = 0
        disappear.beginTime = AVCoreAnimationBeginTimeAtZero + max(line.start, line.end)
        disappear.duration = fade
        disappear.fillMode = .forwards
        disappear.isRemovedOnCompletion = false
        container.add(disappear, forKey: "disappear")

        return container
    }

    /// 拼接 → 裁剪 → 变速 → （可选）本地字幕 → 设定输出尺寸 → 导出 mp4。
    static func buildAndExport(sources: [URL], durations: [Double], plan: EditPlan,
                               wantSubtitles: Bool,
                               log: @escaping (String) -> Void,
                               progress: @escaping (Double) -> Void,
                               register: @escaping (AVAssetExportSession?) -> Void) async throws -> URL {
        let mute = plan.actions.contains(where: { $0.op == "mute" })
        let rawRate = plan.actions.first(where: { $0.op == "speed" })?.rate ?? 1.0
        let rate = min(max(rawRate, 0.25), 4.0)
        let longEdge = plan.actions.first(where: { $0.op == "resize" })?.longEdge
        if mute { log("静音") }
        if abs(rate - 1.0) > 0.001 { log("变速：\(rate)x") }
        if let le = longEdge { log("分辨率：长边 \(le)") }

        var segs = segments(sources: sources, durations: durations, plan: plan)
        let trim = plan.actions.first(where: { $0.op == "trim" })
        if let t = trim {
            segs = applyTrim(segs, start: t.start, end: t.end)
            log("裁剪：\(String(format: "%.1f", t.start ?? 0))s → \(String(format: "%.1f", t.end ?? 0))s")
        }
        guard !segs.isEmpty else { throw VErr("没有可用片段") }

        // （可选）本地字幕：先抽音频再识别，得到每条字幕的起止时间。
        var subs: [SubtitleLine] = []
        if wantSubtitles {
            log("提取音频用于字幕…")
            if let audioURL = try await exportAudio(segs: segs, rate: rate) {
                log("本地语音识别中…（无需联网）")
                do {
                    subs = try await Subtitler.recognize(audioURL: audioURL)
                    log("识别到 \(subs.count) 条字幕")
                } catch {
                    log("字幕失败：\(error.localizedDescription)")
                }
            } else {
                log("没有可用音轨，跳过字幕")
            }
        }

        // 视频合成
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video,
                                                preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VErr("无法创建视频轨")
        }
        let aTrack = mute ? nil : comp.addMutableTrack(withMediaType: .audio,
                                                       preferredTrackID: kCMPersistentTrackID_Invalid)

        var placed: [Placed] = []
        var cursor = CMTime.zero

        for seg in segs {
            let asset = AVURLAsset(url: seg.url)
            guard let v = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let range = CMTimeRange(
                start: CMTime(seconds: seg.start, preferredTimescale: 600),
                duration: CMTime(seconds: seg.end - seg.start, preferredTimescale: 600)
            )
            try vTrack.insertTimeRange(range, of: v, at: cursor)
            if let aTrack = aTrack {
                if let a = try await asset.loadTracks(withMediaType: .audio).first {
                    try aTrack.insertTimeRange(range, of: a, at: cursor)
                } else {
                    aTrack.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: range.duration))
                }
            }
            let natural = try await v.load(.naturalSize)
            let transform = try await v.load(.preferredTransform)
            placed.append(Placed(start: cursor, dur: range.duration, natural: natural, transform: transform))
            cursor = cursor + range.duration
        }
        guard let first = placed.first else { throw VErr("没有视频轨道") }

        let oriented = orientedSize(natural: first.natural, transform: first.transform)
        let render = renderSize(longEdge: longEdge, source: oriented)

        // 变速：缩放整条轨道，记录缩放因子用于换算各片段在最终时间轴上的时间。
        let originalDuration = comp.duration
        var factor = 1.0
        if abs(rate - 1.0) > 0.001 {
            factor = 1.0 / rate
            let full = CMTimeRange(start: .zero, duration: originalDuration)
            let newDur = CMTime(seconds: CMTimeGetSeconds(originalDuration) * factor, preferredTimescale: 600)
            vTrack.scaleTimeRange(full, toDuration: newDur)
            aTrack?.scaleTimeRange(full, toDuration: newDur)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = render
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        var instructions: [AVMutableVideoCompositionInstruction] = []
        for p in placed {
            let inst = AVMutableVideoCompositionInstruction()
            let st = CMTimeGetSeconds(p.start) * factor
            let dur = CMTimeGetSeconds(p.dur) * factor
            inst.timeRange = CMTimeRange(
                start: CMTime(seconds: st, preferredTimescale: 600),
                duration: CMTime(seconds: dur, preferredTimescale: 600)
            )
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: vTrack)
            layer.setTransform(fitTransform(natural: p.natural, transform: p.transform, render: render), at: .zero)
            inst.layerInstructions = [layer]
            instructions.append(inst)
        }
        videoComposition.instructions = instructions

        // 字幕烧进视频
        if !subs.isEmpty {
            videoComposition.animationTool = makeAnimationTool(subs: subs, render: render)
            log("字幕已合成")
        }

        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("out-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: out)

        guard let session = AVAssetExportSession(asset: comp,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            throw VErr("导出器创建失败")
        }
        session.outputURL = out
        session.outputFileType = .mp4
        session.videoComposition = videoComposition
        session.shouldOptimizeForNetworkUse = true
        register(session)

        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            progress(Double(session.progress))
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                timer.invalidate()
                register(nil)
                switch session.status {
                case .completed: c.resume()
                case .cancelled: c.resume(throwing: VErr("已取消"))
                default: c.resume(throwing: VErr(session.error?.localizedDescription ?? "导出失败"))
                }
            }
        }
        progress(1.0)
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

// MARK: - 视图模型
final class CutModel: ObservableObject {
    @Published var pickerItems: [PhotosPickerItem] = []
    @Published var sources: [URL] = []
    @Published var durations: [Double] = []
    @Published var instruction = "按顺序拼接，压到 720p，并自动加字幕"
    @Published var makeSubtitles = true
    @Published var logs: [String] = []
    @Published var busy = false
    @Published var progress: Double = 0
    private var currentSession: AVAssetExportSession?

    var totalDuration: Double { durations.reduce(0, +) }

    @MainActor
    func load(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { sources = []; durations = []; logs = []; return }
        busy = true
        logs = ["读取视频…"]
        var urls: [URL] = []
        var durs: [Double] = []
        for item in items {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("in-\(UUID().uuidString).mov")
                try data.write(to: url)
                let asset = AVURLAsset(url: url)
                let d = try await asset.load(.duration).seconds
                urls.append(url)
                durs.append(d)
            } catch {
                logs.append("❌ 读取失败：\(error.localizedDescription)")
            }
        }
        sources = urls
        durations = durs
        busy = false
        if urls.isEmpty {
            logs.append("没有读到视频，请重新选择")
        } else {
            logs = ["已选择 \(urls.count) 段视频，总时长 \(String(format: "%.1f", durs.reduce(0, +))) 秒"]
        }
    }

    func moveUp(_ i: Int) {
        guard i > 0, i < sources.count else { return }
        sources.swapAt(i, i - 1)
        durations.swapAt(i, i - 1)
    }

    func moveDown(_ i: Int) {
        guard i >= 0, i < sources.count - 1 else { return }
        sources.swapAt(i, i + 1)
        durations.swapAt(i, i + 1)
    }

    @MainActor
    func run(base: String, key: String, model: String) async {
        guard !sources.isEmpty else { logs = ["请先选择视频"]; return }
        busy = true
        progress = 0
        logs = ["正在让模型生成剪辑计划…"]
        do {
            let plan = try await LLM.makePlan(
                base: base, key: key, model: model,
                instruction: instruction, duration: totalDuration, count: sources.count
            )
            let desc = plan.actions.map { $0.op }.joined(separator: " + ")
            logs.append("计划：\(desc.isEmpty ? "无操作" : desc)")
            logs.append("开始处理…")
            // 计划里带 subtitle，或用户手动开了开关，都会加字幕
            let planHasSub = plan.actions.contains(where: { $0.op == "subtitle" })
            let subs = makeSubtitles || planHasSub
            let out = try await VideoEngine.buildAndExport(
                sources: sources, durations: durations, plan: plan,
                wantSubtitles: subs,
                log: { line in DispatchQueue.main.async { self.logs.append(line) } },
                progress: { p in DispatchQueue.main.async { self.progress = p } },
                register: { s in DispatchQueue.main.async { self.currentSession = s } }
            )
            try await VideoEngine.saveToPhotos(out)
            logs.append("✅ 完成，已保存到相册")
        } catch {
            logs.append("❌ \(error.localizedDescription)")
        }
        busy = false
        progress = 0
    }

    @MainActor
    func cancel() {
        currentSession?.cancelExport()
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var vm = CutModel()
    @AppStorage("baseURL") private var baseURL = "https://api.deepseek.com"
    @AppStorage("apiKey") private var apiKey = ""
    @AppStorage("model") private var model = "deepseek-chat"
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            Form {
                Section("素材（可多选，按顺序拼接）") {
                    PhotosPicker(selection: $vm.pickerItems,
                                 maxSelectionCount: 10,
                                 matching: .videos) {
                        Label(vm.sources.isEmpty ? "选择视频" : "重新选择（已选 \(vm.sources.count) 段）",
                              systemImage: "video.badge.plus")
                    }
                    ForEach(Array(vm.sources.enumerated()), id: \.offset) { i, _ in
                        HStack {
                            Text("视频 \(i + 1)")
                            Spacer()
                            Text(String(format: "%.1fs", vm.durations[i]))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Button { vm.moveUp(i) } label: { Image(systemName: "arrow.up") }
                                .buttonStyle(.borderless)
                                .disabled(i == 0)
                            Button { vm.moveDown(i) } label: { Image(systemName: "arrow.down") }
                                .buttonStyle(.borderless)
                                .disabled(i == vm.sources.count - 1)
                        }
                    }
                }

                Section("要求（用一句话说）") {
                    TextEditor(text: $vm.instruction)
                        .frame(minHeight: 80)
                    Toggle("自动加字幕（本地识别，无需联网）", isOn: $vm.makeSubtitles)
                }

                Section {
                    Button {
                        Task { await vm.run(base: baseURL, key: apiKey, model: model) }
                    } label: {
                        HStack {
                            Spacer()
                            if vm.busy {
                                ProgressView().padding(.trailing, 6)
                                Text("处理中…")
                            } else {
                                Text("开始剪辑")
                            }
                            Spacer()
                        }
                    }
                    .disabled(vm.busy || vm.sources.isEmpty || vm.instruction.isEmpty)

                    if vm.busy {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: vm.progress)
                            Button(role: .destructive) { vm.cancel() } label: { Text("停止") }
                        }
                    }
                }

                if !vm.logs.isEmpty {
                    Section("日志") {
                        ForEach(Array(vm.logs.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.footnote.monospaced())
                        }
                    }
                }

                Section("说明") {
                    Text("剪辑与字幕都在本机完成，视频不上传。只有那句文字需求会发给模型，且必须填 Chat Completions 兼容接口。首次加字幕会请求语音识别权限。")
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
            .onChange(of: vm.pickerItems) { items in
                Task { await vm.load(items) }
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
                    Text("地址会自动补 /v1/chat/completions；如果地址已带 /v1 也没关系。")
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

// MARK: - App 入口
@main
struct VideoAgentApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
