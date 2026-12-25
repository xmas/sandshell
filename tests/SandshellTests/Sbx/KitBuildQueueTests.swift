import Foundation
import Testing
@testable import Sandshell

// Tests for `KitBuildQueue` (Sbx/KitBuildQueue.swift): which kits sbx builds
// in its shared builder, its stuck-builder error, and the queue that keeps
// those builds one at a time.

struct KitBuildQueueSourceTests {
    @Test("A folder or a git reference builds in sbx's builder", arguments: [
        "/Applications/Sandshell.app/Contents/Resources/kits/sandshell-claude",
        "/Users/someone/Code/sandshell-kits/berg",
        "~/kits/mine",
        "./kits/local",
        "https://github.com/xmas/sandshell-kits.git#main&dir=berg",
        "github.com/xmas/sandshell-kits#v1&dir=berg",
        "git@github.com:xmas/sandshell-kits.git",
    ])
    func sourceKits(ref: String) {
        #expect(KitBuildQueue.buildsFromSource(ref))
    }

    @Test("An image from a registry is pulled, not built", arguments: [
        "docker.io/sbx/git-ssh-sign:latest",
        "docker.io/sbx/code-server:latest",
        "ghcr.io/xmas/sandshell-claude:0.2.69",
        "docker.io/sbx/claude@sha256:4ec245bdff7f7b5f923a31175dab0501d020a6b5b213e35e2b23d442ccb5cd07",
    ])
    func imageKits(ref: String) {
        #expect(!KitBuildQueue.buildsFromSource(ref))
    }

    @Test("The kits of an sbx create are each --kit's value")
    func kitArguments() {
        let args = ["create", "--name", "putttrack",
                    "--kit", "docker.io/sbx/git-ssh-sign:latest",
                    "--kit", "/Applications/Sandshell.app/Contents/Resources/kits/sandshell-claude",
                    "--kit-arg", "berg.hub=http://host.docker.internal:8180",
                    "claude", "/Users/someone/Code/PuttTrack"]
        #expect(SbxClient.kitArguments(in: args) == [
            "docker.io/sbx/git-ssh-sign:latest",
            "/Applications/Sandshell.app/Contents/Resources/kits/sandshell-claude",
        ])
        #expect(SbxClient.kitArguments(in: ["create", "claude", "/tmp/x"]).isEmpty)
    }

    @Test("sbx's lost build output reads as a stuck builder")
    func stuckBuilder() {
        let message = """
            ✗ /Applications/Sandshell.app/Contents/Resources/kits/sandshell-claude — build failed (17s)
            error: resolve kits: kit "/Applications/Sandshell.app/Contents/Resources/kits/sandshell-claude": \
            build kit /Applications/Sandshell.app/Contents/Resources/kits/sandshell-claude: \
            open /Users/someone/.sbx/kit-build/out-3724320311/out.tar: no such file or directory
            """
        #expect(KitBuildQueue.isStuckBuilder(message))
        #expect(!KitBuildQueue.isStuckBuilder("error: global network policy has not been initialized"))
        #expect(!KitBuildQueue.isStuckBuilder("open /Users/someone/Code/kit/spec.yaml: no such file or directory"))
    }

    /// docker/sbx-releases#993, as sbx 0.56 says it.
    static let refusal = """
        error: resolve kits: kit "/Applications/Sandshell.app/Contents/Resources/kits/beads": build kit \
        /Applications/Sandshell.app/Contents/Resources/kits/beads: create builder sandbox sbx-kit-builder: \
        sandbox "sbx-kit-builder" has Kit storage at "/var/lib/docker" retained by an earlier sbx version whose \
        ownership cannot be verified; it is kept unchanged. Create the sandbox under another name to start with empty storage
        """

    @Test("A builder refused over an older sbx's cache is told from a stuck one, and both get a new one")
    func refusedStorage() {
        #expect(KitBuildQueue.isRefusedStorage(Self.refusal))
        #expect(!KitBuildQueue.isStuckBuilder(Self.refusal))
        #expect(KitBuildQueue.needsNewBuilder(Self.refusal))
        #expect(!KitBuildQueue.needsNewBuilder("error: global network policy has not been initialized"))
    }

    @Test("Another sandbox's refused storage isn't the builder's")
    func anotherSandboxsStorage() {
        #expect(!KitBuildQueue.isRefusedStorage(Self.refusal.replacing("sandbox \"sbx-kit-builder\"", with: "sandbox \"mine\"")))
    }

    @Test("A failure whose last line ends the build log is in it")
    func logEndsWithMessage() {
        var log = BuildLog()
        log.append(["KITS", "  ✗ kits/beads — build failed (1s)", Self.refusal, ""])
        #expect(log.ends(with: "KITS\n" + Self.refusal))
        #expect(!log.ends(with: "sbx create failed (exit 1)."))
        #expect(!log.ends(with: ""))
    }
}

