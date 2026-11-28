import Foundation

// MARK: - 文件类型粗分类

/// 按扩展名把素材粗分为七类，用于「类型分布」占比统计。
/// 只看扩展名、不读内容，所以对任何文件系统都适用，也不会因为媒体文件损坏而失败。
public enum FileCategory: String, CaseIterable, Sendable, Identifiable {
    case video
    case audio
    case image
    case document
    case archive
    case project
    case other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .video: return "视频"
        case .audio: return "音频"
        case .image: return "图片"
        case .document: return "文档"
        case .archive: return "压缩包"
        case .project: return "工程文件"
        case .other: return "其它"
        }
    }

    public var systemImage: String {
        switch self {
        case .video: return "film"
        case .audio: return "waveform"
        case .image: return "photo"
        case .document: return "doc.text"
        case .archive: return "archivebox"
        case .project: return "slider.horizontal.3"
        case .other: return "square.dashed"
        }
    }

    /// 扩展名 → 类别。键为小写、不含点，每个键只出现一次。
    public static let extensionMap: [String: FileCategory] = {
        let table: [(FileCategory, [String])] = [
            (.video, ["mov", "mp4", "m4v", "mxf", "mkv", "avi", "mts", "m2ts",
                      "mpg", "mpeg", "webm", "r3d", "braw", "crm", "ari",
                      "cine", "yuv", "dv", "flv", "wmv", "3gp", "ts"]),
            (.audio, ["wav", "aif", "aiff", "aifc", "mp3", "m4a", "flac", "caf",
                      "ogg", "aac", "bwf", "w64", "opus", "aepx"]),
            (.image, ["jpg", "jpeg", "png", "tif", "tiff", "heic", "heif", "gif",
                      "bmp", "webp", "exr", "dpx", "tga", "psd", "dng",
                      "cr2", "cr3", "nef", "arw", "raf", "rw2", "srw"]),
            (.document, ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
                         "txt", "rtf", "csv", "tsv", "md", "pages", "numbers",
                         "key", "odt", "xlsm"]),
            (.archive, ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "tgz",
                        "dmg", "iso", "z", "lz4"]),
            (.project, ["prproj", "aep", "drp", "fcpxml", "xml", "aaf", "edl",
                        "ale", "otio", "rpp", "blend", "c4d", "nk", "prcomp",
                        "kdenlive", "mlt", "motn", "json"]),
            (.other, [])
        ]
        var map: [String: FileCategory] = [:]
        for (category, extensions) in table {
            for ext in extensions where map[ext] == nil {
                map[ext] = category
            }
        }
        return map
    }()

    /// 由扩展名（可带前导点、可大写）判定类别，未知一律归入「其它」。
    public init(ext: String) {
        let key = ext
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        self = Self.extensionMap[key] ?? .other
    }
}

// MARK: - 结果模型

/// 单个文件：一条大文件排行记录。
public struct FileRecord: Sendable, Equatable, Identifiable {
    public let path: String
    public let name: String
    public let bytes: Int64
    public let category: FileCategory

    public var id: String { path }
    public var directory: String { (path as NSString).deletingLastPathComponent }

    public init(path: String, name: String, bytes: Int64, category: FileCategory) {
        self.path = path
        self.name = name
        self.bytes = bytes
        self.category = category
    }
}

/// 一个类别的汇总：总占用、文件数。
public struct CategoryStat: Sendable, Equatable, Identifiable {
    public let category: FileCategory
    public let bytes: Int64
    public let fileCount: Int

    public var id: String { category.rawValue }

    public init(category: FileCategory, bytes: Int64, fileCount: Int) {
        self.category = category
        self.bytes = bytes
        self.fileCount = fileCount
    }

    /// 该类占全盘已统计字节的比例。
    public func ratio(total: Int64) -> Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(bytes) / Double(total)))
    }
}

/// 扫描过程中的进度快照（每 2000 个文件上报一次，避免主线程被刷屏）。
public struct ScanProgress: Sendable, Equatable {
    public let fileCount: Int
    public let totalBytes: Int64
    public let currentPath: String

    public init(fileCount: Int = 0, totalBytes: Int64 = 0, currentPath: String = "") {
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.currentPath = currentPath
    }
}

/// 一次整卷扫描的完整结果：TOP N 大文件 + 七类占比 + 总量。
public struct VolumeContent: Sendable, Equatable {
    public let rootPath: String
    /// 按字节降序，最多 `topLimit` 条。
    public let topFiles: [FileRecord]
    /// 按字节降序，含所有类别（无文件的类别也会给出 0 值）。
    public let categories: [CategoryStat]
    public let totalBytes: Int64
    public let fileCount: Int
    /// 无权限或读取失败而跳过的目录数。
    public let skippedDirectories: Int
    public let elapsedSeconds: Double
    public let wasCancelled: Bool

    public init(rootPath: String, topFiles: [FileRecord], categories: [CategoryStat],
                totalBytes: Int64, fileCount: Int, skippedDirectories: Int,
                elapsedSeconds: Double, wasCancelled: Bool) {
        self.rootPath = rootPath
        self.topFiles = topFiles
        self.categories = categories
        self.totalBytes = totalBytes
        self.fileCount = fileCount
        self.skippedDirectories = skippedDirectories
        self.elapsedSeconds = elapsedSeconds
        self.wasCancelled = wasCancelled
    }

    public var isEmpty: Bool { fileCount == 0 }

    public func category(_ category: FileCategory) -> CategoryStat {
        categories.first { $0.category == category }
            ?? CategoryStat(category: category, bytes: 0, fileCount: 0)
    }

