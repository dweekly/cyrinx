package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.audio.LinkEvent
import com.dweekly.cyrinx.audio.LinkMailboxEntry
import com.dweekly.cyrinx.chat.ChatEnvelope
import com.dweekly.cyrinx.chat.ChatEnvelopeCodec
import com.dweekly.cyrinx.chat.ChatEnvelopeKind
import com.dweekly.cyrinx.chat.ChatEvent
import com.dweekly.cyrinx.chat.toHexString
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.toList

/** A fake link: events and mailbox entries scripted by the test, commands recorded. */
class ScriptedLinkPort : LinkPort {
    override var maxMessageBytes = 32_768
    val events = ArrayDeque<LinkEvent>()
    val mailbox = ArrayList<Pair<Long, ByteArray>>()
    val sent = ArrayList<Pair<Long, ByteArray>>()

    /** The connection each of them names. */
    val sentOn = ArrayList<Long>()
    val cancels = ArrayList<Long>()
    var nextCommand = 100L
    var sendOverride: LinkSendResult? = null
    var stopCount = 0
    var shutDownCount = 0
    var lifecycleValue = 2

    override fun start() = true

    var disconnectCount = 0

    /** The stop came before the end of the connection was reported. */
    var stoppedTooSoon = false

    /** Report the end of the connection a little later, as the link does once the other device was told. */
    var answersDisconnect = true
    private var servicesUntilClosed = 0

    override fun disconnect(): Boolean {
        if (refuseCommands > 0) {
            refuseCommands -= 1
            return false
        }
        disconnectCount += 1
        if (answersDisconnect) servicesUntilClosed = 3
        return true
    }

    /** How many stop, disconnect and cancel commands to refuse as a full queue would, before accepting. */
    var refuseCommands = 0

    override fun stop(): Boolean {
        if (refuseCommands > 0) {
            refuseCommands -= 1
            return false
        }
        stopCount += 1
        stoppedTooSoon = servicesUntilClosed > 0
        lifecycleValue = LinkCodes.LIFECYCLE_STOPPED
        return true
    }

    override fun send(payload: ByteArray, connection: Long): LinkSendResult {
        sendOverride?.let { return it }
        nextCommand += 1
        sent += nextCommand to payload
        sentOn += connection
        return LinkSendResult.Accepted(nextCommand)
    }

    override fun cancel(transfer: Long): Boolean {
        if (refuseCommands > 0) {
            refuseCommands -= 1
            return false
        }
        cancels += transfer
        return true
    }

    override fun service() {
        if (servicesUntilClosed == 0) return
        servicesUntilClosed -= 1
        if (servicesUntilClosed == 0) events += Script.connection(LinkCodes.CONNECTION_CLOSED, reason = 1)
    }

    override fun pollEvent(): LinkEvent? = events.removeFirstOrNull()

    /** The connection the messages in the mailbox arrived on. */
    var mailboxConnection = 1L

    /** How many claims to fail, leaving the message where it is. */
    var refuseClaims = 0

    override fun mailboxPeek(): LinkMailboxEntry? =
        mailbox.firstOrNull()?.let { LinkMailboxEntry(it.first, mailboxConnection, 1, Script.PEER, it.second.size) }

    override fun claim(transfer: Long): ByteArray? {
        if (refuseClaims > 0) {
            refuseClaims -= 1
            return null
        }
        val index = mailbox.indexOfFirst { it.first == transfer }
        return if (index < 0) null else mailbox.removeAt(index).second
    }

    override fun lifecycle() = lifecycleValue

    override fun shutdown() {
        shutDownCount += 1
    }
}

object Script {
    const val LOCAL = 0x11223344L
    const val PEER = 0xB1A2C3D4L
    const val PEER_HEX = "b1a2c3d4"

    fun event(
        kind: Int,
        state: Int = 0,
        reason: Int = 0,
        outcome: Int = 0,
        direction: Int = 0,
        peer: Long = 0,
        local: Long = 0,
        tick: Long = 0,
        command: Long = 0,
        transfer: Long = 0,
        sha256: String? = null,
        connection: Long = 0,
        value: Long = 0,
    ) = LinkEvent(
        kind, 0, state, reason, outcome, direction, 0, peer, local, 0, 0, 0, 0, tick, command, transfer, connection, 0, 0, 0, 0,
        value, sha256,
    )

    fun peerFound(wire: Long = PEER) = event(LinkCodes.EVENT_PEER_FOUND, peer = wire, local = LOCAL, tick = 50)

    fun peerLost(wire: Long = PEER) = event(LinkCodes.EVENT_PEER_LOST, peer = wire, reason = 15)

    fun connection(state: Int, peer: Long = PEER, reason: Int = 0, id: Long = 1) =
        event(LinkCodes.EVENT_CONNECTION, state = state, peer = peer, local = LOCAL, reason = reason, connection = id)

    fun outbound(command: Long, state: Int, transfer: Long = 1, outcome: Int = 0, reason: Int = 0, sha256: String? = null) =
        event(
            LinkCodes.EVENT_TRANSFER, state = state, outcome = outcome, reason = reason,
            direction = LinkCodes.DIRECTION_OUTBOUND, command = command, transfer = transfer, sha256 = sha256,
        )

    fun received(transfer: Long, id: Long = 1, from: Long = PEER) =
        event(
            LinkCodes.EVENT_TRANSFER, state = LinkCodes.TRANSFER_TERMINAL, outcome = LinkCodes.OUTCOME_RECEIVED,
            direction = LinkCodes.DIRECTION_INBOUND, transfer = transfer, connection = id, peer = from,
        )

    fun rejected(command: Long, reason: Int) = event(LinkCodes.EVENT_COMMAND_REJECTED, command = command, reason = reason)

    fun envelope(sequence: Long, body: String, id: Int = 0xA0, from: Long = PEER): ByteArray =
        ChatEnvelopeCodec.encode(
            ChatEnvelope(
                ChatEnvelopeCodec.VERSION, ChatEnvelopeKind.TEXT, ByteArray(16) { id.toByte() }, null,
                LiveChatTransportClient.wireBytes(from), sequence, body,
            ),
        )

    fun sha(bytes: ByteArray): String = LiveChatTransportClient.sha256(bytes).toHexString()
}

fun makeClient(port: ScriptedLinkPort, scope: CoroutineScope): LiveChatTransportClient {
    var counter = 0
    return LiveChatTransportClient(
        port, scope, pumpIntervalMs = null, stopTimeoutMs = 200, goodbyeTimeoutMs = 100, nowWallClockMs = { 1234 },
        randomBytes = { n -> counter += 1; ByteArray(n) { counter.toByte() } },
    )
}

suspend fun connected(port: ScriptedLinkPort, scope: CoroutineScope): LiveChatTransportClient {
    val client = makeClient(port, scope)
    client.start()
    port.events += listOf(
        Script.peerFound(), Script.connection(LinkCodes.CONNECTION_ESTABLISHING), Script.connection(LinkCodes.CONNECTION_ACTIVE),
    )
    client.pumpOnce()
    return client
}

/** Every event the client emitted, after stop() closed its stream. */
suspend fun allEvents(client: LiveChatTransportClient): List<ChatEvent> = client.events.toList()
