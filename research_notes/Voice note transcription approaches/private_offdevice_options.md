# Private off-device transcription options and the hosted speech-to-text ceiling (state as of 30 November 2026)

Reading notes for the report writer:

- "Vendor claim" marks a statement that comes only from the provider. "Audited" or "independent" marks third-party evidence.
- WER = word error rate, lower is better. RTF speed is given as "x real time" (audio seconds per processing second).
- Several figures came through search-result summaries rather than a full read of the primary page. Those are marked "(via search summary)". Check them before quoting them as exact.
- Sources I could not open or find are listed under Gaps, not filled in from memory, except where a line says "from memory, not re-fetched".

## 1. Confidential computing for AI inference in messengers (WhatsApp, Apple, Google, Signal)

### Takeaway
All three large deployments use the same pattern: hardware-isolated VMs, remote attestation checked by the client, an IP-hiding relay, stateless processing and a public log of allowed binaries. The audits show the pattern is workable but brittle: WhatsApp's pre-launch audit found 8 high-severity flaws that would have let a Meta insider or a compromised host read plaintext, and the pattern still rests on trusting the CPU/GPU vendor and on physical security of the data centre. None of the three uses it for voice-note transcription in a messenger; WhatsApp's own voice transcripts are on-device.

### Cited Findings

