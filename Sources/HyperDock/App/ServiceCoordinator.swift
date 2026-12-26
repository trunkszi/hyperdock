import Foundation

/// A subsystem that may only run while Accessibility is granted.
///
/// Both calls must be idempotent. That is what lets the coordinator re-assert the wanted
/// state instead of remembering which service got how far.
@MainActor
protocol AuthorizedService: AnyObject {
    func start()
    func stop()
}

/// Brings every authorized service to the state the permission calls for.
///
/// Holds no "started" flag on purpose. One flag cannot describe several services: with the
/// event tap up and the pointer monitor refused, it said "started" and the monitor was
/// never asked for again.
@MainActor
final class ServiceCoordinator {
    private let services: [any AuthorizedService]

    init(_ services: [any AuthorizedService]) {
        self.services = services
    }

    func reconcile(isAuthorized: Bool) {
        for service in services {
            if isAuthorized { service.start() } else { service.stop() }
        }
    }
}

/// Facts about the process the app finds itself in.
nonisolated enum AppRuntime {
    /// Whether this launch only exists to host the unit-test bundle.
    ///
    /// The test host is the real application under the real bundle identifier. Composed
    /// normally it would rewrite the Dock's and WindowManager's preferences, install a
    /// session-wide event tap and, on exit, consume the restore snapshots belonging to the
    /// copy the user is running.
    ///
    /// Debug only, so no environment variable can turn a shipped build inert.
    static var isHostingUnitTests: Bool {
        #if DEBUG
        isHostingUnitTests(environment: ProcessInfo.processInfo.environment)
        #else
        false
        #endif
    }

    static func isHostingUnitTests(environment: [String: String]) -> Bool {
        ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
            .contains { environment[$0] != nil }
    }
}
