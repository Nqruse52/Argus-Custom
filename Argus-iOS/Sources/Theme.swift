import SwiftUI

enum ArgusTheme {
    static let bgPrimary = Color(red: 0x11 / 255.0, green: 0x12 / 255.0, blue: 0x14 / 255.0)
    static let bgSecondary = Color(red: 0x1e / 255.0, green: 0x1f / 255.0, blue: 0x22 / 255.0)
    static let bgElevated = Color(red: 0x2b / 255.0, green: 0x2d / 255.0, blue: 0x31 / 255.0)
    static let cardBg = Color(red: 0x18 / 255.0, green: 0x19 / 255.0, blue: 0x1c / 255.0)
    static let border = Color.white.opacity(0.08)

    static let textPrimary = Color.white
    static let textSecondary = Color(red: 0xdb / 255.0, green: 0xde / 255.0, blue: 0xe1 / 255.0)
    static let textMuted = Color(red: 0x94 / 255.0, green: 0x9b / 255.0, blue: 0xa4 / 255.0)

    static let accent = Color.white
    static let accentText = Color(red: 0x11 / 255.0, green: 0x12 / 255.0, blue: 0x14 / 255.0)

    static let statusOk = Color(red: 0x3b / 255.0, green: 0xa5 / 255.0, blue: 0x5d / 255.0)
    static let statusWarn = Color(red: 0xfa / 255.0, green: 0xa6 / 255.0, blue: 0x1a / 255.0)
    static let statusDanger = Color(red: 0xed / 255.0, green: 0x42 / 255.0, blue: 0x45 / 255.0)
}

enum ArgusFormat {
    static func bytes(_ value: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(value)
        var idx = 0
        while v >= 1024.0 && idx < units.count - 1 {
            v /= 1024.0
            idx += 1
        }
        if idx == 0 {
            return "\(value) B"
        } else if v >= 100 {
            return String(format: "%.0f %@", v, units[idx])
        } else {
            return String(format: "%.1f %@", v, units[idx])
        }
    }

    static func speed(_ bps: UInt64) -> String {
        "\(bytes(bps))/s"
    }

    static func percent(_ value: Double) -> String {
        String(format: "%.1f%%", value)
    }

    static func uptime(_ ms: UInt64) -> String {
        let totalSec = ms / 1000
        let days = totalSec / 86400
        let hours = (totalSec % 86400) / 3600
        let mins = (totalSec % 3600) / 60
        if days > 0 {
            return "\(days)d \(hours)h \(mins)m"
        } else if hours > 0 {
            return "\(hours)h \(mins)m"
        } else {
            return "\(mins)m"
        }
    }
}