**WhatsApp Private Processing (Meta)**
- Announced 29 April 2025. Flow: anonymous credentials prove a genuine WhatsApp client; the client fetches HPKE keys from a third-party CDN; it connects by Oblivious HTTP through a third-party relay that hides its IP from Meta; it opens an RA-TLS session with the TEE and checks the attestation measurement against a third-party ledger; the request is encrypted with an ephemeral key; a confidential VM processes it without storing messages. Meta does not name the third parties in this post. — [Meta Engineering, 29 Apr 2025](https://engineering.fb.com/2025/04/29/security/whatsapp-private-processing-ai-tools/)
- Features named at announcement: summaries of unread messages and writing suggestions, both opt-in and user-triggered. The page's sidebar lists a later post, "Bringing Private Processing to Meta AI Glasses" (23 Sep 2026); only the headline was visible. — [Meta Engineering](https://engineering.fb.com/2025/04/29/security/whatsapp-private-processing-ai-tools/)
- Meta's stated guarantees (vendor claims): no intermediary including Meta can read the data; failures should be fail-closed or publicly discoverable; no remote shell into the CVM, even from the host; builds only from checked-in source with multi-engineer review; only "limited reliability logs" may leave the CVM. Meta committed to publish the CVM image, a third-party log of image digests, attestation-verification source and an in-app request log. — [Meta Engineering](https://engineering.fb.com/2025/04/29/security/whatsapp-private-processing-ai-tools/)
- Hardware: AMD SEV-SNP confidential VMs with NVIDIA confidential GPUs. — [Trail of Bits blog, 7 Apr 2026](https://blog.trailofbits.com/2026/04/07/what-we-learned-about-tee-security-from-auditing-whatsapps-private-inference/)
- Trail of Bits audit (report dated August 2025, public write-up 7 April 2026): 28 issues, 8 high, 4 medium, 4 low, 12 informational (severity split via search summary). 16 fully fixed, 4 partially fixed, 8 low/informational not addressed with Meta's justification in Appendix F. — [Trail of Bits blog](https://blog.trailofbits.com/2026/04/07/what-we-learned-about-tee-security-from-auditing-whatsapps-private-inference/); [report PDF mirror](https://cyberinsider.com/wp-content/uploads/2026/04/2025-08-meta-whatsapp-privateprocessing-securityreview.pdf)
- Named findings: TOB-WAPI-13, environment variables loaded after measurement, so an insider could inject `LD_PRELOAD` and attestation would not show it; TOB-WAPI-17, ACPI tables not measured, so a malicious hypervisor could add fake devices with memory access; TOB-WAPI-8, firmware patch level taken from the report instead of AMD's certificate; TOB-WAPI-7, attestation not fresh, so a stolen report plus TLS key could be replayed indefinitely; TOB-WAPI-10, physical attacks outside AMD's threat model; TOB-WAPI-18, CVM images not fully reproducible (progress, not complete). — [Trail of Bits blog](https://blog.trailofbits.com/2026/04/07/what-we-learned-about-tee-security-from-auditing-whatsapps-private-inference/)
- Further concerns reported from the same audit (via search summary): OHTTP key configuration was delivered directly from Meta's servers; attestation was not tied to Meta-controlled CPUs, so a compromised SEV-SNP CPU anywhere could have impersonated the service; security checks on the NVIDIA GPUs were missing. — [CyberInsider](https://cyberinsider.com/whatsapp-private-inference-pre-launch-audit-uncovered-critical-flaws/)
- NCC Group reviewed the "Message Summarization Service" (115 person-days, first half of 2025, report dated 27 Aug 2025). 21 findings: 16 fixed, 1 low not fixed, 4 risk-accepted by Meta. One finding: unneeded network interfaces in the protected VMs that a compromised host could have used to exfiltrate data (counts via search summary). — [NCC Group public report](https://www.nccgroup.com/research/public-report-meta-whatsapp-message-summarization-service/); [CyberInsider](https://cyberinsider.com/whatsapps-ai-system-passes-security-audit-but-with-asterisks/)
- WhatsApp voice message transcripts (launched 21 Nov 2024) are generated on the device, off by default, and initially covered only a few languages (English, Portuguese, Spanish, Russian reported). They do not use Private Processing. — [WhatsApp blog](https://blog.whatsapp.com/introducing-voice-message-transcripts); [TechCrunch, 21 Nov 2024](https://techcrunch.com/2024/11/21/whatsapp-rolls-out-voice-message-transcripts)
- ACLU critique: if an attestation key is extracted from one server, a compromised machine can impersonate the enclave and receive user data. — [ACLU, "Secure messaging and AI don't mix"](https://www.aclu.org/news/privacy-technology/secure-messaging-and-ai-dont-mix)

**Apple Private Cloud Compute (PCC)**
- Design as published by Apple in June 2024 (from memory, not re-fetched this session): Apple-silicon servers, stateless computation, no privileged runtime access, OHTTP relay run by a third party, client refuses to send unless the node's attested software measurement is in a public transparency log, plus a Virtual Research Environment for researchers. — [Apple Security Research](https://security.apple.com/blog/private-cloud-compute/)
- Independent evidence is narrow: Apple publishes rolling SOC 3 reports (EY), latest seen covering 1 Aug 2025 to 31 Jul 2026, scoped to the "PCC Provisioning System"; the auditor explicitly gives no assurance on Apple's AI services. — [Apple PCC SOC 3 report](https://help.apple.com/pdf/certifications/en_US/2026-Apple-PCC-SOC-3-Report-08-01-25-to-07-31-26.pdf)
- Academic critique (HPI, TU Darmstadt, IMDEA Networks, arXiv 2605.24239, May 2026): specifications are public but the shipped binaries are not reproducible and carry no symbols, so spec and binary can differ unnoticed; the models are not accessible. Their tests found responses state-independent, as claimed (via search summary). — [arXiv 2605.24239](https://arxiv.org/html/2605.24239)

**Google Private AI Compute**
- Announced 11–12 November 2025. Runs Gemini models in AMD-based TEEs on CPUs and on Google TPUs ("Titanium Intelligence Enclaves"), with attestation, an IP-blinding relay and a transparency log. First uses: Pixel features, including an upgrade to the Recorder app. — [The Register, 12 Nov 2025](https://www.theregister.com/2025/11/12/google_touts_private_ai_compute/); [Google technical brief](https://services.google.com/fh/files/misc/private_ai_compute_technical_brief.pdf); [InfoQ](https://www.infoq.com/news/2025/11/google-private-ai-compute-tee)
- NCC Group review (started spring 2025, public report 11 Nov 2025) covered the Oak session library, attestation between front end and model serving, the IP-blinding relay, the transparency log, outbound RPC enforcement and the front-end server. Conclusion: a high level of protection from malicious insiders. Findings included a timing side channel in the IP-blinding relay that could in theory unmask users, and attestation flaws leading to denial of service and protocol attacks, with Google working on fixes (findings via search summary). — [NCC Group public report](https://www.nccgroup.com/research/public-report-google-private-ai-compute-review/)

**Signal**
- Signal has no server-side AI features. Whittaker publicly promised "no AI clutter, no surveillance ads — whatever the rest of the industry does" in response to WhatsApp's AI and ads. — [GB News](https://www.gbnews.com/tech/signal-app-ai-adverts-whatsapp-rival)
- At SXSW (March 2025) she said agentic AI is not in Signal's future because Signal collects no user data. — [Austin American-Statesman, 8 Mar 2025](https://www.statesman.com/story/business/technology/2025/03/08/sxsw-2025-austin-signal-meredith-whittaker-keynote-openai-google-meta-guy-kawasaki/78978133007/)

**Attacks on the hardware the pattern depends on**
- TEE.fail (October 2025; Georgia Tech, Purdue, Synkhronix): a DDR5 memory-bus interposer costing under $1,000 extracts secrets from Intel SGX/TDX and AMD SEV-SNP (even with Ciphertext Hiding), including Intel attestation keys; the researchers say extracted keys also defeat NVIDIA GPU confidential computing. Needs physical access. AMD and Intel treat physical attacks as out of scope. — [The Hacker News, Oct 2025](https://thehackernews.com/2025/10/new-teefail-side-channel-attack.html); [BleepingComputer](https://www.bleepingcomputer.com/news/security/teefail-attack-breaks-confidential-computing-on-intel-amd-nvidia-cpus/amp/); [Schneier](https://schneier.com/blog/archives/2025/11/new-attacks-against-secure-enclaves.html)
- Mior (CVE-2026-0462, ETH Zurich, disclosed 10 Nov 2026): a malicious host with BIOS control and a PCIe device can read and write SEV-SNP guest memory and forge attestation reports; 1,000 of 1,000 attempts succeeded on EPYC 9135. SEV firmware fix released 12 Aug 2026; the BIOS part is targeted for December 2026. Affects EPYC 7003 to 9005. — [Cloud Security Alliance research note, 16 Nov 2026](https://labs.cloudsecurityalliance.org/research/csa-research-note-confidential-ai-inference-tee-limits-20261/)
- Skyfall (CVE-2026-40671, ETH Zurich and Google, disclosed 10 Nov 2026): a malicious hypervisor alone, with no hardware tampering, can leak SEV-SNP guest register state; researchers recovered a disk encryption key. Shown on Zen 3 and Zen 4, not Zen 5. Microcode fix 12 Aug 2026. — [CSA research note](https://labs.cloudsecurityalliance.org/research/csa-research-note-confidential-ai-inference-tee-limits-20261/)

**Who can technically reach plaintext in this pattern**
- Per design: only the attested VM. Per the audits and attacks above, also: (a) anyone who can change unmeasured inputs to the VM (Meta insider before the fixes), (b) anyone with physical access to a server in the fleet, or to any server whose attestation the client accepts, (c) a malicious host exploiting an unpatched CPU flaw, (d) anyone who exploits a bug in the software inside the VM. — [Trail of Bits](https://blog.trailofbits.com/2026/04/07/what-we-learned-about-tee-security-from-auditing-whatsapps-private-inference/); [CSA research note](https://labs.cloudsecurityalliance.org/research/csa-research-note-confidential-ai-inference-tee-limits-20261/)

### Inferences
- The guarantee is "the operator would have to break hardware or ship a detectably different binary", not "the operator cannot". It is strictly weaker than Shroud's present rule and of a different kind: end-to-end encryption needs no trust in hardware vendors or in the party that physically holds the machines.
- Every one of these systems had to be audited by a top firm for months (NCC: 115 person-days for one component) and still shipped with unreproducible images. A small project cannot reproduce that assurance itself; it could only inherit it from a provider.
- No large E2EE messenger sends voice notes to a TEE for transcription. WhatsApp chose on-device for exactly this feature while having Private Processing available, which is a relevant precedent.

### Gaps
- No statement found in which Signal or Whittaker addresses Private Processing or confidential computing by name; her recorded objections are to AI agents and OS-level access in general.
- Meta's security white paper, the names of its OHTTP relay and ledger operators, and the full list of Private Processing features as of November 2026 were not retrieved.
- Apple's PCC post was not re-fetched; the feature list using PCC in 2026 is not confirmed. Whether Google's Recorder transcription itself runs in Private AI Compute is not confirmed by any source found.
- NCC's Google findings and the ToB severity split come from secondary summaries; the PDFs were not read in full.

## 2. Building blocks for a small team: confidential GPU VMs and turnkey attested inference

### Takeaway
Attested speech-to-text can be bought off the shelf in late 2026: Tinfoil (Whisper large-v3-turbo, Voxtral), Privatemode by Edgeless Systems in the EU (Whisper large-v3, Voxtral Mini), and NEAR AI / Phala (Whisper large-v3 at $0.006/min). The weak points for Shroud are client verification in the browser and on mobile, the single central provider this adds to a self-hosted product, and a real breach of one such provider in November 2026.

### Cited Findings

**Tinfoil (US, "Made in SF")**
- Speech-to-text models: `whisper-large-v3-turbo` (809M, 90+ languages, `/v1/audio/transcriptions`, OpenAI-compatible), `voxtral-small-24b` (8 languages, up to 30 min per transcription), `voxtral-mini-4b-realtime` (streaming over WebSocket, 13 languages). Plain large-v3 is not offered. — [Tinfoil audio docs](https://docs.tinfoil.sh/models/audio.md)
- Price (vendor page, fetched Nov 2026): Whisper Turbo $0.01 per request; Voxtral $0.20 per 1M input tokens and $0.60 per 1M output tokens; Voxtral Realtime $0.002 per request. — [Tinfoil pricing](https://tinfoil.sh/pricing)
- Verification design (vendor documentation): AMD SEV-SNP or Intel TDX report covering firmware, kernel, initrd and config; NVIDIA GPU checked at boot with `nvattest` and bound to the CPU report; expected measurements published as a Sigstore bundle in the transparency log and tied to a public GitHub repo; model weights checked with dm-verity; the enclave's TLS key is in the attestation, and the client sends nothing if it differs. — [Tinfoil attestation architecture](https://docs.tinfoil.sh/verification/attestation-architecture)
- Browser: certificate pinning is not available to web pages, so the JavaScript SDK uses "EHBP", which fetches the enclave's attested HPKE public key and encrypts request and response bodies to it (RFC 9180); headers stay readable for routing. — [Tinfoil attestation architecture](https://docs.tinfoil.sh/verification/attestation-architecture)
- Limit: realtime transcription can be verifiably connected only with `tinfoil-js` in Node, not in browsers. — [Tinfoil audio docs](https://docs.tinfoil.sh/models/audio.md)
- SDKs confirmed in the pages read: JavaScript, Python, a Go verifier and a CLI. The Python client picks a router enclave and verifies it against the GitHub repo automatically. "V3 attestation" and features depending on it were described as beta (via search summary). — [PyPI tinfoil](https://pypi.org/project/tinfoil/); [Tinfoil changelog](https://docs.tinfoil.sh/resources/changelog)
- Trust that remains (from the vendor's own description): AMD, Intel and NVIDIA root keys; Sigstore; Tinfoil's release pipeline; and the unnamed data-centre host, which can drop traffic but is claimed unable to read CVM memory. — [Tinfoil attestation architecture](https://docs.tinfoil.sh/verification/attestation-architecture)

**Privatemode (Edgeless Systems, Germany)**
- Speech-to-text: `whisper-large-v3` (default) and Voxtral Mini 3B, OpenAI-compatible transcription API. Limits per request: 50 MB, 1 hour of audio, 1 GB decoded PCM. — [Privatemode STT cookbook](https://docs.privatemode.ai/cookbook/stt/)
- Client verification: a local "Privatemode proxy" (the documented path; apps talk to `localhost:8080`) or a JavaScript/TypeScript SDK that does attestation and encryption in the application. Operated by a German company on confidential-computing infrastructure in the EU (vendor statement). — [Privatemode docs](https://docs.privatemode.ai/)

**NEAR AI Cloud and Phala**
- NEAR AI Cloud launched 3 December 2025 on Intel TDX with Intel and NVIDIA attestations (via search summary). — [NEAR AI](https://near.ai/?p=10856)
- Phala's catalogue (fetched Nov 2026) lists TEE-hosted speech-to-text: Whisper large-v3 $0.006/min (served by NEAR AI per the page's verifier graphic), Voxtral Small 24B $0.003/min (served by Tinfoil), Qwen3 ASR 1.7B $0.00045/min, Qwen3 ASR 0.6B $0.0002/min. Stack described as TDX with H100/H200/B300 GPUs. The client verifies the gateway's TDX quote with a fresh nonce using `dcap-qvl`; each response carries a signed receipt. Only OpenAI-compatible Python and cURL usage is shown. — [Phala private inference](https://phala.com/solutions/private-ai-inference)
- Incident: on 8 November 2026 an attacker exploited a remote-code-execution flaw in the SGLang inference engine on a NEAR AI server and pivoted further. The attacker could observe requests processed on that server that day, including confidential-mode requests; NEAR AI has not said whether any were read. About 100 users' names and emails, 18 agents' chat histories on a non-TEE legacy deployment and two customers' API keys (found in logs) were exposed. The SGLang flaw CVE-2026-15969 still had no fixed release on 16 Nov 2026. — [CSA research note, 16 Nov 2026](https://labs.cloudsecurityalliance.org/research/csa-research-note-confidential-ai-inference-tee-limits-20261/)

**Confident Security / OpenPCC**
- OpenPCC is an open-source Go framework modelled on Apple PCC (encrypted requests, confidential GPU attestation); Confident Security sells a managed service, CONFSEC. An arXiv paper (2606.11145, June 2026) benchmarks a prototype on Llama-3 8B. No speech-to-text offering was found. — [OpenPCC on GitHub](https://github.com/openpcc/openpcc); [CSA, Introducing OpenPCC](https://cloudsecurityalliance.org/articles/introducing-openpcc); [arXiv 2606.11145](https://arxiv.org/html/2606.11145v1)

**Raw confidential GPU capacity**
- Tinfoil rents confidential containers with GPUs at $5.90 (H200), $8.12 (B200) and $9.23 (B300) per GPU-hour with a monthly commitment. — [Tinfoil pricing](https://tinfoil.sh/pricing)
- Azure has offered confidential inferencing with Whisper since a September 2024 preview (via search-result title only; not read). — [Microsoft Tech Community](https://techcommunity.microsoft.com/blog/azure-ai-services-blog/azure-ai-confidential-inferencing-preview/4248181)

### Inferences
- Cost is not the obstacle. At Phala/NEAR's $0.006/min a 30-second voice note costs $0.003; at Tinfoil's $0.01 per request it costs $0.01 regardless of length. Someone has to hold the API key and pay, though: in Shroud that would be each operator (key on the operator's server, which then relays ciphertext it cannot read only if the client encrypts to the enclave) or the project.
- For Shroud's clients the verification story is uneven. Web: possible in principle with Tinfoil's JS SDK and HPKE body encryption, but the verifier is JavaScript served by the operator's nginx, so the operator who serves the web client can swap the verifier. That weakness already exists for the web client's E2EE code, so it adds no new trusted party, but it means browser attestation proves nothing against the operator. iOS and Android: no native Swift or Kotlin verifier was confirmed for any provider; Privatemode's documented path is a local proxy, which does not fit a phone app.
- A turnkey provider puts one company and one jurisdiction (Tinfoil and NEAR: US; Privatemode: Germany/EU) in the path of every opted-in voice note from every Shroud deployment. That is a central party in a product whose design has none.
- The NEAR AI incident is the most relevant single fact for this decision: attestation was intact and plaintext requests were still observable, because the bug was inside the measured software. A voice note sent that day could have been read.
- Renting a confidential GPU and running the attested stack oneself costs roughly $4,300–6,700 per GPU-month at Tinfoil's rates (my arithmetic, 730 h), which is out of reach for a small self-hosted project and still leaves the reproducible-build and verifier work to do.

### Gaps
- Privatemode's prices, exact TEE hardware and browser verification details were not retrieved (pricing and attestation pages not read).
- Whether any provider ships a Swift or Kotlin attestation verifier was not confirmed either way. Tinfoil's SDK list on the pages read does not mention them.
- No information found on attested speech-to-text from Brave, Proton or Venice.
- Azure and GCP confidential GPU VM prices and regions, and NVIDIA's own documentation on Blackwell confidential computing, were not researched.
- Server locations for Tinfoil, NEAR AI and Phala are not stated on the pages read.

## 3. Self-hosted, operator-run transcription next to the Shroud stack

### Takeaway
An operator-run Whisper server is cheap and fast on a GPU and usable on a strong CPU, but it is not a privacy design: the operator's machine holds the plaintext audio and transcript, so it ends "the server only sees ciphertext" for every message that uses it. A CPU-only SEV-SNP VM does not change that, because the operator is the host, has physical access, and is exactly the attacker that 2025–2026 attacks serve.

### Cited Findings
- faster-whisper reference benchmark, 13 minutes of audio, large-v2 on an RTX 3070 Ti 8 GB, beam 5: 63 s fp16 (about 12x real time, 4.5 GB VRAM); 59 s int8 (2.9 GB VRAM); 16–17 s with `batch_size=8` (about 46–49x real time, 4.5–6.1 GB VRAM). openai/whisper took 143 s. — [faster-whisper README](https://raw.githubusercontent.com/SYSTRAN/faster-whisper/master/README.md)
- Same benchmark, small model on CPU (Intel i7-12700K, 8 threads, beam 5): faster-whisper int8 102 s (about 7.6x real time, 1.5 GB RAM); batched int8 51 s (about 15x, 3.6 GB RAM); whisper.cpp fp32 125 s. — [faster-whisper README](https://raw.githubusercontent.com/SYSTRAN/faster-whisper/master/README.md)
- The README has no CPU figures for large-v3 or large-v3-turbo. — [faster-whisper README](https://raw.githubusercontent.com/SYSTRAN/faster-whisper/master/README.md)
- Third-party CPU figures for large-v3 disagree by an order of magnitude (all via search summary, methodology unclear): about 10x real time on a Ryzen 7 7700X with int8; about 2x real time with faster-whisper on an i5-13400F; slower than real time (RTF about 2.5) on an i9-12900K. One 2026 comparison puts large-v3-turbo on CPU at RTF about 0.2 (5x real time), roughly 5x the throughput of large-v3 on the same unnamed CPU. — [runaihome.com](https://runaihome.com/blog/whisper-large-v3-self-hosted-transcription-server-2026/); [promptquorum.com](https://www.promptquorum.com/power-local-llm/local-whisper-stt-comparison); [dev.to](https://dev.to/jovan_chan_9500711396d4e6/self-host-whisper-large-v3-as-a-transcription-server-in-2026-faster-whisper-fastapi-3d9g); [x2q.net](https://www.x2q.net/post/whisper-backend-shootout/)
- Model sizes: base 74M parameters, small 244M, large-v3 1550M, large-v3-turbo 809M. Turbo is large-v3 with the decoder cut from 32 layers to 4, described by OpenAI as a "minor quality degradation". — [openai/whisper-large-v3-turbo model card](https://huggingface.co/openai/whisper-large-v3-turbo)
- SEV-SNP against the machine's own operator: Mior needs host and BIOS control plus a PCIe device and yields guest memory access and forged attestation; Skyfall needs only a malicious hypervisor on Zen 3/4; TEE.fail needs physical access and under $1,000 of equipment. AMD treats physical attacks as out of scope. — [CSA research note](https://labs.cloudsecurityalliance.org/research/csa-research-note-confidential-ai-inference-tee-limits-20261/); [The Hacker News](https://thehackernews.com/2025/10/new-teefail-side-channel-attack.html)

### Inferences
- Plain statement of exposure: with an operator-run transcription service, the operator (and anyone who compromises or seizes the server, or the hosting company) can read the audio and the transcript of every voice note sent to it. The client must decrypt the note and send plaintext, or send the key. "No logging", RAM-only processing and per-request ephemeral keys reduce what is left on disk afterwards and what a later intruder finds. They do nothing against the operator, who controls the code that runs.
- Per-request ephemeral keys only help if the key's other end is something the operator cannot open, which means an attested TEE. On an operator-owned commodity server the attacker in the TEE threat model and the server owner are the same person, and the owner has the physical access all the published attacks require. A cloud-hosted SEV-SNP VM moves the trust to the cloud provider but the operator still chooses the image, so clients would need reproducible builds and a pinned measurement published by the Shroud project. That is the Meta/Tinfoil engineering effort without the staff.
- Hardware sizing for voice notes (typically under 2 minutes): any 6–8 GB GPU runs large-v3 or turbo at tens of times real time, so a note transcribes in a few seconds. On CPU-only hosts, which is what a typical Docker Compose VPS is, large-v3 is somewhere between slower than real time and 10x real time depending on cores; turbo int8 is the realistic choice at a few times real time. Expect several GB of RAM (large-v2 int8 used 2.9 GB of VRAM in the reference benchmark; CPU RAM will be of that order).
- This could still be offered honestly as "trusted-server transcription": an explicit opt-in that says the server operator can read these voice notes. That suits a family or company deployment where the users and the operator are the same people. It must not be described as private from the server.
- One more leak: transcription by the recipient sends the sender's speech to a server without the sender's consent. Any off-device option needs a rule for that (sender-side flag or per-conversation consent).

### Gaps
- No reliable, reproducible CPU benchmark for large-v3 or large-v3-turbo with stated core counts was found. An own measurement on a typical operator VPS (4–8 vCPU) is needed.
- No documented, deployed pattern was found for a small self-hosted service that runs Whisper in a CPU SEV-SNP VM with client-side attestation. WhisperX and Speaches specifics were not researched.

## 4. Accuracy, speed and price ceiling: hosted and large models versus Whisper base and small

### Takeaway
The gap between what Shroud runs today and a large model is very large outside the major languages: on FLEURS the mean WER over Shroud's 30 languages is 38.8% for base, 21.5% for small and 10.3% for large-v2. The best 2026 hosted models are better again than Whisper large-v3 (about 2% versus 4–4.6% on an English-heavy index; roughly a third to a quarter of large-v3's error on multilingual sets by vendor claim), at $0.7 to $6 per 1,000 minutes.

### Cited Findings

**Whisper by size, FLEURS and Common Voice 9, WER %, from the Whisper paper (December 2022, Appendix D.2).** Extracted by an automated reader from tables split across chunks; the reader flagged a small risk of column misalignment, so spot-check against the PDF before publishing. — [Whisper paper via ar5iv](https://ar5iv.labs.arxiv.org/html/2212.04356); [arXiv PDF](https://arxiv.org/pdf/2212.04356)

| Language | FLEURS base | FLEURS small | FLEURS medium | FLEURS large-v2 | CV9 base | CV9 small | CV9 large-v2 |
|---|---|---|---|---|---|---|---|
| English | 8.9 | 6.1 | 4.4 | 4.2 | 21.9 | 14.5 | 9.4 |
| German | 17.9 | 10.2 | 6.5 | 4.5 | 24.5 | 13.0 | 6.4 |
| Spanish | 9.9 | 5.6 | 3.6 | 3.0 | 19.6 | 10.3 | 5.6 |
| French | 28.5 | 15.0 | 8.7 | 8.3 | 37.3 | 22.7 | 13.9 |
| Italian | 17.9 | 9.8 | 5.2 | 4.0 | 30.5 | 16.0 | 7.1 |
| Portuguese | 13.0 | 7.3 | 5.0 | 4.3 | 23.7 | 12.5 | 6.3 |
| Dutch | 33.0 | 16.4 | 9.9 | 6.7 | 29.5 | 14.2 | 5.8 |
| Polish | 30.8 | 14.7 | 8.0 | 5.4 | 32.8 | 16.9 | 7.6 |
| Russian | 20.5 | 11.4 | 7.2 | 5.6 | 28.8 | 15.0 | 7.1 |
| Ukrainian | 37.7 | 19.3 | 11.6 | 8.6 | n/a | n/a | n/a |
| Turkish | 27.5 | 15.9 | 10.4 | 8.4 | 38.6 | 23.7 | 14.5 |
| Arabic | 48.8 | 30.6 | 20.4 | 16.0 | 84.4 | 66.4 | 53.8 |
| Hindi | 101.1 | 38.4 | 26.8 | 21.5 | 106.5 | 43.6 | 21.9 |
| Japanese | 22.8 | 12.0 | 7.1 | 5.3 | 24.2 | 14.0 | 9.1 |
| Korean | 27.8 | 19.6 | 16.4 | 14.3 | n/a | n/a | n/a |
| Chinese | 34.1 | 20.8 | 12.1 | 14.7 | 44.9 | 29.4 | 26.8 |
| Swedish | 37.4 | 20.8 | 11.2 | 8.5 | 42.4 | 22.1 | 10.6 |
| Danish | 57.6 | 32.8 | 19.5 | 13.8 | 57.5 | 32.1 | 14.4 |
| Norwegian | 44.0 | 24.2 | 12.9 | 9.5 | n/a | n/a | n/a |
| Finnish | 43.1 | 24.0 | 13.9 | 9.7 | 52.9 | 30.5 | 14.4 |
| Czech | 66.0 | 37.6 | 21.3 | 13.3 | 63.1 | 34.1 | 13.5 |
| Greek | 53.5 | 30.8 | 19.0 | 12.5 | 51.5 | 31.7 | 16.0 |
| Hebrew | 61.7 | 44.4 | 33.1 | 27.1 | n/a | n/a | n/a |
| Indonesian | 33.1 | 16.3 | 10.2 | 7.1 | 36.1 | 18.4 | 8.5 |
| Thai | 38.2 | 21.9 | 15.4 | 11.5 | 32.1 | 18.1 | 8.0 |
| Vietnamese | 40.5 | 21.2 | 12.7 | 10.3 | 51.6 | 33.3 | 18.2 |
| Romanian | 56.0 | 29.8 | 20.0 | 14.4 | 55.9 | 33.2 | 15.8 |
| Hungarian | 65.0 | 38.9 | 24.3 | 17.0 | 71.9 | 44.4 | 19.7 |
| Catalan | 29.0 | 16.2 | 9.6 | 7.3 | 39.9 | 23.8 | 14.1 |
| Croatian | 59.1 | 33.4 | 19.3 | 13.4 | n/a | n/a | n/a |

- Chinese, Japanese, Thai and Korean rows are character-based or differently normalised in the paper and are not comparable with the others as "words wrong". — [Whisper paper](https://arxiv.org/pdf/2212.04356)
- Whisper large-v3 on FLEURS in a newer paper (Voxtral, arXiv 2507.13264, July 2025, Table 4, via search summary): Arabic 15.44, Dutch 5.87, German 5.46, Hindi 28.87, Italian 2.71. Voxtral Mini Transcribe on the same sets: 14.64, 4.89, 3.54, 10.32, 2.31. Normalisation differs from the 2022 paper, so these do not line up exactly with the table above. — [Voxtral paper](https://arxiv.org/pdf/2507.13264)
- Mistral claims (vendor, 2026, secondhand report): Voxtral Small Transcribe 3 reaches 4.1% WER on "FLEURS 45" with the language given and 4.0% inferred, against 16.0% and 14.9% for Whisper large-v3; no per-language breakdown published. — [AI Weekly](https://aiweekly.co/alerts/mistral-voxtral-3-posts-41-wer-on-fleurs-beating-whisper)
- ElevenLabs claims (vendor): Scribe beats Whisper large-v3 on FLEURS and Common Voice across 99 languages (charts are images); Scribe v3 cuts FLEURS WER by 27% relative to v2 across 102 languages, German by 42%. — [ElevenLabs Scribe launch](https://www.elevenlabs.io/blog/new-speech-to-text-ai); [ElevenLabs Scribe v3](https://elevenlabs.io/blog/scribe-v3)

**Independent index: Artificial Analysis, non-streaming speech-to-text, fetched 30 November 2026.** AA-WER v2 is a weighted mean over AA-AgentTalk (50%), VoxPopuli-Cleaned (25%) and Earnings22-Cleaned (25%); it is English-heavy and not per language. Speed factor = audio seconds per processing second. Price in USD per 1,000 minutes. — [Artificial Analysis](https://artificialanalysis.ai/speech-to-text/non-streaming)

| Model (provider) | AA-WER % | Speed factor | $ / 1,000 min |
|---|---|---|---|
| Scribe v3 (ElevenLabs) | 1.95 | 57 | 3.33 |
| MAI-Transcribe-2 (Microsoft AI) | 2.04 | 349 | 1.67 |
| Voxtral Small Transcribe 3 (Mistral) | 2.09 | 78 | 4.00 |
| Scribe v2 (ElevenLabs) | 2.18 | 100 | 3.67 |
| Voxtral Mini Transcribe 3 (Mistral) | 2.22 | 90 | 3.50 |
| AssemblyAI-STT-3.7 | 2.51 | 108 | 3.50 |
| Gemini 3.5 Transcribe (Google) | 2.60 | 109 | 5.00 |
| Universal-3.5 Pro (AssemblyAI) | 2.99 | 104 | 3.50 |
| GPT Transcribe (OpenAI) | 3.31 | 49 | 4.50 |
| Gemini 3.1 Flash-Lite Preview (Google) | 3.43 | 99 | 1.10 |
| Universal (AssemblyAI) | 3.82 | 104 | 2.50 |
| GPT-4o Transcribe (OpenAI) | 3.96 | 40 | 6.00 |
| Speechmatics Enhanced | 4.05 | 57 | 12.50 |
| Whisper large-v2 (OpenAI API) | 4.06 | 33 | 6.00 |
| Whisper large-v3 (fal.ai) | 4.07 | 115 | 1.15 |
| Chirp 3 (Google) | 4.32 | 31 | 16.00 |
| GPT-4o Mini Transcribe (OpenAI) | 4.47 | 72 | 3.00 |
| Whisper large-v3 (Together AI) | 4.53 | 274 | 1.50 |
| Parakeet TDT 0.6B v3 (Together AI) | 4.55 | 587 | 1.50 |
| Whisper large-v3-turbo (Groq) | 4.62 | 428 | 0.67 |
| Nova-3 (Deepgram) | 5.18 | 770 | 4.30 |

- The same page names "Fun-Realtime-ASR-preview" as the most accurate of its 92 models at 1.73%. Whisper small and base are not listed. — [Artificial Analysis](https://artificialanalysis.ai/speech-to-text/non-streaming)
- The same model varies by host: Whisper large-v3 scores 4.07 on fal.ai, 4.53 on Together and 10.06 on Replicate. — [Artificial Analysis](https://artificialanalysis.ai/speech-to-text/non-streaming)

**Who can read plaintext with a standard hosted API:** the provider, in full, under its retention terms. None of the hosted APIs in the table is a confidential-computing service. (This follows from the design; the attested alternatives are in section 2.)

### Inferences
- Size of the gap, computed from the table above over the 30 languages (my arithmetic): mean FLEURS WER 38.8% (base), 21.5% (small), 13.5% (medium), 10.3% (large-v2); medians 35.8, 20.2, 11.9, 9.1. Base is above 30% WER in 19 of 30 languages; small is above 20% in 15 of 30; large-v2 is above 10% in 13 of 30. So going from base to a large model cuts errors by about 3.8x on average, from small by about 2.1x.
- The gain is concentrated where base is unusable: Hindi (101 → 21.5), Czech (66 → 13.3), Hungarian (65 → 17), Croatian (59 → 13.4), Danish (58 → 13.8), Romanian (56 → 14.4), Greek (54 → 12.5), Hebrew (62 → 27). For English and Spanish the gain is a few points (8.9 → 4.2, 9.9 → 3.0).
- Base to small alone, which iOS already has, roughly halves the error (38.8 → 21.5 mean). Bringing Android and web from base to small is the cheapest large step and needs nothing off-device.
- Best hosted versus Whisper large-v3: on the English-heavy AA index the leaders have about half of large-v3's error (about 2.0 versus 4.1–4.6). On multilingual FLEURS, Mistral claims a factor of about 4 (4.1 versus 16.0), and the 2025 Voxtral paper shows the gain varies from near zero (Arabic) to almost 3x (Hindi). The multilingual advantage is vendor-claimed and not independently confirmed per language.
- An off-device option therefore buys a lot in absolute terms for about half of Shroud's languages. Most of that gain is available from large-v3-turbo-class open weights (809M parameters), which is also what the attested providers serve. The step from large-v3 to the proprietary leaders is smaller and available only from providers that see plaintext, with the exception of Voxtral, which Tinfoil and Privatemode host in TEEs.
- Price is small at messenger scale: $0.67 to $6 per 1,000 minutes means a 30-second note costs $0.0003 to $0.003.
- FLEURS is read speech. Real voice notes (noise, casual speech, code-switching) score worse on every model, and small models degrade more, so the practical gap is probably wider than the table.

### Gaps
- No per-language table for Whisper large-v3 or large-v3-turbo across all 30 languages was retrieved; the per-language figures here are large-v2 (2022) plus five large-v3 languages from the Voxtral paper. OpenAI's repository publishes a per-language large-v3 chart that was not read.
- No independent per-language WER for Scribe v2/v3, GPT-4o Transcribe, Nova-3, Universal, Chirp 3, Gemini or Speechmatics was found. Vendor charts exist but are images or unpublished.
- The Open ASR Leaderboard was not consulted.
- No data on latency for short clips (time to first result for a 20-second note); the AA speed factor is measured on longer files.
- No quantified measure of how much large-v3-turbo loses against large-v3 per language; OpenAI only says "minor".

## 5. Cryptographic alternatives: homomorphic encryption and MPC for speech recognition

### Takeaway
Still research-only. No 2025–2026 result runs a Whisper-class model under homomorphic encryption; the best published encrypted transformer inference takes seconds to minutes for a short text input on one or more data-centre GPUs, which is several orders of magnitude from transcribing a voice note.

### Cited Findings
- The only per-utterance encrypted speech recognition latency found is from 2019: a small polynomial network (not a transformer) on a Cortana task, 373 ms total against 177 ms in the clear, with WER rising from 12.9% to 14.8%. — [Encrypted Speech Recognition using Deep Polynomial Networks, arXiv 1905.05605](https://arxiv.org/pdf/1905.05605)
- A 2018 secure two-party computation approach needed 6.35 hours of preparation per day of operation. — [IPSJ 2018](https://ipsj.ixsq.nii.ac.jp/record/192183/files/IPSJCSS2018088.pdf)
- A 2025 paper on homomorphic encryption for audio (QASP, arXiv 2505.10500) states that practical uses of homomorphic encryption are still limited to linear models, tree models and shallow networks. — [arXiv 2505.10500](https://www.arxiv.org/abs/2505.10500)
- Encrypted transformer inference, text models, 2025–2026 (all via search summary): BERT-Base with 128 tokens in 100.5 s on one GPU (Tricycle, ePrint 2025/1200); BERT-Base in 8 s and Llama-3 8B in 134 s on multiple GPUs (Cerium, arXiv 2512.11269, Dec 2025); Llama-3 8B at 18–33 s per generated token on eight high-end GPUs (arXiv 2601.18511, Jan 2026). — [ePrint 2025/1200](https://eprint.iacr.org/2025/1200); [arXiv 2512.11269](https://arxiv.org/abs/2512.11269v1); [arXiv 2601.18511](https://arxiv.org/html/2601.18511v1)
- An unreviewed forum post claims about 1 s per token for CKKS LLM inference on one NVIDIA DGX Spark. — [NVIDIA developer forum](https://forums.developer.nvidia.com/t/llm-inference-under-ckks-fhe-on-one-dgx-spark-1-s-token-interactive-and-a-full-every-layer-encrypted-run/381842)

### Inferences
- BERT-Base is about 110M parameters and one forward pass. Whisper large-v3 is 1550M parameters, takes 1,500 encoder frames per 30 seconds and decodes one token at a time. At the published rates (8–100 s per BERT pass, tens of seconds per token for an 8B model on eight GPUs) a single voice note would take minutes to hours of multi-GPU time, with ciphertexts far larger than the audio. Not usable for a messenger in 2026.
- With these schemes nobody but the client sees plaintext, which is the only off-device design that keeps Shroud's present guarantee. It is the right long-term thing to watch and the wrong thing to build on now.

### Gaps
- No 2025–2026 paper demonstrating encrypted inference of Whisper or any modern speech model was found; absence in two searches is not proof that none exists.
- MPC-based speech recognition after 2018 was not found.

## 6. EU legal and regulatory angle

### Takeaway
Nothing in EU law as of 30 November 2026 forces an E2EE messenger to process voice content off-device, and the permanent CSA Regulation is still not agreed; the revived interim rule only permits voluntary scanning. Legal analysis of GDPR and ePrivacy for an opt-in transcription service was not researched from primary sources and is given only as inference.

### Cited Findings
- The interim ePrivacy derogation ("Chat Control 1.0", voluntary scanning by providers) expired on 3 April 2026. The European Parliament voted on 9 July 2026 to revive it; it was reinstated by Regulation (EU) 2026/1881 of 24 July 2026 and runs until 3 April 2028 (in force since 31 July 2026 per one tracker). — [eucrim](https://eucrim.eu/news/interim-rules-on-voluntary-csam-detection-reinstated-until-2028/); [The Register](https://www.theregister.com/a/5269379); [chat-control.eu tracker](https://chat-control.eu/)
- Permanent CSA Regulation ("Chat Control 2.0"): a trilogue on 29 June 2026 ended without agreement. After the sixth trilogue on 29 September 2026 there was agreement in principle on detection orders for publicly accessible content on large platforms and on the EU Centre, but not on detection in private messages. A round on 12 November 2026 again produced no agreement on private content. A seventh, possibly final, trilogue is tentatively set for 8 December 2026 (dates from advocacy trackers, via search summary; confirm against Council or Parliament records). — [chat-control.eu tracker](https://chat-control.eu/); [Patrick Breyer](https://www.patrick-breyer.de/en/posts/chat-control/); [heise](https://heise.de/-11349760); [netzpolitik.org](https://netzpolitik.org/2026/interne-dokumente-trilog-zur-chatkontrolle-geht-in-entscheidende-phase/)
- Council position reported in late 2025: voluntary scanning rather than mandatory detection orders for private chats. — [EFF, Dec 2025](https://www.eff.org/deeplinks/2025/12/after-years-controversy-eus-chat-control-nears-its-final-hurdle-what-know); [TechRadar](https://techradar.com/vpn/vpn-privacy-security/chat-control-eu-lawmakers-finally-agree-on-the-voluntary-scanning-of-your-private-chats)

### Inferences
- These points are my own reading and were not checked against primary legal sources in this session. Treat them as prompts for a lawyer, not findings.
- An off-device transcription service makes someone a processor of message content: the operator (self-hosted Whisper) or the attested-inference provider. That needs a legal basis, most plausibly consent, a processing agreement with any third-party provider, and for a US provider a transfer mechanism. An EU provider (Privatemode) avoids the transfer question.
- Consent of the recipient who taps "transcribe" does not cover the sender, whose voice and words are what gets processed. A design where the sender's client or the sender's setting decides is easier to defend.
- A server-side component able to receive plaintext is exactly what a future detection obligation could attach to. Keeping plaintext on devices keeps Shroud outside that discussion; an operator-run transcription service would give each operator technical access they do not have today and, with it, exposure to orders addressed to them.
- Voice recordings can reveal health, origin or other sensitive facts and can serve as biometric data if used for identification; transcription alone is not identification, but it raises the sensitivity of any breach.

### Gaps
- GDPR and ePrivacy analysis for this specific processing was not researched; no regulator guidance or case law was looked up.
- The CSAR state after 12 November 2026 comes from advocacy sites and news summaries, not from Council or Parliament documents. The 8 December 2026 trilogue lies after the cut-off date.
- Whether the final CSAR text would treat TEE-based or client-side processing as a route for detection in E2EE services is unknown until a text is agreed.
