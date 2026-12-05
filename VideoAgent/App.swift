import SwiftUI
import PhotosUI
import AVFoundation
import AVKit
import Photos
import Speech
import UIKit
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
