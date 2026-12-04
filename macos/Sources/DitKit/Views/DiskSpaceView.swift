import SwiftUI
import AppKit
import DitKitCore

/// 内容分析区的两种视图。
private enum ContentMode: String {
    case largest
    case distribution
}

/// 磁盘空间页：所有已挂载卷的容量概览，选中卷后按需展开目录树。
struct DiskSpaceView: View {
    @State private var volumes: [VolumeInfo] = []
    @State private var selectedID: String?
    @State private var tree = DiskTreeStore()
    @State private var content = VolumeContentStore()
    @State private var analysisExpanded = true
    @State private var contentMode: ContentMode = .largest
    /// 分栏视图中从左到右已点开的目录链；第 0 列固定为卷根。
    @State private var columnPath: [DiskEntry] = []
    /// 当前高亮的条目（目录或文件）。
    @State private var selectedEntryID: String?

    private var selected: VolumeInfo? { volumes.first { $0.id == selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            volumeList
            treePane
            // 折叠时只占一行标题；展开时给足下限、按窗口高度弹性增长。
            // 目录区优先占用高度，内容分析区下限收小，保证每列能看到更多行。
            analysisPane
                .frame(minHeight: analysisExpanded ? 150 : 52,
                       idealHeight: analysisExpanded ? 210 : 52,
                       maxHeight: analysisExpanded ? .infinity : 52)
        }
        .padding(20)
        // 只约束宽度：高度交给 VStack 的弹性子项（目录树与分析区）自己吃满窗口。
        .frame(maxWidth: .infinity)
        .task { await refresh() }
        .onChange(of: selectedID) { _, newID in
            content.reset()
            columnPath = []
            selectedEntryID = nil
            guard let volume = volumes.first(where: { $0.id == newID }) else { return }
            Task { await tree.load(volume: volume) }
        }
        .onDisappear {
            tree.stop()
            content.stop()
        }
    }

    // MARK: 顶部说明

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("磁盘空间").font(.headline)
                Text("只读枚举所有已挂载卷；目录占用沿用访达式分栏，点击目录在右侧展开下一列，按占用大小降序排列，顶层全部显示；右键可在 Finder 中显示或复制路径。内容分析一次整卷遍历，同时给出七类占比与大文件排行。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await refresh() }
            } label: {
                Label("刷新卷列表", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
        }
    }

    // MARK: 卷列表

