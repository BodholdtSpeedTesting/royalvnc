// An update of one area, asked for by the embedder (`VNCConnection.requestUpdate(x:y:width:height:)`), and the count of
// updates received (`framebufferUpdatesReceived`). RFC 6143 7.5.3 (lines 812-816): a FramebufferUpdateRequest with
// incremental false asks the server to "send the entire contents of the specified area as soon as possible"; its layout,
// lines 829-838. A FramebufferUpdate of no rectangles is a whole message (7.6.1's number-of-rectangles is a U16, and
// nothing says it is not zero), and it is counted though nothing is drawn.

import XCTest
import Foundation
@testable import RoyalVNCKit

/// A transport whose peer is bytes a test feeds as it goes: a read waits for them, as a socket's does, until the
/// transport is cancelled.
private final class FedTransport: VNCTransport, @unchecked Sendable {
	private let lock = NSLock()
	private var bytes = [UInt8]()
	private var offset = 0
	private var cancelled = false
	private var writes = [Data]()

	func feed(_ more: [UInt8]) {
		lock.lock()
		bytes += more
		lock.unlock()
	}

	/// Each write the connection has made, in order.
	var writtenMessages: [Data] {
		lock.lock()
		defer { lock.unlock() }

		return writes
	}

	var isTransportReady: Bool {
		lock.lock()
		defer { lock.unlock() }

		return !cancelled
	}

	var transportState: VNCTransportState {
		isTransportReady ? .ready : .cancelled
	}

	func setTransportStateHandler(_ handler: VNCTransportStateHandler?) { }

	func startTransport(queue: DispatchQueue) { }

	func cancelTransport() {
		lock.lock()
		cancelled = true
		lock.unlock()
	}

	func readTransport(minimumLength: Int, maximumLength: Int) async throws -> Data {
		let minimum = max(1, minimumLength)

		while true {
			lock.lock()

			if cancelled || maximumLength < minimum {
				lock.unlock()
				throw VNCError.connection(.closed)
			}

			if bytes.count - offset >= minimum {
				let count = min(maximumLength, bytes.count - offset)
				let chunk = Data(bytes[offset..<offset + count])

				offset += count
				lock.unlock()

				return chunk
			}

			lock.unlock()

			try await Task.sleep(nanoseconds: 5_000_000)
		}
	}

	func writeTransport(data: Data) async throws {
		lock.lock()
		defer { lock.unlock() }

		guard !cancelled else {
			throw VNCError.connection(.closed)
		}

		writes.append(data)
	}
}

/// A FramebufferUpdateRequest the client wrote (RFC 6143 7.5.3).
private struct Request: Equatable, CustomStringConvertible {
	let incremental: Bool
	let x: UInt16
	let y: UInt16
	let width: UInt16
	let height: UInt16

	init?(_ data: Data) {
		let bytes = [UInt8](data)

		guard bytes.count == 10, bytes[0] == 3 else { return nil }

		func u16(_ at: Int) -> UInt16 { UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1]) }

		incremental = bytes[1] != 0
		x = u16(2)
		y = u16(4)
		width = u16(6)
		height = u16(8)
	}

	init(incremental: Bool, x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
		self.incremental = incremental
		self.x = x
		self.y = y
		self.width = width
		self.height = height
	}

	var description: String { "\(incremental ? "incremental" : "full") \(x),\(y) \(width)x\(height)" }
}

final class AreaUpdateRequestTests: XCTestCase {
	private var transport: FedTransport!
	private var connection: VNCConnection!
	private var outcome: ConnectionOutcome!

	/// A connection to a fed server, through its handshake to a framebuffer of 8 x 4, when `handshake` is true.
	private func start(handshake: Bool = true) async throws {
		transport = FedTransport()
		outcome = ConnectionOutcome()

		let settings = VNCConnection.Settings(isDebugLoggingEnabled: false,
											  hostname: "fed.invalid",
											  port: 5900,
											  isShared: true,
											  isScalingEnabled: false,
											  useDisplayLink: false,
											  inputMode: .none,
											  isClipboardRedirectionEnabled: false,
											  colorDepth: .depth24Bit,
											  frameEncodings: [.raw])

		connection = VNCConnection(settings: settings,
								   logger: QuietLogger(),
								   framebufferAllocator: CappedAllocator(limit: 64 * 1024 * 1024),
								   context: nil)

		let transport = transport!

		connection.transportProvider = { _, _ in transport }
		connection.delegate = outcome
		connection.connect()

		guard handshake else { return }

		transport.feed(ScriptedServer.serverInit(width: 8, height: 4))

		guard case .framebuffer = await outcome.outcome(within: 10) else {
			throw LoopbackFailure("no framebuffer within 10 s")
		}
	}

