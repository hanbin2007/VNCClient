import SwiftUI
import SwiftData
import VNCKit

@main
@MainActor
struct VNCClientApp: App {
    let container: ModelContainer

    init() {
        MainActor.assertIsolated("App.init must run on main actor")
        do {
            container = try BookmarkStore.makeContainer()
        } catch {
            fatalError("SwiftData container failed: \(error)")
        }

        // BGTask handlers must register before launch completes. The live
        // coordinator is created later (inside SessionView), so we wire the
        // BGTask closure through a shared ref it can publish into.
        CoordinatorRef.shared.reset()
        BackgroundLifecycleCoordinator.registerBackgroundTasks {
            CoordinatorRef.shared.value
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .modelContainer(container)
    }
}

/// Weak bridge between BGTask registration (at app launch, before any
/// session exists) and the live coordinator (created later, inside
/// `SessionView`). Mutations are funnelled through the main actor.
final class CoordinatorRef: @unchecked Sendable {
    static let shared = CoordinatorRef()
    private(set) var value: BackgroundLifecycleCoordinator?

    private init() {}

    @MainActor
    func set(_ coordinator: BackgroundLifecycleCoordinator?) {
        value = coordinator
    }

    @MainActor
    func reset() {
        value = nil
    }
}