    private var volumeList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已挂载卷（\(volumes.count)）")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            // 卷少时按内容高度铺开，不留空白；卷多时才出现滚动。
            if volumes.count <= 2 {
                VStack(spacing: 6) {
                    ForEach(volumes) { volume in volumeButton(volume) }
                }
                .background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(volumes) { volume in volumeButton(volume) }
                    }
                }
                .frame(maxHeight: 170)
                .background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func volumeButton(_ volume: VolumeInfo) -> some View {
        Button {
            selectedID = volume.id
        } label: {
            volumeRow(volume)
        }
        .buttonStyle(.plain)
    }

    private func volumeRow(_ volume: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: volume.isRoot ? "internaldrive" :
                      (volume.isRemovable ? "externaldrive" : "opticaldisc"))
                    .foregroundStyle(volume.id == selectedID ? Color.accentColor : .secondary)
                Text(volume.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(volume.id == selectedID ? Color.accentColor : .primary)
                if volume.isRoot { Text("启动卷").font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                Text("已用 \(IOFormat.capacity(volume.usedBytes)) · 剩余 \(IOFormat.capacity(volume.freeBytes)) · 总量 \(IOFormat.capacity(volume.totalBytes))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            CapacityBar(ratio: volume.usedRatio)
                .frame(height: 8)
            HStack(spacing: 10) {
                Text(volume.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                if !volume.fileSystemType.isEmpty {
                    Text(volume.fileSystemType).font(.caption2).foregroundStyle(.secondary)
                }
                Text(volume.isLocal ? "本地" : "网络").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(
            volume.id == selectedID
                ? Color.accentColor.opacity(0.10)
                : Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    // MARK: 目录树

    private var treePane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("目录占用").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if let selected { Text("· \(selected.name)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if tree.isMeasuring {
                    ProgressView().controlSize(.small)
                    Button("停止统计") { tree.stop() }
                        .controlSize(.small)
                }
            }
            Text(tree.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if tree.isMeasuring && tree.progress.total > 0 {
                Text("已统计 \(tree.progress.done)/\(tree.progress.total) 个目录，完成后按大小排列")
                    .font(.caption2).foregroundStyle(.tertiary)
            }

            // 访达式分栏：每列一个目录，点目录在右侧追加下一列，可横向滚动。
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    // 第 0 列固定为卷根的顶层；随后是 columnPath 中逐级点开的目录。
                    columnView(entries: tree.rootURL.flatMap { tree.nodes[$0.path] },
                               title: selected?.name ?? "卷",
                               column: -1)
                    ForEach(Array(columnPath.enumerated()), id: \.element.id) { index, entry in
                        Divider().frame(maxHeight: .infinity)
                        columnView(entries: tree.nodes[entry.path],
                                   title: entry.name,
                                   column: index)
                    }
                }
                .padding(6)
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxHeight: .infinity)
            .background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        }
        .frame(maxWidth: .infinity, minHeight: 220, maxHeight: .infinity, alignment: .leading)
    }

    /// 单独一列：列头固定显示目录名，列内条目可点击、可右键。
    private func columnView(entries: [DiskEntry]?, title: String,
                            column: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill").font(.caption).foregroundStyle(Color.accentColor)
                Text(title).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.10))
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let entries {
                        if entries.isEmpty {
                            Text("此目录为空").font(.caption2).foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        } else {
                            ForEach(entries) { entry in
                                DiskColumnRow(entry: entry,
                                              selected: selectedEntryID == entry.path) {
                                    selectEntry(entry, column: column)
                                }
                            }
                        }
                    } else if column < 0 && tree.isReadingRoot {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在读取顶层…").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(8)
                    } else {
                        // 顶层或子目录尚未统计完成：提示进度，完成后自动填充该列。
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(tree.isMeasuring ? "正在统计占用…" : "准备统计…")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(8)
                    }
                }
                .padding(4)
            }
        }
        .frame(width: 240)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(Rectangle().stroke(Color.secondary.opacity(0.12), lineWidth: 0.5))
    }

    /// 点击某列条目：文件只高亮；目录高亮并在右侧追加/截断分栏。
    private func selectEntry(_ entry: DiskEntry, column: Int) {
        selectedEntryID = entry.path
        guard entry.isDirectory else { return }
        // 截断到所点列之后，换上新的目录链（回到上级重新选时会丢弃旧的下游列）。
        columnPath = Array(columnPath.prefix(max(0, column + 1))) + [entry]
        Task { await tree.expand(entry) }
    }

    // MARK: 内容分析（全盘大文件与类型分布）

    private var analysisPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { analysisExpanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: analysisExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2).foregroundStyle(.secondary)
                        Text("内容分析").font(.caption.weight(.semibold))
                        Text("· 全盘大文件与类型分布").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                if content.isScanning {
                    ProgressView().controlSize(.small)
                    Button(content.isStopping ? "停止中…" : "停止") { content.stop() }
                        .controlSize(.small)
                        .disabled(content.isStopping)
                } else {
                    Button(content.result == nil ? "开始扫描" : "重新扫描") {
                        guard let volume = selected else { return }
                        analysisExpanded = true
                        Task { await content.start(volume: volume) }
                    }
                    .controlSize(.small)
                    .disabled(selected == nil)
                }
            }

            if analysisExpanded {
                Text(content.status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if content.isScanning, !content.progress.currentPath.isEmpty {
                    Text("当前：\(content.progress.currentPath)")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }

            if analysisExpanded {
                Picker("", selection: $contentMode) {
                    Text("大文件").tag(ContentMode.largest)
                    Text("类型分布").tag(ContentMode.distribution)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                analysisContent
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var analysisContent: some View {
        if content.isScanning, content.result == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在遍历整卷，首次扫描可能需要数十秒到数分钟…")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let result = content.result {
            switch contentMode {
            case .largest: largestList(result)
            case .distribution: distributionList(result)
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Text("点「开始扫描」遍历整卷，一次得出两类结果：")
                Text("· 大文件排行：不必逐层点开也能找到吃空间的元凶")
                Text("· 类型分布：视频 / 音频 / 图片 / 文档 / 压缩包 / 工程文件 / 其它 七类占比")
                Text("只读文件属性、不读内容；隐藏项（.Trashes、.git 等）与无权限目录不参与统计。")
            }
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func largestList(_ result: VolumeContent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let category = content.selectedCategory {
                    HStack(spacing: 4) {
                        Circle().fill(color(for: category)).frame(width: 7, height: 7)
                        Text("仅 \(category.displayName)").font(.caption2)
                        Button {
                            content.selectedCategory = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill").font(.caption2)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
                Spacer(minLength: 4)
                Text("前 \(result.topFiles.count) 大 · 共 \(result.fileCount.formatted()) 个文件")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            let files = content.files
            if files.isEmpty {
                Text(content.selectedCategory == nil
                     ? "没有扫描到文件"
                     : "该类别下没有进入前 \(result.topFiles.count) 的文件")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                            fileRow(index: index, file: file)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    private func fileRow(index: Int, file: FileRecord) -> some View {
        HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 24, alignment: .trailing)
            Image(systemName: file.category.systemImage)
                .font(.caption2)
                .foregroundStyle(color(for: file.category))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(.system(size: 12)).lineLimit(1)
                Text(file.directory)
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(IOFormat.capacity(file.bytes))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
        .contextMenu {
            Button("在 Finder 中显示") { revealInFinder(file.path) }
            Button("复制完整路径") { copyPath(file.path) }
        }
    }

    private func distributionList(_ result: VolumeContent) -> some View {
        ScrollView {
            VStack(spacing: 5) {
                ForEach(content.stats) { stat in
                    categoryRow(stat, total: result.totalBytes)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxHeight: .infinity)
    }

    private func categoryRow(_ stat: CategoryStat, total: Int64) -> some View {
        let ratio = stat.ratio(total: total)
        return Button {
            content.selectedCategory = stat.category
            contentMode = .largest
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle().fill(color(for: stat.category)).frame(width: 8, height: 8)
                    Text(stat.category.displayName).font(.system(size: 12, weight: .medium))
                    Text("\(stat.fileCount.formatted()) 个")
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(IOFormat.capacity(stat.bytes))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.1f%%", ratio * 100))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.12))
                        Capsule()
                            .fill(color(for: stat.category).opacity(0.85))
                            .frame(width: max(2, geometry.size.width * ratio))
                    }
                }
                .frame(height: 6)
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("点击查看该类最大的文件")
    }

    private func color(for category: FileCategory) -> Color {
        switch category {
        case .video: return .blue
        case .audio: return .purple
        case .image: return .green
        case .document: return .indigo
        case .archive: return .orange
        case .project: return .teal
        case .other: return .gray
        }
    }

    private func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    // MARK: 数据

    private func refresh() async {
        content.reset()
        columnPath = []
        selectedEntryID = nil
        let found = await Task.detached(priority: .utility) {
            DiskSpaceScanner.volumes()
        }.value
        volumes = found
        if selectedID == nil || !found.contains(where: { $0.id == selectedID }) {
            selectedID = found.first?.id
        }
        if let volume = volumes.first(where: { $0.id == selectedID }) {
            await tree.load(volume: volume)
        }
    }
}

/// 分栏中的一行：目录右侧带箭头表示可继续展开，右键提供 Finder 定位与复制路径。
private struct DiskColumnRow: View {
    let entry: DiskEntry
    let selected: Bool
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill")
                .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                .font(.caption)
            Text(entry.name)
                .font(.system(size: 12.5))
                .lineLimit(1)
            Spacer(minLength: 4)
            sizeLabel
            // 箭头放在占用大小的右边，与访达列视图一致（只在目录上出现）。
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(width: 12, alignment: .trailing)
            } else {
                Spacer(minLength: 12).frame(width: 12)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            selected ? Color.accentColor.opacity(0.16) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .onTapGesture { onSelect() }
        .contextMenu {
            Button("在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            }
            Button("复制完整路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.path, forType: .string)
            }
        }
    }

    @ViewBuilder
    private var sizeLabel: some View {
        if let size = entry.size {
            Text(IOFormat.capacity(size))
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: 76, alignment: .trailing)
        } else {
            Text("—").font(.caption).foregroundStyle(.tertiary)
                .frame(width: 76, alignment: .trailing)
        }
    }
}

private struct CapacityBar: View {
    let ratio: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15))
                Capsule()
                    .fill(ratio > 0.9 ? Color.red : (ratio > 0.75 ? Color.orange : Color.accentColor))
                    .frame(width: max(0, min(1, ratio)) * geometry.size.width)
            }
        }
    }
}
