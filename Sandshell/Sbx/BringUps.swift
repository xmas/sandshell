import Foundation

/// Sandbox bring-ups in flight, by sandbox name, one at a time per name:
/// shared by every window (`WorkspaceController.bringUps`), since sbx names
/// are global and the windows on one folder share its sandboxes.
@MainActor
final class BringUps {
    /// An in-flight bring-up, and the window (controller) that started it.
    struct Entry {
        let task: Task<Void, Error>
        let owner: ObjectIdentifier
    }

    private var inflight: [String: Entry] = [:]
    private var started: [String: Int] = [:]

    /// The bring-up in flight for `name`, if any.
    subscript(name: String) -> Entry? { inflight[name] }

    /// How many bring-ups `name` has had (a status poll that spans one drops its answer).
    func startedCount(_ name: String) -> Int? { started[name] }

    /// Run `work` as `name`'s bring-up: the one in flight until it ends.
    /// Callers wait out any other first (`waitUntilIdle`), with no suspension
    /// between, or two would run at once.
    func run(_ name: String, owner: ObjectIdentifier,
             _ work: @escaping @MainActor () async throws -> Void) async throws {
        let task = Task { @MainActor in try await work() }
        inflight[name] = Entry(task: task, owner: owner)
        started[name, default: 0] += 1
        defer { drop(task, name) }
        try await task.value
    }

    /// Wait for `entry` to end, then take it off the list if it's still there.
    /// Its `run` does that too, but only once the main actor gets back to it,
    /// and a caller that waits and looks again in a loop never lets it:
    /// awaiting a finished task returns without suspending, so the loop spun
    /// on the main thread for good (0.2.72, opening a window during a bring-up).
    func waitOut(_ entry: Entry, _ name: String) async {
        _ = try? await entry.task.value
        drop(entry.task, name)
    }

    /// Wait until no bring-up of `name` is in flight: after each, another
    /// waiter may have started its own meanwhile.
    func waitUntilIdle(_ name: String) async {
        while let entry = inflight[name] { await waitOut(entry, name) }
    }

    /// Only that bring-up's entry: a later one in its place stays.
    private func drop(_ task: Task<Void, Error>, _ name: String) {
        if inflight[name]?.task == task { inflight[name] = nil }
    }
}
