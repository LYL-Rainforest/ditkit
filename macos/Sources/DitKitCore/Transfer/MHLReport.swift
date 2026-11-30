import Foundation

/// 旧版报告里的完整明细段（`dk:report` 扩展命名空间）。
///
/// 新版只把标准内容写进 `.mhl`，完整明细改由同目录的 PDF 承载；
/// 这个类型仅保留用于**读取历史报告**，保证升级前生成的文件仍能在查看器里完整展示。
public struct MHLReportDetail: Sendable {
    public struct Record: Identifiable, Sendable {
        /// 操作名：复制 / 更新 / 跳过 / 删除 / 失败 / 已重命名 / 无需改动 / 待处理。
        public let action: String
        /// 相对清单所在目录的路径（重命名场景为新文件名）。
        public let path: String
        /// 改动前的路径 / 原文件名。
        public let previousPath: String?
        public let size: Int64?
        /// MHL 元素名，例如 "xxh128" / "md5"。
        public let algorithm: String
        public let sourceHash: String
        public let targetHash: String
        /// 校验结果：一致 / 不一致 / —。
        public let verify: String
        public let note: String
        public let sourcePath: String?
        public let targetPath: String?

        public var id: String { action + "\u{1}" + path + "\u{1}" + sourceHash }

        public init(
            action: String,
            path: String,
            previousPath: String? = nil,
            size: Int64? = nil,
            algorithm: String = "",
            sourceHash: String = "",
            targetHash: String = "",
            verify: String = "",
            note: String = "",
            sourcePath: String? = nil,
            targetPath: String? = nil
        ) {
            self.action = action
            self.path = path
            self.previousPath = previousPath
            self.size = size
            self.algorithm = algorithm
            self.sourceHash = sourceHash
            self.targetHash = targetHash
            self.verify = verify
            self.note = note
            self.sourcePath = sourcePath
            self.targetPath = targetPath
        }
    }

    /// 与 PDF 一致的元信息行（模式、目录、时间、状态等）。
    public let meta: [String]
    /// 与 PDF 一致的汇总行。
    public let summary: [String]
    /// 本次任务的全部操作记录（顺序与 PDF 明细表一致）。
    public let records: [Record]

    public init(meta: [String] = [], summary: [String] = [], records: [Record] = []) {
        self.meta = meta
        self.summary = summary
        self.records = records
    }
}

/// ASC MHL v2.0（媒体哈希清单）生成器，遵循官方 xsd/ASCMHL.xsd：
///
/// ```xml
/// <hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0">
///   <creatorinfo>
///     <creationdate>ISO8601</creationdate>
///     <hostname>…</hostname>
///     <tool version="0.4.1">DitKit</tool>
///   </creatorinfo>
///   <processinfo>
///     <process>transfer|in-place|flatten</process>
///     <roothash>                        ← 可选，目录内容/结构哈希
///       <content><c4 …/></content>
///       <structure><c4 …/></structure>
///     </roothash>
///   </processinfo>
///   <hashes>
///     <hash>
///       <path size="…" lastmodificationdate="ISO8601">相对路径</path>
///       <xxh128 action="original|verified|failed">64 位十六进制（大端）</xxh128>
///       <previousPath>原路径（可选，重命名场景）</previousPath>
///     </hash>
///     <directoryhash>                   ← 可选，每个子目录一条
///       <path>相对路径</path>
///       <content><c4 …/></content>
///       <structure><c4 …/></structure>
///     </directoryhash>
///   </hashes>
/// </hashlist>
/// ```
///
/// 哈希值要求（规范 Appendix D）：XXH128 大端、seed 0，与 `xxhsum -H2` 输出一致；
/// MD5 为常规 32 位十六进制——与 DitKit 现有哈希输出格式完全兼容。
///
/// 文件落在 `<root>/ascmhl/` 里，代际只增不改（详见 `MHLHistory`）；
/// `<path>` 相对 **root**（ascmhl 的父目录），不是相对 ascmhl。
/// 清单只保留标准内容——跳过/删除/失败等完整明细写进同目录的 PDF，不再塞扩展命名空间。
public enum MHLReport {
    public struct Entry: Sendable {
        /// 相对媒体根目录（ascmhl 的父目录）的路径。
        public let path: String
        public let size: Int64?
        public let lastModificationDate: Date?
        /// xsd 元素名："md5" / "xxh128" / "xxh3" / "xxh64" / "sha1" / "c4"。
        public let algorithm: String
        public let hashValue: String
        /// 重命名场景：改动前的原路径。
        public let previousPath: String?
        /// 规范要求的操作语义：original / verified / failed / new。
        /// - original：本次首次为该文件记录哈希；
        /// - verified：哈希与已有记录一致（拷贝时目标已相同而跳过）。
        public let action: String

