import Foundation
import CommonCrypto
import Darwin

/// ASC MHL v2.0 history 目录管理。
///
/// 官方布局（`ascmhl` 文件夹是固定名，不能改）：
/// ```
/// <root>/
///   …媒体文件…
///   ascmhl/
///     0001_<root 目录名>_2026-11-28_131500.mhl    ← manifest（一代一份）
///     0002_<root 目录名>_2026-11-29_091200.mhl
///     ascmhl_chain.xml                            ← chain，按序记录每一代及其 C4
/// ```
///
/// 三条硬性规则（否则官方工具判定 history 损坏）：
/// 1. manifest 只能新增，不能删除或改写——chain 指向的文件必须存在；
/// 2. manifest 里的 `<path>` 相对于 **ascmhl 的父目录**（即 root），不是 ascmhl 自身；
/// 3. chain 的 `sequencenr` 从 1 起连续递增，每代一条，并带该 manifest 的 C4。
public enum MHLHistory {
    public static let folderName = "ascmhl"
    public static let chainFileName = "ascmhl_chain.xml"
    public static let chainNamespace = "urn:ASC:MHL:DIRECTORY:v2.0"

    /// chain 里的一条代际记录。
    public struct ChainEntry: Sendable, Equatable {
        public let sequence: Int
        /// 相对 ascmhl 目录的 manifest 文件名。
        public let path: String
        /// manifest 文件本身的 C4 哈希。
        public let c4: String

        public init(sequence: Int, path: String, c4: String) {
            self.sequence = sequence
            self.path = path
            self.c4 = c4
        }
    }

    // MARK: - 路径

    /// 是否为 ASC MHL 的 history 目录（名为 `ascmhl`）。
    public static func isHistoryFolder(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased() == folderName
    }

    /// history 目录（`<root>/ascmhl`）。
    public static func folder(inRoot root: URL) -> URL {
        root.appendingPathComponent(folderName, isDirectory: true)
    }

    /// manifest 对应的真实媒体根目录。
    /// manifest 位于 `ascmhl/` 内时取上上级，否则（外部散放的清单）取父目录。
    public static func root(of manifest: URL) -> URL {
        let parent = manifest.deletingLastPathComponent()
        return isHistoryFolder(parent) ? parent.deletingLastPathComponent() : parent
    }

    /// manifest 文件名：`0001_<root 目录名>_2026-11-28_131500Z.mhl`。
    /// 官方规范用 UTC 时刻并在秒后带 `Z`，不能写本地时间。
    public static func manifestName(sequence: Int, rootName: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd_HHmmss'Z'"
        return String(format: "%04d_%@_%@.mhl", sequence, sanitize(rootName), formatter.string(from: date))
    }

    /// 目录名里的文件名不安全字符替换成下划线，并限长，保证 manifest 名不超文件系统限制。
    private static func sanitize(_ name: String) -> String {
        let cleaned = String(name.map { ch -> Character in
            if ch.isLetter || ch.isNumber || ch == "_" || ch == "-" { return ch }
            return "_"
        })
        let trimmed = String(cleaned.prefix(64))
        return trimmed.isEmpty ? "root" : trimmed
    }

    // MARK: - 代际序号

    /// 下一代序号：chain 与目录扫描取最大值 + 1（chain 丢失也能接着编号）。
    public static func nextSequence(inRoot root: URL) -> Int {
        let folder = folder(inRoot: root)
        let fromChain = readChain(inRoot: root).map(\.sequence).max() ?? 0
        let fromDisk = manifestSequences(inFolder: folder).max() ?? 0
        return max(fromChain, fromDisk) + 1
    }

