import Foundation

/// A subagent a Claude session started (the Agent/Task tool): Claude Code
/// keeps its transcript beside the session's, under
/// `<session>/subagents/agent-<id>.jsonl`, with `agent-<id>.meta.json`
/// (`agentType`, `description`).
struct SubagentInfo: Identifiable, Equatable, Sendable {
    enum State: String, Sendable { case running, done, failed, stopped }
    let id: String
    let sessionID: UUID
    let title: String
    let agentType: String?
    let transcript: URL
    let startedAt: Date
    var lastWrite: Date
    var state: State

    var isRunning: Bool { state == .running }
}

extension SubagentInfo {
    /// A workflow agent's run folder: its transcript is
    /// `subagents/workflows/<run id>/agent-<id>.jsonl` (a subagent's sits in
    /// `subagents/` itself). Its state is the run journal's, not the transcript's.
    var workflowRunDir: URL? {
        let dir = transcript.deletingLastPathComponent()
        return dir.lastPathComponent.hasPrefix("wf_") && dir.deletingLastPathComponent().lastPathComponent == "workflows"
            ? dir : nil
    }
}

extension SubagentInfo.State {
    /// A workflow agent's, for its transcript window.
    init(_ state: WorkflowRun.Agent.State) {
        switch state {
        case .running: self = .running
        case .done: self = .done
        case .failed: self = .failed
        }
    }

    /// A background subagent's, from the task the background-task monitor tracks.
    init(_ state: BackgroundTask.State) {
        switch state {
        case .running: self = .running
        case .completed: self = .done
        case .failed: self = .failed
        case .stopped: self = .stopped
        }
    }
}

/// What was read from a file, kept while the file is unchanged (the same
/// size and modification date). The subagent poll looks at every Claude
/// session's subagents and workflows every 3 s, and nearly all of them are
/// long finished: it rereads only the files that changed. `sweep` after each
/// poll drops what it didn't ask for (files gone, sessions closed).
final class FileReadCache: @unchecked Sendable {
    private struct Entry {
        let size: UInt64
        let modified: Date
        let value: Any
        var sweep: Int
    }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var generation = 0
    #if DEBUG
    private(set) var reads = 0
    #endif

    /// `read(url)`, or what it gave the last time while the file's the same.
    /// `kind` keeps different reads of one file apart.
    func value<T>(_ url: URL, kind: String, read: (URL) -> T) -> T {
        let path = url.path(percentEncoded: false)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value, let modified = attrs[.modificationDate] as? Date
        else { return read(url) }
        let key = kind + "\u{0}" + path
        let cached: T? = lock.withLock {
            guard let entry = entries[key], entry.size == size, entry.modified == modified,
                  let value = entry.value as? T else { return nil }
            entries[key]?.sweep = generation
            return value
        }
        if let cached { return cached }
        let value = read(url)
        lock.withLock {
            entries[key] = Entry(size: size, modified: modified, value: value, sweep: generation)
            #if DEBUG
            reads += 1
            #endif
        }
        return value
    }

    /// A poll's over: what it didn't ask for goes.
    func sweep() {
        lock.withLock {
            entries = entries.filter { $0.value.sweep == generation }
            generation += 1
        }
    }

    var count: Int { lock.withLock { entries.count } }
}

