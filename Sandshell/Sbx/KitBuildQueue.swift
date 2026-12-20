import Foundation
import Synchronization

/// One kit build at a time.
///
/// sbx builds a source kit (a folder or a git reference) in one shared
/// builder sandbox, `sbx-kit-builder`, and sbx 0.55 mounts each build's
/// output folder at the same path in it. Builds run together take each
/// other's output (`…/kit-build/out-…/out.tar: no such file or directory`),
/// and the failed ones leave their mounts on the builder, so every build
/// after them fails the same way. Several windows making sandboxes at once
/// (a relaunch, say) did just that. So Sandshell's builds queue here, first
/// come first served, and a builder left stuck is removed and the build
/// tried once more (`SbxClient.create`, `SbxClient.kitAdd`).
actor KitBuildQueue {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Whether a build holds the builder now.
    var isBusy: Bool { busy }
    /// How many builds wait for it.
    var waiting: Int { waiters.count }

    /// Waits for the builder; the ticket hands it on when released.
    /// `onWait` is called first when another build has it.
    func acquire(onWait: (@Sendable () async -> Void)? = nil) async -> Ticket {
        if busy { await onWait?() }
        // Asked again: the build it waited on may have ended while it said so.
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        return Ticket(queue: self)
    }

    /// The next one waiting gets the builder (still busy), else it's free.
    fileprivate func handOn() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// The builder, held until `release` (later calls do nothing).
    final class Ticket: Sendable {
        private let queue: KitBuildQueue
        private let released = Mutex(false)

        fileprivate init(queue: KitBuildQueue) { self.queue = queue }

        func release() async {
            let first = released.withLock { done in
                defer { done = true }
                return !done
            }
            if first { await queue.handOn() }
        }
    }

    // MARK: What needs the builder

    /// Whether sbx builds the kit sbx is given (`KitStore.resolve`'s
    /// answer) in its builder: a folder on this Mac or a git reference, not
    /// an image it pulls from a registry.
    nonisolated static func buildsFromSource(_ resolvedRef: String) -> Bool {
        if KitStore.isLocal(resolvedRef) { return true }
        let ref = resolvedRef.lowercased()
        return ref.contains("#") || ref.hasSuffix(".git")
            || ["git@", "git://", "ssh://", "http://", "https://", "github.com/"].contains { ref.hasPrefix($0) }
    }

    /// sbx's answer when its builder is stuck: the build ran, but its output
    /// went somewhere else.
    nonisolated static func isStuckBuilder(_ message: String) -> Bool {
        message.contains("kit-build/out-") && message.contains("out.tar")
            && message.contains("no such file or directory")
    }
}