    /// 扫描目录里符合 `<4位序号>_….mhl` 的 manifest，取序号。
    public static func manifestSequences(inFolder folder: URL) -> [Int] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return []
        }
        return children.compactMap { url -> Int? in
            guard url.pathExtension.lowercased() == "mhl" else { return nil }
            let name = url.lastPathComponent
            guard let underscore = name.firstIndex(of: "_") else { return nil }
            return Int(name[name.startIndex..<underscore])
        }
    }

    /// 目录里最新一代 manifest（按序号取最大，同序号按文件名兜底）。
    public static func latestManifest(inRoot root: URL) -> URL? {
        let folder = folder(inRoot: root)
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return nil
        }
        return children
            .filter { $0.pathExtension.lowercased() == "mhl" }
            .max { lhs, rhs in
                let left = sequenceOf(lhs), right = sequenceOf(rhs)
                return left == right ? lhs.lastPathComponent < rhs.lastPathComponent : left < right
            }
    }

    /// 从 manifest 文件名前缀解析序号（`0002_…` → 2），无法解析时按 0 处理。
    private static func sequenceOf(_ url: URL) -> Int {
        let name = url.lastPathComponent
        guard let underscore = name.firstIndex(of: "_") else { return 0 }
        return Int(name[name.startIndex..<underscore]) ?? 0
    }

    // MARK: - chain

    /// 读 chain；不存在或无法解析时返回空数组。
    public static func readChain(inRoot root: URL) -> [ChainEntry] {
        let url = folder(inRoot: root).appendingPathComponent(chainFileName)
        guard let data = try? Data(contentsOf: url),
              let xml = try? XMLDocument(data: data, options: []),
              let rootElement = xml.rootElement() else { return [] }
        var entries: [ChainEntry] = []
        for node in (rootElement.children ?? []) where node.kind == .element {
            guard let element = node as? XMLElement,
                  (element.localName ?? element.name ?? "").lowercased() == "hashlist" else { continue }
            let sequence = Int(element.attribute(forName: "sequencenr")?.stringValue ?? "") ?? 0
            let path = text(of: firstChild("path", in: element))
            guard !path.isEmpty else { continue }
            entries.append(ChainEntry(sequence: sequence, path: path,
                                      c4: text(of: firstChild("c4", in: element))))
        }
        return entries.sorted { $0.sequence < $1.sequence }
    }

    /// 把刚写入的一代追加到 chain（读旧 → 追加/替换 → 原子写）。
    ///
    /// chain 缺失时会扫描目录重建，保证接管已有 ascmhl 文件夹时历史不丢。
    public static func appendToChain(manifest: URL, sequence: Int, inRoot root: URL) throws {
        let folder = folder(inRoot: root)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        var entries = readChain(inRoot: root)
        if entries.isEmpty {
            // 兜底重建：把目录里已有的 manifest 全部纳入，按序号排序。
            let existing = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for url in existing where url.pathExtension.lowercased() == "mhl" {
                let name = url.lastPathComponent
                guard let underscore = name.firstIndex(of: "_"),
                      let seq = Int(name[name.startIndex..<underscore]) else { continue }
                entries.append(ChainEntry(sequence: seq, path: name, c4: (try? c4(ofFileAt: url)) ?? ""))
            }
        }
        let name = manifest.lastPathComponent
        entries.removeAll { $0.path == name }
        entries.append(ChainEntry(sequence: sequence, path: name, c4: try c4(ofFileAt: manifest)))
        entries.sort { $0.sequence < $1.sequence }

        let xml = renderChain(entries)
        try xml.write(to: folder.appendingPathComponent(chainFileName), atomically: true, encoding: .utf8)
    }

    private static func renderChain(_ entries: [ChainEntry]) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ascmhldirectory xmlns="\(chainNamespace)">
        """
        for entry in entries {
            xml += "\n  <hashlist sequencenr=\"\(entry.sequence)\">"
            xml += "\n    <path>\(escape(entry.path))</path>"
            xml += "\n    <c4>\(escape(entry.c4))</c4>"
            xml += "\n  </hashlist>"
        }
        xml += "\n</ascmhldirectory>\n"
        return xml
    }

    // MARK: - 辅助报告清理

    /// 清理目录里同前缀的旧报告文件（默认只用于 PDF）。
    ///
    /// manifest 与 chain **绝不能**走这里——它们只增不改；
    /// PDF 只是人类可读摘要，不进 chain，保留最新一份即可。
    public static func cleanOldReports(in folder: URL, filePrefix: String, ext: String, except: URL? = nil) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return
        }
        let lowered = ext.lowercased()
        let keep = except?.standardizedFileURL.path
        for child in children {
            guard child.pathExtension.lowercased() == lowered else { continue }
            if let keep, child.standardizedFileURL.path == keep { continue }
            // 只认新命名：<时间戳>_<prefix>.ext
            if ReportNaming.stripTimestamp(child.lastPathComponent) == filePrefix + "." + lowered {
                try? fm.removeItem(at: child)
            }
        }
    }

    // MARK: - C4

    /// C4ID（官方 C4 算法）：SHA-512 → 转成大整数 → Base58 → 左补 '1' 到 88 位 → 前缀 "c4"，共 90 字符。
    /// 字符集去掉了 0/O/I/l，与 Bitcoin Base58 相同；chain 里固定用它，与媒体文件算法无关。
    /// 官方参考实现：ascmitc/mhl `ascmhl/hasher.py` 的 `C4.string_digest()`。
    public static func c4(of data: Data) -> String {
        let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA512(buffer.baseAddress, CC_LONG(buffer.count), &digest)
        }

        // SHA-512 = 512 bit ≈ 88 位 base58 数字，数组必须 ≥88，否则高位被截断。
        var digits = [UInt8](repeating: 0, count: 96)
        for byte in digest {
            var carry = Int(byte)
            for i in stride(from: 95, through: 0, by: -1) {
                carry += Int(digits[i]) * 256
                digits[i] = UInt8(carry % 58)
                carry /= 58
            }
        }
        var start = 0
        while start < digits.count - 1 && digits[start] == 0 { start += 1 }
        var body = digits[start...].map { alphabet[Int($0)] }
        if body.count < 88 { body = Array(repeating: Character("1"), count: 88 - body.count) + body }
        return "c4" + String(body)
    }

    public static func c4(ofFileAt url: URL) throws -> String {
        c4(of: try Data(contentsOf: url))
    }

    // MARK: - XML 辅助

    private static func firstChild(_ name: String, in element: XMLElement) -> XMLElement? {
        for node in (element.children ?? []) where node.kind == .element {
            guard let child = node as? XMLElement else { continue }
            let local = (child.localName ?? child.name ?? "").lowercased()
            if local == name.lowercased() { return child }
        }
        return nil
    }

    private static func text(of element: XMLElement?) -> String {
        (element?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