enum SubagentScanner {
    /// The session's subagents, oldest first. Blocks: call off main.
    /// `known`: what the background-task monitor already knows (state wins).
    /// `parentWorkingSince`: when the session's current turn began (nil: it isn't working).
    /// `cache`: what's been read before (a finished subagent's transcript, its
    /// meta), so an unchanged file isn't read again.
    nonisolated static func scan(sessionID: UUID, transcript: URL, known: [String: BackgroundTask.State] = [:],
                                 parentWorkingSince: Date? = nil, now: Date = .now,
                                 cache: FileReadCache? = nil) -> [SubagentInfo] {
        let dir = transcript.deletingPathExtension().appending(path: "subagents", directoryHint: .isDirectory)
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path(percentEncoded: false)) else { return [] }
        return names.filter { $0.hasPrefix("agent-") && $0.hasSuffix(".jsonl") }.compactMap { name -> SubagentInfo? in
            let id = String(name.dropFirst("agent-".count).dropLast(".jsonl".count))
            let url = dir.appending(path: name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path(percentEncoded: false)) else { return nil }
            let modified = attrs[.modificationDate] as? Date ?? now
            let created = attrs[.creationDate] as? Date ?? modified
            let metaURL = dir.appending(path: "agent-\(id).meta.json")
            let (description, type) = cache?.value(metaURL, kind: "meta", read: Self.meta) ?? Self.meta(metaURL)
            let state = known[id].map { SubagentInfo.State($0) }
                ?? Self.state(url, lastWrite: modified, parentWorkingSince: parentWorkingSince, now: now,
                              finished: { cache?.value($0, kind: "finished", read: Self.finished) ?? Self.finished($0) })
            return SubagentInfo(id: id, sessionID: sessionID, title: description ?? type ?? "Subagent",
                                agentType: type, transcript: url, startedAt: created, lastWrite: modified, state: state)
        }
        .sorted { $0.startedAt < $1.startedAt }
    }

    /// The state of a subagent no background task tracks (a foreground one),
    /// from its transcript: done once its turn ended. Until then its session's
    /// turn waits on it, so it's running while that turn is (if it's written
    /// since the turn began: an earlier turn's was cut off), however long it's
    /// quiet; otherwise for 90 s after its last write, then it was stopped.
    nonisolated static func state(_ url: URL, lastWrite: Date, parentWorkingSince: Date?,
                                  now: Date = .now, finished: (URL) -> Bool = SubagentScanner.finished) -> SubagentInfo.State {
        if finished(url) { return .done }
        if let since = parentWorkingSince, lastWrite >= since { return .running }
        return now.timeIntervalSince(lastWrite) > 90 ? .stopped : .running
    }

    /// A subagent's meta file: its description and agent type.
    nonisolated static func meta(_ url: URL) -> (description: String?, type: String?) {
        let meta = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        func text(_ key: String) -> String? {
            (meta[key] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        return (text("description"), text("agentType"))
    }

    /// Its turn ended (the subagent is done): its last assistant message
    /// stopped for good, or a tool that ends the turn answered after it
    /// (`"toolEndsTurn": true` — Claude Code 2.1.286+ hands a subagent's report
    /// back with SubagentHandback, and a workflow agent's with StructuredOutput,
    /// and writes no end_turn after). Other user lines (tool results, a message
    /// that resumes it) are passed over. Reads the file's tail, widened while
    /// it holds no whole line that says (a long final report runs well past 16 KB).
    nonisolated static func finished(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        var window: UInt64 = 16_384
        while true {
            let start = size > window ? size - window : 0
            try? fh.seek(toOffset: start)
            guard var data = try? fh.readToEnd() else { return false }
            // Past the file's start, the window's first line is cut: skip it.
            if start > 0 { data = data.firstIndex(of: 0x0A).map { data[data.index(after: $0)...] } ?? Data() }
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
                guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                if o["type"] as? String == "user", o["toolEndsTurn"] as? Bool == true { return true }
                guard o["type"] as? String == "assistant", let m = o["message"] as? [String: Any] else { continue }
                return (m["stop_reason"] as? String).map(TranscriptReader.claudeTurnEndingStopReasons.contains) ?? false
            }
            guard start > 0, window < 4 << 20 else { return false }
            window *= 4
        }
    }

    /// The subagent's transcript as chat items (its prompt, replies, tool calls).
    /// Decoded leniently: a read mid-write can end inside a character, and that
    /// half-written last line is skipped like any other unfinished one.
    nonisolated static func items(_ url: URL) -> [ChatItem] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return items(from: ClaudeTranscriptTail.parse(String(decoding: data, as: UTF8.self), sidechains: true).events)
    }

    nonisolated static func items(from events: [ClaudeTranscriptTail.Event]) -> [ChatItem] {
        var items: [ChatItem] = []
        var tools: [String: Int] = [:]
        for event in events {
            switch event {
            // Numbered by position, so rereading the growing transcript keeps
            // its id (the viewer updates in place instead of starting over).
            case .user(let text, _):
                let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", items.count))!
                items.append(.user(id: id, text: text, attachments: []))
            case .stopped:
                let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", items.count))!
                items.append(.notice(id: id, text: ChatItem.stoppedText, isError: false))
            case .text(let mid, let text):
                if case .agentText(let id, let t)? = items.last, ChatItem.id(id, isOfMessage: mid) {
                    items[items.count - 1] = .agentText(id: id, text: t + "\n\n" + text)
                } else {
                    items.append(.agentText(id: ChatItem.newID(forMessage: mid, thought: false, in: items), text: text))
                }
            case .thought(let mid, let text): items.append(.thought(id: "\(mid)-\(items.count)", text: text))
            case .toolUse(let call):
                tools[call.id] = items.count
                items.append(.tool(call))
            case .toolResult(let id, let output, let images, let failed):
                guard let i = tools[id], case .tool(var call) = items[i] else { continue }
                call.status = failed ? "failed" : "completed"
                call.output = output
                call.images = images
                items[i] = .tool(call)
            }
        }
        return items
    }
}
