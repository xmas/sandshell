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

    /// sbx 0.56 and 0.57 won't make their builder on the build cache 0.55
    /// left behind, and can't remove it either (docker/sbx-releases#993), so
    /// no source kit builds. From 0.58 `sbx kit builder rm` clears it; before
    /// that, a builder under another name does (`KitBuilderOverride`).
    nonisolated static func isRefusedStorage(_ message: String) -> Bool {
        message.contains("\"sbx-kit-builder\" has Kit storage") && message.contains("ownership cannot be verified")
    }

    /// Whether removing the builder and building again may be all it takes.
    nonisolated static func needsNewBuilder(_ message: String) -> Bool {
        isStuckBuilder(message) || isRefusedStorage(message)
    }
}

/// Docker's way around a builder sbx refuses to make (`KitBuildQueue.isRefusedStorage`):
/// the same image by another address, which gives the builder another name and
/// an empty cache. sbx takes it from the environment, each time it makes the
/// builder, and only from an address it allows (`KitSources`).
/// Chosen by the person (the launch failure's Use a New Builder), then kept.
enum KitBuilderOverride {
    static let variable = "SBX_KIT_BUILDER_KIT"
    static let source = "registry-1.docker.io/docker/sbx-kit-builder"
    static let image = source + ":1"
    private static let key = "kitBuilderOverride"

    static var isOn: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// `environment` for an sbx call; a builder the person set themselves stays.
    static func apply(to environment: [String: String], isOn: Bool = isOn) -> [String: String] {
        guard isOn, environment[variable] == nil else { return environment }
        return environment.merging([variable: image]) { old, _ in old }
    }
}

/// Where sbx takes kits from: its `kit.allowedSources` setting, a list of
/// address prefixes. A new install has only Docker's, and refuses a kit from
/// anywhere else, Sandshell's own published ones too.
enum KitSources {
    static let setting = "kit.allowedSources"
    /// Sandshell's published kits (`KitStore.publishedRepository`), and nothing else there.
    static let sandshell = KitStore.publishedRepository + "/"

    /// The sources sbx allows, from `sbx settings get --json kit.allowedSources`:
    /// the setting's record, its value a list (or one written as a string).
    /// Nil when it can't be read, or is empty: never write over what isn't known.
    static func allowed(in output: String) -> [String]? {
        guard let object = SbxClient.firstJSONObject(in: output),
              let record = try? JSONSerialization.jsonObject(with: Data(object.utf8)) as? [String: Any] else { return nil }
        var list = record["value"] as? [String]
        if list == nil, let text = record["value"] as? String {
            list = try? JSONDecoder().decode([String].self, from: Data(text.utf8))
        }
        return list?.isEmpty == false ? list : nil
    }

    /// Whether `sources` lets a kit at `source` in ("*" is any). A prefix
    /// ends at a `/`, as sbx has it: `ghcr.io/xmas` isn't `ghcr.io/xmas-other`.
    static func allows(_ source: String, in sources: [String]) -> Bool {
        sources.contains { prefix in
            prefix == "*" || source == prefix || source.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
        }
    }

    /// The setting's new value: `source` added to `sources`, which all stay;
    /// nil when they allow it already.
    static func adding(_ source: String, to sources: [String]) -> String? {
        guard !allows(source, in: sources) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(sources + [source])).map { String(decoding: $0, as: UTF8.self) }
    }
}
