import Foundation
import SwiftData

/// SwiftData container factory for the app's bookmark schema.
///
/// The ModelContainer is created once at app launch and injected via
/// `.modelContainer(_:)`. This type centralizes the schema definition so
/// future migrations can be slotted in here with a `VersionedSchema`.
@MainActor
public enum BookmarkStore {
    public static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        let schema = Schema([ServerBookmark.self])
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: inMemory,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}
