import CyrinxChatKit
import Foundation

/// Pictures: the model feeds a `ChatPictureExchange` the transport's events and sends what it has to send.
extension ChatModel {
    // MARK: - The person's choices

    /// Makes a picture ready away from the main actor, then queues it.
    public func sendPicture(_ original: Data, size: ChatPictureImages.Size) async {
        let picture = await Task.detached { ChatPictureImages.encode(original, size: size) }.value
        guard let picture else {
            composerError = "This picture can't be sent."
            return
        }
        sendPicture(picture)
    }

    /// Queues a picture; its row in `conversationRows` shows how it goes.
    public func sendPicture(_ picture: ChatPicture) {
        let queued = pictures.send(picture, precedingMessageCount: messages.count)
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
        if let message = pictures.cancel(rowId) { await transport.cancelSend(messageIdHex: message) }
    }

    // MARK: - Events

    func updatePictureConnection() {
        switch connection {
        case .connected, .degraded:
            guard !picturesConnected, let peer = transport.connectedPeerIdHex ?? connectedPeerIdHex else { return }
            picturesConnected = true
            pictures.connected(to: peer)
        case .connecting, .disconnected:
            guard picturesConnected else { return }
            picturesConnected = false
            pictures.disconnected()
        }
    }

    /// True when the message is part of a picture, which gets no row of its own.
    func receivePictureMessage(_ message: ChatMessage) -> Bool {
        switch message.content {
        case .text, .contact: return false
        case .picturePart, .pictureStatus: break
        }
        let whole = pictures.received(
            message.content, from: message.senderPeerIdHex, precedingMessageCount: messages.count)
        guard let whole else { return true }
        // One at a time: a decoded picture takes far more memory than its bytes.
        let previous = pictureDecoding
        let canDecode = canDecodePicture
        pictureDecoding = Task { [weak self] in
            await previous?.value
            let shown = await Task.detached { canDecode(whole.picture) }.value
            self?.pictures.decoded(whole, shown: shown)
            self?.takePictureTurns()
        }
        return true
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
        guard pictureTurns == nil, pictures.isActive else { return }
        pictureTurns = Task { [weak self] in
            while !Task.isCancelled, let self, self.pictures.isActive {
                await self.sendNextPictureMessage()
                try? await Task.sleep(for: Self.turnInterval)
            }
            self?.pictureTurns = nil
        }
    }

    private func sendNextPictureMessage() async {
        // The transport takes one command at a time.
        guard sendsInFlight == 0 else { return }
        let personWaiting = messages.contains {
            $0.direction == .outgoing && ($0.status == .queued || $0.status == .transmitting)
        }
        let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1_000)
        guard let content = pictures.nextMessage(personWaiting: personWaiting, nowMs: nowMs) else { return }
        beginSend()
        pictureCommandInFlight = true
        defer {
            pictureCommandInFlight = false
            endSend()
        }
        guard let id = try? await transport.send(content: content) else {
            pictures.turnedAway()
            return
        }
        nextOutgoingSequence += 1
        pictureMessageIds.insert(id)
        let isUnwanted = pictures.accepted(messageIdHex: id)
        if let status = earlyStatuses.removeValue(forKey: id) { _ = updatePictureMessage(id, status) }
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
