import Foundation
import Testing
@testable import Sandshell

// Tests for `BringUps` (Sbx/BringUps.swift): one sandbox bring-up in flight
// per name, and waiting one out.
//
// The case that wedged 0.2.72: a bring-up's work has ended, but its `run` hasn't
// had the main actor back yet to take it off the list, and a waiter looks. Each
// test that could hit that order would hang (the main thread spinning), not fail.

@MainActor
struct BringUpsTests {
    private let owner = ObjectIdentifier(BringUpsTests.self)

    /// Start a bring-up of `name` whose work ends when `gate` finishes, and
    /// return once it's in flight.
    private func start(_ bringUps: BringUps, _ name: String,
                       until gate: AsyncStream<Void>) async -> Task<Void, Error> {
        let task = Task { @MainActor in
            try await bringUps.run(name, owner: owner) { for await _ in gate {} }
        }
        while bringUps[name] == nil { await Task.yield() }
        return task
    }

    @Test("A waiter that looks after the work ended, before its run is back, still returns")
    func waiterAfterWorkEnded() async throws {
        let bringUps = BringUps()
        let (ended, signal) = AsyncStream<Void>.makeStream()
        let starter = Task { @MainActor in
            try await bringUps.run("box", owner: owner) { signal.finish() }
        }
        // This resumes before `run` does: the work finishes it, then returns.
        for await _ in ended {}
        #expect(bringUps["box"] != nil, "run hasn't taken it off yet")

        await bringUps.waitUntilIdle("box")

        #expect(bringUps["box"] == nil)
        try await starter.value
    }

    @Test("A waiter that arrives while it runs returns once it ends")
    func waiterDuringBringUp() async throws {
        let bringUps = BringUps()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let starter = await start(bringUps, "box", until: gate)

        let waiter = Task { @MainActor in await bringUps.waitUntilIdle("box") }
        await Task.yield()
        release.finish()
        await waiter.value

        #expect(bringUps["box"] == nil)
        try await starter.value
        #expect(bringUps.startedCount("box") == 1)
    }

    @Test("Waiting out an earlier bring-up leaves a later one in flight")
    func laterBringUpStays() async throws {
        let bringUps = BringUps()
        let (firstGate, releaseFirst) = AsyncStream<Void>.makeStream()
        let first = await start(bringUps, "box", until: firstGate)
        let firstEntry = try #require(bringUps["box"])
        releaseFirst.finish()
        try await first.value

        let (secondGate, releaseSecond) = AsyncStream<Void>.makeStream()
        let second = await start(bringUps, "box", until: secondGate)
        let secondEntry = try #require(bringUps["box"])

        await bringUps.waitOut(firstEntry, "box")

        #expect(bringUps["box"]?.task == secondEntry.task)
        releaseSecond.finish()
        try await second.value
        #expect(bringUps["box"] == nil)
        #expect(bringUps.startedCount("box") == 2)
    }

    @Test("A failed bring-up is waited out like any other")
    func failedBringUp() async throws {
        struct Failed: Error {}
        let bringUps = BringUps()
        let starter = Task { @MainActor in
            try await bringUps.run("box", owner: owner) { throw Failed() }
        }
        while bringUps.startedCount("box") == nil { await Task.yield() }

        await bringUps.waitUntilIdle("box")

        #expect(bringUps["box"] == nil)
        await #expect(throws: Failed.self) { try await starter.value }
    }
}
