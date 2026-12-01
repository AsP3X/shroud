import Foundation

/// The language the debug-only test model (Qwen3-ASR) is told for one run, as an ISO 639-1 code it
/// supports (`QwenLanguage.name(for:)` is not nil), or nil to let the model detect it. Plain code
/// with no engine types; the caller of `TestTranscription.run` computes it, so the coordinator never
/// sees the per-chat history. Same rule as Android's `TestLanguageHint`.
///
/// Told nothing, Qwen3-ASR guesses the language for every stretch of audio and drifts into another
/// one or misspells names on unclear speech; told `German`, it stays in German.
// Human: The rule, in order: the pin (a pin Qwen3-ASR lacks gives nil, never another language);
// else the chat history's leading language when it is supported and holds at least `chatShare` of
// the usable weight; else the first supported device language; else nil. The hint forces the
// language: a wrong guess makes the model write the note in that language. The caller passes the
// history `TranscriptionLanguageMemory.history` returns, which for a chat with no history of its
// own is the user's overall history, so a new chat inherits the user's usual language. The
// Developer switch turns the hint off.
// Agent: PURE; READS QwenLanguage only.
nonisolated enum TestLanguageHint {
    /// The share of the chat history's total weight the leading language needs before it is used.
    /// A first guess, not a measured threshold: high enough that a chat mixing two languages about
    /// equally is left to the phone's language.
    static let chatShare = 0.6

    /// The hint, in order: `pinned` when Qwen3-ASR supports it (a pin it lacks gives nil, with no
    /// other language substituted: the user asked for a language the model cannot be told); else
    /// the leading language of `chatHistory` when Qwen3-ASR supports it and it holds at least
    /// `chatShare` of the total weight (a tie never does); else the first of `deviceLanguages`
    /// Qwen3-ASR supports; else nil. Codes may carry a region or any case (`de-DE`, `DE`, `pt_BR`);
    /// negative, zero, NaN and infinite weights are ignored.
    static func pick(pinned: String?, chatHistory: [String: Double], deviceLanguages: [String]) -> String? {
        if let pinned { return supported(pinned) }
        if let leader = chatLeader(chatHistory) { return leader }
        return deviceLanguages.lazy.compactMap(supported).first
    }

    /// `pick` behind Settings › Developer's "Tell the model the language" switch: `enabled` false
    /// gives nil, so the model detects the language even with a pin.
    static func forRun(enabled: Bool, pinned: String?, chatHistory: [String: Double], deviceLanguages: [String]) -> String? {
        enabled ? pick(pinned: pinned, chatHistory: chatHistory, deviceLanguages: deviceLanguages) : nil
    }

    // Human: Weights are summed per base language (`pt_BR` and `pt` are one), junk weights dropped
    // first, so a NaN or infinity cannot win or swamp the total.
    // Agent: PURE.
    private static func chatLeader(_ history: [String: Double]) -> String? {
        var weights: [String: Double] = [:]
        for (code, weight) in history where weight.isFinite && weight > 0 {
            guard let base = base(code) else { continue }
            weights[base, default: 0] += weight
        }
        let total = weights.values.reduce(0, +)
        guard total > 0, let top = weights.values.max() else { return nil }
        let leaders = weights.filter { $0.value == top }.map(\.key)
        guard leaders.count == 1, top >= chatShare * total else { return nil }
        return supported(leaders[0])
    }

    /// `code` as the base ISO code when Qwen3-ASR supports it, else nil.
    private static func supported(_ code: String) -> String? {
        guard let base = base(code), QwenLanguage.name(for: base) != nil else { return nil }
        return base
    }

    /// The base language of `code` as `QwenLanguage.name(for:)` reads it: no region suffix, lower
    /// case; nil when blank.
    private static func base(_ code: String) -> String? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let base = (language.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false).first ?? "").lowercased()
        return base.isEmpty ? nil : base
    }
}

#if DEBUG
extension TestLanguageHint {
    /// The hint for a test run on a note in `peerID`'s chat, read from the same sources the normal
    /// request uses: the pin (`TranscriptionLanguage.pinnedLanguage`), this chat's language history
    /// (`TranscriptionLanguageMemory.history(peerID:)`, read only; empty while locked) and the
    /// device's languages (`TranscriptionLanguage.deviceLanguages`), behind the Developer switch.
    // Human: Lives here, on the caller's side, so neither the coordinator nor the menu file ever
    // names the language history; their structural tests forbid it.
    // Agent: READS TestTranscription.shared.languageHintEnabled, TranscriptionLanguage,
    // TranscriptionLanguageMemory.history; WRITES nothing.
    @MainActor
    static func forConversation(_ peerID: UUID) -> String? {
        forRun(
            enabled: TestTranscription.shared.languageHintEnabled,
            pinned: TranscriptionLanguage.pinnedLanguage,
            chatHistory: TranscriptionLanguageMemory.history(peerID: peerID),
            deviceLanguages: TranscriptionLanguage.deviceLanguages
        )
    }
}
#endif
