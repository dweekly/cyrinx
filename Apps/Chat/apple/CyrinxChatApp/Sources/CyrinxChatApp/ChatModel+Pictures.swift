import CyrinxChatKit
import Foundation

/// Pictures: the model feeds a `ChatPictureExchange` the transport's events and sends what it has to send.
extension ChatModel {
    // MARK: - The person's choices

    /// The device a picture chosen now is for. Ask before the person starts to choose, which can take long
    /// enough for another device to connect.
    public var pictureRecipient: String? { pictures.peer }

    /// Makes a picture ready away from the main actor, then queues it for `recipient`.
    public func sendPicture(_ original: Data, size: ChatPictureImages.Size, to recipient: String) async {
        let picture = await Task.detached { ChatPictureImages.encode(original, size: size) }.value
        guard let picture else {
            composerError = "This picture can't be sent."
            return
        }
        sendPicture(picture, to: recipient)
    }

    /// Queues a picture; its row in `conversationRows` shows how it goes.
    public func sendPicture(_ picture: ChatPicture, to recipient: String) {
        let queued = pictures.send(picture, to: recipient, at: picturePlace)
        composerError = queued ? nil : "Too many unfinished pictures. Stop one first."
        takePictureTurns()
    }

    public func resumePicture(_ rowId: String) {
        pictures.resume(rowId)
        takePictureTurns()
    }

    public func sendPictureToCurrentPeer(_ rowId: String) {
        pictures.sendToCurrentPeer(rowId)
        takePictureTurns()
    }

    public func cancelPicture(_ rowId: String) async {
        guard let message = pictures.cancel(rowId) else { return }
        await command { await transport.cancelSend(messageIdHex: message) }
    }

    private var picturePlace: ChatPictureExchange.Place {
        .init(messages: messages.count, gapNotices: messageGapNotices.count)
    }

    // MARK: - Events

    func updatePictureConnection() {
        switch connection {
        case .connected where !hasFailed, .degraded where !hasFailed:
            // Also when one connection has replaced another and the event that said so was lost.
            if let peer = transport.connectedPeerIdHex ?? connectedPeerIdHex { pictures.connected(to: peer) }
        case .connected, .degraded, .connecting, .disconnected:
            if pictures.peer != nil { pictures.disconnected() }
        }
    }

    /// True when the message is part of a picture, which gets no row of its own.
    func receivePictureMessage(_ message: ChatMessage) -> Bool {
        switch message.content {
        case .text, .contact: return false
        case .picturePart, .pictureStatus: break
        }
        updatePictureConnection()
        pictures.received(message.content, from: message.senderPeerIdHex, at: picturePlace)
        decodeNextPicture()
        return true
    }

    private func decodeNextPicture() {
        guard let whole = pictures.nextUndecoded() else { return }
        let canDecode = canDecodePicture
        Task { [weak self] in
            let shown = await Task.detached { canDecode(whole.picture) }.value
            self?.pictures.decoded(whole, shown: shown)
            self?.takePictureTurns()
            self?.decodeNextPicture()
        }
    }

    /// True when the status is about one of the exchange's own messages.
    func updatePictureMessage(_ messageIdHex: String, _ status: ChatMessageDisplayStatus) -> Bool {
        guard pictureMessageIds.contains(messageIdHex) else { return false }
        switch status {
        case .queued, .transmitting: break
        case .delivered: _ = pictures.ended(messageIdHex: messageIdHex, delivered: true)
        case .failed: _ = pictures.ended(messageIdHex: messageIdHex, delivered: false)
        }
        return true
    }

    // MARK: - Sending

    /// How often a waiting message is offered to the link.
    private static let turnInterval = Duration.milliseconds(100)

    /// Offers the exchange's messages to the link for as long as there may be one.
    func takePictureTurns() {
        guard !isTornDown, pictureTurns == nil, pictures.isActive else { return }
        pictureTurns = Task { [weak self] in
            while !Task.isCancelled, let self, self.pictures.isActive {
                await self.sendNextPictureMessage()
                try? await Task.sleep(for: Self.turnInterval)
            }
            self?.pictureTurns = nil
        }
    }

    private func sendNextPictureMessage() async {
        // A message of the person's that waits for the transport goes first.
        guard sendsInFlight == 0 else { return }
        await command { await offerNextPictureMessage() }
    }

    private var unfinishedMessages: [ChatMessage] {
        messages.filter { $0.direction == .outgoing && ($0.status == .queued || $0.status == .transmitting) }
    }

    /// Some of the transport's events are gone, perhaps the end of a message that something waits for.
    func reconcileAfterLostEvents() {
        maybeFinished = Set(unfinishedMessages.map(\.id))
        pictures.eventsLost()
    }

    private func offerNextPictureMessage() async {
        // The model may have been torn down while this waited for its turn.
        guard !Task.isCancelled else { return }
        let personWaiting = unfinishedMessages.contains { !maybeFinished.contains($0.id) }
        let gapsBefore = eventGaps
        let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1_000)
        guard let next = pictures.nextMessage(personWaiting: personWaiting, nowMs: nowMs) else { return }
        beginSend()
        defer { endSend() }
        guard let id = try? await transport.send(content: next.content, onlyTo: next.peerIdHex) else {
            pictures.turnedAway()
            updatePictureConnection()
            return
        }
        nextOutgoingSequence += 1
        pictureMessageIds.append(id)
        if pictureMessageIds.count > 64 { pictureMessageIds.removeFirst() }
        let isUnwanted = pictures.accepted(messageIdHex: id)
        if let status = earlyStatuses.removeValue(forKey: id) { _ = updatePictureMessage(id, status) }
        // The message's end may be among the lost events: without effect when it was not.
        if eventGaps > gapsBefore { pictures.eventsLost() }
        if isUnwanted { await transport.cancelSend(messageIdHex: id) }
    }
}

extension ChatPictureExchange.Row {
    /// What the row says about its picture, in plain words.
    public var statusText: String {
        let percent = "\(100 * length / totalLength)%"
        switch state {
        case .receiving: return "Receiving, \(percent)"
        case .checking: return "Checking"
        case .received: return picture == nil ? "Received, no longer kept" : "Received"
        case .refused: return "Not a picture this app can show"
        case .abandoned: return "Never finished"
        case .sending(.sending): return "Sending, \(percent)"
        case .sending(.disconnected): return "Paused at \(percent) until the device is back"
        case .sending(.stalled): return "Interrupted at \(percent)"
        case .sending(.otherPeer): return "A different device is connected now"
        case .sending(.awaitingConfirmation): return "Sent, waiting for the other device to confirm"
        case .sending(.confirmed): return "The other device has it"
        case .sending(.unconfirmed): return "Sent, not confirmed"
        case .sending(.refused): return "The other device could not take it"
        case .sending(.cancelled): return "Stopped"
        }
    }

    /// True while bytes are moving, or should be.
    public var isMoving: Bool { state == .receiving || state == .sending(.sending) }

    /// The picture's sending state while it can still be stopped.
    public var unfinishedSend: ChatPictureSender.State? {
        guard case .sending(let sending) = state, !sending.isFinal else { return nil }
        return sending
    }
}
