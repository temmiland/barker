import Foundation

/// Facts about the process the app code runs in, decided once at launch.
enum AppRuntime {
    /// True while the app only hosts the unit tests (`BarkerTests`). The host then skips
    /// everything with an effect outside its own process - loading and saving the
    /// iCloud-synced account list, push registration, network sync - so a test run can
    /// never touch real accounts (see #104 for what an overwritten account list costs).
    static let isHostingTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
}
