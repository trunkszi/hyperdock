import Foundation
import Testing
@testable import HyperDock

private final class FakeService: AuthorizedService {
    private(set) var isRunning = false
    private(set) var startAttempts = 0
    /// How many starts are refused before one succeeds, as a missing monitor would be.
    var refusals = 0

    func start() {
        guard !isRunning else { return }
        startAttempts += 1
        guard refusals == 0 else { refusals -= 1; return }
        isRunning = true
    }

    func stop() { isRunning = false }
}

@Test func aServiceThatFailedToStartIsRetriedWhileItsPeerRuns() {
    let watcher = FakeService(), manager = FakeService()
    watcher.refusals = 1
    let coordinator = ServiceCoordinator([watcher, manager])

    coordinator.reconcile(isAuthorized: true)
    #expect(!watcher.isRunning)
    #expect(manager.isRunning)

    coordinator.reconcile(isAuthorized: true)
    #expect(watcher.isRunning)
    #expect(manager.startAttempts == 1)
}

@Test func revokingAuthorizationStopsEveryServiceAndGrantingItAgainRestartsThem() {
    let services = [FakeService(), FakeService()]
    let coordinator = ServiceCoordinator(services)
    coordinator.reconcile(isAuthorized: true)
    coordinator.reconcile(isAuthorized: false)
    #expect(services.allSatisfy { !$0.isRunning })
    coordinator.reconcile(isAuthorized: true)
    #expect(services.allSatisfy { $0.isRunning && $0.startAttempts == 2 })
}

@Test func theTestHostNeverComposesTheRealApplication() {
    #expect(AppRuntime.isHostingUnitTests)
    #expect(!AppRuntime.isHostingUnitTests(environment: ["HOME": "/Users/someone"]))

    let delegate = AppDelegate()
    delegate.applicationDidFinishLaunching(
        Notification(name: Notification.Name("HyperDockTests.launch")))
    #expect(!delegate.isComposed)
}
