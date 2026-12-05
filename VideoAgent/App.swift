import SwiftUI
import PhotosUI
import AVFoundation
import AVKit
import Photos
import Speech
import UIKit
import AudioToolbox
import CoreImage
import QuartzCore
import UniformTypeIdentifiers

// MARK: - 错误
struct VErr: LocalizedError {
    let msg: String
    init(_ m: String) { msg = m }
    var errorDescription: String? { msg }
}

// MARK: - 结构化剪辑配置 EditConfig（模型只输出这个 JSON）
struct ClipRef: Codable {
    var source: Int
    var inPoint: Double?
    var outPoint: Double?
    enum CodingKeys: String, CodingKey { case source, inPoint = "in", outPoint = "out" }
}

struct FilterConfig: Codable {
    var name: String?
    var intensity: Double?
}

struct SubtitleStyle: Codable {
    var fontSizeRatio: Double?
    var colorHex: String?
    var strokeHex: String?
    var strokeWidth: Double?
    var position: String?
    var maxCharsPerLine: Int?
    var animation: String?
}

struct SubtitleConfig: Codable {
    var enabled: Bool?
    var refine: Bool?
    var style: SubtitleStyle?
}

struct BGMConfig: Codable {
    var name: String?
    var volume: Double?
    var duckOriginal: Bool?
}

struct TransitionRef: Codable {
    var at: Double?
    var type: String?
    var dur: Double?
}

struct EditConfig: Codable {
    var version: Int?
    var aspect: String?
    var outputDuration: Double?
    var beatSync: Bool?
    var speed: Double?
    var filter: FilterConfig?
    var subtitles: SubtitleConfig?
    var bgm: BGMConfig?
    var clips: [ClipRef]?
    var transitions: [TransitionRef]?
    var template: String?

    static func empty() -> EditConfig {
        EditConfig(version: 1, aspect: "9:16", outputDuration: nil, beatSync: false,
                   speed: 1.0, filter: FilterConfig(name: "none", intensity: 0.6),
                   subtitles: SubtitleConfig(enabled: true, refine: true, style: nil),
                   bgm: nil, clips: [], transitions: [], template: nil)
    }

    func pretty() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? enc.encode(self), let s = String(data: d, encoding: .utf8) { return s }
        return "{}"
    }
}

// MARK: - 模板库
struct TemplatePreset {
    let id: String
    let name: String
    let beatSync: Bool
    let speed: Double
    let filter: String
    let filterIntensity: Double
    let fontSizeRatio: Double
    let colorHex: String
    let strokeHex: String
    let animation: String

    static let all: [TemplatePreset] = [
        TemplatePreset(id: "douyin-fast", name: "抖音快剪卡点", beatSync: true, speed: 1.0,
                       filter: "vivid", filterIntensity: 0.7, fontSizeRatio: 0.052,
                       colorHex: "#FFFFFF", strokeHex: "#000000", animation: "pop"),
        TemplatePreset(id: "warm-film", name: "胶片暖调", beatSync: false, speed: 1.0,
                       filter: "warm", filterIntensity: 0.6, fontSizeRatio: 0.045,
                       colorHex: "#FFF4D6", strokeHex: "#3A2A10", animation: "fade"),
        TemplatePreset(id: "white-sub", name: "纯字幕白底", beatSync: false, speed: 1.0,
                       filter: "none", filterIntensity: 0.0, fontSizeRatio: 0.058,
                       colorHex: "#111111", strokeHex: "#FFFFFF", animation: "fade"),
        TemplatePreset(id: "vlog-cool", name: "Vlog 冷调", beatSync: false, speed: 1.05,
                       filter: "cool", filterIntensity: 0.5, fontSizeRatio: 0.042,
                       colorHex: "#EAF3FF", strokeHex: "#0A1B2A", animation: "fade"),
        TemplatePreset(id: "retro", name: "复古颗粒", beatSync: true, speed: 1.0,
                       filter: "mono", filterIntensity: 0.8, fontSizeRatio: 0.05,
                       colorHex: "#F5E6C8", strokeHex: "#221A0F", animation: "pop")
    ]
}

// MARK: - 云端 LLM：文字需求 → EditConfig
struct ChatMessage: Codable { let role: String; let content: String }
struct ChatBody: Encodable { let model: String; let messages: [ChatMessage]; let temperature: Double; let stream: Bool }
struct ChatResp: Decodable {
    struct Choice: Decodable { let message: ChatMessage }
    let choices: [Choice]
}

enum LLM {
    static func endpoint(_ base: String) -> URL? {
        var s = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/chat/completions") { return URL(string: s) }
        if s.hasSuffix("/v1") { return URL(string: s + "/chat/completions") }
        return URL(string: s + "/v1/chat/completions")
    }