struct KitBuilderOverrideTests {
    @Test("sbx is told of the other builder only when it's on, and never over the person's own")
    func environment() {
        let name = KitBuilderOverride.variable
        #expect(KitBuilderOverride.apply(to: ["PATH": "/bin"], isOn: false) == ["PATH": "/bin"])
        #expect(KitBuilderOverride.apply(to: ["PATH": "/bin"], isOn: true) == ["PATH": "/bin", name: KitBuilderOverride.image])
        #expect(KitBuilderOverride.apply(to: [name: "mine:1"], isOn: true) == [name: "mine:1"])
    }
}

struct KitSourcesTests {
    @Test("The allowed sources are read from the setting's record", arguments: [
        #"{"key":"kit.allowedSources","value":["docker.io/","github.com/docker/"],"source":"default"}"#,
        #"{"key":"kit.allowedSources","value":"[\"docker.io/\",\"github.com/docker/\"]"}"#,
        "Starting the daemon…\n" + #"{"value":["docker.io/","github.com/docker/"]}"#,
    ])
    func readsSources(output: String) {
        #expect(KitSources.allowed(in: output) == ["docker.io/", "github.com/docker/"])
    }

    @Test("What can't be read is never taken for an empty list", arguments: [
        "", "error: unknown setting", #"{"value":null}"#, #"{"value":[]}"#, #"{"value":"docker.io/"}"#,
    ])
    func unreadableSources(output: String) {
        #expect(KitSources.allowed(in: output) == nil)
    }

    @Test("The builder's address joins the others, once")
    func addsSource() {
        #expect(KitSources.adding(KitBuilderOverride.source, to: ["docker.io/", "github.com/xmas/"])
            == #"["docker.io/","github.com/xmas/","registry-1.docker.io/docker/sbx-kit-builder"]"#)
        #expect(KitSources.adding(KitBuilderOverride.source, to: ["docker.io/", KitBuilderOverride.source]) == nil)
        #expect(KitSources.adding(KitBuilderOverride.source, to: ["registry-1.docker.io/"]) == nil)
        #expect(KitSources.adding(KitSources.sandshell, to: ["docker.io/"]) == #"["docker.io/","ghcr.io/xmas/"]"#)
    }

    @Test("A new sbx refuses Sandshell's published kits; its address, a wider one or any allows them", arguments: [
        (["docker.io/"], false), (["docker.io/", "github.com/docker/", "github.com/xmas/"], false),
        (["ghcr.io/xmas-other/"], false), (["ghcr.io/xm"], false),
        (["docker.io/", "ghcr.io/xmas/"], true), (["ghcr.io/xmas"], true), (["ghcr.io/"], true), (["*"], true),
    ])
    func allowsSandshells(sources: [String], isAllowed: Bool) {
        #expect(KitSources.allows(KitSources.sandshell, in: sources) == isAllowed)
        #expect((KitSources.adding(KitSources.sandshell, to: sources) == nil) == isAllowed)
    }
}

struct KitBuildQueueOrderTests {
    private actor Recorder {
        var items: [String] = []
        func append(_ item: String) { items.append(item) }
    }

    @Test("A second build waits until the first is done", .timeLimit(.minutes(1)))
    func secondWaitsForFirst() async {
        let queue = KitBuildQueue()
        let first = await queue.acquire()
        let (waiting, waitingSignal) = AsyncStream.makeStream(of: Void.self)
        let order = Recorder()
        let second = Task {
            let ticket = await queue.acquire(onWait: { waitingSignal.yield() })
            await order.append("second builds")
            return ticket
        }
        for await _ in waiting { break }   // it's been told it waits
        await order.append("first done")
        await first.release()

        let ticket = await second.value
        #expect(await order.items == ["first done", "second builds"])
        #expect(await queue.isBusy)
        await ticket.release()
        #expect(await !queue.isBusy)
    }

    @Test("Waiting builds go in the order they came", .timeLimit(.minutes(1)))
    func firstComeFirstServed() async {
        let queue = KitBuildQueue()
        let holder = await queue.acquire()
        let order = Recorder()
        var tasks: [Task<Void, Never>] = []
        for (i, name) in ["a", "b", "c"].enumerated() {
            tasks.append(Task {
                let ticket = await queue.acquire()
                await order.append(name)
                await ticket.release()
            })
            // Queued before the next one asks.
            while await queue.waiting < i + 1 { await Task.yield() }
        }
        await holder.release()
        for task in tasks { await task.value }
        #expect(await order.items == ["a", "b", "c"])
        #expect(await !queue.isBusy)
    }

    @Test("Releasing a ticket again doesn't hand on a builder it no longer has", .timeLimit(.minutes(1)))
    func releaseOnce() async {
        let queue = KitBuildQueue()
        let first = await queue.acquire()
        await first.release()
        let second = await queue.acquire()
        await first.release()
        #expect(await queue.isBusy, "The second build still has it")
        await second.release()
        #expect(await !queue.isBusy)
    }

    @Test("Nobody waiting: no wait is reported", .timeLimit(.minutes(1)))
    func noWait() async {
        let queue = KitBuildQueue()
        let order = Recorder()
        let ticket = await queue.acquire(onWait: { await order.append("waited") })
        #expect(await order.items.isEmpty)
        await ticket.release()
    }
}
