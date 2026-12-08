// The next FramebufferUpdateRequest goes out when an update begins, not after it is decoded, so
// the server prepares the next update while the client decodes this one. RFC 6143 section 4
// (lines 250-251): "When several requests from the client are outstanding, a single update from
// the server may satisfy all of them"; section 7.5.3 (lines 805-806) the same.

import XCTest
import Foundation
@testable import RoyalVNCKit

/// A FramebufferUpdateRequest the client wrote (RFC 6143 7.5.3).
private struct Request: Equatable, CustomStringConvertible {
	let incremental: Bool
	let width: UInt16
	let height: UInt16

	init?(_ data: Data) {
		let bytes = [UInt8](data)

		guard bytes.count == 10, bytes[0] == 3 else { return nil }

		incremental = bytes[1] != 0
		width = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
		height = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
	}

	init(incremental: Bool, width: UInt16, height: UInt16) {
		self.incremental = incremental
		self.width = width
		self.height = height
	}

	var description: String { "\(incremental ? "incremental" : "full") \(width)x\(height)" }
}

/// Records, at each rectangle the connection reports drawn, the requests written by then.
private final class RequestWatcher: VNCConnectionDelegate, @unchecked Sendable {
	private let lock = NSLock()
	private var transport: ScriptedTransport?
	private var atDraws = [[Request]]()
	private var batchNotifications = [VNCFramebuffer.BatchNotification]()
	private var ended = false

	init(transport: ScriptedTransport) {
		self.transport = transport
	}

	var result: (atDraws: [[Request]], ended: Bool) {
		lock.lock()
		defer { lock.unlock() }

		return (atDraws, ended)
	}

	/// Where each drawn rectangle's notification fell in its update's batch.
	var batches: [VNCFramebuffer.BatchNotification] {
		lock.lock()
		defer { lock.unlock() }

		return batchNotifications
	}

	func connection(_ connection: VNCConnection, stateDidChange connectionState: VNCConnection.ConnectionState) {
		guard connectionState.status == .disconnected else { return }

		lock.lock()
		ended = true
		lock.unlock()
	}

	func connection(_ connection: VNCConnection,
					credentialFor authenticationType: VNCAuthenticationType,
					completion: @escaping (VNCCredential?) -> Void) {
		completion(nil)
	}

	func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) { }
	func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) { }

	func connection(_ connection: VNCConnection,
					didUpdateFramebuffer framebuffer: VNCFramebuffer,
					x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
		let requests = (transport?.writtenMessages ?? []).compactMap(Request.init)

		lock.lock()
		atDraws.append(requests)
		batchNotifications.append(framebuffer.batchNotification)
		lock.unlock()
	}

	func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) { }
}

final class EarlyUpdateRequestTests: XCTestCase {
	/// Runs the scripted server's handshake for a `width` by 1 framebuffer, then `messages`, and
	/// returns the requests written at each drawn rectangle and in all.
	private func run(width: UInt16, messages: [UInt8]) async -> (atDraws: [[Request]], all: [Request], batches: [VNCFramebuffer.BatchNotification]) {
		let transport = ScriptedTransport(script: ScriptedServer.serverInit(width: width, height: 1) + messages)
		let watcher = RequestWatcher(transport: transport)

		let settings = VNCConnection.Settings(isDebugLoggingEnabled: false,
											  hostname: "scripted.invalid",
											  port: 5900,
											  isShared: true,
											  isScalingEnabled: false,
											  useDisplayLink: false,
											  inputMode: .none,
											  isClipboardRedirectionEnabled: false,
											  colorDepth: .depth24Bit,
											  frameEncodings: [.raw])

		let connection = VNCConnection(settings: settings,
									   logger: QuietLogger(),
									   framebufferAllocator: CappedAllocator(limit: 64 * 1024 * 1024),
									   context: nil)

		connection.transportProvider = { _, _ in transport }
		connection.delegate = watcher
		connection.connect()

		let deadline = Date().addingTimeInterval(10)

		while Date() < deadline, !watcher.result.ended {
			try? await Task.sleep(nanoseconds: 20_000_000)
		}

		connection.disconnect()

		XCTAssertTrue(watcher.result.ended, "still connected after 10 s")

		return (watcher.result.atDraws, transport.writtenMessages.compactMap(Request.init), watcher.batches)
	}

	/// A Raw update of one 4x1 rectangle.
	private func rawUpdate(_ stream: inout ServerStream) {
		stream.u8(0)
		stream.framebufferUpdateHeader(rectangles: 1)
		stream.rectangle(x: 0, y: 0, width: 4, height: 1, encoding: 0)
		stream.append([UInt8](repeating: 0x7f, count: 16))
	}

	/// Two updates: each has asked for the next before its rectangle is drawn, and none asks again
	/// after it.
	func testTheNextUpdateIsAskedForBeforeThisOneIsDrawn() async {
		var messages = ServerStream()
		rawUpdate(&messages)
		rawUpdate(&messages)

		let (atDraws, all, _) = await run(width: 4, messages: messages.bytes)

		let full = Request(incremental: false, width: 4, height: 1)
		let incremental = Request(incremental: true, width: 4, height: 1)

		XCTAssertEqual(atDraws.count, 2, "rectangles drawn")
		XCTAssertEqual(atDraws.first, [full, incremental], "requests written when the first update was drawn")
		XCTAssertEqual(atDraws.last, [full, incremental, incremental], "requests written when the second update was drawn")
		XCTAssertEqual(all, [full, incremental, incremental], "requests written in all")
	}

	/// The Mac view renders once an update is wholly decoded, at its last region (it copies the
	/// framebuffer then, and draws from the copy, so no render shows an update half written). Two
	/// updates, of three rectangles and of one: each one's regions are reported together after it,
	/// the last of them marked last.
	func testAnUpdatesLastRegionIsMarked() async {
		var messages = ServerStream()
		messages.u8(0)
		messages.framebufferUpdateHeader(rectangles: 3)

		for x in [0, 1, 2] as [UInt16] {
			messages.rectangle(x: x, y: 0, width: 1, height: 1, encoding: 0)
			messages.append([0x10, 0x20, 0x30, 0])
		}

		rawUpdate(&messages)

		let (_, _, batches) = await run(width: 4, messages: messages.bytes)

		XCTAssertEqual(batches, [.earlierRegion, .earlierRegion, .lastRegion, .lastRegion])
	}

	/// A DesktopSize inside an update: the early request was for the old size, so the new size's
	/// non-incremental request still follows the update, and the update after asks early again.
	func testAResizeStillGetsItsFullRequest() async {
		var messages = ServerStream()
		messages.u8(0)
		messages.framebufferUpdateHeader(rectangles: 1)
		messages.rectangle(x: 0, y: 0, width: 8, height: 1, encoding: -223)
		messages.u8(0)
		messages.framebufferUpdateHeader(rectangles: 1)
		messages.rectangle(x: 0, y: 0, width: 4, height: 1, encoding: 0)
		messages.append([UInt8](repeating: 0x7f, count: 16))

		let (_, all, _) = await run(width: 4, messages: messages.bytes)

		XCTAssertEqual(all, [
			Request(incremental: false, width: 4, height: 1),  // after ServerInit
			Request(incremental: true, width: 4, height: 1),   // early, at the DesktopSize update
			Request(incremental: false, width: 8, height: 1),  // after it: the new size, in full
			Request(incremental: true, width: 8, height: 1),   // early, at the Raw update
		])
	}
}
