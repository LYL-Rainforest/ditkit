import Foundation
import Observation

public enum ConnectionState: String, Sendable {
    case idle
    case connecting
    case connected
    case failed
}

@MainActor
@Observable
public final class AppState {
    public var connection: ConnectionState = .idle
    public var statusMessage: String = "尚未连接本机采集后端"
    public var health: HealthResponse?
    public var disks: [DiskDTO] = []
    public var unsupportedDisks: [UnsupportedDiskDTO] = []
    public var selectedDiskID: String?
    public var report: ReportDTO?
    public var errorMessage: String?
    /// 设备插拔等一次性提示，与错误分开显示，避免用红色错误样式展示正常事件。
    public var noticeMessage: String?

    @ObservationIgnored private var client: APIClient?

    public init() {}

    public func connect(forceRefresh: Bool = false) async {
        connection = .connecting
        statusMessage = "正在连接本机采集后端…"
        errorMessage = nil
        do {
            // 安装包模式：先确保内嵌的 ditkitd 已启动（开发态会自动跳过）。
            try await DaemonController.shared.ensureRunning()
            let runtime = try RuntimeStore.load()
            let api = try APIClient(runtime: runtime)
            client = api
            let h: HealthResponse = try await api.request(Endpoints.health)
            health = h
            connection = .connected
            statusMessage = "已连接 · 后端版本 \(h.version) · smartctl：\(h.smartctl)"
            await refreshDisks(force: forceRefresh)
        } catch {
            connection = .failed
            statusMessage = "连接失败"
            errorMessage = "\(error.localizedDescription)。请确认已安装 smartmontools（brew install smartmontools）后重新连接。"
        }
    }

    public func refreshDisks(force: Bool = false) async {
        guard let client else { return }
        do {
            let result: DisksResponse = try await client.request(Endpoints.disks(force: force))
            let previousID = selectedDiskID
            disks = result.disks
            unsupportedDisks = result.unsupportedDisks

            let selectedVanished = previousID != nil
                && !result.disks.contains(where: { $0.id == previousID })
            if selectedVanished {
                // 旧盘已拔出：不再展示它的最后一次采样，避免误读成当前状态。
                report = nil
                selectedDiskID = result.disks.first?.id
            } else if selectedDiskID == nil || !result.disks.contains(where: { $0.id == selectedDiskID }) {
                selectedDiskID = result.disks.first?.id
            }

            if let id = selectedDiskID {
                await selectDisk(id)
            } else {
                report = nil
                if !result.unsupportedDisks.isEmpty {
                    errorMessage = "检测到的 \(result.unsupportedDisks.count) 块磁盘硬件不支持 SMART，详见下方说明"
                } else {
                    errorMessage = "smartctl 未发现可读取 SMART 的磁盘"
                }
            }

            // 放在 selectDisk 之后：用户手动切换磁盘时会清掉提示，这里再按插拔结果设置。
            if selectedVanished {
                noticeMessage = selectedDiskID == nil
                    ? "原选中的磁盘已移除，当前没有可读取 SMART 的磁盘"
                    : "原选中的磁盘已移除，已切换到 \(result.disks.first?.label ?? "")"
            }
        } catch {
            errorMessage = "读取磁盘列表失败：\(error.localizedDescription)"
        }
    }

    public func selectDisk(_ id: String) async {
        selectedDiskID = id
        noticeMessage = nil // 用户主动切换磁盘，插拔提示已完成使命
        guard let client else { return }
        do {
            let rep: ReportDTO = try await client.request(Endpoints.smart(device: id))
            report = rep
            // 趋势数据随每次成功采样落盘；60 秒内的重复刷新会自动去重。
            SMARTHistory.record(rep)
            errorMessage = nil
        } catch {
            errorMessage = "读取 SMART 报告失败：\(error.localizedDescription)"
        }
    }
}
