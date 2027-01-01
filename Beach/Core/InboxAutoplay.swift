import Foundation

@MainActor
final class InboxAutoplay {
    private var autoJumpedEmbyIDs: Set<String> = []

    // Reserve across suspension so polling and submission cannot both play
    // the same import. Only a completed handoff consumes its automatic play.
    func perform(taskID: String?, handoff: () async throws -> Void) async rethrows {
        guard let taskID else { try await handoff(); return }
        guard autoJumpedEmbyIDs.insert(taskID).inserted else { return }
        do {
            try await handoff()
        } catch {
            autoJumpedEmbyIDs.remove(taskID)
            throw error
        }
    }
}
