// Every connection the kit dials turns off Nagle's algorithm (TCP_NODELAY). A viewer
// sends pointer events and update requests on one socket; with Nagle on, an update
// request queued behind an unacknowledged pointer event waited for the server's
// delayed acknowledgement, and the picture slowed to a half or less while the mouse
// moved.
//
// On Apple platforms the dialled transport is an NWConnection, whose parameters say
// what it asked for; elsewhere a Socket, whose option is read back from the socket.
// The control reads the same option from a plain socket the kit did not make, so a
// read that always said "on" would fail it.

import XCTest
@testable import RoyalVNCKit

#if canImport(Network)
import Network
#endif

#if canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Android)
import Android
#endif

final class NoDelayTests: XCTestCase {
#if canImport(Network)
	func testADialledConnectionAsksForNoDelay() throws {
		let settings = NetworkConnectionSettings(connectionTimeout: 15, host: "127.0.0.1", port: 5900)
		let connection = NWConnection(settings: settings)

		defer { connection.cancel() }

		let tcp = try XCTUnwrap(connection.parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)

		XCTAssertTrue(tcp.noDelay, "no delay asked for")

		let plain = NWProtocolTCP.Options()

		XCTAssertFalse(plain.noDelay, "control: Network.framework's own default is off")
	}
#endif

	private var noDelayName: (level: Int32, name: Int32) {
#if canImport(WinSDK)
		return (Int32(IPPROTO_TCP.rawValue), 1)
#elseif canImport(Glibc) || canImport(Android)
		return (Int32(IPPROTO_TCP), TCP_NODELAY)
#elseif canImport(Darwin)
		return (IPPROTO_TCP, TCP_NODELAY)
#endif
	}

	func testASocketHasNoDelay() throws {
#if canImport(WinSDK)
		try Winsock.intializeWinsock()
#endif

		let socket = try Socket(addressInfo: AddressInfo(host: "127.0.0.1", port: 5900))
		let option = noDelayName

		// As on or off: a platform may read back a flag bit rather than 1.
		XCTAssertEqual(socket.intOption(level: option.level, name: option.name).map { $0 != 0 }, true, "no delay on")
	}

	func testControlAPlainSocketReadsNoDelayOff() throws {
#if canImport(WinSDK)
		try Winsock.intializeWinsock()

		let plain = WinSDK.socket(AF_INET, SOCK_STREAM, Int32(IPPROTO_TCP.rawValue))

		defer { closesocket(plain) }

		XCTAssertNotEqual(plain, INVALID_SOCKET)

		var value: Int32 = 0
		var size = Int32(MemoryLayout<Int32>.size)
		let result = withUnsafeMutableBytes(of: &value) { raw in
			getsockopt(plain, noDelayName.level, noDelayName.name,
					   raw.baseAddress?.assumingMemoryBound(to: CChar.self), &size)
		}
#else
#if canImport(Glibc)
		let plain = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
#elseif canImport(Android)
		let plain = Android.socket(AF_INET, Int32(SOCK_STREAM), 0)
#else
		let plain = Darwin.socket(AF_INET, SOCK_STREAM, 0)
#endif

		defer { close(plain) }

		XCTAssertGreaterThanOrEqual(plain, 0)

		var value: Int32 = 0
		var size = socklen_t(MemoryLayout<Int32>.size)
		let result = getsockopt(plain, noDelayName.level, noDelayName.name, &value, &size)
#endif

		XCTAssertEqual(result, 0, "the read itself works")
		XCTAssertEqual(value, 0, "control: a socket nobody set reads no delay off")
	}
}
