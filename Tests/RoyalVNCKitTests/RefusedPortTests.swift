// A closed port is an answer: the default transport reports the refusal as a failure at once,
// rather than as a wait that lasts the whole connection timeout.
//
// Network.framework reports a refused connection as `.waiting(ECONNREFUSED)` and retries, and
// `NWConnection.isAnAnswer` exists so that the kit stops there. 1d50ace made
// `NWConnectionTransport` the default transport, and its own state mapping passed `.waiting`
// through, so a mistyped port took the full timeout (about 16 s in the app) to say so again.

#if canImport(Network)
import Foundation
import Network
import XCTest
@testable import RoyalVNCKit

final class RefusedPortTests: XCTestCase {
	/// A loopback port nothing listens on: bound by the kernel's choice, then closed.
	private func closedPort() throws -> UInt16 {
		let fd = socket(AF_INET, SOCK_STREAM, 0)
		XCTAssertGreaterThanOrEqual(fd, 0)
		defer { close(fd) }

		var address = sockaddr_in()
		address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		address.sin_family = sa_family_t(AF_INET)
		address.sin_addr.s_addr = inet_addr("127.0.0.1")
		address.sin_port = 0

		var length = socklen_t(MemoryLayout<sockaddr_in>.size)
		let bound = withUnsafeMutablePointer(to: &address) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
				Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
			}
		}
		guard bound else { throw XCTSkip("could not find a free loopback port (errno \(errno))") }

		return UInt16(bigEndian: address.sin_port)
	}

	/// The kit's own connection, dialled as the kit dials it, fails within a few seconds of the
	/// refusal, with the refusal as its error. A connection timeout of 15 s is what the app gives.
	func testAClosedPortFailsAtOnceWithTheRefusal() async throws {
		let port = try closedPort()
		let connection = TransportNetworkConnection(settings: NetworkConnectionSettings(connectionTimeout: 15,
																						   host: "127.0.0.1",
																						   port: port))
		defer { connection.cancel() }

		let failed = expectation(description: "the connection fails")
		let seen = Seen()

		connection.setStatusUpdateHandler { status in
			switch status {
				case .waiting(let error): seen.add("waiting(\(error))")
				case .failed(let error):
					seen.add("failed(\(error))")
					seen.setFailure(error)
					failed.fulfill()
				default: break
			}
		}

		let started = Date()
		connection.start(queue: DispatchQueue(label: "RefusedPortTests"))

		await fulfillment(of: [failed], timeout: 5)

		let elapsed = Date().timeIntervalSince(started)
		XCTAssertLessThan(elapsed, 3, "the refusal took \(elapsed) s to be reported (states: \(seen.states))")
		XCTAssertEqual(seen.failure as? NWError, .posix(.ECONNREFUSED), "states: \(seen.states)")

		guard case .failed = connection.status else {
			return XCTFail("the connection's status after the refusal is \(connection.status), not failed")
		}
	}
}

private final class Seen: @unchecked Sendable {
	private let lock = NSLock()
	private var _states: [String] = []
	private var _failure: (any Error)?

	var states: [String] { lock.withLock { _states } }
	var failure: (any Error)? { lock.withLock { _failure } }

	func add(_ state: String) { lock.withLock { _states.append(state) } }
	func setFailure(_ error: any Error) { lock.withLock { if _failure == nil { _failure = error } } }
}
#endif
