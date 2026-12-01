import Foundation

/// One run: verify the model, load it once, decode every clip of the set in manifest order, write
/// the JSONL. A clip that cannot be read is recorded and skipped; the exit code says so at the end.
// Human: Progress (id, length, decode time) goes through `log` (stderr in the tool). Transcripts are
// written only to the run file, and to stdout with `--print`.
// Agent: READS manifest + audio; WRITES options.out (parent folders created); RETURNS 0, or 1 when a
// clip failed; THROWS for a missing manifest, a model mismatch or a model that does not load.
nonisolated enum Run {
    static func execute(_ options: RunOptions, home: EvalHome, log: (String) -> Void, print: (String) -> Void = { Swift.print($0) }) throws -> Int32 {
        let entries = try Manifest.load(from: options.set)
        log("Checking \(options.model.rawValue) against the catalogue…")
        try ModelVerifier.verify(options.model, in: home)
        let loadStart = ContinuousClock.now
        let engine = try EvalEngine(model: options.model, home: home, threads: options.threads)
        log("Loaded \(options.model.rawValue) in \(seconds(since: loadStart)) s; \(entries.count) clips, language \(options.language.description).")

        try FileManager.default.createDirectory(at: options.out.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: options.out.path, contents: nil) else { throw RunError.cannotWrite(options.out) }
        let output = try FileHandle(forWritingTo: options.out)
        defer { try? output.close() }
        func write(_ line: String) throws {
            try output.write(contentsOf: Data((line + "\n").utf8))
        }
        try write(JSONL.line(RunHeader.Line(run: RunHeader(
            model: options.model.rawValue,
            language: options.language.description,
            threads: options.threads,
            settings: settingsSummary
        ))))

        var failures = 0
        for entry in entries {
            let pcm: [Float]
            do {
                pcm = try AudioLoader.load16k(options.set.appendingPathComponent(entry.file))
            } catch {
                failures += 1
                log("\(entry.id): cannot read \(entry.file)")
                try write(JSONL.line(FailedClip(id: entry.id, lang: entry.lang, ref: entry.ref, error: "unreadable")))
                continue
            }
            let hint = RunOptions.hint(for: entry, mode: options.language)
            let started = ContinuousClock.now
            let result = try engine.transcribe(pcm, language: hint)
            let decodeSeconds = seconds(since: started)
            let audioSeconds = Double(pcm.count) / Double(QwenDecodeSettings.sampleRate)
            let record = ClipRecord(
                id: entry.id, lang: entry.lang, ref: entry.ref, hyp: result.text, hint: hint ?? "detect",
                model: options.model.rawValue, seconds: round3(audioSeconds), decodeSeconds: round3(decodeSeconds),
                rtf: audioSeconds > 0 ? round3(decodeSeconds / audioSeconds) : 0,
                stretches: result.stretches, pieces: result.pieces
            )
            try write(JSONL.line(record))
            log("\(entry.id): \(record.seconds) s → \(record.decodeSeconds) s, \(result.stretches) stretch(es)")
            if options.print { print("\(entry.id): \(result.text)") }
        }
        log("Wrote \(options.out.path)\(failures > 0 ? " (\(failures) clip(s) could not be read)" : "")")
        return failures > 0 ? 1 : 0
    }

    /// Every numeric `QwenDecodeSettings` value, so a run file says how it was decoded.
    static var settingsSummary: [String: Double] {
        [
            "maxSegmentSeconds": Double(QwenDecodeSettings.maxSegmentSeconds),
            "vadMaxSpeechSeconds": Double(QwenDecodeSettings.vadMaxSpeechSeconds),
            "minSilenceSeconds": Double(QwenDecodeSettings.minSilenceSeconds),
            "minSpeechSeconds": Double(QwenDecodeSettings.minSpeechSeconds),
            "vadThreshold": Double(QwenDecodeSettings.vadThreshold),
            "vadWindowSize": Double(QwenDecodeSettings.vadWindowSize),
            "maxNewTokens": Double(QwenDecodeSettings.maxNewTokens),
            "maxTotalLen": Double(QwenDecodeSettings.maxTotalLen),
            "temperature": Double(QwenDecodeSettings.temperature),
            "topP": Double(QwenDecodeSettings.topP),
        ]
    }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now)
        return round3(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
    }

    private static func round3(_ value: Double) -> Double {
        (value * 1000).rounded() / 1000
    }
}

nonisolated enum RunError: Error {
    case cannotWrite(URL)
}