    static func systemPrompt(count: Int, duration: Double) -> String {
        """
        你是短视频剪辑配置生成器。用户说一句需求，你只输出一个 JSON 对象（不要解释、不要 markdown 代码块）。
        JSON 结构（字段都可选，缺省自动补）：
        {
          "aspect":"9:16",
          "outputDuration": 目标总秒数,
          "beatSync": true/false（是否卡点切镜头）,
          "speed": 倍速 0.25~4,
          "filter": {"name":"none|warm|cool|vivid|mono|cinematic","intensity":0~1},
          "subtitles": {"enabled":true/false,"refine":true/false,
                        "style":{"fontSizeRatio":0.05,"colorHex":"#FFFFFF","strokeHex":"#000000","strokeWidth":4,"position":"bottom","maxCharsPerLine":14,"animation":"pop|fade"}},
          "bgm": {"name":"曲名","volume":0.35,"duckOriginal":true},
          "clips":[{"source":素材序号,"in":入点秒,"out":出点秒}],
          "template":"模板id或空"
        }
        当前共 \(count) 段素材，总时长约 \(String(format: "%.1f", duration)) 秒，目标是竖屏短视频。
        只输出用户明确或合理推断的字段；没提到的不要瞎加。只输出 JSON 本身。
        """
    }

    static func makeConfig(base: String, key: String, model: String,
                           instruction: String, count: Int, duration: Double) async throws -> EditConfig {
        guard !key.isEmpty else { throw VErr("还没填 API Key") }
        guard let url = endpoint(base) else { throw VErr("接口地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let body = ChatBody(model: model, messages: [
            ChatMessage(role: "system", content: systemPrompt(count: count, duration: duration)),
            ChatMessage(role: "user", content: instruction)
        ], temperature: 0.1, stream: false)
        req.httpBody = try JSONEncoder().encode(body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let t = String(data: data, encoding: .utf8) ?? ""
            throw VErr("接口返回 \(code)：\(t.prefix(160))")
        }
        let r = try JSONDecoder().decode(ChatResp.self, from: data)
        guard let content = r.choices.first?.message.content else { throw VErr("模型没有返回内容") }
        return try parse(content)
    }

    static func parse(_ raw: String) throws -> EditConfig {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let nl = s.firstIndex(of: "\n") { s = String(s[s.index(after: nl)...]) }
            if let r = s.range(of: "```", options: .backwards) { s = String(s[..<r.lowerBound]) }
        }
        guard let l = s.firstIndex(of: "{"), let r = s.lastIndex(of: "}") else {
            throw VErr("模型没给出 JSON：\(raw.prefix(120))")
        }
        let json = String(s[l...r])
        do {
            return try JSONDecoder().decode(EditConfig.self, from: Data(json.utf8))
        } catch {
            throw VErr("JSON 解析失败：\(json.prefix(160))")
        }
    }
}

// MARK: - 本地规则解析（离线兜底）
enum LocalPlanner {
    static func makeConfig(_ text: String, count: Int, duration: Double) -> EditConfig {
        var c = EditConfig.empty()
        let t = text
        func has(_ ks: [String]) -> Bool { ks.contains { t.contains($0) } }

        c.beatSync = has(["卡点", "踩点", "beat", "节奏"])
        c.subtitles = SubtitleConfig(enabled: has(["字幕", "文字", "标题"]), refine: true,
                                     style: SubtitleStyle(fontSizeRatio: nil, colorHex: nil, strokeHex: nil,
                                                          strokeWidth: nil, position: "bottom",
                                                          maxCharsPerLine: nil, animation: "fade"))

        if has(["2倍", "两倍", "加快"]) { c.speed = 2.0 }
        else if has(["0.5", "慢放", "慢动作"]) { c.speed = 0.5 }
        else if has(["1.5"]) { c.speed = 1.5 }

        var filter = "none"
        if has(["暖", "复古胶片"]) { filter = "warm" }
        else if has(["冷", "蓝调"]) { filter = "cool" }
        else if has(["鲜艳", "饱和", "vivid"]) { filter = "vivid" }
        else if has(["黑白", "单色"]) { filter = "mono" }
        else if has(["电影", "cinematic"]) { filter = "cinematic" }
        c.filter = FilterConfig(name: filter, intensity: 0.6)

        if let r = t.range(of: "([0-9]+)\\s*(秒|s)", options: .regularExpression) {
            let num = t[r].filter { $0.isNumber }
            if let v = Double(num) { c.outputDuration = v }
        }
        c.clips = (0..<count).map { ClipRef(source: $0, inPoint: nil, outPoint: nil) }
        return c
    }
}

