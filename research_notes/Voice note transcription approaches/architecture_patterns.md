# Where and when voice-note transcription happens: architecture patterns (state: 30 November 2026)

Reading note: web sources were reached through search and page fetches on 2026-11-30. Two primary
pages would not load their body text (WhatsApp Help Center article 241617298315321, Apple iPhone
User Guide "Send and receive audio messages"); what is cited from them comes from search-engine
excerpts of those pages and is marked as such. Repository facts cite file paths in
`/Users/niklas/Documents/development/shroud` (branch `dev`, working tree as of 2026-11-30).

## 0. What Shroud does today (from the repository)

### Takeaway
The brief's description ("the receiver's device transcribes when the user taps") is incomplete:
all three clients already have **sender-side transcription** (the recording device transcribes its
own note beside the send, behind a "Transcribe automatically" setting that is off by default) and
the transcript annotation already goes to **the chat peer and the user's own other devices**. So
"sender-side" and "share one transcript with every device" are existing mechanisms that need
tightening, not new architecture.

### Cited Findings
- **Trigger, received notes:** on tap. iOS bubble shows "Transcribe" until a transcript exists —
  `ios/shroud/ShroudUI/Components/VoiceMessageBubble.swift:628`. No client transcribes a
  *received* note automatically; the setting text says "Transcribes the voice messages you send,
  right after sending. When off, tap the transcript button next to a voice message to transcribe
  it." — `ios/shroud/Features/Main/TranscriptionLanguageView.swift` (automaticTranscriptionCard).
