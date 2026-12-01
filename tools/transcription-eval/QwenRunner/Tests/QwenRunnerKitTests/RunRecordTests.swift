import Foundation
import Testing
@testable import QwenRunnerKit

/// One JSON object per line, keys sorted, nothing pretty: the scorer reads it line by line.
struct RunRecordTests {
    @Test func clipRecordIsOneLine() throws {
        let record = ClipRecord(id: "a", lang: "de", ref: "Hallo Welt", hyp: "Hallo Welt", hint: "German",
                                model: "qwen3-0.6b", seconds: 1.5, decodeSeconds: 0.5, rtf: 0.333, stretches: 1, pieces: 1)
        let line = try JSONL.line(record)
        #expect(!line.contains("\n"))
        #expect(line.contains("\"id\":\"a\""))
        #expect(line.contains("\"hint\":\"German\""))
        #expect(line.hasPrefix("{\"decodeSeconds\":"))
    }

    @Test func failedClipAndHeader() throws {
        #expect(try JSONL.line(FailedClip(id: "b", lang: "de", ref: "x", error: "unreadable")) == "{\"error\":\"unreadable\",\"id\":\"b\",\"lang\":\"de\",\"ref\":\"x\"}")
        let header = RunHeader(model: "qwen3-0.6b", language: "auto", threads: 4, settings: ["maxSegmentSeconds": 20])
        let line = try JSONL.line(RunHeader.Line(run: header))
        #expect(line.hasPrefix("{\"run\":{"))
        #expect(line.contains("\"maxSegmentSeconds\":20"))
    }
}