// MARK: - 音频节拍检测（纯算法）
enum BeatDetector {
    static func readPCM(_ url: URL) throws -> (samples: [Float], sampleRate: Double) {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else { return ([], 44100) }
        var sr: Double = 44100
        if let desc = track.formatDescriptions.first as? CMAudioFormatDescription,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
            if asbd.mSampleRate > 0 { sr = asbd.mSampleRate }
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(out)
        _ = reader.startReading()
        var samples: [Float] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            var len = 0
            var ptr: UnsafeMutablePointer<Int8>? = nil
            CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
            if let p = ptr {
                let count = len / MemoryLayout<Float>.size
                p.withMemoryRebound(to: Float.self, capacity: count) { fp in
                    for i in 0..<count { samples.append(fp[i]) }
                }
            }
        }
        return (samples, sr)
    }

    static func beats(from url: URL) -> [Double] {
        guard let (samples, sr) = try? readPCM(url), samples.count > sr / 2, sr > 0 else { return [] }
        let hop = max(256, Int(sr / 100))
        var energy: [Double] = []
        var i = 0
        while i + hop <= samples.count {
            var sum = 0.0
            for j in 0..<hop { let v = Double(samples[i + j]); sum += v * v }
            energy.append((sum / Double(hop)).squareRoot())
            i += hop
        }
        guard energy.count > 8 else { return [] }
        var onset = [Double](repeating: 0, count: energy.count)
        for k in 1..<energy.count { onset[k] = max(0, energy[k] - energy[k - 1]) }
        let fps = sr / Double(hop)
        let minLag = Int(fps * 60.0 / 180.0)
        let maxLag = Int(fps * 60.0 / 60.0)
        var bestLag = minLag
        var best = -1.0
        if maxLag > minLag && onset.count > maxLag {
            for lag in minLag...maxLag {
                var s = 0.0
                var k = 0
                while k + lag < onset.count { s += onset[k] * onset[k + lag]; k += 1 }
                if s > best { best = s; bestLag = lag }
            }
        }
        let period = Double(bestLag) / fps
        guard period > 0.1 else { return [] }
        var firstPeak = 0.0
        var maxOnset = 0.0
        for k in onset.indices { if onset[k] > maxOnset { maxOnset = onset[k] } }
        if maxOnset > 0 {
            for k in onset.indices where onset[k] > maxOnset * 0.5 { firstPeak = Double(k) / fps; break }
        }
        var beats: [Double] = []
        var b = firstPeak
        let total = Double(samples.count) / sr
        while b < total { beats.append(b); b += period }
        return beats
    }

    static func snap(_ t: Double, to beats: [Double]) -> Double {
        guard !beats.isEmpty else { return t }
        var best = beats[0]
        for x in beats where abs(x - t) < abs(best - t) { best = x }
        return best
    }
}

// MARK: - 本地语音识别（SFSpeechRecognizer）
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

    static func recognize(audioURL: URL) async throws -> [SubtitleLine] {
        let status = await requestAuth()
        guard status == .authorized else {
            throw VErr("没有语音识别权限，请在 设置 > 隐私 > 语音识别 里允许")
        }
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer()
        guard let recognizer = recognizer else { throw VErr("语音识别不可用") }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }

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
                    if !t.isEmpty { segs.append((t, seg.timestamp, seg.duration)) }
                }
                if !finished { finished = true; c.resume(returning: segs) }
            }
        }
        return group(raw)
    }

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
                lines.append(SubtitleLine(text: buf, start: start, end: end)); buf = ""
            }
        }
        if !buf.isEmpty { lines.append(SubtitleLine(text: buf, start: start, end: end)) }
        return lines
    }
}

// MARK: - 字幕精简（规则版）
enum Refiner {
    static let fillers = ["嗯", "呃", "那个", "就是说", "然后呢", "这个", "你知道吧", "对吧"]
    static func refine(_ lines: [SubtitleLine], maxChars: Int) -> [SubtitleLine] {
        var out: [SubtitleLine] = []
        for line in lines {
            var text = line.text
            for f in fillers { text = text.replacingOccurrences(of: f, with: "") }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if text.count > maxChars {
                let chars = Array(text)
                var idx = 0
                while idx < chars.count {
                    let endIdx = min(idx + maxChars, chars.count)
                    let piece = String(chars[idx..<endIdx])
                    let frac0 = Double(idx) / Double(chars.count)
                    let frac1 = Double(endIdx) / Double(chars.count)
                    let s = line.start + (line.end - line.start) * frac0
                    let e = line.start + (line.end - line.start) * frac1
                    out.append(SubtitleLine(text: piece, start: s, end: e))
                    idx = endIdx
                }
            } else {
                out.append(SubtitleLine(text: text, start: line.start, end: line.end))
            }
        }
        return out
    }
}

// MARK: - 渲染引擎（两段式：先合成，再套滤镜+字幕）
enum Renderer {

    struct Segment { let url: URL; let start: Double; let end: Double }

    struct Stage1 {
        let composition: AVMutableComposition
        let videoComposition: AVMutableVideoComposition
        let audioMix: AVMutableAudioMix?
        let duration: Double
    }

    private struct Placed {
        let start: CMTime
        let dur: CMTime
        let natural: CGSize
        let transform: CGAffineTransform
    }

    static func buildStage1(sources: [URL], segments: [Segment], speed: Double,
                            bgmURL: URL?, bgmVolume: Double, duck: Bool,
                            log: @escaping (String) -> Void) async throws -> Stage1 {
        let render = CGSize(width: 1080, height: 1920)
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video,
                                                preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VErr("无法创建视频轨")
        }
        let aTrack = comp.addMutableTrack(withMediaType: .audio,
                                          preferredTrackID: kCMPersistentTrackID_Invalid)

