#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Server to Client Messages
extension VNCConnection {
	func startReceiveLoop() {
        logger.logDebug("Starting receive loop")

        receiveTask = Task(priority: taskPriority) {
			while !state.disconnectRequested,
                  connection.isReady {
				do {
					try await receive()
				} catch {
					handleBreakingError(error)
				}
			}
		}
	}
}

private extension VNCConnection {
	/// How many incremental FramebufferUpdateRequests are kept waiting at the server.
	static let waitingRequests = 3

	func receive() async throws {
		guard !state.disconnectRequested else {
			// Just ignore, since disconnect has already been requested
			return
		}

        guard connection.isReady else {
			throw VNCError.connection(.notReady)
		}

		let serverToClientMessage = try await VNCProtocol.ServerToClientMessage.receive(connection: connection)

		try await didReceive(messageType: serverToClientMessage.messageType)
	}

	func didReceive(messageType: UInt8) async throws {
		switch messageType {
			case VNCProtocol.FramebufferUpdate.messageType:
				try await handleFramebufferUpdateMessage()

			case VNCProtocol.SetColourMapEntries.messageType:
				try await handleSetColourMapEntriesMessage()

			case VNCProtocol.ServerCutText.messageType:
				try await handleServerCutTextMessage()

			case VNCProtocol.Bell.messageType:
				try await handleBellMessage()

			case VNCProtocol.EndOfContinuousUpdates.messageType:
				try await handleEndOfContinuousUpdatesMessage()

			default:
				throw VNCError.protocol(.unsupportedServerToClientMessage(messageType: messageType))
		}
	}

	func handleFramebufferUpdateMessage() async throws {
		guard let framebuffer = framebuffer else {
			throw VNCError.protocol(.framebufferUpdateReceivedWithoutFramebuffer)
		}

		logger.logDebug("Receiving Framebuffer Update")

		// The next request goes out now, before this update is read and decoded, so the server
		// can prepare the next update while this one is decoded and drawn. Asked for only after
		// it, every update waited a round trip plus the server's encoding on top of the decoding:
		// a window dragged on a Mac's screen moved 13 to 21 times a second (owner, 2026-12-08,
		// "choppiness when dragging around the finder window"). RFC 6143 allows it: "When
		// several requests from the client are outstanding, a single update from the server may
		// satisfy all of them" (section 4, lines 250-251; section 7.5.3, lines 805-806).
		//
		// Only an incremental request goes early. A non-incremental one -- the first after a resize
		// or a change of pixel format -- is sent after the update, as before, for the framebuffer
		// that update left; so is the one a resize inside this update calls for, below.
		let requestedEarly = state.incrementalUpdatesEnabled && !state.areContinuousUpdatesEnabled

		if requestedEarly {
			try await sendFramebufferUpdateRequest()

			// More than one waiting: a Mac's screen sharing answers each request with one rectangle
			// of what changed, so a window moved arrived over several updates, in strips (packet
			// capture, 2026-12-09: 614 updates for 615 requests, one rectangle each). With several
			// requests waiting, the rest of the change can follow at once. Each update takes one and
			// this sends one, so the number stays; a server that answers several with one update
			// (RFC 6143 section 4, lines 250-251) leaves fewer waiting, never more.
			if !state.extraRequestsSent {
				state.extraRequestsSent = true

				for _ in 1..<Self.waitingRequests {
					try await sendFramebufferUpdateRequest()
				}
			}
		}

		let framebufferUpdate = try await VNCProtocol.FramebufferUpdate.receive(connection: connection,
																				framebuffer: framebuffer,
																				encodings: encodings,
																				logger: logger)

		logger.logDebug("Received Framebuffer Update: \(framebufferUpdate)")

		// Tallied here rather than in the decode loop, because the decoded
		// update already carries every rectangle it read and the protocol layer
		// has no reference to the connection. See `rectanglesByEncoding`.
		countRectangles(framebufferUpdate.rectangles)

		/*
		// Write out the framebuffer for testing purposes
		try framebuffer.writeSurface()
		*/

		// Asked for already, unless the request went out non-incremental, or this update
		// resized the framebuffer (which turns incremental updates off until the next request).
		guard !requestedEarly || !state.incrementalUpdatesEnabled else { return }

		try await sendFramebufferUpdateRequest()
	}

	func handleSetColourMapEntriesMessage() async throws {
		guard let framebuffer = framebuffer else {
			throw VNCError.protocol(.setColourMapEntriesReceivedWithoutFramebuffer)
		}

		logger.logDebug("Receiving Colour Map Entries")

		let colourMapEntries = try await VNCProtocol.SetColourMapEntries.receive(connection: connection,
																				 logger: logger)

		logger.logDebug("Received Colour Map Entries")

		try framebuffer.updateColorMap(colourMapEntries)
	}

	func handleServerCutTextMessage() async throws {
		logger.logDebug("Receiving Clipboard Text from Server")

		let serverCutText = try await VNCProtocol.ServerCutText.receive(connection: connection,
																		logger: logger)

		let text = serverCutText.text

		logger.logDebug("Received Clipboard Text from Server")

		serverClipboardTextHandler?(text)

		guard settings.isClipboardRedirectionEnabled else { return }

		clipboard.text = text

		// Our own write, not the user's, and recorded where EVERY connection's
		// monitor can see it. Telling only this connection's monitor stops the
		// echo back to this server but not the leak to another one: the
		// pasteboard belongs to the process, so a second session's monitor sees
		// the same change and forwards this server's clipboard to its own.
		VNCClipboardWrites.record(clipboard.changeCount)
	}

	func handleBellMessage() async throws {
		logger.logDebug("Receiving Bell Message from Server")

		_ = try await VNCProtocol.Bell.receive(connection: connection,
											   logger: logger)

		logger.logDebug("Received Bell Message from Server")

		systemSound.play()
	}

	func handleEndOfContinuousUpdatesMessage() async throws {
		let first = !state.areContinuousUpdatesSupported

		state.areContinuousUpdatesSupported = true
		state.areContinuousUpdatesEnabled = false

		if first {
			logger.logDebug("Continuous Updates supported (server sent EndOfContinuousUpdates)")
		} else {
			logger.logDebug("Disabling Continuous Updates")
		}

		try await sendFramebufferUpdateRequest()
	}
}
