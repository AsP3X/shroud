# Security remediation register, 10 December 2026

Static review of dev at e839736f. Priorities below reflect the data exposed and the preconditions. Production settings, physical devices, dependency advisories and the full message protocol were outside this pass. A source finding describes reachable application behavior. Actual disclosure depends on the environment.

## Open source findings

| ID | Priority and evidence | Impact | Fix and closure evidence |
| --- | --- | --- | --- |
| WEB-1 | Medium. The phrase screen passes all twelve words to the generic copy button, which writes them as plain text to the system clipboard. [Phrase.tsx](../web/src/components/auth/Phrase.tsx#L25), [CopyButton.tsx](../web/src/components/CopyButton.tsx#L15) | Once the user clicks Copy, clipboard history or cross-device sync can retain the recovery secret beyond the browser session. Exposure depends on OS settings. | Mitigated on web. A phrase-specific confirmation explains clipboard history and sync before copying. The user can cancel and keep a paper backup. An intentional copy still carries the original exposure. |
| AND-1 | Medium. Android accepts HTTP for self-hosted LAN endpoints and attaches the session bearer token to authenticated requests. [ServerConfiguration.kt](../android/app/src/main/java/de/corespace/shroud/core/net/ServerConfiguration.kt#L44), [ApiClient.kt](../android/app/src/main/java/de/corespace/shroud/core/net/ApiClient.kt#L258) | A user must explicitly configure HTTP. A party able to observe that network path can read a reusable session credential. Message encryption does not protect the HTTP header. The official service uses HTTPS. | Require TLS for authenticated API and realtime traffic in release builds. Preserve emulator development through a debug-only exception. Test that release builds reject saved HTTP configurations before sending credentials. |

## Outstanding items from previous assessments

| Prior item | Remaining work | Evidence needed to close |
| --- | --- | --- |
| December A1, registration limits | Verify rollout of the source fix | Record deployed revision and the passing registration budget tests for that revision. |
| December A2, old clients | Compose defaults both mobile version floors to empty. Set supported floors after signed-message builds ship. | Record active floors and verify an obsolete supported-platform client receives the update response. |
| December A3, console origin | ADMIN_HOST still defaults to empty. Configure a dedicated origin where the console is enabled. | Record deployed hostname separation and verify messenger-host requests cannot reach console routes. |
| December A4, health details | Compose pins Nebular 0.2.0. The December assessment records that this version ignores NOS_HEALTH_TOKEN. | Verify network isolation, then pin a release supporting the token and check that unauthenticated health responses disclose status only. |
| December A5, test accounts | Owner to reconcile the five assessment IDs | Record account status or owner-approved cleanup. |
| October L15 and L17 | Device validation outstanding | Record a synthetic-phrase two-device clipboard check and a NAT64 link-preview result, respectively. |

Sources for carry-over status and deployment defaults are the [December assessment](security-audit-2026-12.md), [November reconciliation](security-audit-2026-11.md), [October assessment](security-audit-2026-10.md) and [Compose configuration](../docker-compose.yml). November S5 is an accepted product decision. The table tracks verification separately from source remediation so an unverified rollout does not reopen a fixed code defect.