        var placed: [Placed] = []
        var cursor = CMTime.zero
        for seg in segments {
            let asset = AVURLAsset(url: seg.url)
            guard let v = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let range = CMTimeRange(start: CMTime(seconds: seg.start, preferredTimescale: 600),
                                    duration: CMTime(seconds: seg.end - seg.start, preferredTimescale: 600))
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
        _ = orientedSize(natural: first.natural, transform: first.transform)

        var factor = 1.0
        let original = comp.duration
        if abs(speed - 1.0) > 0.001 {
            factor = 1.0 / speed
            let newDur = CMTime(seconds: CMTimeGetSeconds(original) * factor, preferredTimescale: 600)
            vTrack.scaleTimeRange(CMTimeRange(start: .zero, duration: original), toDuration: newDur)
            aTrack?.scaleTimeRange(CMTimeRange(start: .zero, duration: original), toDuration: newDur)
        }

        var bgmTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
        if let bgmURL = bgmURL,
           let bgmAsset = try? AVURLAsset(url: bgmURL),
           let bgmSrc = try? await bgmAsset.loadTracks(withMediaType: .audio).first,
           let bgmTrack = comp.addMutableTrack(withMediaType: .audio,
                                               preferredTrackID: kCMPersistentTrackID_Invalid) {
            bgmTrackID = bgmTrack.trackID
            let total = CMTimeGetSeconds(comp.duration)
            let bgmAssetDuration = (try? await bgmAsset.load(.duration).seconds) ?? total
            var filled = 0.0
            while filled < total {
                let take = min(bgmAssetDuration, total - filled)
                if take <= 0.01 { break }
                let r = CMTimeRange(start: .zero, duration: CMTime(seconds: take, preferredTimescale: 600))
                try? bgmTrack.insertTimeRange(r, of: bgmSrc, at: CMTime(seconds: filled, preferredTimescale: 600))
                filled += take
            }
            log("已叠加 BGM")
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = render
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        var instructions: [AVMutableVideoCompositionInstruction] = []
        for p in placed {
            let inst = AVMutableVideoCompositionInstruction()
            let st = CMTimeGetSeconds(p.start) * factor
            let dur = CMTimeGetSeconds(p.dur) * factor
            inst.timeRange = CMTimeRange(start: CMTime(seconds: st, preferredTimescale: 600),
                                         duration: CMTime(seconds: dur, preferredTimescale: 600))
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: vTrack)
            layer.setTransform(fitTransform(natural: p.natural, transform: p.transform, render: render), at: .zero)
            inst.layerInstructions = [layer]
            instructions.append(inst)
        }
        videoComposition.instructions = instructions

        var audioMix: AVMutableAudioMix?
        if aTrack != nil || bgmTrackID != kCMPersistentTrackID_Invalid {
            let mix = AVMutableAudioMix()
            var params: [AVMutableAudioMixInputParameters] = []
            if let aTrack = aTrack {
                let p = AVMutableAudioMixInputParameters(track: aTrack)
                p.setVolume(duck ? 0.25 : 1.0, at: .zero)
                params.append(p)
            }
            if bgmTrackID != kCMPersistentTrackID_Invalid {
                if let bt = comp.tracks(withMediaType: .audio).first(where: { $0.trackID == bgmTrackID }) {
                    let p = AVMutableAudioMixInputParameters(track: bt)
                    p.setVolume(Float(bgmVolume), at: .zero)
                    let end = CMTime(seconds: CMTimeGetSeconds(comp.duration), preferredTimescale: 600)
                    p.setVolumeRamp(fromStartVolume: 0, toEndVolume: Float(bgmVolume),
                                    timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 0.6, preferredTimescale: 600)))
                    p.setVolumeRamp(fromStartVolume: Float(bgmVolume), toEndVolume: 0,
                                    timeRange: CMTimeRange(start: CMTimeSubtract(end, CMTime(seconds: 0.6, preferredTimescale: 600)),
                                                           duration: CMTime(seconds: 0.6, preferredTimescale: 600)))
                    params.append(p)
                }
            }
            mix.inputParameters = params
            audioMix = mix
        }

        return Stage1(composition: comp, videoComposition: videoComposition,
                      audioMix: audioMix, duration: CMTimeGetSeconds(comp.duration))
    }

    static func orientedSize(natural: CGSize, transform: CGAffineTransform) -> CGSize {
        let r = CGRect(origin: .zero, size: natural).applying(transform)
        return CGSize(width: abs(r.width), height: abs(r.height))
    }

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

    static func exportStage1(_ s: Stage1, progress: @escaping (Double) -> Void,
                             register: @escaping (AVAssetExportSession?) -> Void) async throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("stage1-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: out)
        guard let session = AVAssetExportSession(asset: s.composition,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            throw VErr("导出器创建失败")
        }
        session.outputURL = out
        session.outputFileType = .mp4
        session.videoComposition = s.videoComposition
        session.audioMix = s.audioMix
        session.shouldOptimizeForNetworkUse = true
        register(session)
        try await run(session, progress: progress)
        register(nil)
        return out
    }

    static func finish(intermediate: URL, filterName: String, filterIntensity: Double,
                       overlays: [(Double, Double, CIImage)], renderSize: CGSize,
                       progress: @escaping (Double) -> Void,
                       register: @escaping (AVAssetExportSession?) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: intermediate)
        let composition = AVVideoComposition(asset: asset, applyingCIFiltersWithHandler: { request in
            let extent = request.sourceImage.extent
            var image = request.sourceImage.clampedToExtent()
            image = applyFilter(image, name: filterName, intensity: filterIntensity)
            image = image.cropped(to: extent)
            let t = CMTimeGetSeconds(request.compositionTime)
            if let ov = overlayImage(at: t, overlays: overlays) {
                image = ov.composited(over: image)
            }
            request.finish(with: image, context: nil)
        })
        _ = renderSize

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("final-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: out)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            throw VErr("导出器创建失败")
        }
        session.outputURL = out
        session.outputFileType = .mp4
        session.videoComposition = composition
        session.shouldOptimizeForNetworkUse = true
        register(session)
        try await run(session, progress: progress)
        register(nil)
        return out
    }

    static func run(_ session: AVAssetExportSession, progress: @escaping (Double) -> Void) async throws {
        let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            progress(Double(session.progress))
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                timer.invalidate()
                switch session.status {
                case .completed: c.resume()
                case .cancelled: c.resume(throwing: VErr("已取消"))
                default: c.resume(throwing: VErr(session.error?.localizedDescription ?? "导出失败"))
                }
            }
        }
        progress(1.0)
    }

    static func applyFilter(_ image: CIImage, name: String, intensity: Double) -> CIImage {
        guard name != "none" else { return image }
        var filtered: CIImage = image
        switch name {
        case "mono":
            if let f = CIFilter(name: "CIPhotoEffectMono") {
                f.setValue(image, forKey: kCIInputImageKey)
                filtered = f.outputImage ?? image
            }
        case "warm":
            if let f = CIFilter(name: "CITemperatureAndTint") {
                f.setValue(image, forKey: kCIInputImageKey)
                f.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
                f.setValue(CIVector(x: 5000, y: 0), forKey: "inputTargetNeutral")
                filtered = f.outputImage ?? image
            }
        case "cool":
            if let f = CIFilter(name: "CITemperatureAndTint") {
                f.setValue(image, forKey: kCIInputImageKey)
                f.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
                f.setValue(CIVector(x: 8200, y: 0), forKey: "inputTargetNeutral")
                filtered = f.outputImage ?? image
            }
        case "vivid":
            if let f = CIFilter(name: "CIColorControls") {
                f.setValue(image, forKey: kCIInputImageKey)
                f.setValue(1.4, forKey: kCIInputSaturationKey)
                f.setValue(1.08, forKey: kCIInputContrastKey)
                filtered = f.outputImage ?? image
            }
        case "cinematic":
            if let f = CIFilter(name: "CIColorControls") {
                f.setValue(image, forKey: kCIInputImageKey)
                f.setValue(0.9, forKey: kCIInputSaturationKey)
                f.setValue(1.15, forKey: kCIInputContrastKey)
                f.setValue(-0.02, forKey: kCIInputBrightnessKey)
                filtered = f.outputImage ?? image
            }
        default:
            return image
        }
        if intensity >= 0.999 { return filtered }
        if let blend = CIFilter(name: "CIDissolveTransition") {
            blend.setValue(image, forKey: kCIInputImageKey)
            blend.setValue(filtered, forKey: kCIInputTargetImageKey)
            blend.setValue(intensity, forKey: kCIInputTimeKey)
            return blend.outputImage ?? filtered
        }
        return filtered
    }

    static func overlayImage(at t: Double, overlays: [(Double, Double, CIImage)]) -> CIImage? {
        for (s, e, img) in overlays where t >= s && t < e { return img }
        return nil
    }

    static func buildOverlays(subs: [SubtitleLine], style: SubtitleStyle, renderSize: CGSize) -> [(Double, Double, CIImage)] {
        let fr = style.fontSizeRatio ?? 0.05
        let colorHex = style.colorHex ?? "#FFFFFF"
        let strokeHex = style.strokeHex ?? "#000000"
        let strokeW = style.strokeWidth ?? 4
        let pos = style.position ?? "bottom"

        var out: [(Double, Double, CIImage)] = []
        for line in subs {
            let ui = renderSubtitleImage(line.text, size: renderSize, fontRatio: fr,
                                         colorHex: colorHex, strokeHex: strokeHex,
                                         strokeWidth: strokeW, position: pos)
            guard let cg = ui?.cgImage else { continue }
            let ci = CIImage(cgImage: cg)
            let flip = CGAffineTransform(translationX: 0, y: -renderSize.height).scaledBy(x: 1, y: -1)
            let flipped = ci.transformed(by: flip)
            out.append((line.start, max(line.start + 0.3, line.end), flipped))
        }
        return out
    }

    static func renderSubtitleImage(_ text: String, size: CGSize, fontRatio: Double,
                                    colorHex: String, strokeHex: String, strokeWidth: Double,
                                    position: String) -> UIImage? {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            let fontSize = max(20, size.height * fontRatio)
            let font = UIFont.boldSystemFont(ofSize: fontSize)
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byWordWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor(hex: colorHex),
                .strokeColor: UIColor(hex: strokeHex),
                .strokeWidth: -strokeWidth,
                .paragraphStyle: para
            ]
            let inset = size.width * 0.06
            let boxH = size.height * 0.28
            let y: CGFloat = (position == "top") ? size.height * 0.06 : size.height * (1 - 0.06) - boxH
            let rect = CGRect(x: inset, y: y, width: size.width - 2 * inset, height: boxH)
            (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                    attributes: attrs, context: nil)
        }
    }

    static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw VErr("没有相册写入权限") }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, err in
                if ok { c.resume() } else { c.resume(throwing: err ?? VErr("保存到相册失败")) }
            }
        }
    }
}