        public init(
            path: String,
            size: Int64? = nil,
            lastModificationDate: Date? = nil,
            algorithm: String,
            hashValue: String,
            previousPath: String? = nil,
            action: String = "original"
        ) {
            self.path = path
            self.size = size
            self.lastModificationDate = lastModificationDate
            self.algorithm = algorithm
            self.hashValue = hashValue
            self.previousPath = previousPath
            self.action = action
        }
    }

    /// 在 `<root>/ascmhl/` 下**追加一代** manifest，并更新 `ascmhl_chain.xml`。
    ///
    /// 代际只增不改：旧 manifest 永不被删除或覆盖，chain 里记录每一代及其 C4。
    /// - parameter entries: 条目路径必须**相对 root**（即 ascmhl 的父目录），不是相对 ascmhl。
    /// - returns: 新写入的 manifest URL。
    public static func write(
        entries: [Entry],
        process: String,
        root: URL,
        startedAt: Date,
        finishedAt: Date,
        toolVersion: String = "0.4.1"
    ) throws -> URL {
        let folder = MHLHistory.folder(inRoot: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // 目录哈希：用清单里实际使用的算法，对本次收录的文件计算官方 content/structure。
        // 算法混用时取第一条（DitKit 单次任务只有一种算法），不支持的算法则省略。
        let hashAlgorithm = entries.first?.algorithm.lowercased() ?? ""
        let dirHashes = MHLDirectoryHash.compute(
            entries: entries.map { (path: $0.path, hashValue: $0.hashValue) },
            algorithm: hashAlgorithm
        )

        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0">
          <creatorinfo>
            <creationdate>\(iso(startedAt))</creationdate>
            <hostname>\(escape(hostname()))</hostname>
            <tool version="\(escape(toolVersion))">DitKit</tool>
          </creatorinfo>
          <processinfo>
            <process>\(process)</process>
        """
        if let root = dirHashes.root { xml += renderHashBlock(root, indent: "    ", tag: "roothash") }
        xml += "\n  </processinfo>\n  <hashes>"
        for entry in entries {
            var attrs = ""
            if let size = entry.size { attrs += " size=\"\(size)\"" }
            if let mtime = entry.lastModificationDate { attrs += " lastmodificationdate=\"\(iso(mtime))\"" }
            // 官方 XSD：action 挂在算法元素上，不是 <hash> 上。
            xml += "\n    <hash>"
            xml += "\n      <path\(attrs)>\(escape(entry.path))</path>"
            xml += "\n      <\(entry.algorithm) action=\"\(escape(entry.action))\">\(escape(entry.hashValue))</\(entry.algorithm)>"
            if let previous = entry.previousPath {
                xml += "\n      <previousPath>\(escape(previous))</previousPath>"
            }
            xml += "\n    </hash>"
        }
        for dir in dirHashes.directories {
            xml += "\n    <directoryhash>"
            xml += "\n      <path>\(escape(dir.path))</path>"
            xml += renderHashBlock(dir.digest, indent: "      ", tag: nil)
            xml += "\n    </directoryhash>"
        }
        xml += "\n  </hashes>\n</hashlist>\n"

        let sequence = MHLHistory.nextSequence(inRoot: root)
        let name = MHLHistory.manifestName(sequence: sequence,
                                           rootName: root.lastPathComponent,
                                           at: finishedAt)
        let fileURL = folder.appendingPathComponent(name)
        // 先落盘 manifest，成功后再登记到 chain；反过来会留下指向空文件的坏 history。
        try xml.write(to: fileURL, atomically: true, encoding: .utf8)
        try MHLHistory.appendToChain(manifest: fileURL, sequence: sequence, inRoot: root)
        return fileURL
    }

    /// `<content>` / `<structure>` 各包一个哈希算法元素。roothash 外层再包一层同名标签。
    private static func renderHashBlock(_ digest: MHLDirectoryHash.Digest,
                                        indent: String, tag: String?) -> String {
        let algorithm = digest.algorithm
        let content = escape(digest.content)
        let structure = escape(digest.structure)
        let inner = "\n\(indent)  <content>\n\(indent)    <\(algorithm)>\(content)</\(algorithm)>\n\(indent)  </content>"
            + "\n\(indent)  <structure>\n\(indent)    <\(algorithm)>\(structure)</\(algorithm)>\n\(indent)  </structure>"
        guard let tag else { return inner }
        return "\n\(indent)<\(tag)>" + inner + "\n\(indent)</\(tag)>"
    }

    private static func hostname() -> String {
        let host = Host.current()
        return host.localizedName ?? host.name ?? ""
    }

    private static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
