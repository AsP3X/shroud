import Foundation
import Testing
@testable import QwenRunnerKit

/// The command line, and which language name a clip's decode is told.
struct RunOptionsTests {
    private let base = ["--set", "/sets/s", "--out", "/runs/o.jsonl", "--model", "0.6b"]

    @Test func defaultsAreAutoAndFourThreads() throws {
        let options = try RunOptions.parse(base)
        #expect(options.set.path == "/sets/s")
        #expect(options.out.path == "/runs/o.jsonl")
        #expect(options.model == .qwen3_0_6b)
        #expect(options.language == .auto)
        #expect(options.threads == 4)
        #expect(options.print == false)
    }

    @Test func languageModes() throws {
        #expect(try RunOptions.parse(base + ["--language", "manifest"]).language == .manifest)
        #expect(try RunOptions.parse(base + ["--language", "de"]).language == .fixed("de"))
        #expect(try RunOptions.parse(base + ["--language", "auto", "--threads", "2", "--print"]).threads == 2)
        #expect(try RunOptions.parse(base + ["--print"]).print == true)
    }

    @Test func missingModelIsAUsageError() {
        #expect(throws: RunOptionsError.self) { try RunOptions.parse(["--set", "/s", "--out", "/o"]) }
        #expect(throws: RunOptionsError.self) { try RunOptions.parse(base + ["--model", "large"]) }
        #expect(throws: RunOptionsError.self) { try RunOptions.parse(base + ["--bogus"]) }
    }

    @Test func hintFollowsTheMode() {
        let german = ManifestEntry(id: "a", file: "a.m4a", lang: "de", ref: "")
        let ukrainian = ManifestEntry(id: "b", file: "b.m4a", lang: "uk", ref: "")
        #expect(RunOptions.hint(for: german, mode: .auto) == nil)
        #expect(RunOptions.hint(for: german, mode: .manifest) == "German")
        #expect(RunOptions.hint(for: ukrainian, mode: .manifest) == nil)
        #expect(RunOptions.hint(for: german, mode: .fixed("en")) == "English")
        #expect(RunOptions.hint(for: german, mode: .fixed("uk")) == nil)
    }
}