// MARK: - 颜色扩展
extension UIColor {
    convenience init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        _ = Scanner(string: s).scanHexInt64(&v)
        let r, g, b: CGFloat
        if s.count == 6 {
            r = CGFloat((v >> 16) & 0xFF) / 255
            g = CGFloat((v >> 8) & 0xFF) / 255
            b = CGFloat(v & 0xFF) / 255
        } else {
            r = 1; g = 1; b = 1
        }
        self.init(red: r, green: g, blue: b, alpha: 1)
    }
}

// MARK: - 视图模型
final class CutModel: ObservableObject {
    @Published var pickerItems: [PhotosPickerItem] = []
    @Published var sources: [URL] = []
    @Published var durations: [Double] = []
    @Published var instruction = "做成抖音卡点短视频，自动加字幕，30 秒内，压到 9:16"
    @Published var engine = "cloud"
    @Published var beatSync = false
    @Published var subtitlesOn = true
    @Published var speed = 1.0
    @Published var filterName = "none"
    @Published var outputDuration = 0.0
    @Published var templateId = ""
    @Published var bgmURL: URL?
    @Published var bgmVolume = 0.35
    @Published var duckOriginal = true
    @Published var configText = ""
    @Published var logs: [String] = []
    @Published var busy = false
    @Published var progress: Double = 0
    @Published var previewItem: AVPlayerItem?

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
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("in-\(UUID().uuidString).mov")
                try data.write(to: url)
                let asset = AVURLAsset(url: url)
                let d = try await asset.load(.duration).seconds
                urls.append(url); durs.append(d)
            } catch {
                logs.append("❌ 读取失败：\(error.localizedDescription)")
            }
        }
        sources = urls; durations = durs; busy = false
        logs = urls.isEmpty ? ["没有读到视频，请重新选择"]
            : ["已选择 \(urls.count) 段视频，总时长 \(String(format: "%.1f", durs.reduce(0, +))) 秒"]
    }

    func moveUp(_ i: Int) {
        guard i > 0, i < sources.count else { return }
        sources.swapAt(i, i - 1); durations.swapAt(i, i - 1)
    }
    func moveDown(_ i: Int) {
        guard i >= 0, i < sources.count - 1 else { return }
        sources.swapAt(i, i + 1); durations.swapAt(i, i + 1)
    }

    @MainActor
    func apply(_ cfg: EditConfig) {
        if let b = cfg.beatSync { beatSync = b }
        if let s = cfg.subtitles?.enabled { subtitlesOn = s }
        if let sp = cfg.speed { speed = min(4, max(0.25, sp)) }
        if let f = cfg.filter?.name { filterName = f }
        if let od = cfg.outputDuration { outputDuration = od }
        if let t = cfg.template { templateId = t }
        configText = cfg.pretty()
    }

    @MainActor
    func applyTemplate(_ t: TemplatePreset) {
        templateId = t.id
        beatSync = t.beatSync
        speed = t.speed
        filterName = t.filter
        subtitlesOn = true
    }

    @MainActor
    func generate(base: String, key: String, model: String) async {
        guard !sources.isEmpty else { logs = ["请先选择视频"]; return }
        busy = true; logs = ["解析需求…"]
        do {
            let cfg: EditConfig
            if engine == "local" {
                cfg = LocalPlanner.makeConfig(instruction, count: sources.count, duration: totalDuration)
                logs.append("本地规则解析完成")
            } else {
                cfg = try await LLM.makeConfig(base: base, key: key, model: model,
                                               instruction: instruction, count: sources.count, duration: totalDuration)
                logs.append("云端模型解析完成")
            }
            apply(cfg)
            logs.append("配置：\(cfg.pretty())")
        } catch {
            logs.append("❌ \(error.localizedDescription)")
        }
        busy = false
    }

    private func buildSegments() -> [Renderer.Segment] {
        var segs: [Renderer.Segment] = []
        let n = sources.count
        guard n > 0 else { return [] }
        let target = outputDuration > 0 ? outputDuration : totalDuration

        let beats: [Double] = beatSync ? BeatDetector.beats(from: sources[0].url) : [Double]()
        if beatSync && !beats.isEmpty {
            let shot = target / Double(n)
            var bounds: [Double] = [0]
            var acc = 0.0
            for _ in 1..<max(2, n) { acc += shot; bounds.append(BeatDetector.snap(acc, to: beats)) }
            bounds.append(target)
            for i in 0..<n {
                let len = max(0.3, bounds[min(i + 1, bounds.count - 1)] - bounds[max(0, i)])
                let avail = durations[i]
                let outP = min(avail, len)
                if outP > 0.05 { segs.append(Renderer.Segment(url: sources[i], start: 0, end: outP)) }
            }
            return segs
        }

        var cursor = 0.0
        for i in 0..<n {
            let d = durations[i]
            let s = 0.0
            var e = d
            if outputDuration > 0 && cursor + d > outputDuration {
                e = max(0.05, outputDuration - cursor)
            }
            if e > 0.05 { segs.append(Renderer.Segment(url: sources[i], start: s, end: e)) }
            cursor += d
            if outputDuration > 0 && cursor >= outputDuration { break }
        }
        return segs
    }

    @MainActor
    func render(base: String, key: String, model: String) async {
        guard !sources.isEmpty else { logs = ["请先选择视频"]; return }
        busy = true; progress = 0; logs = []
        do {
            let segs = buildSegments()
            guard !segs.isEmpty else { throw VErr("没有可用片段") }

            let stage1 = try await Renderer.buildStage1(
                sources: sources, segments: segs, speed: speed,
                bgmURL: bgmURL, bgmVolume: bgmVolume, duck: duckOriginal,
                log: { line in DispatchQueue.main.async { self.logs.append(line) } }
            )
            logs.append("合成中…")
            let mid = try await Renderer.exportStage1(stage1, progress: { p in
                DispatchQueue.main.async { self.progress = p * 0.5 }
            }, register: { s in DispatchQueue.main.async { self.currentSession = s } })

            var overlays: [(Double, Double, CIImage)] = []
            if subtitlesOn {
                logs.append("本地语音识别…")
                if let lines = try? await Subtitler.recognize(audioURL: mid) {
                    let refined = Refiner.refine(lines, maxChars: 14)
                    let style = SubtitleStyle(fontSizeRatio: 0.05, colorHex: "#FFFFFF", strokeHex: "#000000",
                                              strokeWidth: 4, position: "bottom", maxCharsPerLine: 14, animation: "pop")
                    overlays = Renderer.buildOverlays(subs: refined, style: style, renderSize: CGSize(width: 1080, height: 1920))
                    logs.append("识别到 \(refined.count) 条字幕")
                } else {
                    logs.append("字幕识别失败，跳过")
                }
            }

            logs.append("渲染滤镜与字幕…")
            let final = try await Renderer.finish(
                intermediate: mid, filterName: filterName, filterIntensity: 0.7,
                overlays: overlays, renderSize: CGSize(width: 1080, height: 1920),
                progress: { p in DispatchQueue.main.async { self.progress = 0.5 + p * 0.5 } },
                register: { s in DispatchQueue.main.async { self.currentSession = s } }
            )
            try await Renderer.saveToPhotos(final)
            logs.append("✅ 完成，已保存到相册（9:16）")
        } catch {
            logs.append("❌ \(error.localizedDescription)")
        }
        busy = false
        progress = 0
    }

    @MainActor
    func preparePreview() async {
        guard !sources.isEmpty else { return }
        let segs = buildSegments()
        guard !segs.isEmpty else { return }
        if let stage1 = try? await Renderer.buildStage1(sources: sources, segments: segs, speed: speed,
                                                        bgmURL: bgmURL, bgmVolume: bgmVolume, duck: duckOriginal,
                                                        log: { _ in }) {
            let item = AVPlayerItem(asset: stage1.composition)
            item.videoComposition = stage1.videoComposition
            item.audioMix = stage1.audioMix
            previewItem = item
        }
    }

    @MainActor
    func cancel() { currentSession?.cancelExport() }
}

