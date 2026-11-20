import Foundation
import Testing
@testable import Sandshell

/// `sandshell://` links (App/SandshellLink.swift): what the CLI, Shortcuts and
/// pages ask Sandshell to open.
struct SandshellLinkTests {
    private func link(_ s: String) throws -> SandshellLink { SandshellLink(try #require(URL(string: s))) }

    @Test func aFolderWithItsMounts() throws {
        #expect(try link("sandshell://open?workspace=%2FUsers%2Fme%2FMy%20Proj&ro=%2Fdata&rw=%2Fout&rw=%2Ftmp")
                == .open(path: "/Users/me/My Proj", ro: [URL(filePath: "/data")], rw: [URL(filePath: "/out"), URL(filePath: "/tmp")],
                         runs: nil, chat: false, prompt: nil))
    }

    @Test func howItRunsAChatAndItsPrompt() throws {
        #expect(try link("sandshell://open?workspace=%2Fp&runs=mac&chat=1&prompt=fix%20the%20build")
                == .open(path: "/p", ro: [], rw: [], runs: .mac, chat: true, prompt: "fix the build"))
        #expect(try link("sandshell://open?workspace=%2Fp&runs=sandbox")
                == .open(path: "/p", ro: [], rw: [], runs: .sandbox, chat: false, prompt: nil))
    }

    @Test(arguments: ["sandshell://open?workspace=%2Fp&runs=cloud", "sandshell://open?workspace=%2Fp&runs="])
    func anUnknownRunnerIsLeftAlone(url: String) throws {
        guard case .open(_, _, _, let runs, _, _) = try link(url) else { Issue.record("not an open link"); return }
        #expect(runs == nil)
    }

    @Test func aBlankPromptIsNone() throws {
        #expect(try link("sandshell://open?workspace=%2Fp&prompt=%20%20")
                == .open(path: "/p", ro: [], rw: [], runs: nil, chat: false, prompt: nil))
    }

    @Test func aChatOnThisMac() throws {
        #expect(try link("sandshell://chat") == .chat(prompt: nil))
        #expect(try link("sandshell://chat?prompt=sort%20my%20downloads") == .chat(prompt: "sort my downloads"))
    }

    @Test(arguments: ["sandshell://open", "sandshell://open?ro=%2Fx", "sandshell://other?workspace=%2Fp", "https://open?workspace=%2Fp"])
    func anythingElseIsUnknown(url: String) throws {
        #expect(try link(url) == .unknown)
    }
}