- **Trigger, own notes (sender side):** when `transcribesAutomatically` is on, the sender's device
  transcribes its own recording *beside* the send, never in front of it; the note goes out at once
  and the transcript follows. iOS: `ios/shroud/Features/Main/ConversationView.swift:1594-1612`
  (`transcriptProvider`, guarded by `TranscriptionPreferences.transcribesAutomatically` and
  `VoiceTranscriber.modelIsInstalled()`); preference defined in
  `ios/shroud/Services/Voice/TranscriptionLanguage.swift:177-186` (UserDefaults
  `transcription.automatic`, default off, wiped on log out). Android:
  `android/app/src/main/java/de/corespace/shroud/core/messaging/SendPipeline.kt:1659-1665` →
  `AnnotationSender.beginOwnTranscript`
  (`android/app/src/main/java/de/corespace/shroud/core/messaging/AnnotationSender.kt:71`), gated in
  `ui/conversation/composer/ComposeController.kt:384,457`. Web:
  `web/src/voice/recorder.ts:495,520` (`pendingTranscript`), `web/src/screens/AppShell.tsx:2026-2095`
  (`sendVoiceNote`), `web/src/voice/transcriber.ts:41` ("Send never waits on it — the transcript
  follows the note as an annotation"). I did not find a web/`transcribesAutomatically` switch by
  that name; the web path transcribes whenever the recorder produced a `pendingTranscript`.
- **Two carriers for a sender transcript:** (a) inside the sealed voice media payload (field `c`)
  when the transcript is known before sending — `ios/shroud/Services/Messaging/MessagingController.swift:3494`
  ("A `transcript` known up front is sealed inside the media payload"), read on web at
  `web/src/messaging.ts:822-823`; (b) as a later annotation message when it finishes after the send.
- **Who receives a shared transcript:** the chat peer *and* the sharer's other devices. "is shown
  here at once and follows to the other side — and our other devices — as `content_type =
  annotation` … so nobody transcribes the same note twice" —
  `android/.../core/messaging/AnnotationSender.kt:15-21`; same wording in
  `web/src/messaging.ts:1467-1471` (`shareTranscript`). This holds both for a transcript of a
  received note (`shareTranscript`) and of one's own note (`beginOwnTranscript`).
- **Precedence / trust today:** the first transcript shared for a note wins and a later one never
  replaces it — `ios/shroud/Services/Messaging/PendingSharedTranscripts.swift:15-20`. Android shares
  only if the note has no transcript yet — `AnnotationSender.kt:61`. Web accepts an annotation
  from either party of the chat (`web/src/messaging.ts:826-834`). The annotation names its
  recipient inside the sealed body (audit finding M7) — `AnnotationSender.kt` `send`,
  `web/src/messaging.ts:1489`. I saw no field recording *which device or which model* produced
  the text, and no UI marking a transcript as "made by the other side".
- **Server view:** the server sees only `content_type` (`text` / `media` / `annotation`) and
  ciphertext — `docs/architecture.md:64,76`. Annotations never push — `docs/architecture.md:267`.
- **Limits:** transcript clamped to 16 KiB (`web/src/crypto/mediaPayload.ts:179`); web does not
  transcribe notes over 300 s (`web/src/voice/transcriber.ts:28`). Notes-to-self share nothing;
  a failed share is silent ("best effort") — `AnnotationSender.kt:23-26`.
- **Models and rules:** iOS Whisper small, web base, Android base; Whisper detects the language
  once per note with device-language and per-chat-history weighting —
  `docs/architecture.md:328`, `docs/transcription-plan.md` (T0.5, rules R1–R3). Rule R3: "Audio
  and transcripts stay on the device. Only model weights are downloaded."
- `docs/voice-takes.md` covers multi-note "takes" (`tk`/`tp`/`tn` payload fields) and says nothing
  about transcription.

### Inferences
- Because the annotation already reaches the peer, **the receiver already trusts sender-supplied
  (and peer-supplied) transcript text** without any provenance label. The spoofing exposure
  discussed in section 2 exists today; moving more transcription to the sender does not create it,
  it makes it the common case.
- "First transcript wins" means quality is decided by whichever device finishes first, which may
  be the weakest one (web/Android base), and a better later transcript (iPhone small or larger)
  is discarded. This is the main obstacle to a "best device transcribes" policy.
- With automatic transcription off by default, most notes are probably transcribed by a
  recipient on tap; the sender path only helps users who turned the setting on.

### Gaps
- Not checked: whether Android's `MessageAnnotation.parseTranscript` enforces first-wins the same
  way as iOS, and whether the web client has an equivalent of the automatic-transcription switch.
- No telemetry exists (by design) on how often transcripts are requested or shared.

## 1. How other messengers do it

### Takeaway
Among end-to-end encrypted messengers only WhatsApp, Apple Messages and Google Messages ship
transcription, and all three run it **on the device that displays the transcript, per device,
without syncing the text**; Telegram and WeChat do it on servers (not E2EE chats). Signal,
Threema, Wire, Element, Session and Viber had no built-in feature that I could find.

### Cited Findings

**WhatsApp**
- Launched 21 November 2024. "Transcripts are generated on your device so that no one else, not
  even WhatsApp, can hear or read your personal messages." Enable under Settings › Chats › Voice
  message transcripts, choose a transcript language; transcribe one message by long-press ›
  "transcribe". — [WhatsApp blog](https://blog.whatsapp.com/introducing-voice-message-transcripts)
- Help Center (excerpt via search; body would not load): transcripts are off by default; "Once
  enabled, the message recipient can see voice message transcripts. The sender can't see the
  transcripts."; generated on device, voice messages stay end-to-end encrypted. —
  [WhatsApp Help Center](https://faq.whatsapp.com/241617298315321/?helpref=uf_share&cms_platform=android)
- The user picks **one transcript language in settings**; there is no per-note language detection.
  WhatsApp's own explanation of "Transcript unavailable": the language setting doesn't match the
  message, words aren't recognised (noise), or the language isn't supported; WhatsApp says
  transcripts may be inaccurate. — reported from the Help Center by
  [PhoneArena](https://www.phonearena.com/news/whatsapp-update-voice-message-transcripts_id165096)
  and [TechPP, 14 Apr 2025](https://techpp.com/2025/04/14/whatsapp-voice-message-transcripts/)
- Launch languages: Android English, Portuguese, Spanish, Russian; iOS a longer list that depends
  on the iOS version (iOS 16 about a dozen, iOS 17 more). —
  [The Star/launch coverage](https://www.thestar.com.my/tech/tech-news/2024/11/22/whatsapp-rolling-out-transcription-for-voice-messages-in-multiple-languages),
  [MacRumors](https://www.macrumors.com/2024/11/21/whatsapp-voice-message-transcripts/)
- Android uses downloadable language packs "downloaded locally on the device"; by 17 Sep 2026
  (beta 2.26.37.5) WhatsApp was adding English, German, French, Italian and Japanese variants on
  top of Arabic, Spanish, Hindi, Portuguese and Russian; the article also describes a mode in
  which WhatsApp transcribes automatically and "the transcription appears as text below the audio
  player". — [WABetaInfo, 17 Sep 2026](https://wabetainfo.com/whatsapp-is-rolling-out-new-languages-for-voice-transcriptions/)
- Linked devices: WhatsApp's Help Center says channel voice-update transcripts "aren't supported
  for linked devices including WhatsApp Web, WhatsApp for Mac, and WhatsApp for Windows" —
  [WhatsApp Help Center, channels](https://faq.whatsapp.com/1339924517208346/?cms_platform=android).
  For personal voice messages a third-party guide says the Help Center lists WhatsApp Web as
  unsupported — [Kaption](https://kaptionai.com/blog/en/whatsapp-voice-message-transcription-not-showing/) (not verified against the primary page).

**Signal**
- No built-in voice-note transcription; third-party guides dated June 2026 state Signal's
  documentation lists none. — [Sonix guide](https://sonix.ai/resources/transcribe-signal-voice-notes/) (vendor; no Signal statement found)
- Community workarounds run Whisper locally as a *linked desktop device* that can read the
  account's messages: [signal-voice-scribe](https://github.com/JakeTheRabbit/signal-voice-scribe);
  an earlier Signal Desktop fork with Coqui STT was shown in a
  [Mozilla community call, July 2022](https://community.mozilla.org/it/?p=4342).

**Telegram**
- Server-side. `messages.transcribeAudio` starts a transcription that may return pending and be
  updated later; non-Premium users get a weekly quota and a per-message duration cap set by
  server config; boosted supergroups can unlock it for members. —
  [Telegram API docs](https://core.telegram.org/api/transcribe)
- Launched for Premium in June 2022; opened to all users with a limit of two per week (reported
  late 2023). — [Engadget](https://www.engadget.com/telegram-now-offers-all-users-limited-transcriptions-of-voice-messages-185114448.html?src=rss),
  [PhoneArena](https://www.phonearena.com/news/Telegram-expands-voice-transcription-to-free-users-and-adds-new-features_id153129)
- Engine: Telegram's Privacy Policy (clause 8.5, as quoted) says the content of voice messages
  users choose to convert "may be passed to Google"; Kod.ru reports Google Cloud Speech-to-Text,
  on tap only ("→A"), and **not available in secret chats** (Telegram's only E2EE mode). —
  [Kod.ru, 23 Jun 2022](https://kod.ru/telegram-and-google-speech-to-text)

**Apple Messages (iMessage)**
- iOS 17 (announced June 2023): "When sending an audio message, it's transcribed automatically so
  users can read it in the moment or listen later." The same release states on-device processing
  only for Live Voicemail, not explicitly for audio messages. —
  [Apple Newsroom](https://www.apple.com/au/newsroom/2023/06/ios-17-makes-iphone-more-personal-and-intuitive)
- Automatic, no setting; the transcript also shows for audio messages you send; both sides need
  iOS 17. — [iPhone Life, 16 Sep 2024](https://www.iphonelife.com/content/voice-message-transcription)
- Apple publishes no language list for this feature; transcription follows the keyboard language.
  — [iPhone Life troubleshooting](https://www.iphonelife.com/content/voice-message-transcription-not-working)

**Google Messages**
- Launched with Pixel 7 (October 2022): Pixel "will now transcribe" received voice messages;
  features "work on your Pixel device itself"; English, Japanese, German, French at launch. —
  [Google blog](https://blog.google/products/pixel/calling-messaging-pixel-7/)
- Later extended to Pixel 6 and some Samsung phones, Spanish added, works in SMS/MMS/RCS threads,
  enabled by default with an off switch in settings. —
  [Android Central](https://androidcentral.com/apps-software/how-set-up-voice-message-transcription)

**WeChat**
- Sender-side convert-while-recording: swipe to the top right while recording and release to
  convert the voice message to text; the language is the one set for the account. —
  [WeChat Help Center](https://cs.help.wechat.com/hc/en-us/articles/11917834863247-How-do-I-convert-a-voice-message-to-text-during-recording)
- WeChat exposes server speech-recognition interfaces to developers —
  [Weixin developer docs](https://developers.weixin.qq.com/doc/oplatform/en/Mobile_App/WeChat_Smart_APIs/Speech_recognition_interface.html).

**Element / Matrix**
- No shipped feature. A community RFC (element-x-android #7462, opened 17 Aug 2026) proposes
  on-device Whisper via sherpa-onnx (tiny 104 MB default, base, small), opt-in, on tap, models
  downloaded from Hugging Face, transcripts kept only in memory and **not shared as events**.
  A maintainer labelled it "X-Needs-Product" and raised app size and model-download/verification
  complexity; no decision by 1 Oct 2026. —
  [element-x-android #7462](https://github.com/element-hq/element-x-android/issues/7462)
- Existing Matrix transcription runs as bots that decrypt the attachment and send it to an ASR
  server — e.g. [matrix-transcribe-voice-messages](https://github.com/MarioCakeDev/matrix-transcribe-voice-messages).

**Threema, Wire, Session, Viber, LINE**
- Threema's recent Android changelog lists voice-message playback speed, no transcription —
  [Threema 4.55 changelog](https://threema.com/en/changelog/threema-455-for-android).
- For Threema, LINE and Viber only third-party "export the audio and upload it" tools turned up —
  e.g. [Speechy (App Store)](https://apps.apple.com/us/app/read-a-voice-message-speechy/id1610599711?uo=4),
  [ScreenApp/Viber](https://screenapp.io/transcription/viber-voice-message) (vendor pages).

**Instagram DMs** (not asked, for context): a comparison post says Instagram added voice-message
transcription to DMs in May 2025 — [VoxPrint](https://voxprint.app/en/blog/how-to-transcribe-voice-messages) (third party, unverified).

### Inferences
- Comparison table (from the findings above):

  | Product | Where | Which side | Trigger | Language choice | Transcript synced |
  | --- | --- | --- | --- | --- | --- |
  | WhatsApp | on device (Android language packs) | receiver only; sender cannot see it | on tap; an automatic mode is reported in 2026 beta coverage | one language set by the user | no evidence of sync; Web/desktop unsupported per third-party reading of the Help Center |
  | Apple Messages | Apple's system recogniser (on-device not stated by Apple for this feature) | each side for itself | automatic | keyboard language | not stated |
  | Google Messages | on device | receiver | automatic, default on | few languages | not stated |
  | Telegram | server (Google) | whoever taps | on tap, quota | server | server-side result; not in secret chats |
  | WeChat | server-style ASR | sender converts while recording (text replaces voice) | gesture | account language | n/a |
  | Signal, Threema, Wire, Element, Session, Viber, LINE | none found | – | – | – | – |
  | Shroud | on device (Whisper) | sender (opt-in) and receiver (on tap) | both | detected per note | yes, E2EE annotation to peer and own devices |

- **Shroud is already ahead of every E2EE messenger found on two axes**: per-note language
  detection (WhatsApp makes the user pick one language and fails on a mismatch) and an encrypted
  shared transcript (nobody else syncs it; every WhatsApp device and every Apple device computes
  its own).
- The mainstream products use vendor/OS speech engines with per-language packs rather than one
  multilingual model; that buys small downloads and speed but produces the "wrong language →
  transcript unavailable" failure.
- The mainstream E2EE design deliberately does **not** show the receiver any text produced by the
  sender; WhatsApp states the sender cannot even see the receiver's transcript. That sidesteps
  the trust question in section 2 entirely.

### Gaps
- WhatsApp's engine on iOS (launch coverage said Siri must be enabled, which suggests Apple's
  speech framework) and on Android (model family) — no vendor statement or reverse-engineering
  write-up found. The exact wording of an Automatic/Manual setting in the Help Center could not
  be read.
- Apple: no primary statement that Messages audio transcription is on-device, no language list,
  nothing on whether transcripts sync through iCloud Messages.
- Signal: no official statement of position found (blog, GitHub or forum).
- Wire, Session, Viber, LINE: absence is inferred from lack of results, not confirmed in their
  changelogs.

## 2. Sender-side transcription

### Takeaway
Sender-side transcription exists in two forms in the wild: Apple Messages shows the sender a
transcript of their own audio, and WeChat lets the sender convert speech to text before sending.
No E2EE messenger found ships the sender's transcript *to the receiver as the transcript of the
audio* — except Shroud, which already does. I found no published security analysis of
sender-supplied transcripts; the nearest literature is on sender-crafted link previews and on
split-view ("equivocation") attacks.

### Cited Findings
- Apple: transcription happens automatically "when sending an audio message"; the transcript also
  appears on audio messages you send. — [Apple Newsroom](https://www.apple.com/au/newsroom/2023/06/ios-17-makes-iphone-more-personal-and-intuitive),
  [iPhone Life](https://www.iphonelife.com/content/voice-message-transcription)
- WeChat: convert-to-text during recording on the sender's side. —
  [WeChat Help Center](https://cs.help.wechat.com/hc/en-us/articles/11917834863247-How-do-I-convert-a-voice-message-to-text-during-recording)
- WhatsApp takes the opposite position: "The sender can't see the transcripts." —
  [WhatsApp Help Center](https://faq.whatsapp.com/241617298315321/?helpref=uf_share&cms_platform=android) (search excerpt)
- Shroud already ships both carriers (payload field and annotation) — see section 0,
  `MessagingController.swift:3494`, `AnnotationSender.kt:71`.
- Nearest security literature: link previews are generated from content the sender or page
  controls, and the displayed hostname/title can be crafted to mislead —
  [Stivala & Pellegrino, NDSS 2020](https://trouge.net/papers/link-previews_ndss20.pdf).
- "Send and Pretend" (USENIX Security 2026) shows a malicious member can give different group
  members different views of the same message and says this is possible across prevalent E2EE
  messenger designs. — [arXiv 2607.27510](https://arxiv.org/pdf/2607.27510),
  [USENIX PDF](https://www.usenix.org/system/files/usenixsecurity26-gegenhuber.pdf)
- A bug-bounty write-up describes a Messenger E2EE client keeping a trusted-looking display label
  while the sender changed the target URI (display/target mismatch). —
  [GitHub PoC](https://github.com/Aryal-rajiv/Messenger-bugbounty-research) (researcher's own claim, not peer reviewed)

### Inferences
- **Benefits (reasoned, not sourced):** one compute pass instead of one per recipient device; the
  sender's device knows the speaker's languages (device locale, keyboard) so detection is easier;
  the raw PCM is available before lossy encoding; it can run while recording; the sender can see
  and, if the UI allows, correct the text before or after sending; the recipient gets text with
  the note, including on a web client or weak phone that could not produce a good one.
- **Risks (reasoned):**
  - *Spoofing/mismatch.* A sender with a modified client can attach any text to any audio. The
    sender could equally send that text as a normal message, so authorship is not forged; what is
    new is the UI claim "this is what the audio says". Harm cases: a receiver who reads and never
    listens (the feature's purpose), search/notification previews built from the transcript,
    accessibility users who cannot listen, and forwarding or quoting the transcript as evidence.
    In Shroud the *peer* can also annotate *my* note (transcript of a received note is shared
    back), so the spoof works in both directions.
  - *Honest errors look authoritative.* A Whisper hallucination from the sender's base model
    becomes the fixed transcript on every device under "first wins".
  - *Metadata.* A separate annotation message leaks to the server that a voice note was
    transcribed, when, and roughly how long the text is (ciphertext length); a transcript inside
    the media payload hides the event but still adds length unless padded. Shroud's server
    already sees `content_type = annotation`.
  - *Sender cost.* Battery, heat and model download on the sender, who gets nothing from it
    unless they read their own transcript; a sender on a weak device produces the worst
    transcript for everyone.
  - *Consent.* The sender may not want a searchable text form of what they said to exist; Shroud
    handles this by making it opt-in.
- **Mitigations that follow:** label provenance in the UI ("Transcript from Anna's device" versus
  "Made on this device"); carry model id and language in the annotation; let the receiver always
  re-transcribe locally and prefer the local result; replace "first wins" by a quality order;
  keep notification/search text from peer-supplied transcripts distinguishable; pad or bucket
  annotation sizes.

### Gaps
- No paper, CVE or audit that analyses transcript or caption spoofing in an E2EE messenger was
  found. The trade-off analysis above is reasoning from the link-preview and split-view
  literature, not a cited result.
- Google Recorder/Pixel: Recorder transcribes on device as a product, but I found no case of a
  Google app sending a sender-made transcript to a recipient; not researched further.

## 3. "Best device transcribes" and syncs the transcript

### Takeaway
No product found lets the user's strongest device transcribe and sync the text to their other
devices; WhatsApp and Apple recompute per device and WhatsApp's linked clients appear to have no
transcripts at all. Shroud's annotation is already the transport for this pattern; what is
missing is a policy for *which* transcript wins and a way to ask another device to do the work.

### Cited Findings
- WhatsApp linked devices (Web, Mac, Windows) do not support transcripts for channel voice
  updates per WhatsApp; third-party reading says the same for personal messages. —
  [WhatsApp Help Center, channels](https://faq.whatsapp.com/1339924517208346/?cms_platform=android),
  [Kaption](https://kaptionai.com/blog/en/whatsapp-voice-message-transcription-not-showing/)
- The closest existing thing is community tooling that links a desktop as a Signal device and
  runs Whisper there — but it shows the text on that desktop only. —
  [signal-voice-scribe](https://github.com/JakeTheRabbit/signal-voice-scribe)
- Element X proposal keeps transcripts in memory on one device and shares nothing. —
  [element-x-android #7462](https://github.com/element-hq/element-x-android/issues/7462)
- Shroud: the annotation reaches "our other devices, iPhone included" —
  `web/src/messaging.ts:1467-1471`; first transcript wins —
  `ios/shroud/Services/Messaging/PendingSharedTranscripts.swift:15-20`.

### Inferences
- What Shroud would need for "best device": (1) provenance in the annotation (model, language,
  maybe a quality score) and a rule that a better model's transcript replaces a weaker one;
  (2) optionally an E2EE "please transcribe message X" request to the user's own devices, so a
  tap on web is answered by the iPhone; (3) a fallback to local transcription after a short wait
  when no stronger device is online. Step 1 alone already fixes the case where the iPhone has
  seen the note.
- Limits: the strong device must be online and unlocked enough to decrypt and run a model in the
  background; iOS background execution time is restricted, so a phone in a pocket is an
  unreliable transcription server. A desktop/web client with WebGPU may be the better "strong
  device" for some users.
- In a two-person chat the strongest device overall may belong to the *other* person. Shroud's
  annotation already crosses to the peer, so "best device in the chat" works today, at the cost of
  the trust question in section 2. A stricter variant would only auto-accept transcripts from
  one's own devices and show the peer's as "from the other side".

### Gaps
- No product precedent, so no data on reliability of device-to-device transcription requests.
- Whether a request/response between own devices fits Shroud's push rules (annotations never
  push, `docs/architecture.md:267`) needs a design decision.

## 4. Streaming / live transcription while recording

### Takeaway
Streaming models are mature for dictation and captions, but the only voice-message use found is
WeChat's convert-while-recording; no messenger was found showing a live transcript for a note
that is still sent as audio. For Shroud, streaming would mainly buy a transcript that is finished
at the moment of sending (so it travels inside the media payload) and a chance for the sender to
see mistakes.

### Cited Findings
- Apple's SpeechAnalyzer/SpeechTranscriber (iOS 26, WWDC 2025) can emit "volatile" results —
  quick, less accurate guesses that are later replaced by final results — and is aimed at longer
  on-device audio. — [Apple WWDC25 session 277](https://developer.apple.com/videos/play/wwdc2025/277/),
  [SpeechTranscriber docs](https://developer.apple.com/documentation/speech/speechtranscriber.md)
- SpeechAnalyzer had no equivalent of `contextualStrings` (term biasing) as of iOS 26.0, per a
  developer write-up. — [dev.to](https://dev.to/simple_memo/ios-26s-speechanalyzer-on-a-live-mic-the-5-things-the-docs-dont-tell-you-2ng5)
- Moonshine v2 (Feb 2026) is a streaming-encoder model for latency-critical on-device use; the
  streaming model card targets English. — [arXiv 2602.12241](https://arxiv.org/abs/2602.12241),
  [model card](https://huggingface.co/UsefulSensors/moonshine-streaming-tiny)
- Kyutai STT is streaming with a fixed delay: `stt-1b-en_fr` 0.5 s (English, French),
  `stt-2.6b-en` 2.5 s (English). — [Kyutai](https://kyutai.org/stt)
- WhisperKit is documented as on-device real-time ASR. — [arXiv 2507.10860](https://arxiv.org/html/2507.10860v1)
- WeChat converts speech to text during recording. —
  [WeChat Help Center](https://cs.help.wechat.com/hc/en-us/articles/11917834863247-How-do-I-convert-a-voice-message-to-text-during-recording)

### Inferences
- Streaming-only models found cover one or two languages; Shroud's 30-language requirement
  (`docs/transcription-plan.md`, Goal) rules them out as the single engine. Apple's SpeechTranscriber
  is per-locale, so it would also give up per-note language detection (rule R1) unless the
  language is known first.
- A cheaper route to the same benefit with Whisper: transcribe completed 30 s windows in the
  background while recording continues, so only the last window remains at send time. Shroud
  already starts the model when recording begins (`ConversationView.swift:1531-1536`).
- Live text in the recording UI changes the product (the user watches text instead of speaking
  freely) and exposes errors mid-sentence; showing the finished transcript on the sender's own
  bubble, as Shroud does now, gets most of the correction benefit without it.

### Gaps
- No evidence of any messenger using streaming ASR for audio notes other than WeChat's
  conversion; no measurements of what streaming costs in battery during a recording.
- Multilingual coverage of Moonshine v2 and newer streaming models was not verified (another
  researcher covers models).

## 5. Automatic on receipt versus on tap

### Takeaway
The two E2EE products that transcribe automatically (Apple Messages, Google Messages) use an OS
speech engine that is already resident and cheap; WhatsApp launched opt-in and on tap, with an
automatic mode only reported later. Nobody found auto-transcribes with a Whisper-class model on
receipt.

### Cited Findings
- WhatsApp at launch: off by default, per-message long-press › Transcribe; "It will not
  automatically transcribe every message". — [WhatsApp blog](https://blog.whatsapp.com/introducing-voice-message-transcripts),
  [TechCrunch](https://techcrunch.com/2024/11/21/whatsapp-rolls-out-voice-message-transcripts)
- By Sep 2026 WABetaInfo describes automatic transcription as an existing mode, with language
  packs downloaded when the user first enables transcripts. —
  [WABetaInfo](https://wabetainfo.com/whatsapp-is-rolling-out-new-languages-for-voice-transcriptions/)
- Apple: automatic, no switch. — [iPhone Life](https://www.iphonelife.com/content/voice-message-transcription)
- Google Messages: on by default, can be switched off. —
  [Android Central](https://androidcentral.com/apps-software/how-set-up-voice-message-transcription)
- Shroud: automatic applies to *own sent* notes only and is off by default because "runs it for
  every note, which not everyone wants" — `ios/shroud/Services/Voice/TranscriptionLanguage.swift:177-179`.
- Element maintainers' concern about on-device Whisper: app size and model download/verification.
  — [element-x-android #7462](https://github.com/element-hq/element-x-android/issues/7462)

### Inferences
- Battery/latency: automatic-on-receipt multiplies compute by every device of every recipient and
  runs for notes nobody would have read; sender-side automatic runs once per note. If Shroud wants
  "text is just there", sender-side (already built) is the cheap way; on-receipt automatic should
  at most be a fallback when no transcript arrived, limited to short notes, Wi-Fi/charging, or
  the open chat.
- Privacy: on-device automatic transcription creates plaintext text of every note at rest
  (searchable, shown in previews) without the user asking; Shroud seals stored transcripts
  (rule R3) but the text still widens what a seized unlocked device shows. Push-triggered
  background work also cannot decrypt when the history key is locked.
- Setting patterns seen: off / on-tap / automatic (WhatsApp); default-on with off switch
  (Google); no switch (Apple); plus a language choice. Shroud's current two-state switch covers
  only own notes.

### Gaps
- No vendor battery figures for automatic transcription. WhatsApp's exact setting names were not
  readable from the primary page.

## 6. UX research and data on voice-message transcripts

### Takeaway
I found no public usage data (how often transcripts are opened) and no study of the accuracy
users accept for voice-note transcripts. The citable material is about failure modes: wrong
language and noise produce "unavailable" in WhatsApp, and Whisper is documented to invent text.

### Cited Findings
- WhatsApp lists language mismatch, unrecognised words/background noise and unsupported language
  as causes of "Transcript unavailable" and warns transcripts may be inaccurate. —
  [PhoneArena](https://www.phonearena.com/news/whatsapp-update-voice-message-transcripts_id165096),
  [TechPP](https://techpp.com/2025/04/14/whatsapp-voice-message-transcripts/)
- Apple users report audio-message transcription stopping for Spanish; Apple gives no language
  list and transcription follows keyboard language. —
  [Apple Community thread](https://discussions.apple.com/thread/256071599),
  [iPhone Life](https://www.iphonelife.com/content/voice-message-transcription-not-working)
- Whisper hallucination: about 1 % of transcriptions (1.4 % of 13,140 segments, spring 2023 API)
  contained invented phrases or sentences; about 38–40 % of those were judged harmful; more
  frequent with long pauses (aphasia speakers). — [Koenecke et al., "Careless Whisper", FAccT 2024](https://arxiv.org/abs/2402.08021)
- Acceptability: in an accessibility study a corrected transcript at about 6.2 % WER fell in the
  range deaf and hard-of-hearing participants rated highly acceptable, and WER is criticised as
  not matching perceived accuracy. — [arXiv 2503.15120](https://arxiv.org/html/2503.15120)
- A survey-research paper treats WER below 25 % as usable for analysis (a research convention,
  not a user threshold). — [Survey Practice](https://www.surveypractice.org/article/90388-keep-the-noise-down-on-the-performance-of-automatic-speech-recognition-of-voice-recordings-in-web-surveys)
- Vendor argument that names and numbers matter more to readers than average WER. —
  [AssemblyAI blog](https://www.assemblyai.com/blog/transcription-accuracy-vs-transcription-quality) (vendor)

### Inferences
- Hallucinated text is worse in a *shared* transcript than in a local one: under sender-side or
  best-device designs one device's invented sentence is shown to everyone as the note's content.
  That argues for running the shared transcript on the best available model and for the
  silence/tail guards already planned (`docs/transcription-plan.md` T1.3–T1.8) before widening
  sharing.
- WhatsApp's main documented complaint class (language mismatch) is one Shroud avoids by
  detecting the language; Shroud's exposure is instead wrong detection on short notes and
  small-model errors.

### Gaps
- No vendor or academic numbers on the share of voice notes that get transcribed, read-instead-
  of-listen rates, or user-rated accuracy thresholds for messaging. No systematic collection of
  user complaints (app-store reviews, Reddit) was retrieved.
