import Foundation
import OSLog

public enum VNCLog {
    public static let discovery = Logger(subsystem: subsystem, category: "discovery")
    public static let session = Logger(subsystem: subsystem, category: "session")
    public static let rendering = Logger(subsystem: subsystem, category: "rendering")
    public static let input = Logger(subsystem: subsystem, category: "input")
    public static let persistence = Logger(subsystem: subsystem, category: "persistence")
    public static let background = Logger(subsystem: subsystem, category: "background")

    private static let subsystem = Bundle.main.bundleIdentifier ?? "dev.local.VNCClient"
}
