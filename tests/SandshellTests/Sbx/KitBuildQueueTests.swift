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
