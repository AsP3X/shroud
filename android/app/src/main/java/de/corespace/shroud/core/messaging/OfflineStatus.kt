package de.corespace.shroud.core.messaging

/**
 * Whether the app shows itself as offline, kept as two separate facts (`OfflineStatus.swift`).
 *
 * One flag used to hold both. With Wi-Fi up but the server down, the 3 s poll cleared it ("there is
 * a network") and the next failed request set it again, so the Offline banner slid out and back in
 * every 3 seconds. Now neither fact can overwrite the other.
 *
 * @param hasNetwork only from the connectivity monitor.
 * @param serverUnreachable only from the chat list refresh, the one request the poll always repeats.
 *   A second source (contacts, a thread) could disagree with it and make the banner move again.
 */
data class OfflineStatus(val hasNetwork: Boolean = true, val serverUnreachable: Boolean = false) {
    val isOffline: Boolean get() = !hasNetwork || serverUnreachable
}