    /// 某一类别下最大的若干文件（从 TOP N 里筛，不重新扫描）。
    public func largest(_ category: FileCategory, limit: Int = 20) -> [FileRecord] {
        topFiles.filter { $0.category == category }.prefix(max(0, limit)).map { $0 }
    }
}

// MARK: - 扫描器

/// 整卷文件枚举：**一次遍历同时产出**大文件排行与类型汇总。
/// 只读属性、不读文件内容，不执行外部命令、不需要 root。
public enum VolumeContentScanner {
    /// 每扫描这么多个文件回调一次进度。
    public static let progressInterval = 2_000

    /// 扫描整卷。
    /// - parameter topLimit: 大文件排行保留的条数（按字节降序）。
    /// - parameter isCancelled: 返回 true 时尽快停下，并返回已统计的部分结果。
    /// - parameter onProgress: 进度回调，在调用线程同步执行。
    public static func scan(
        root: URL,
        topLimit: Int = 50,
        isCancelled: () -> Bool = { false },
        onProgress: (ScanProgress) -> Void = { _ in }
    ) -> VolumeContent {
        let started = Date()
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let exclusions = excludedRelativePaths(forRoot: rootPath)
        let limit = max(0, topLimit)

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .fileSizeKey, .totalFileAllocatedSizeKey, .fileResourceIdentifierKey
        ]

        var top: [FileRecord] = []
        var bytesByCategory: [FileCategory: Int64] = [:]
        var countByCategory: [FileCategory: Int] = [:]
        var totalBytes: Int64 = 0
        var fileCount = 0
        var cancelled = false
        // 硬链接在磁盘上只占一份空间，用 fileResourceIdentifier（含 dev + inode）去重，
        // 否则同一份素材被链接两次就会在统计里翻倍。
        var seenIdentifiers = Set<AnyHashable>()
        let skipCounter = SkipCounter()

        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in
                // 无权限目录（系统卷上的 SIP 保护目录等）直接跳过，不中断整次扫描。
                skipCounter.bump()
                return true
            }
        ) else {
            return VolumeContent(
                rootPath: rootPath, topFiles: [], categories: emptyCategories(),
                totalBytes: 0, fileCount: 0, skippedDirectories: 0,
                elapsedSeconds: Date().timeIntervalSince(started), wasCancelled: false
            )
        }

        while let url = enumerator.nextObject() as? URL {
            if isCancelled() {
                cancelled = true
                break
            }

            // 卷内其它挂载点（系统卷上的 /System/Volumes、/Volumes 等）会重复统计同一批文件，
            // 枚举到就整棵子树跳过。
            if !exclusions.isEmpty,
               let rel = relativePath(url.path, prefix: rootPrefix),
               exclusions.contains(where: { rel == $0 || rel.hasPrefix($0 + "/") }) {
                enumerator.skipDescendants()
                continue
            }

            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true else { continue }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else { continue }

            if let identifier = values.fileResourceIdentifier as? NSObject,
               !seenIdentifiers.insert(AnyHashable(identifier)).inserted {
                continue
            }

            let bytes = max(0, Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0))
            let category = FileCategory(ext: url.pathExtension)

            fileCount += 1
            totalBytes += bytes
            bytesByCategory[category, default: 0] += bytes
            countByCategory[category, default: 0] += 1

            if limit > 0, bytes > 0 {
                if top.count < limit {
                    insertRanked(FileRecord(path: url.path, name: url.lastPathComponent,
                                            bytes: bytes, category: category), into: &top)
                } else if let smallest = top.last, bytes > smallest.bytes {
                    top.removeLast()
                    insertRanked(FileRecord(path: url.path, name: url.lastPathComponent,
                                            bytes: bytes, category: category), into: &top)
                }
            }

            if fileCount % progressInterval == 0 {
                onProgress(ScanProgress(fileCount: fileCount, totalBytes: totalBytes,
                                        currentPath: url.path))
            }
        }

        let skipped = skipCounter.count

        let categories = FileCategory.allCases
            .map { CategoryStat(category: $0,
                                bytes: bytesByCategory[$0] ?? 0,
                                fileCount: countByCategory[$0] ?? 0) }
            .sorted { $0.bytes > $1.bytes }

        return VolumeContent(
            rootPath: rootPath,
            topFiles: top,
            categories: categories,
            totalBytes: totalBytes,
            fileCount: fileCount,
            skippedDirectories: skipped,
            elapsedSeconds: Date().timeIntervalSince(started),
            wasCancelled: cancelled
        )
    }

    // MARK: - 内部

    /// 保序插入：始终维持字节降序，长度由调用方控制。
    private static func insertRanked(_ record: FileRecord, into list: inout [FileRecord]) {
        let index = list.firstIndex { $0.bytes < record.bytes } ?? list.count
        list.insert(record, at: index)
    }

    /// 相对根目录的路径（不含前导斜杠）；不在根目录下则返回 nil。
    private static func relativePath(_ path: String, prefix: String) -> String? {
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    /// 根为 `/` 时要排除的卷内挂载点：它们指向同一批文件，重复统计会让占比失真。
    /// 扫的是外置卷（root 不是 `/`）时无需排除。
    private static func excludedRelativePaths(forRoot rootPath: String) -> [String] {
        rootPath == "/" ? ["System/Volumes", "Volumes", "dev"] : []
    }

    private static func emptyCategories() -> [CategoryStat] {
        FileCategory.allCases.map { CategoryStat(category: $0, bytes: 0, fileCount: 0) }
    }
}

/// 枚举器的错误回调可能来自任意线程，用加锁的小盒子计数。
private final class SkipCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func bump() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
