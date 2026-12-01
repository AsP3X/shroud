# Models and runtimes update, 27 Oct – 30 Nov 2026 (plus 2026 items the earlier pass missed)

Scope note: this file only adds to `reports/Whisper replacement for voice notes.md` and the notes under `research_notes/Whisper replacement for voice notes/`. Checked on 30 November 2026. The 30 required codes are: en de es fr it pt nl pl ru uk tr ar hi ja ko zh sv da nb fi cs el he id th vi ro hu ca hr.

## Has any of the three reopen conditions been met?

### Takeaway
No. Qwen3-ASR has no new checkpoint and still lacks uk, he, nb, ca, hr; Omnilingual ASR has had no release since December 2025; Voxtral 3 is still API / sales-led self-deployment under a "Premier" licence with no weights on Hugging Face. The only relevant movement is on the runtime side: sherpa-onnx now ships Qwen3-ASR examples, which does not help while the language gap remains.

### Cited Findings

**(a) Qwen3-ASR or successor adds uk, he, nb, ca, hr: NOT MET**
- The Qwen3-ASR README has two news entries only: 2026-01-29 (release of 0.6B / 1.7B and ForcedAligner-0.6B) and 2026-06-26 (native Transformers support with `torch.compile`, `-hf` model cards). No Qwen3.5-ASR / Qwen4-ASR / v2 is mentioned. — [QwenLM/Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR)
- The supported list is unchanged at 30 languages: zh, en, yue, ar, de, fr, es, pt, id, it, ko, ru, th, vi, ja, tr, hi, ms, nl, sv, da, fi, pl, cs, fil, fa, el, hu, mk, ro. Against Shroud's 30 codes the missing ones are still **uk, he, nb, ca, hr**. The README still names no ONNX/GGUF/mobile runtime and does not mention punctuation. — [QwenLM/Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR)
- The repository has no GitHub releases at all (the releases API returns an empty list), so there is no tagged successor. — [QwenLM/Qwen3-ASR releases](https://github.com/QwenLM/Qwen3-ASR/releases)
- Runtime status changed from "unverified" to confirmed in sherpa-onnx: the v2.0.0 notes (23 Oct 2026) list "Add subtitle generation Python API example for Qwen3 ASR" and "Fix Flutter VAD+ASR examples for Qwen3 ASR". — [sherpa-onnx v2.0.0](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.0)

**(b) Phone-sized Omnilingual ASR gains punctuation and real language ID: NOT MET**
- The latest release of `facebookresearch/omnilingual-asr` is 0.2.0, dated 22 December 2025 ("unlimited audio length support"); the one before is 0.1.0 on 12 December 2025. Nothing was released in 2026. — [omnilingual-asr releases](https://github.com/facebookresearch/omnilingual-asr/releases)
- A search for Omnilingual punctuation / language-identification checkpoints returned only the November 2025 paper and the v2 family (`omniASR_{CTC,LLM}_{300M,1B,3B,7B}_v2`); no source describes punctuation or language-ID output. — [Omnilingual paper](https://arxiv.org/abs/2511.09690); [omniASR-LLM-7B card](https://huggingface.co/facebook/omniASR-LLM-7B)
- sherpa-onnx kept maintaining the CTC path in the window: "Add an Omnilingual ASR CTC example for the Rust API" (#4215) and, in v2.0.0, "Fix omnilingual ASR aborting on input shorter than 400 samples" (#4043). These are runtime fixes, not model capability changes. — [sherpa-onnx v2.0.2](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.2); [sherpa-onnx v2.0.0](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.0)
- An independent November 2026 benchmark of 52 public ASR models on 39 African languages (PazaBench, Microsoft Research Africa) ranks omniASR-LLM-7B first (median CER 0.09, median WER 0.34). That is the 7B model, not a phone-sized one, and the languages are outside Shroud's list. — [arXiv 2611.31578](https://arxiv.org/abs/2611.31578) (read via [Voice AI News week 48](https://www.voiceaispace.com/news/voice-ai-news-2026-11-29-w48))

**(c) Voxtral 3 publishes weights: NOT MET**
- The Voxtral 3 announcement page, re-read on 30 Nov 2026, does not mention Hugging Face, open weights or an open-source licence. Every model in its table is listed as "Licence: Premier". Availability is "through Mistral's EU-hosted API or for self-deployment on your own infrastructure", with on-premises handled through sales ("talk to our team"). — [Mistral, Voxtral 3](https://mistral.ai/news/voxtral-3/)
- The page gives a size only for Voxtral Mini Transcribe 3: 4B parameters. Sizes for Small Transcribe 3 and Mini Transcribe Realtime 3 are not stated. — [Mistral, Voxtral 3](https://mistral.ai/news/voxtral-3/)
- Mistral's Hugging Face "Voxtral" collection holds five items, none of the "3" generation: Voxtral-4B-TTS-2603, Voxtral-Mini-4B-Realtime-2602, Voxtral-Mini-4B-Realtime-Arabic (updated 12 Oct 2026), Voxtral-Small-24B-2507, Voxtral-Mini-3B-2507. The collection was last updated 23 Oct. — [mistralai Voxtral collection](https://huggingface.co/collections/mistralai/voxtral); [mistralai org page](https://huggingface.co/mistralai)
- A web search for Voxtral 3 weights/licence found no Hugging Face model page and no licence statement for Voxtral 3; Apache-2.0 applies only to the 2025 models. — [Mistral, July 2025](https://mistral.ai/news/voxtral/)

### Inferences
- Even if Voxtral Mini Transcribe 3 weights appeared, a 4B-parameter audio LLM is roughly five times turbo's 0.8B parameters; it would not fit the under-1.1 GiB budget without aggressive quantisation, and no iOS/Android/web runtime trio exists for the Voxtral architecture.
- Condition (a) is the closest on runtime (sherpa-onnx covers iOS, Android and WASM and now wires Qwen3-ASR), but it is blocked on the model, not the runtime.

### Gaps
- Voxtral 3's full language-code list was not re-extracted in this pass (the page prints part of it as abbreviations in figure footnotes); the earlier report's reading (Hebrew and Croatian absent) stands unverified here.
- No statement from Alibaba, Meta or Mistral about planned releases was found.

## Any other new or missed 2026 multilingual open model that fits (30 languages, language ID, punctuation, phone size)?

### Takeaway
No. The window's biggest open release, NVIDIA Nemotron 3.5 Transcribe (28 Oct 2026), has punctuation and language ID and covers 28 of the 30 codes, but it is a 30B-parameter datacentre model. Gemma 4 E2B (missed earlier) is now Apache-2.0 with audio input, but publishes no audio language list, no language-ID output and caps audio at 30 s. Everything else is either narrow in languages or far too large.

### Cited Findings

**NVIDIA Nemotron 3.5 Transcribe (new, 28 Oct 2026)**
- Released 28 October 2026 on Hugging Face, GitHub, NGC and build.nvidia.com. About 30B total parameters with about 4B active per token (hybrid Mamba–Transformer mixture-of-experts LM); the HF listing shows 34B. Offline transcription only ("built for recorded audio, not live streaming"). — [NVIDIA blog on HF](https://huggingface.co/blog/nvidia/nemotron-transcribe-granary); [model card](https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B)
- Licence: OpenMDW-1.1, "ready for commercial or non-commercial use". — [model card](https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B)
- Languages in the card's matrix: Arabic, Bengali, Bulgarian, Mandarin, Croatian, Czech, Danish, Dutch, English, Estonian, Finnish, French, German, Greek, Hebrew, Hindi, Hungarian, Indonesian, Italian, Japanese, Korean, Latvian, Lithuanian, Maltese, Marathi, Norwegian, Polish, Portuguese, Romanian, Russian, Slovak, Slovenian, Spanish, Swedish, Tagalog, Tamil, Telugu, Thai, Turkish, Ukrainian, Vietnamese. That is 41 rows for a "40 language" model; Norwegian is listed with no supported tasks. Against the 30 codes: **ca is missing, nb is listed but unsupported**; the other 28 are present. — [model card](https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B)
- Punctuation and capitalisation can be requested by prompt; language identification is a supported task with per-language accuracy reported on FLEURS and VoxLingua107; word-level timestamps and speaker labels are supported. — [model card](https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B); [NVIDIA blog](https://huggingface.co/blog/nvidia/nemotron-transcribe-granary)
- Vendor numbers (datacentre GPU): 4.71% mean WER on the English Open ASR set versus 4.94% for Qwen3-ASR-1.7B; 4.62% mean WER across seven languages. No Whisper large-v3 comparison on the card. Reference deployment is one H100 80 GB; local targets named are RTX/DGX Spark and Jetson AGX Thor, via "NeMo-Speech.cpp". No phone runtime. — [model card](https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B); [NVIDIA blog](https://huggingface.co/blog/nvidia/nemotron-transcribe-granary)
- The blog announces no smaller edge model (no Parakeet v4 or Canary v3). — [NVIDIA blog](https://huggingface.co/blog/nvidia/nemotron-transcribe-granary)

**Google Gemma 4 audio (2026; only a lead in the earlier notes)**
- Licence is Apache 2.0 (a change from Gemma 3n's Gemma Terms of Use). Audio input exists on E2B, E4B and 12B Unified; 26B A4B and 31B are text+image only. — [Gemma 4 model card](https://gemma.ai/models/gemma-4/model-card/); [Gemma audio docs](https://ai.google.dev/gemma/docs/capabilities/audio)
- E2B is 2.3B effective parameters (5.1B with embeddings); E4B is 4.5B effective (8B with embeddings). Maximum audio length is 30 seconds. — [Gemma 4 model card](https://gemma.ai/models/gemma-4/model-card/)
- Card ASR numbers: FLEURS 0.09 (E2B), 0.08 (E4B), 0.069 (12B, excluding Chinese); languages averaged are not listed and there is no Whisper comparison. The card says "35+ languages" out of the box and gives no audio language list; it does not document language-ID output or punctuation behaviour. — [Gemma 4 model card](https://gemma.ai/models/gemma-4/model-card/)
- The technical report (dated 19 June 2026 in its PDF title) describes a 305M-parameter audio encoder for E2B/E4B, a 17% relative transcription improvement over Gemma 3n for E2B, and an encoder footprint cut from 390 MB to 87 MB after quantisation. — [Gemma 4 Technical Report](https://arxiv.org/html/2607.02770) (figures taken from the search summary of the report, not a full read)

**Salute GigaAM-v4 and GigaAM-Multilingual-v2 (new, 27 Nov 2026)**
- Released November 2026, repository MIT-licensed. GigaAM-v4 is Russian + English (vendor: 5.99% average Russian WER versus 16.01% for Whisper large-v3). GigaAM-Multilingual-v2 covers 21 languages, described as "SOTA for CIS" and as outperforming "leading open-weight models on European languages"; the family is 220M–780M parameters with ONNX export documented. The README does not list the 21 languages and does not mention punctuation or language ID. — [salute-developers/GigaAM](https://github.com/salute-developers/GigaAM); [Voice AI News week 48](https://www.voiceaispace.com/news/voice-ai-news-2026-11-29-w48)
- 21 languages cannot cover the 30 codes, so at least nine are missing whichever they are.

**Moondream Parakeet Redux / Ultra (22 Sep 2026; primary source not read earlier)**
- CC-BY-4.0, same 25 languages as Parakeet v3 with automatic language detection, punctuation and capitalisation preserved. Redux compresses the weights from 1.2 GB to 178 MB. FLEURS 25-language average WER: original Parakeet v3 11.62%, Redux 10.56%, Ultra 9.55%; English 7-set average 6.26 / 6.55 / 5.80. No Whisper comparison. Speed figures are Mac and server CPU only (M2 MacBook Air CPU: 38 s of audio per second). Runtime is Moondream's Photon engine / Python package (`cpu`, `mps`, `cuda`); no ONNX, Core ML, browser or mobile support is mentioned by the vendor. — [Moondream blog](https://moondream.ai/blog/introducing-parakeet-redux-and-ultra)
- sherpa-onnx added export scripts for Parakeet Ultra (#4163) and Parakeet Redux (#4168) and int8 handling for Ultra (#4179). — [sherpa-onnx v2.0.2](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.2)
- Missing codes are unchanged from Parakeet v3: **tr, ar, hi, ja, ko, zh, nb, he, id, th, vi, ca** (12 of 30).

**Others checked**
- Salesforce SOV-Transcribe-1 (reported 12 Nov 2026): 26.6B parameters, Apache-2.0, vendor claim of 2.28% WER on the Artificial Analysis non-streaming benchmark. Found only in secondary coverage; language count not stated. Not phone-sized. — [CASRAI news](https://casrai.org/news/salesforce-sov-transcribe-1-open-weight-asr-2026)
- NVIDIA `parakeet-unified-en-0.6b` (April 2026) is English only. — [aiwiki Parakeet page](https://aiwiki.ai/wiki/parakeet) (secondary)
- Moonshine: no 2026 multilingual/language-detecting model was found; the Hugging Face org still lists tiny and base, and the September 2025 "Flavors" paper remains per-language models (ar, zh, ja, ko, uk, vi). — [Flavors of Moonshine](https://arxiv.org/abs/2509.02523); [moonshine-ai/moonshine](https://huggingface.co/moonshine-ai/moonshine)
- The week-48 industry roundup (23–29 Nov 2026) lists no other open-weight ASR release; its remaining ASR items are hosted APIs (Amazon Transcribe Turbo preview, Sarvam Dictate, Deepgram Nova-3 language additions). — [Voice AI News week 48](https://www.voiceaispace.com/news/voice-ai-news-2026-11-29-w48)

### Inferences
- Nemotron 3.5 Transcribe is the first open-weight model found that pairs prompted punctuation and reported language-ID accuracy with near-complete coverage of the 30 codes (28/30). It shows the capability set is no longer Whisper-exclusive, but at 30B parameters it is two orders of magnitude over the phone budget. A distilled edge variant would be a new reopen trigger; none is announced.
- Gemma 4 E2B removes the licence objection raised against Gemma 3n, but as a 2.3B-effective LLM with a 30 s audio cap, no published audio language list and no language-probability output it still fails the constraints.
- Parakeet Redux at 178 MB is the strongest "European-only fast path" seen so far, should Shroud ever accept a two-model split; it does not change the one-family conclusion.

### Gaps
- GigaAM-Multilingual-v2's exact 21 languages, punctuation and language-ID behaviour (in `evaluation.md` / model cards, not read).
- Gemma 4's per-language ASR WER and the audio language list; whether the E2B FLEURS 0.09 is a WER fraction over all FLEURS languages.
- No new information was found in the window for Kyutai STT, FunASR/SenseVoice, FireRedASR, Dolphin, IBM Granite Speech, Microsoft Phi, Apple, Meta (beyond Omnilingual) or OpenAI open-weight speech models; absence of a search hit is not proof of no release.
- SOV-Transcribe-1 has no primary source in hand.

## Runtime news

### Takeaway
Nothing released in the window changes what each client can run, but three earlier gaps close: whisper.cpp 1.9.4 demonstrably runs turbo-architecture ggml files on Android phones, argmax-oss-swift's own notes use the 626 MB turbo build, and sherpa-onnx now exposes Whisper's language-probability distribution. The first real phone numbers for turbo show it is slower than real time on a mid-range Android CPU; NPU and WebGPU paths exist but only outside the current three runtimes or with caveats.

### Cited Findings

**whisper.cpp**
- v1.9.5 (6 Oct 2026) is a maintenance release that updates to ggml v0.26.0. v1.9.6 (23 Nov 2026) bumps ggml to 1.0.0, adds an API/ABI check to the release workflow, hides `whisper_log_internal`, fixes `.wts` output and pins the emscripten SDK to 7.0.0. Neither changelog contains a Whisper model feature, turbo-specific change or Parakeet change. — [v1.9.5](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.9.5); [v1.9.6](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.9.6)
- Synced ggml backend changes relevant to Android in v1.9.6: "ggml-cpu: use the 4x4 simd_gemm tile on ARM NEON", "hexagon: add Q5_0 and Q5_1 support", "opencl: add decomposed FA for Adreno", "vulkan: cap scalar flash attention at 8 rows for large heads on Qualcomm". In v1.9.5: "vulkan: disable large matmul tile on Samsung GPUs with 32KB shared memory", "hexagon: add q2_k and q3_k quant type support", "webgpu: add MMVQ support for … Q5_0 …". — [v1.9.6](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.9.6); [v1.9.5](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.9.5)
- Commits on master after v1.9.6 up to 30 Nov are fixes only (KV-cache re-allocation use-after-free #4218, struct naming #4203). — [whisper.cpp commits](https://github.com/ggml-org/whisper.cpp/commits/master)
- Turbo on the pinned version: two third-party model cards ran large-v3-turbo fine-tunes as ggml files on whisper.cpp v1.9.4, one of them on two Android phones (CPU backend with KleidiAI, OpenMP). — [Aivo Estonian turbo ggml](https://huggingface.co/Aivo/whisper-large-v3-turbo-et-verbatim-2604-ggml); [Jevvellabs turbo](https://huggingface.co/Jevvellabs/whisper-large-v3-turbo-cs-de-en-es-pl)
- Measured on phones (whisper.cpp 1.9.4, CPU, turbo fine-tune Q8_0, 10 minutes of continuous audio): OPPO Find X9 (Dimensity 9500) RTF 0.54, peak RAM about 2.1 GB; POCO X3 NFC (Snapdragon 732G, mid-range) RTF 1.34 (0.75× real time), peak RAM about 1.5 GB. On the Dimensity 9500, Q4_0 took 41 s per 30 s window with flash attention on and 13.5 s with it off. — [Aivo Estonian turbo ggml](https://huggingface.co/Aivo/whisper-large-v3-turbo-et-verbatim-2604-ggml)
- whisper.cpp ships Silero VAD as ggml `silero-v6.2.0` (download script and `--vad` / `-vm` flags in the README); a downstream PR states it is natively supported from v1.9.1. — [whisper.cpp README](https://github.com/ggml-org/whisper.cpp); [ggml-org/whisper-vad](https://huggingface.co/ggml-org/whisper-vad/commit/c5c26827b67dfd053856f92e824e14fdcc123daf); [openscreen PR 639](https://github.com/getopenscreen/openscreen/pull/639)

**Qualcomm NPU path (outside whisper.cpp)**
- Qualcomm AI Hub publishes Whisper-Large-V3-Turbo (Apache-2.0 tag, float precision, AI Hub Models v0.67.0, QAIRT 2.50/2.51, ONNX Runtime 1.30.0) with NPU latencies for one 30 s encoder pass and per decoder token: Snapdragon 8 Elite Gen 5 286 ms + 6.4 ms/token; 8 Gen 3 about 400 ms + 7.8 ms/token; 8 Gen 1 about 858 ms + 11.3 ms/token (QNN context binary). Input is fixed at 30 s (128×3000), max 200 decoded tokens. — [qualcomm/Whisper-Large-V3-Turbo](https://huggingface.co/qualcomm/Whisper-Large-V3-Turbo)
- Research prototype NPUsper (July 2026) runs Whisper base on a Galaxy S25 NPU via QNN with 0.46 W average power; the authors report Whisper large ran out of memory on the S25 in their setup. English-only evaluation; code is released. — [NPUsper](https://arxiv.org/html/2607.01108v1)

**WhisperKit / argmax-oss-swift**
- No release in the window. Latest is v1.1.1 (8 Oct 2026): crash fixes, removal of force unwraps, HF download changes (tokens only from config or `HF_TOKEN`, cancelled downloads now throw `CancellationError`), optional `useBackgroundSession` on `recommendedRemoteModels` / `fetchModelSupportConfig`. A 9 Oct commit adds overridable model-loading hooks. — [v1.1.1](https://github.com/argmaxinc/argmax-oss-swift/releases/tag/v1.1.1); [commits](https://github.com/argmaxinc/argmax-oss-swift/commits/main)
- v1.1.0 (6 Aug 2026) added incremental file loading (70%+ peak-memory saving on 3-hour inputs) and fixes for `promptTokens` and Chinese word timestamps; its CLI example uses `--model large-v3-v20240930_626MB`, i.e. the compressed turbo build runs on the current major version. — [v1.1.0](https://github.com/argmaxinc/argmax-oss-swift/releases/tag/v1.1.0)

**transformers.js / ONNX Runtime Web**
- transformers.js 4.3.0 (16 Sep 2026): WebGPU enabled for Safari 26 and above, ONNX Runtime upgraded, "Fix Whisper progress callbacks", structured-output package. 4.3.1 (7 Oct). 4.3.2 (28 Oct 2026): `getSupportedDevices()` exposed under `env.backends.onnx`, fix for external-data download failures hanging `from_pretrained`, LFM3 support. No Whisper feature change. — [4.3.0](https://github.com/huggingface/transformers.js/releases/tag/4.3.0); [4.3.2](https://github.com/huggingface/transformers.js/releases/tag/4.3.2)
- A community turbo export tuned for transformers.js/WebGPU (musetric, a lyrics-transcription project) documents: q4 encoder 433 MB + fp16 merged decoder 318 MB; requires a WebGPU adapter with `shader-f16`; workarounds for Adreno 600-series GPU bugs; measured one decoder token over a 30 s window at 266 ms on Adreno 660 (after optimisation, from 325 ms) versus 37 ms on a desktop NVIDIA GPU; cached decoder step 49.7 ms on Adreno 750; WASM memory about 272 MiB with separate weight files versus 1080–1445 MiB otherwise; peak VRAM 3101 MiB with the fp16 decoder versus 4089 MiB with q4. — [musetric/whisper-large-v3-turbo-onnx](https://huggingface.co/musetric/whisper-large-v3-turbo-onnx)
- The same card warns that "on repetitive non-English material the q4 decoder sometimes collapses instead of transcribing, and float16 does not", and that the turbo decoder is "more prone to repetition loops" than large-v3 on repeated sung lines. — [musetric/whisper-large-v3-turbo-onnx](https://huggingface.co/musetric/whisper-large-v3-turbo-onnx)
- A browser demo of the stock `onnx-community/whisper-large-v3-turbo` lists a 983 MB download on WebGPU with WASM fallback. Another community card recommends q4f16 encoder+decoder on WebGPU and a uint8 encoder with q4 decoder on WASM. — [hjlabs demo](https://ai.hjlabs.in/models/onnx-community/whisper-large-v3-turbo); [svonava turbo-uk ONNX](https://huggingface.co/svonava/whisper-large-v3-turbo-uk-onnx)

**sherpa-onnx**
- v2.0.0 (23 Oct), v2.0.1 (26 Oct), v2.0.2 (19 Nov), v2.0.3 (22 Nov 2026). Whisper-relevant changes: "Expose Whisper language ID probability distribution on OfflineRecognitionResult" (#4143), per-stream `language` override and per-stream language candidates for Whisper (#4189, #4093), configurable max tokens per second for Whisper (#4211), Rust `lang` / `lang_probs` (#4245, v2.0.3), a fix for character loss on byte-level-BPE tokens in the Whisper/Cohere recognisers (#3965), HLG decoding for offline CTC in C/JNI/Kotlin/WASM, and docs for reproducible F-Droid builds of the Android AAR. — [v2.0.2](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.2); [v2.0.3](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.3); [v2.0.0](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.0)

**ExecuTorch**
- v1.6.0 (12 Nov 2026) adds an experimental "ExecuTorch Native" portable `.ptn` program lowered at load time by Vulkan or ggml engines, and updates the QNN SDK to 2.51. The release notes contain no Whisper/ASR item. — [ExecuTorch v1.6.0](https://github.com/pytorch/executorch/releases/tag/v1.6.0)

### Inferences
- Shroud's Android pin (1.9.4) can load turbo; moving to 1.9.6 is not required for turbo and brings only backend tuning (NEON GEMM tile, Adreno/Qualcomm GPU fixes). The ABI check added in 1.9.6 and the ggml 1.0.0 bump suggest API stabilisation rather than new features.
- On mid-range Android CPUs turbo is not real-time: RTF 1.34 on a Snapdragon 732G means a 30 s voice note costs roughly 40 s of compute and about 1.5 GB peak RAM (Q8_0; lower quantisations should reduce RAM, speed not measured). Turbo as a default therefore needs a device-class gate; flagship SoCs (RTF 0.54) are fine.
- Flash attention should stay off on at least some ARM CPUs (41 s vs 13.5 s per window on Dimensity 9500); Shroud should check its own setting.
- An NPU route to turbo exists on Snapdragon (about 0.3–0.9 s encoder), but through Qualcomm's QNN binaries, not whisper.cpp, and fixed to 30 s inputs; it would be a second Android runtime.
- In browsers, turbo is practical only with WebGPU and `shader-f16` and roughly 3–4 GiB of GPU memory; decoder latency on phone GPUs (Adreno 660: about 0.27 s per token) makes mobile browsers a poor target. With Shroud's current single-threaded WASM build, turbo is not realistic; base/small stay the web choice unless WebGPU is adopted.
- sherpa-onnx now covers Shroud's "language with a probability" requirement for Whisper, making it a credible single-runtime alternative for all three clients if the three-stack maintenance cost ever becomes the problem.

### Gaps
- ONNX Runtime release notes could not be retrieved (the GitHub releases page and API returned 404 in this session), so WASM-threads/WebNN/WebGPU changes in ORT Web during the window are unverified. The only version signal is Qualcomm's use of ONNX Runtime 1.30.0.
- No measured turbo numbers for WhisperKit on specific iPhones were collected in this pass, and none for whisper.cpp with Vulkan/OpenCL on Android. Whether whisper.cpp's Android build can use the ggml Hexagon backend was not established.
- No news found for LiteRT/MediaPipe or MLX-on-iOS Whisper paths in the window.
- The musetric numbers come from a lyrics project on songs, not voice notes; its phone figures are per-token micro-benchmarks, not end-to-end real-time factors.
- transformers.js has no documented WASM multi-thread Whisper benchmark in the sources read.

## In-family improvements with published evidence

### Takeaway
There is still no multilingual distillation or fine-tune of large-v3/turbo that keeps all languages and repairs Thai/Hindi; fixes are per-language. Quantisation down to Q4/Q5 costs almost nothing on English and Estonian (at most +0.27 pp WER on phones), but the only per-language caveats point at the 4-bit decoder on non-English repetitive audio. Removing the 30 s padding naively raises hallucinations sharply, and turbo loops about five times as often as large-v3 on FLEURS.

### Cited Findings

**Multilingual distillations / fine-tunes**
- A Thai-only distillation of large-v3 exists (biodatlab `distill-whisper-th-large-v3`, MIT); a community ggml q5_0 build reports FLEURS Thai improving from 16.4% (stock large-v3-turbo) to 9.0% and warns against using it for other languages. — [whisper-th-thonburian-distil-ggml](https://github.com/yangyang1508/whisper-th-thonburian-distil-ggml) (figures from the search summary of the repository, not a full read)
- A four-language turbo fine-tune for code-switching (de/en/es/pl, MIT, Q8_0 ggml 834 MiB) cut held-out code-switching WER from 30.48% to 16.52% while monolingual FLEURS WER stayed within noise (6.33% stock vs 6.65%, n=48); it reports nothing for languages outside the four. Evaluated on whisper.cpp v1.9.4 with Silero VAD v5.1.2. — [Jevvellabs turbo](https://huggingface.co/Jevvellabs/whisper-large-v3-turbo-cs-de-en-es-pl)
- A 2026 SCiL paper fine-tunes Whisper large-v3 independently on each of the 81 FLEURS languages (one model per language, not turbo, not a single multilingual model). — [Fine-tuning Whisper Across 81 Languages](https://aclanthology.org/2026.scil-main.37/)
- Fine-tuning to suppress hallucination damages multilingual accuracy: a LoRA (r64) fine-tune of large-v3 on negatives plus synthetic positives cut silence hallucination from 61.9% to 2.4% but raised LibriSpeech WER from 3.5% to 4.1% and macro FLEURS CER from 0.305 to 0.398; negative-only training (Malaysian-turbo-v3) pushed typical-language CER to 1.259. — [Zolkepli, v2](https://arxiv.org/html/2609.32560v2)

**Quantisation loss**
- GGUF turbo on LibriSpeech test-clean: F16 (1.63 GB) 2.01%, Q8_0 (886 MB) 2.01%, Q6_K (693 MB) 2.01%, Q5_K_M (620 MB) 2.03%, Q4_K_M (536 MB) 2.04% WER. English only; desktop hardware. — [transcribe.cpp turbo docs](https://github.com/handy-computer/transcribe.cpp/blob/main/docs/models/whisper-large-v3-turbo.md)
- On two Android phones (Estonian turbo fine-tune, 287 items / about 65 min of FLEURS et, VoxPopuli et, degraded and non-speech audio): paired-bootstrap ΔWER versus on-device F16 was at most +0.27 pp for every quantisation (Q8_0 874 MB, Q5_K 574 MB, Q4_0 474 MB). On the desktop reference, Q4_0 matched F16 on clean audio (10.83% vs 10.90%) but was worse on degraded audio (19.39% vs 16.96%); Q8_0 was identical to F16 on both. — [Aivo Estonian turbo ggml](https://huggingface.co/Aivo/whisper-large-v3-turbo-et-verbatim-2604-ggml)
- A German turbo fine-tune card describes "~1% WER increase vs. FP16" as the expected cost of q5_0 on FLEURS de. — [MolyProduction turbo German q5_0](https://huggingface.co/MolyProduction/whisper-large-v3-turbo-german-ggml-q5_0) (from search summary)
- INT8 weight+activation quantisation of turbo (W8A8) reports roughly 98–100% recovery on LibriSpeech and FLEURS subsets including cmn_hans_cn and yue_hant_hk against a BF16 baseline (server stack, vLLM). — [RedHatAI turbo W8A8](https://huggingface.co/RedHatAI/whisper-large-v3-turbo-quantized.w8a8) (from search summary)
- ONNX q4 decoder: collapses "sometimes" on repetitive non-English material where fp16 does not; average WER over 13 songs was 22.75% (q4 decoder) vs 22.59% (fp16 decoder), and the fp16 decoder costs only 10 MB more download. — [musetric/whisper-large-v3-turbo-onnx](https://huggingface.co/musetric/whisper-large-v3-turbo-onnx)

**Hallucination and looping**
- On FLEURS (58 languages, 20 clips each, greedy, no forced language, no temperature fallback), looping affects 4.7% of turbo clips versus 0.9% for large-v3; macro-mean CER is 0.511 (turbo) vs 0.305 (large-v3) while the typical-language median is 0.078 vs 0.075. On repeated-speech clips the 95th-percentile ratio of emitted to true repeats is 18.3 for turbo and 1.00 for large-v3. — [Zolkepli, v2](https://arxiv.org/html/2609.32560v2)
- On 4,421 voice-free clips both OpenAI checkpoints wrote something on every clip; 53.6% of large-v3's outputs and 72.1% of turbo's were stock lexicon phrases. The authors note a blocklist only works once the audio is already known to be blank, and report no measurements for VAD or `no_speech` thresholds. Suppress-token approaches were not tested; a planned 34-configuration decoder ablation (beam, temperature fallback, repetition penalties) was not run. — [Zolkepli, v2](https://arxiv.org/html/2609.32560v2)
- With a VAD pre-pass and the recommended pipeline, the Estonian turbo build reports 0.0 false words per minute on its non-speech items for F16, Q8_0 and Q4_0 (desktop reference run). — [Aivo Estonian turbo ggml](https://huggingface.co/Aivo/whisper-large-v3-turbo-et-verbatim-2604-ggml)
- whisper.cpp's CLI documentation lists phantom text on music/silence as a known issue and suggests VAD, language pinning, `--no-fallback` and tighter thresholds; a downstream issue describes trimming non-speech before decoding as "the standard defence" for push-to-talk recordings. — [whisper.cpp README](https://github.com/ggml-org/whisper.cpp); [whisper_ggml PR 28](https://github.com/sk3llo/whisper_ggml/pull/28)

**Short-audio / variable-length encoder**
- Skipping the 30 s padding is not free: on 250 LibriSpeech samples a no-padding Whisper baseline hallucinated on 34.4% versus 0.0% with full padding. NPUsper recovers 0.0% by detecting hallucinated tokens online from last-layer decoder cross-attention (stop decoding when the attention peak pattern reverses); the same detector cut hallucination from 24.0% to 2.0% on Whisper small and 36.4% to 6.8% on medium. A padded encoder pass costs about 720 ms, 3.8× the unpadded pass for roughly 9 s of input (Galaxy S25 / Snapdragon X Plus). English only; evaluated end to end with Whisper base. — [NPUsper](https://arxiv.org/html/2607.01108v1)
- WhisperFlow (Dec 2024) appends a learned 0.5 s "hush word" instead of padding, cutting effective input from 30 s to about 10 s, and reports that zero or white-noise padding is ineffective. — [WhisperFlow](https://arxiv.org/html/2412.11272v1)
- WhisperKit's paper uses block-diagonal masking so the encoder output for a 15 s zero-padded block is computed at compile time and reused. Voxtral's paper investigated dropping the 30 s padding and kept it. — [WhisperKit paper](https://arxiv.org/html/2507.10860); [Voxtral paper](https://arxiv.org/pdf/2507.13264)

**LLM post-correction**
- The only on-topic result: a fine-tuned 3B Llama correcting Whisper output for Rajasthani reached 40.83% WER versus 62.30% raw, but a fine-tuned Whisper baseline did better on WER (38.05%). — [Post-ASR Correction for Low-Resource Rajasthani](https://dl.acm.org/doi/10.1145/3793254) (from search summary)

### Inferences
- Q5-class quantisation of turbo (about 550–620 MB) is supported by evidence on English and Estonian; the residual risk is on noisy audio at 4-bit and on a 4-bit decoder for non-English. Keeping the decoder at higher precision (it is small: 4 layers) is a cheap hedge on ONNX; on ggml, Q5 over Q4 is the analogous choice.
- Turbo's worse macro FLEURS CER is driven by looping tails rather than by the typical language, so loop guards (compression-ratio threshold, max tokens per second, repetition detection) and a VAD front-end matter more for turbo than for large-v3. sherpa-onnx's new configurable max-tokens-per-second for Whisper is the same idea.
- Short-audio encoder tricks (no padding, shorter context) are not safe to adopt in stock whisper.cpp/WhisperKit/transformers.js without a hallucination detector; the published fixes are research code on base-size models in English.
- There is no evidence that on-device LLM post-correction helps the 30 required languages; the one study found fine-tuning Whisper itself was better.

### Gaps
- No per-language quantisation sweep (F16 vs Q8 vs Q5 vs Q4) for Thai, Hindi, Hebrew, Arabic, Ukrainian or Vietnamese was found for either large-v3 or turbo; this remains something Shroud must measure itself.
- No published evaluation of Core ML palettised turbo/large-v3 per language beyond the WhisperKit paper already in the earlier notes.
- No multilingual turbo fine-tune that repairs Thai/Hindi while retaining the other languages was found; no Hindi-specific turbo fine-tune was found.
- No measured comparison of Silero VAD v5 vs v6 as a Whisper front-end, and no measured effect of `suppress_tokens` on silence hallucination.
- No 2026 Calm-Whisper follow-up with released multilingual weights was found.

## Independent 2026 benchmarks per language (small, base, turbo, large-v3)

### Takeaway
No independent 2026 source compares all four Whisper sizes per language on FLEURS or Common Voice. The best new data point is a full FLEURS per-language table for turbo alone (Q8_0), which covers all 30 Shroud codes and shows Hebrew (29.7 WER), Hindi (18.9), Arabic (15.5), Hungarian (15.1) and Thai (13.2 CER) as turbo's weakest required languages.

### Cited Findings
- FLEURS test, large-v3-turbo Q8_0 GGUF (transcribe.cpp, validated 13 Sep 2026; WER unless marked CER), the 30 required codes: en 4.38, de 4.54, es 3.12, fr 5.51, it 2.77, pt 4.17, nl 5.98, pl 5.81, ru 5.93, uk 7.31, tr 6.97, ar 15.48, hi 18.85, ja 4.82 (CER), ko 5.24 (CER), zh 8.50 (CER), sv 8.72, da 13.60, nb 9.10, fi 8.29, cs 11.81, el 13.26, he 29.71, id 7.20, th 13.15 (CER), vi 9.48, ro 10.90, hu 15.07, ca 5.42, hr 12.54. No small/base/large-v3 columns. — [transcribe.cpp turbo docs](https://github.com/handy-computer/transcribe.cpp/blob/main/docs/models/whisper-large-v3-turbo.md)
- Aggregate turbo vs large-v3 on FLEURS (58 languages): typical-language median CER 0.078 vs 0.075; macro mean 0.511 vs 0.305 because of looping tails. Base large-v3 has 35 of 58 languages under 0.15 CER; Spanish, Italian and Dutch are at 0.01. — [Zolkepli, v2](https://arxiv.org/html/2609.32560v2)
- Whisper large-v3 on FLEURS Ukrainian: 6.51% WER, versus 6.79% for Parakeet-TDT-0.6B-v3 and 9.07% for seamless-m4t-v2-large (NVIDIA's paper, Table 11). — [Canary-1B-v2 & Parakeet v3 paper](https://arxiv.org/pdf/2509.14128) (from search summary; column alignment not independently checked)
- Turbo's gap to large-v3 widens on low-resource languages: on Pashto the compression costs about 15 pp on CV24 (zero-shot, outside Shroud's list). — [Pashto benchmark](https://arxiv.org/pdf/2604.04598) (from search summary)
- Small-sample stock-turbo FLEURS WER via whisper.cpp 1.9.4 Q8_0 (n=12 per language): de 9.01, en 8.80, es 2.56, pl 5.42. — [Jevvellabs turbo](https://huggingface.co/Jevvellabs/whisper-large-v3-turbo-cs-de-en-es-pl)

### Inferences
- Combining the turbo table with the earlier report's large-v3 Ukrainian figure, turbo is within about one point of large-v3 on Ukrainian (7.31 vs 6.51), consistent with turbo being close on mid-resource European languages.
- Turbo's Hindi 18.85 on full FLEURS is somewhat better than the 22.3 from the 50-utterance July 2026 sample in the earlier report, so that sample probably overstated the Hindi gap; Hebrew at 29.71 is a new flag that the earlier report did not have.
- Because the turbo table is at Q8_0 and LibriSpeech shows Q8_0 equal to F16, these figures are a fair proxy for unquantised turbo.

### Gaps
- No per-language figures for Whisper base or small from an independent 2026 source for Thai, Hindi, Hebrew, Ukrainian, Arabic or Vietnamese; no same-harness large-v3 column to pair with the turbo table.
- No Common Voice per-language comparison of the four sizes was found.
- Normalisation rules in the transcribe.cpp table (especially for Hebrew, Arabic and Thai) were not read, so the absolute values should not be compared with other tables without checking.
