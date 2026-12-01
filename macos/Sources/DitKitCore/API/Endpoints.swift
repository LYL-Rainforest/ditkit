import Foundation

public enum Endpoints {
    public static let health = "/api/v1/health"
    public static let shutdown = "/api/v1/shutdown"

    /// force 用于设备插拔后的手动刷新：让后端绕过 30 秒扫描缓存。
    public static func disks(force: Bool = false) -> String {
        force ? "/api/v1/disks?force=1" : "/api/v1/disks"
    }

    public static func smart(device: String) -> String {
        let encoded = device.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? device
        return "/api/v1/smart?device=\(encoded)"
    }
}
