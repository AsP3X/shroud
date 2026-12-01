package de.corespace.shroud.core.transcription

import java.util.Locale

/**
 * The language the debug-only test model (Qwen3-ASR) is told for one run, as an ISO 639-1 code it
 * supports ([QwenLanguage.name] is not null), or null to let the model detect it. Plain code with
 * no engine types; the caller of `TestTranscription.run` computes it, so the coordinator never
 * sees the per-chat history. iOS `TestLanguageHint`, with the same rule.
 *
 * Told nothing, Qwen3-ASR guesses the language for every stretch of audio and drifts into another
 * one or misspells names on unclear speech; told `German`, it stays in German.
 */
object TestLanguageHint {
    /**
     * The share of the chat history's total weight the leading language needs before it is used.
     * A first guess, not a measured threshold: high enough that a chat mixing two languages about
     * equally is left to the phone's language.
     */
    const val CHAT_SHARE = 0.6

    /**
     * The hint, in order: [pinned] when Qwen3-ASR supports it (a pin it lacks gives null, with no
     * other language substituted: the user asked for a language the model cannot be told); else the
     * leading language of [chatHistory] when Qwen3-ASR supports it and it holds at least
     * [CHAT_SHARE] of the total weight (a tie never does); else the first of [deviceLanguages]
     * Qwen3-ASR supports; else null. Codes may carry a region or any case (`de-DE`, `DE`, `pt_BR`);
     * negative, zero, NaN and infinite weights are ignored.
     *
     * The hint forces the language: a wrong guess makes the model write the note in that language.
     * The caller passes the history `TranscriptionLanguageMemory.history` returns, which for a chat
     * with no history of its own is the user's overall history, so a new chat inherits the user's
     * usual language. The Developer switch turns the hint off.
     */
    fun pick(pinned: String?, chatHistory: Map<String, Double>, deviceLanguages: List<String>): String? {
        if (pinned != null) return supported(pinned)
        chatLeader(chatHistory)?.let { return it }
        return deviceLanguages.firstNotNullOfOrNull(::supported)
    }

    /**
     * [pick] behind Settings › Developer's "Tell the model the language" switch: [enabled] false
     * gives null, so the model detects the language even with a pin.
     */
    fun forRun(enabled: Boolean, pinned: String?, chatHistory: Map<String, Double>, deviceLanguages: List<String>): String? =
        if (enabled) pick(pinned, chatHistory, deviceLanguages) else null

    /** The history's leading language, when it is supported and holds at least [CHAT_SHARE] of the usable weight. */
    private fun chatLeader(history: Map<String, Double>): String? {
        val weights = HashMap<String, Double>()
        for ((code, weight) in history) {
            if (!weight.isFinite() || weight <= 0.0) continue
            val base = base(code) ?: continue
            weights[base] = (weights[base] ?: 0.0) + weight
        }
        val total = weights.values.sum()
        if (total <= 0.0) return null
        val top = weights.values.max()
        val leaders = weights.filterValues { it == top }.keys
        if (leaders.size != 1 || top < CHAT_SHARE * total) return null
        return supported(leaders.first())
    }

    /** [code] as the base ISO code when Qwen3-ASR supports it, else null. */
    private fun supported(code: String): String? = base(code)?.takeIf { QwenLanguage.name(it) != null }

    /** The base language of [code] as [QwenLanguage.name] reads it: no region suffix, lower case; null when blank. */
    private fun base(code: String): String? =
        code.trim().substringBefore('-').substringBefore('_').lowercase(Locale.ROOT).takeIf { it.isNotEmpty() }
}
