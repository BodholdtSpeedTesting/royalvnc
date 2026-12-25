#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Connect/Disconnect
public extension VNCConnection {
#if canImport(ObjectiveC)
	@objc
#endif
	func connect() {
		beginConnecting()
	}

#if canImport(ObjectiveC)
    @objc
#endif
	func disconnect() {
		beginDisconnecting()
	}
}

// MARK: - Clipboard, for embedders that keep it themselves
public extension VNCConnection {
	/// Sends `text` to the server's clipboard (ClientCutText, RFC 6143 7.5.6),
	/// for an embedder that watches the local clipboard itself -- on Windows and
	/// Linux, where the kit's clipboard monitor has no clipboard to watch. The
	/// text is encoded exactly as the kit's own clipboard text is (see
	/// `VNCProtocol.ClientCutText`). The other direction is
	/// `serverClipboardTextHandler`.
	func sendClipboardText(_ text: String) {
		enqueueClientCutTextMessage(text)
	}
}

// MARK: - An update of one area, asked for by the embedder
public extension VNCConnection {
	/// Asks the server for the whole contents of one area of the framebuffer now: a
	/// FramebufferUpdateRequest with *incremental* false (RFC 6143 7.5.3: the server is to
	/// "send the entire contents of the specified area as soon as possible"). The kit's own
	/// requests always name the whole framebuffer and, once it has the picture, are
	/// incremental, which a server answers only when something has changed. So on a still
	/// screen they cannot tell a server that is answering from one that has stopped; a
	/// request for a small area, answered at once by a working server, can, and costs that
	/// area's pixels rather than the screen's (watch `framebufferUpdatesReceived` for the
	/// answer). A server is to answer one even while continuous updates are on (rfbproto,
	/// EnableContinuousUpdates: "Non-incremental update requests must however be honored").
	///
	/// The area is clipped to the framebuffer. Returns false, and sends nothing, when there
	/// is no framebuffer yet or nothing of the area is left; true when the request is queued,
	/// behind any input already queued.
	///
	/// The update that answers it, like every update, sends the kit's next incremental
	/// request when the kit is not on continuous updates, so each answered request leaves one
	/// more request outstanding with the server. RFC 6143 allows that ("a single update from
	/// the server may satisfy all of them", section 4, line 251; section 7.5.3, lines 805-806);
	/// a server that keeps only whether a request is outstanding sees no difference.
	@discardableResult
	func requestUpdate(x: UInt16, y: UInt16, width: UInt16, height: UInt16) -> Bool {
		guard let framebuffer else { return false }

		let size = framebuffer.size
		let right = min(Int(x) + Int(width), Int(size.width))
		let bottom = min(Int(y) + Int(height), Int(size.height))

		guard Int(x) < right, Int(y) < bottom else { return false }

		enqueueClientToServerMessage(VNCProtocol.FramebufferUpdateRequest(incremental: false,
																		  xPosition: x,
																		  yPosition: y,
																		  width: UInt16(right - Int(x)),
																		  height: UInt16(bottom - Int(y))))

		return true
	}
}

public extension VNCConnection {
#if canImport(ObjectiveC)
    @objc
#endif
	func updateColorDepth(_ colorDepth: Settings.ColorDepth) {
		guard let framebuffer = framebuffer else { return }

		let newPixelFormat = VNCProtocol.PixelFormat(depth: colorDepth.rawValue)

		state.pixelFormat = newPixelFormat

		let sendPixelFormatMessage = VNCProtocol.SetPixelFormat(pixelFormat: newPixelFormat)

		clientToServerMessageQueue.enqueue(sendPixelFormatMessage)

		recreateFramebuffer(size: framebuffer.size,
							screens: framebuffer.screens,
							pixelFormat: newPixelFormat)
	}
}

// MARK: - Mouse Input
public extension VNCConnection {
#if canImport(ObjectiveC)
    @objc
#endif
    func mouseMove(x: UInt16, y: UInt16) {
        enqueueMouseEvent(nonNormalizedX: x,
                          nonNormalizedY: y)
    }

#if canImport(ObjectiveC)
    @objc
#endif
    func mouseButtonDown(_ button: VNCMouseButton,
                         x: UInt16, y: UInt16) {
        updateMouseButtonState(button: button,
                               isDown: true)

        enqueueMouseEvent(nonNormalizedX: x,
                          nonNormalizedY: y)
    }

#if canImport(ObjectiveC)
    @objc
#endif
    func mouseButtonUp(_ button: VNCMouseButton,
                       x: UInt16, y: UInt16) {
        updateMouseButtonState(button: button,
                               isDown: false)

        enqueueMouseEvent(nonNormalizedX: x,
                          nonNormalizedY: y)
    }

#if canImport(ObjectiveC)
    @objc
#endif
    func mouseWheel(_ wheel: VNCMouseWheel,
                    x: UInt16, y: UInt16,
                    steps: UInt32) {
        for _ in 0..<steps {
            updateMouseButtonState(wheel: wheel,
                                   isDown: true)

            enqueueMouseEvent(nonNormalizedX: x,
                              nonNormalizedY: y)

            updateMouseButtonState(wheel: wheel,
                                   isDown: false)

            // The release, which used to be computed and never sent. RFC 6143
            // 7.5.5 has no scroll axis: a wheel step *is* "a press and release"
            // of button 4, 5, 6 or 7, so a PointerEvent carrying the cleared bit
            // is half the event and not a tidy-up.
            //
            // Without it, N steps put N identical masks on the wire. A server
            // that derives button transitions by diffing against the previous
            // mask -- the ordinary implementation -- sees one 0-to-1 edge, so
            // steps 2..N are silently dropped and a three-notch flick scrolls
            // once. The wheel button is also left logically held until whatever
            // pointer event the user happens to send next clears it.
            enqueueMouseEvent(nonNormalizedX: x,
                              nonNormalizedY: y)
        }
    }
}

extension VNCConnection {
    func updateMouseButtonState(button: VNCMouseButton,
                                isDown: Bool) {
        updateMouseButtonState(mousePointerButton: button.mousePointerButton,
                               isDown: isDown)
    }

    func updateMouseButtonState(wheel: VNCMouseWheel,
                                isDown: Bool) {
        updateMouseButtonState(mousePointerButton: wheel.mousePointerButton,
                               isDown: isDown)
    }

    func updateMouseButtonState(mousePointerButton: VNCProtocol.MousePointerButton,
                                isDown: Bool) {
        setMouseButton(mousePointerButton, isDown: isDown)
    }
}

// MARK: - Keyboard Input
public extension VNCConnection {
	func keyDown(_ key: VNCKeyCode) {
		enqueueKeyEvent(key: key,
						isDown: true)
	}

#if canImport(ObjectiveC)
	@objc(keyDown:)
#endif
	func _objc_keyDown(_ key: UInt32) {
		keyDown(.init(key))
	}

	func keyUp(_ key: VNCKeyCode) {
		enqueueKeyEvent(key: key,
						isDown: false)
	}

#if canImport(ObjectiveC)
	@objc(keyUp:)
#endif
	func _objc_keyUp(_ key: UInt32) {
		keyUp(.init(key))
	}
}
