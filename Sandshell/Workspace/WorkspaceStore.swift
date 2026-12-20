import Foundation

/// One folder's persisted workspace (`state.json` + `config.json`), shared by
/// every window open on it. Each window has its own `WorkspaceController`
/// (selection, live sessions), but they read and write this one copy — two
/// windows each saving their own would put back what the other changed.
/// A change from one window tells the others, which redraw from it.
@MainActor
final class WorkspaceStore {
    let root: URL
    private(set) var state: WorkspaceState
    private(set) var config: WorkspaceConfig
    /// Sessions some window on this folder has started since it opened (each
    /// window knows only its own runtimes; "+ New …" mustn't hand out another
    /// window's session as an unused one).
    private(set) var launched: Set<UUID> = []
    /// A failed write of the folder's files was already reported (by any window
    /// on it); cleared by the next one that works.
    var saveFailureReported = false
    /// Control files that were there but couldn't be read when the folder
    /// opened (found by this store, or reported before it existed).
    private var openProblems: [UnreadableWorkspaceFile] = []

    /// What couldn't be read when the folder opened, once: the first window
    /// on it says so.
    func takeOpenProblems() -> [UnreadableWorkspaceFile] {
        defer { openProblems = [] }
        return openProblems
    }

    private init(root: URL, state: WorkspaceState, config: WorkspaceConfig) {
        self.root = root
        self.state = state
        self.config = config
    }

    // MARK: Sharing

    private final class Weak { weak var store: WorkspaceStore?; init(_ s: WorkspaceStore) { store = s } }
    private static var open: [String: Weak] = [:]
    /// Problems found before a store had their folder open, by root.
    private static var pending: [String: [UnreadableWorkspaceFile]] = [:]

    /// The store for `root`: the one a window already has open, else loaded
    /// (bootstrapping the folder's control files).
    static func shared(root: URL) throws -> WorkspaceStore {
        let key = root.standardizedPath
        if let store = open[key]?.store { return store }
        var (state, stateProblem) = try WorkspaceBootstrap.openReportingProblems(root: root)
        let (config, configProblem) = WorkspaceConfig.loadReportingProblems(root: root, home: URL.homeDirectory)
        // Saved now: the folder's runner may change before anything else saves these.
        if state.recordPlaces(config.defaultPlace) {
            do { try state.save(root: root) } catch { Log.error(.workspace, "couldn't record where the sessions run: \(error)") }
        }
        let store = WorkspaceStore(root: root, state: state, config: config)
        // Reported ones first: they found the original (that write may have failed).
        for problem in (pending.removeValue(forKey: key) ?? []) + [stateProblem, configProblem].compactMap(\.self) {
            store.openProblems.add(problem)
        }
        open = open.filter { $0.value.store != nil }
        open[key] = Weak(store)
        return store
    }

    /// A control file of `root`'s was found unreadable (and set aside) before
    /// a window opened on it — by the bootstrap ahead of a window, the CLI's
    /// open, the setup wizard — and a fresh one may already be saved over it:
    /// the store that opens on it next has the first window say so. With a
    /// store already open, its copy is what every window uses (and its next
    /// write puts the file back), so there's nothing to tell.
    static func report(_ problem: UnreadableWorkspaceFile?, root: URL) {
        let key = root.standardizedPath
        guard let problem, open[key]?.store == nil else { return }
        pending[key, default: []].add(problem)
    }

    // MARK: Writes

    enum Part { case state, config }

    /// Each window's controller, told (on the next main-loop turn, coalesced)
    /// which parts someone else changed. Held weakly: a closed window drops out.
    private final class Observer {
        weak var owner: AnyObject?
        let id: ObjectIdentifier
        let notify: (Set<Part>) -> Void
        init(_ owner: AnyObject, _ notify: @escaping (Set<Part>) -> Void) {
            self.owner = owner
            id = ObjectIdentifier(owner)
            self.notify = notify
        }
    }
    private var observers: [Observer] = []
    private var pending: [Part: Set<ObjectIdentifier>] = [:]

    func observe(_ owner: AnyObject, _ notify: @escaping (Set<Part>) -> Void) {
        observers.removeAll { $0.owner == nil }
        observers.append(Observer(owner, notify))
    }

    /// The other observers of type `T`: the other windows open on this folder.
    func others<T: AnyObject>(than owner: T) -> [T] {
        observers.compactMap { $0.owner as? T }.filter { $0 !== owner }
    }

    func markLaunched(_ id: UUID) { launched.insert(id) }

    func setState(_ new: WorkspaceState, by writer: AnyObject) {
        state = new
        changed(.state, by: writer)
    }

    func setConfig(_ new: WorkspaceConfig, by writer: AnyObject) {
        config = new
        changed(.config, by: writer)
    }

    private func changed(_ part: Part, by writer: AnyObject) {
        observers.removeAll { $0.owner == nil }
        guard observers.count > 1 else { return }   // one window: nobody else to tell
        let first = pending.isEmpty
        pending[part, default: []].insert(ObjectIdentifier(writer))
        guard first else { return }
        Task { [weak self] in self?.flush() }
    }

    private func flush() {
        let batch = pending
        pending = [:]
        for observer in observers where observer.owner != nil {
            // Every part someone other than this observer wrote.
            let parts = Set(batch.compactMap { part, writers in
                writers.contains { $0 != observer.id } ? part : nil
            })
            if !parts.isEmpty { observer.notify(parts) }
        }
    }
}

private extension [UnreadableWorkspaceFile] {
    /// Add `problem` unless there's one for that file already (the earlier
    /// one saw the original).
    mutating func add(_ problem: UnreadableWorkspaceFile) {
        if !contains(where: { $0.kind == problem.kind }) { append(problem) }
    }
}
