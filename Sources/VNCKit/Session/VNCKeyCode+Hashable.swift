import RoyalVNCKit

/// VNCKeyCode ships as `Equatable`; we need `Hashable` to store it in
/// `Set<VNCKeyCode>` for the sticky modifier lock state.
extension RoyalVNCKit.VNCKeyCode: @retroactive Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(rawValue)
    }
}
