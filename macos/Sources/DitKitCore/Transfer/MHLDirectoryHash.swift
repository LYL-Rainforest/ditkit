import Foundation

/// ASC MHL 官方目录哈希（content / structure）。
///
/// 参考 ascmitc/mhl 的 `ascmhl/hasher.py` `DirectoryHashContext` 与
/// `ascmhl/traverse.py` `post_order_lexicographic`：
/// - 文件：content = 文件哈希；structure = H(文件名 UTF-8 + bytes(content))
/// - 子目录：content = 子目录 content；structure = H(目录名 UTF-8 + bytes(子目录 structure))
/// - 目录：content = H(sorted(子项 content 的字节))；structure = H(sorted(子项 structure 的字节))
/// - `H(sorted(list))` = 把哈希字符串按字典序排好，逐个解码成字节喂给同一个哈希器
///
/// 本实现只支持 DitKit 实际会写进清单的两种算法：xxh128 / md5。
public enum MHLDirectoryHash {
    public struct Digest: Sendable {
        /// xsd 元素名：xxh128 / md5。
        public let algorithm: String
        public let content: String
        public let structure: String
    }

    public struct Result: Sendable {
        /// 根目录哈希（写进 processinfo/roothash）。
        public let root: Digest?
        /// 每个子目录一条，路径相对 root，按字典序。
        public let directories: [(path: String, digest: Digest)]
    }

    /// 从清单条目计算目录哈希。
    /// - parameter entries: `(相对路径, 哈希值)`，相对 root；哈希值必须与 `algorithm` 同格式。
    public static func compute(
        entries: [(path: String, hashValue: String)],
        algorithm: String
    ) -> Result {
        let format = Format(rawValue: algorithm.lowercased())
        guard let format, !entries.isEmpty else {
            return Result(root: nil, directories: [])
        }

        var files: [FileNode] = []
        for entry in entries {
            let path = normalize(entry.path)
            guard !path.isEmpty else { continue }
            files.append(FileNode(path: path, hash: entry.hashValue))
        }
        guard !files.isEmpty else { return Result(root: nil, directories: []) }

        let tree = buildTree(files)
        let digests = digestTree(tree, format: format)
        let dirs = digests.filter { !$0.key.isEmpty }
            .sorted { $0.key < $1.key }
            .map { (path: $0.key, digest: $0.value) }
        return Result(root: digests[""] ?? nil, directories: dirs)
    }

    /// 单个文件的 structure 哈希：H(文件名 + bytes(content))。
    /// 供外部实现目录哈希复算时单独使用。
    public static func structureHash(
        name: String, contentHash: String, algorithm: String
    ) -> String? {
        guard let format = Format(rawValue: algorithm.lowercased()),
              let bytes = decode(contentHash, format: format) else { return nil }
        return hash(Data(name.utf8) + Data(bytes), format: format)
    }

    /// 哈希列表合成：字典序排序 → 解码成字节 → 依次喂给哈希器。
    public static func hashOfHashes(_ hashes: [String], algorithm: String) -> String? {
        guard let format = Format(rawValue: algorithm.lowercased()) else { return nil }
        var hasher = Hasher(format: format)
        for value in hashes.sorted() {
            guard let bytes = decode(value, format: format) else { return nil }
            hasher.update(Data(bytes))
        }
        return hasher.finalize()
    }

    // MARK: - 树

    private struct FileNode {
        let path: String
        let hash: String
    }

    private final class DirNode {
        let name: String
        var files: [FileNode] = []
        var children: [String: DirNode] = [:]
        init(name: String) { self.name = name }
    }

    private static func normalize(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .filter { !$0.isEmpty && $0 != "." }
            .joined(separator: "/")
    }

    private static func buildTree(_ files: [FileNode]) -> DirNode {
        let root = DirNode(name: "")
        for file in files {
            let parts = file.path.split(separator: "/").map(String.init)
            var node = root
            for part in parts.dropLast() {
                if node.children[part] == nil { node.children[part] = DirNode(name: part) }
                node = node.children[part]!
            }
            node.files.append(FileNode(path: parts.last ?? file.path, hash: file.hash))
        }
        return root
    }

    /// 后序遍历：返回 `[目录相对路径: 目录哈希]`，空字符串代表 root。
    private static func digestTree(
        _ node: DirNode, format: Format
    ) -> [String: Digest] {
        var result: [String: Digest] = [:]

        func walk(_ dir: DirNode, prefix: String) -> Digest {
            var contentHashes: [String] = []
            var structureHashes: [String] = []

            for file in dir.files.sorted(by: { $0.path < $1.path }) {
                contentHashes.append(file.hash)
                if let bytes = decode(file.hash, format: format) {
                    structureHashes.append(hash(Data(file.path.utf8) + Data(bytes), format: format))
                }
            }

            for name in dir.children.keys.sorted() {
                let child = dir.children[name]!
                let childPath = prefix.isEmpty ? name : "\(prefix)/\(name)"
                let childDigest = walk(child, prefix: childPath)
                result[childPath] = childDigest
                contentHashes.append(childDigest.content)
                if let bytes = decode(childDigest.structure, format: format) {
                    structureHashes.append(hash(Data(name.utf8) + Data(bytes), format: format))
                }
            }

            return Digest(
                algorithm: format.rawValue,
                content: hashOfHashes(contentHashes, algorithm: format.rawValue)
                    ?? String(repeating: "0", count: format.hexLength),
                structure: hashOfHashes(structureHashes, algorithm: format.rawValue)
                    ?? String(repeating: "0", count: format.hexLength)
            )
        }

        result[""] = walk(node, prefix: "")
        return result
    }

    // MARK: - 哈希原语

    private enum Format: String {
        case xxh128
        case md5

        var hexLength: Int { self == .xxh128 ? 32 : 32 }
    }

    private struct Hasher {
        let format: Format
        private var inner: IncrementalHasher

        init(format: Format) {
            self.format = format
            self.inner = try! IncrementalHasher(algorithm: format == .xxh128 ? .xxHash128 : .md5)
        }

        mutating func update(_ data: Data) { inner.update(data) }
        func finalize() -> String { inner.finalize() }
    }

    private static func hash(_ data: Data, format: Format) -> String {
        var hasher = Hasher(format: format)
        hasher.update(data)
        return hasher.finalize()
    }

    /// 把 MHL 哈希字符串解码成字节（hash-of-hash-list 的输入）。
    private static func decode(_ value: String, format: Format) -> [UInt8]? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == format.hexLength,
              trimmed.allSatisfy({ $0.isHexDigit }) else { return nil }
        var bytes: [UInt8] = []
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let next = trimmed.index(index, offsetBy: 2)
            guard let byte = UInt8(trimmed[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
