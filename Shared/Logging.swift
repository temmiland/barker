import os

/// Barker's log, in Console.app under the subsystem `land.temmi.barker`. Mail addresses,
/// ids, payloads and server errors go in as `.private`: the system redacts them unless a
/// debugger is attached or private logging is switched on for the device - unlike the
/// `print` calls this replaced, which wrote them out in full.
extension Logger {
    private static let subsystem = "land.temmi.barker"

    static let accounts = Logger(subsystem: subsystem, category: "accounts")
    static let push = Logger(subsystem: subsystem, category: "push")
    static let sync = Logger(subsystem: subsystem, category: "sync")
    static let smime = Logger(subsystem: subsystem, category: "smime")
}