// MARK: - 预览视图
struct PreviewSheet: View {
    let item: AVPlayerItem
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()

    init(item: AVPlayerItem) { self.item = item }

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .ignoresSafeArea()
                .navigationTitle("预览（不含滤镜/字幕）")
                .toolbar { Button("关闭") { player.pause(); dismiss() } }
                .onAppear {
                    player.replaceCurrentItem(with: item)
                    player.play()
                }
        }
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var vm = CutModel()
    @AppStorage("baseURL") private var baseURL = "https://api.deepseek.com"
    @AppStorage("apiKey") private var apiKey = ""
    @AppStorage("model") private var model = "deepseek-chat"
    @State private var showSettings = false
    @State private var showPreview = false
    @State private var showBGM = false

    var body: some View {
        NavigationStack {
            Form {
                Section("素材（可多选，按顺序拼接）") {
                    PhotosPicker(selection: $vm.pickerItems, maxSelectionCount: 10, matching: .videos) {
                        Label(vm.sources.isEmpty ? "选择视频" : "重新选择（已选 \(vm.sources.count) 段）",
                              systemImage: "video.badge.plus")
                    }
                    ForEach(Array(vm.sources.enumerated()), id: \.offset) { i, _ in
                        HStack {
                            Text("视频 \(i + 1)")
                            Spacer()
                            Text(String(format: "%.1fs", vm.durations[i]))
                                .font(.footnote).foregroundStyle(.secondary)
                            Button { vm.moveUp(i) } label: { Image(systemName: "arrow.up") }
                                .buttonStyle(.borderless).disabled(i == 0)
                            Button { vm.moveDown(i) } label: { Image(systemName: "arrow.down") }
                                .buttonStyle(.borderless).disabled(i == vm.sources.count - 1)
                        }
                    }
                }

                Section("一句话需求") {
                    TextEditor(text: $vm.instruction).frame(minHeight: 70)
                    Picker("解析引擎", selection: $vm.engine) {
                        Text("云端大模型").tag("cloud")
                        Text("本地规则").tag("local")
                    }.pickerStyle(.segmented)
                    Button {
                        Task { await vm.generate(base: baseURL, key: apiKey, model: model) }
                    } label: { Label("解析成剪辑配置", systemImage: "sparkles") }
                    .disabled(vm.busy)
                }

                Section("模板（一键套用）") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(TemplatePreset.all, id: \.id) { t in
                                Button(t.name) { vm.applyTemplate(t) }
                                    .buttonStyle(.bordered)
                                    .tint(vm.templateId == t.id ? Color.accentColor : Color.gray)
                            }
                        }
                    }
                }

                Section("参数") {
                    Toggle("卡点切镜头", isOn: $vm.beatSync)
                    Toggle("自动加字幕（本地）", isOn: $vm.subtitlesOn)
                    Stepper("倍速 \(String(format: "%.2f", vm.speed))x", value: $vm.speed, in: 0.25...4, step: 0.25)
                    Picker("滤镜", selection: $vm.filterName) {
                        Text("原片").tag("none"); Text("鲜艳").tag("vivid")
                        Text("暖调").tag("warm"); Text("冷调").tag("cool")
                        Text("黑白").tag("mono"); Text("电影").tag("cinematic")
                    }
                    HStack {
                        Text("目标时长")
                        Spacer()
                        TextField("0=不限", value: $vm.outputDuration, format: .number)
                            .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 80)
                        Text("秒").foregroundStyle(.secondary)
                    }
                    Button(vm.bgmURL == nil ? "导入 BGM（可选）" : "已选 BGM，可重选") { showBGM = true }
                    if vm.bgmURL != nil {
                        Slider(value: $vm.bgmVolume, in: 0...1) { Text("BGM 音量") }
                        Toggle("压低原声（闪避）", isOn: $vm.duckOriginal)
                    }
                }

                Section {
                    Button {
                        Task { await vm.render(base: baseURL, key: apiKey, model: model) }
                    } label: {
                        HStack {
                            Spacer()
                            if vm.busy { ProgressView().padding(.trailing, 6); Text("处理中…") }
                            else { Text("开始剪辑并导出 9:16") }
                            Spacer()
                        }
                    }
                    .disabled(vm.busy || vm.sources.isEmpty)

                    Button {
                        Task { await vm.preparePreview(); showPreview = (vm.previewItem != nil) }
                    } label: { Label("预览（先看画面）", systemImage: "play.rectangle") }
                    .disabled(vm.busy || vm.sources.isEmpty)

                    if vm.busy {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: vm.progress)
                            Button(role: .destructive) { vm.cancel() } label: { Text("停止") }
                        }
                    }
                }

                if !vm.configText.isEmpty {
                    Section("当前剪辑配置") {
                        Text(vm.configText).font(.system(size: 12, design: .monospaced))
                    }
                }

                if !vm.logs.isEmpty {
                    Section("日志") {
                        ForEach(Array(vm.logs.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 12, design: .monospaced))
                        }
                    }
                }
            }
            .navigationTitle("剪辑助手")
            .toolbar { Button("设置") { showSettings = true } }
            .sheet(isPresented: $showSettings) {
                SettingsView(baseURL: $baseURL, apiKey: $apiKey, model: $model)
            }
            .sheet(isPresented: $showPreview) {
                if let item = vm.previewItem { PreviewSheet(item: item) }
            }
            .fileImporter(isPresented: $showBGM, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let u = urls.first {
                    vm.bgmURL = u
                }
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
                Section("接口（OpenAI 兼容）") {
                    TextField("Base URL", text: $baseURL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("API Key", text: $apiKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("模型名", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section("常用配置") {
                    Button("DeepSeek") { baseURL = "https://api.deepseek.com"; model = "deepseek-chat" }
                    Button("国家超算互联网") { baseURL = "https://api.scnet.cn/api/llm/v1"; model = "DeepSeek-V3" }
                    Button("硅基流动") { baseURL = "https://api.siliconflow.cn"; model = "deepseek-ai/DeepSeek-V3" }
                }
                Section {
                    Text("地址会自动补 /v1/chat/completions。剪辑与字幕都在本机完成，只有那句文字需求会发给模型。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar { Button("完成") { dismiss() } }
        }
    }
}

// MARK: - App 入口
@main
struct VideoAgentApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