	override func tearDown() {
		connection?.disconnect()
		transport?.cancelTransport()
		super.tearDown()
	}

	/// The requests written so far, once `count` of them are, or after 5 s.
	private func requests(atLeast count: Int) -> [Request] {
		var written = [Request]()

		_ = holds(within: 5) {
			written = transport.writtenMessages.compactMap(Request.init)
			return written.count >= count
		}

		return written
	}

	func testTheAreaAskedForIsRequestedInFullAndClippedToTheFramebuffer() async throws {
		try await start()

		let before = requests(atLeast: 1)
		XCTAssertEqual(before, [Request(incremental: false, x: 0, y: 0, width: 8, height: 4)], "the kit's own first request")

		XCTAssertTrue(connection.requestUpdate(x: 3, y: 1, width: 1, height: 1))
		XCTAssertTrue(connection.requestUpdate(x: 6, y: 2, width: 100, height: 100))

		XCTAssertEqual(Array(requests(atLeast: 3).dropFirst()), [
			Request(incremental: false, x: 3, y: 1, width: 1, height: 1),
			Request(incremental: false, x: 6, y: 2, width: 2, height: 2),
		])
	}

	func testAnAreaOfNoPixelsOfTheFramebufferIsNotRequested() async throws {
		try await start()
		_ = requests(atLeast: 1)

		XCTAssertFalse(connection.requestUpdate(x: 8, y: 0, width: 4, height: 4), "right of the framebuffer")
		XCTAssertFalse(connection.requestUpdate(x: 0, y: 4, width: 4, height: 4), "below it")
		XCTAssertFalse(connection.requestUpdate(x: 2, y: 2, width: 0, height: 1), "of no width")
		XCTAssertFalse(connection.requestUpdate(x: 2, y: 2, width: 1, height: 0), "of no height")

		try await Task.sleep(nanoseconds: 300_000_000)
		XCTAssertEqual(transport.writtenMessages.compactMap(Request.init).count, 1, "only the kit's own")
	}

	func testNothingIsRequestedBeforeThereIsAFramebuffer() async throws {
		try await start(handshake: false)

		XCTAssertFalse(connection.requestUpdate(x: 0, y: 0, width: 1, height: 1))
		XCTAssertTrue(transport.writtenMessages.isEmpty)
	}

	func testEveryUpdateIsCountedOneOfNoRectanglesToo() async throws {
		try await start()
		XCTAssertEqual(connection.framebufferUpdatesReceived, 0)

		var empty = ServerStream()
		empty.u8(0)
		empty.framebufferUpdateHeader(rectangles: 0)
		transport.feed(empty.bytes)

		XCTAssertTrue(holds(within: 5) { self.connection.framebufferUpdatesReceived == 1 }, "an update of no rectangles")

		var one = ServerStream()
		one.u8(0)
		one.framebufferUpdateHeader(rectangles: 1)
		one.rectangle(x: 3, y: 1, width: 1, height: 1, encoding: 0)
		one.append([0x10, 0x20, 0x30, 0])
		transport.feed(one.bytes)

		XCTAssertTrue(holds(within: 5) { self.connection.framebufferUpdatesReceived == 2 }, "and one of a rectangle")
	}

	func testBytesAreCountedAsTheyArriveBeforeTheirUpdateIsWhole() async throws {
		try await start()

		let atFirst = connection.bytesReceived
		XCTAssertGreaterThan(atFirst, 0, "the handshake's")

		var update = ServerStream()
		update.u8(0)
		update.framebufferUpdateHeader(rectangles: 1)
		update.rectangle(x: 0, y: 0, width: 8, height: 4, encoding: 0)
		update.append([UInt8](repeating: 0x20, count: 8 * 4 * 4))

		// All but the last byte, in two parts: each counted as it comes, and no update yet.
		let half = update.bytes.count / 2
		transport.feed(Array(update.bytes[..<half]))
		XCTAssertTrue(holds(within: 5) { self.connection.bytesReceived == atFirst + half })

		transport.feed(Array(update.bytes[half..<update.bytes.count - 1]))
		XCTAssertTrue(holds(within: 5) { self.connection.bytesReceived == atFirst + update.bytes.count - 1 })
		XCTAssertEqual(connection.framebufferUpdatesReceived, 0)

		transport.feed([update.bytes[update.bytes.count - 1]])
		XCTAssertTrue(holds(within: 5) { self.connection.framebufferUpdatesReceived == 1 })
		XCTAssertEqual(connection.bytesReceived, atFirst + update.bytes.count)
	}
}
