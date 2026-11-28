import SwiftUI
import AppKit
import UniformTypeIdentifiers
import DitKitCore

/// 负责弹出独立窗口并持有窗口控制器，避免窗口被立即释放。
@MainActor
final class MHLViewerPresenter {
    static let shared = MHLViewerPresenter()

    private var windowControllers: [NSWindowController] = []
    /// 窗口 → 校验状态：窗口关闭时停止仍在后台跑的批量校验。
    private var states: [NSWindow: MHLViewerState] = [:]
    private var closeObservers: [NSWindow: NSObjectProtocol] = [:]

    /// 弹选择面板：可挑单个 `.mhl`，也可挑媒体目录（自动读其 `ascmhl/` 里最新一代）。
    func chooseAndOpen() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "查看"
        panel.message = "选择 ASC MHL 报告（.mhl），或包含 ascmhl 文件夹的媒体目录"
        panel.allowedContentTypes = [UTType(filenameExtension: "mhl") ?? .xml, .folder]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    /// 直接打开指定的 MHL 文件或媒体目录（也供结果区调用）。
    func open(_ url: URL) {
        // 清掉已关闭窗口的控制器与对应观察状态，避免长期持有 SwiftUI 视图。
        let closed = windowControllers.filter { $0.window?.isVisible == false }
        for controller in closed {
            guard let window = controller.window else { continue }
            if let observer = closeObservers.removeValue(forKey: window) {
                NotificationCenter.default.removeObserver(observer)
            }
            states.removeValue(forKey: window)
        }
        windowControllers.removeAll { $0.window?.isVisible == false }

        do {
            let document = try loadDocument(at: url)
            let state = MHLViewerState(document: document)
            let hosting = NSHostingController(rootView: MHLViewerView(state: state))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1340, height: 660),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = "MHL 报告 · \(document.url.lastPathComponent)"
            window.contentViewController = hosting
            window.setFrameAutosaveName("DitKitMHLViewer")
            window.center()
            // 窗口关闭时停止后台校验并清理观察者和引用，避免无界面空转与内存滞留。
            states[window] = state
            closeObservers[window] = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] notification in
                guard let closed = notification.object as? NSWindow else { return }
                self?.states[closed]?.cancelAll()
                if let observer = self?.closeObservers.removeValue(forKey: closed) {
                    NotificationCenter.default.removeObserver(observer)
                }
                self?.states.removeValue(forKey: closed)
            }
            let controller = NSWindowController(window: window)
            windowControllers.append(controller)
            controller.showWindow(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "无法打开 MHL 报告"
            alert.informativeText = "\(url.lastPathComponent)\n\n\(error.localizedDescription)"
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }

    /// 文件 → 直接解析；目录 → 读其 `ascmhl/` 里最新一代（直接选 ascmhl 目录也可以）。
    private func loadDocument(at url: URL) throws -> MHLDocument {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw MHLReaderError.noManifest
        }
        guard isDirectory.boolValue else { return try MHLReader.read(url) }
        let root = MHLHistory.isHistoryFolder(url) ? url.deletingLastPathComponent() : url
        return try MHLReader.readLatest(inRoot: root)
    }
}
