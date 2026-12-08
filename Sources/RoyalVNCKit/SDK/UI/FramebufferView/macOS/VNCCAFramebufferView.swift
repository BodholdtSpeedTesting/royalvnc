#if os(macOS)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import AppKit
import Carbon
import QuartzCore
import IOSurface
import Metal

@objc(VNCCAFramebufferView)
public final class VNCCAFramebufferView: NSView, VNCFramebufferView {
    @objc
	public private(set) weak var connection: VNCConnection?
    
    @objc
    public private(set) weak var delegate: VNCConnectionDelegate?

    @objc
	public let settings: VNCConnection.Settings

    @objc
	public var accumulatedScrollDeltaX: CGFloat = 0

    @objc
	public var accumulatedScrollDeltaY: CGFloat = 0

    @objc
	private(set) weak var framebuffer: VNCFramebuffer?

    @objc
	private(set) public var framebufferSize: CGSize

    @objc
	private(set) public var scrollStep: CGFloat = 12

    @objc
	public var currentCursor: NSCursor {
		didSet {
			resetCursorRects()
		}
	}

    @objc
	public var scaleRatio: CGFloat {
		let containerBounds = bounds
		let fbSize = framebufferSize

		guard containerBounds.width > 0,
			  containerBounds.height > 0,
			  fbSize.width > 0,
			  fbSize.height > 0 else {
			return 1
		}

		let targetAspectRatio = containerBounds.width / containerBounds.height
		let fbAspectRatio = fbSize.width / fbSize.height

		let ratio: CGFloat

		if fbAspectRatio >= targetAspectRatio {
			ratio = containerBounds.width / framebufferSize.width
		} else {
			ratio = containerBounds.height / framebufferSize.height
		}

		// Upscaling allowed, deliberately. Clamping here to 1 was not protecting
		// sharpness on the displays this runs on: `contentsScale` is 1 on both
		// the Metal layer and the fallback layer, so a layer whose frame is the
		// framebuffer size in *points* is already being stretched across twice
		// as many device pixels on any Retina screen. The clamp bought no
		// fidelity there; it only left a small remote desktop marooned in the
		// middle of a large window.
		//
		// Both readers of this ratio -- `contentRect`, which lays out the layer,
		// and `scaledContentRelativePosition`, which maps a click back to
		// framebuffer coordinates -- take it from here, so enlarging cannot put
		// the pointer out of step with the picture.
		return ratio
	}

    @objc
	public var contentRect: CGRect {
		let containerBounds = bounds
		let scale = scaleRatio

		var rect = CGRect(x: 0, y: 0,
						  width: framebufferSize.width * scale, height: framebufferSize.height * scale)

		if rect.size.width < containerBounds.size.width {
			rect.origin.x = (containerBounds.size.width - rect.size.width) / 2.0
		}

		if rect.size.height < containerBounds.size.height {
			rect.origin.y = (containerBounds.size.height - rect.size.height) / 2.0
		}

		return rect
	}

    @objc
	public var lastModifierFlags: NSEvent.ModifierFlags = [ ]

	/// Whether the last key to go down, modifiers aside, was a dead key, so that the key after it
	/// goes as it did before (`keyCodesFrom(event:)`).
	private var lastKeyWasDeadKey = false

	/// Whether the modifiers last seen were forgotten (`releaseHeldKeys()`) and no flags change has come since: the
	/// next key-down first brings the server's modifiers to what its event says is held (`handleKeyDown(with:)`).
	private var modifiersForgotten = false

	/// What a key event's key types at its Shift and Caps Lock alone, with no dead key pending, which
	/// tells its own character from what a pending dead key put in its `characters`: the current
	/// layout's (`VNCKeyCode.charactersWithoutDeadKeys(of:)`). Tests, which may not select a layout,
	/// give a named layout's here.
	var charactersWithoutDeadKeys: (NSEvent) -> String? = VNCKeyCode.charactersWithoutDeadKeys(of:)

	public override var canBecomeKeyView: Bool { true }
	public override var acceptsFirstResponder: Bool { true }

	private var displayLink: DisplayLink?
	/// The local monitor that hands this view the key-ups AppKit keeps from its window
	/// (`keyUpWithCommandHeld(_:isForThisView:)`), while the view is in a window.
	private(set) var keyUpMonitor: Any?
	/// The observer of the view's window ceasing to be the key window (`releaseHeldKeys()`), while the view is in
	/// a window.
	private(set) var windowResignKeyObserver: NSObjectProtocol?
	private var trackingArea: NSTrackingArea?
	private var previousHotKeyMode: UnsafeMutableRawPointer?
    
    private static let enableMetalRendering = true
    
    private let renderQueue = DispatchQueue(label: "com.royalvnc.framebufferview.metal",
                                            qos: .userInteractive)
    
    private let renderSemaphore = DispatchSemaphore(value: 1)

    /// Whether the framebuffer changed after the render in flight read it, so that render must be
    /// followed by another. Guarded by `renderPendingLock`.
    private var isRenderPending = false
    private let renderPendingLock = NSLock()

    private var isMetalEnabled = false
    private var isMetalActive = false
    private let pixelFormat = MTLPixelFormat.bgra8Unorm
    
    private var metalDevice: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var metalLayer: CAMetalLayer?

    private var ioSurfaceTexture: MTLTexture?
    private var currentIOSurface: IOSurface?
    private var currentIOSurfaceSize: CGSize = .zero

    // SNAPSHOTS. A render used to copy the framebuffer's IOSurface to the screen while the next
    // update was being decoded into it, and showed bands of the old picture and the new together
    // -- a window torn as it was dragged (owner, 2026-12-08). Now, when an update is wholly in,
    // the thread that decoded it copies the surface into a texture of the view's own and waits
    // for the copy, which needs no drawable and so never waits on the display; renders copy that
    // texture to the screen. Three textures, so the one being written is never the latest
    // (which a render may be about to take) nor the one a render is reading.

    /// Takes snapshots one at a time: the decoding thread's, and any from elsewhere.
    private let snapshotQueue = DispatchQueue(label: "com.royalvnc.framebufferview.snapshot",
                                              qos: .userInteractive)
    /// Guards the snapshot fields below.
    private let snapshotLock = NSLock()
    private var snapshotTextures = [MTLTexture]()
    private var snapshotSize: CGSize = .zero
    private var snapshotSourceTexture: MTLTexture?
    private var snapshotSourceSurface: IOSurface?
    /// The texture holding the newest whole update, if any.
    private var latestSnapshot: Int?
    /// The texture a render is reading, if any.
    private var presentingSnapshot: Int?

    @objc
	public init(frame frameRect: CGRect,
				framebuffer: VNCFramebuffer,
				connection: VNCConnection,
                connectionDelegate: VNCConnectionDelegate) {
		self.framebufferSize = framebuffer.size.cgSize
		self.framebuffer = framebuffer
		self.connection = connection
        self.settings = connection.settings
        self.currentCursor = VNCCursor.empty.nsCursor
        self.delegate = connectionDelegate
        
        super.init(frame: frameRect)

        connection.delegate = self
        
		wantsLayer = true

		guard let layer else {
			fatalError("Framebuffer view failed to get layer")
		}

        // Set some properties that might(!) boost performance a bit
        layer.drawsAsynchronously = true
        layer.isOpaque = true
        layer.masksToBounds = false
        layer.allowsEdgeAntialiasing = false
        layer.backgroundColor = .clear

        if Self.enableMetalRendering,
           let device = MTLCreateSystemDefaultDevice(),
           let commandQueue = device.makeCommandQueue() {
            self.isMetalEnabled = true
            self.metalDevice = device
            self.commandQueue = commandQueue

            let metalLayer = CAMetalLayer()
            metalLayer.device = device
            metalLayer.pixelFormat = pixelFormat
            metalLayer.framebufferOnly = false
            metalLayer.isOpaque = true
            metalLayer.backgroundColor = .clear
            metalLayer.contentsScale = 1
            metalLayer.presentsWithTransaction = false
            metalLayer.allowsNextDrawableTimeout = false

            layer.addSublayer(metalLayer)
            
            self.metalLayer = metalLayer

            let shouldUseMetal = canUseMetal(for: framebuffer)
            setMetalLayerActive(shouldUseMetal)

            if !shouldUseMetal {
                configureFallbackLayer(layer)
            }
        } else {
            self.isMetalEnabled = false
            self.isMetalActive = false
            self.metalDevice = nil
            self.commandQueue = nil

            configureFallbackLayer(layer)
        }

		frameSizeDidChange(frameRect.size)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) {
		fatalError("init(coder:) has not been implemented")
	}

	deinit {
		removeDisplayLink()
		removeKeyUpMonitor()
		removeWindowResignKeyObserver()

		deregisterHotKeys()
	}

	public override func viewDidMoveToWindow() {
		addDisplayLink()

		removeKeyUpMonitor()
		removeWindowResignKeyObserver()

		if let window {
			addKeyUpMonitor()
			addWindowResignKeyObserver(for: window)
		} else {
			releaseHeldKeys()
		}
	}

	func addWindowResignKeyObserver(for window: NSWindow) {
		windowResignKeyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
																		 object: window,
																		 queue: .main) { [weak self] _ in
			MainActor.assumeIsolated {
				self?.releaseHeldKeys()
			}
		}
	}

	func removeWindowResignKeyObserver() {
		guard let windowResignKeyObserver else { return }

		NotificationCenter.default.removeObserver(windowResignKeyObserver)

		self.windowResignKeyObserver = nil
	}

	/// Lets go of every key this connection's views saw go down and have not seen come up, as each went down
	/// (`HeldKeyCodes.releaseAll()`), and forgets the modifiers last seen held: the view is no longer where those
	/// keys' key-ups will go. It stopped being the first responder, its window stopped being the key window --
	/// Command-Tab or a click in another application, a sheet or another window put in front, Command-W -- or it
	/// left its window; and a key let go of then comes up in whatever has the keyboard now, so the server, which
	/// knows a key only by its KeyEvents (RFC 6143 §7.5.4), would hold it, and repeat it, until the connection
	/// ended. A key still held when the view has the keyboard again goes down anew with its next press or
	/// modifier change; a key-up of a key let go of here sends that key's up again, as a key-up never seen going
	/// down always has (`handleKeyUp(with:)`). A modifier held throughout, which no flags change will report, goes
	/// down again ahead of the next key-down (`modifiersForgotten`), so that Command-as-Control held across a sheet
	/// and then C is still Control-C.
	///
	/// The held keys are the connection's, not this view's: a view leaving its window while another view on the
	/// same connection has the keyboard lets go of that view's keys too. The app puts one view on a connection, so
	/// that needs it rebuilt mid-press; that view's next modifier change or key-down presses them again.
	func releaseHeldKeys() {
		lastModifierFlags = [ ]
		modifiersForgotten = true

		guard let connection else { return }

		for keyCode in connection.heldKeyCodes.releaseAll() {
			connection.keyUp(keyCode)
		}
	}

	func addKeyUpMonitor() {
		keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
			guard let self else { return event }

			let isForThisView = event.window != nil
				&& event.window === self.window
				&& self.window?.firstResponder === self

			return self.keyUpWithCommandHeld(event, isForThisView: isForThisView)
		}
	}

	func removeKeyUpMonitor() {
		guard let keyUpMonitor else { return }

		NSEvent.removeMonitor(keyUpMonitor)

		self.keyUpMonitor = nil
	}

	func removeDisplayLink() {
		guard settings.useDisplayLink else { return }
		guard let oldDisplayLink = self.displayLink else { return }

		oldDisplayLink.delegate = nil
		oldDisplayLink.isEnabled = false

		self.displayLink = nil
	}

	func addDisplayLink() {
		guard settings.useDisplayLink else { return }

		removeDisplayLink()

		guard let window,
			  let screen = window.screen ?? NSScreen.main else {
			return
		}

		guard let displayLink = DisplayLink(screen: screen) else {
			return
		}

		displayLink.delegate = self

		self.displayLink = displayLink

		displayLink.isEnabled = true
	}

	public override func updateTrackingAreas() {
		if let trackingArea {
			removeTrackingArea(trackingArea)
		}

		let newTrackingArea = NSTrackingArea(rect: bounds,
											 options: [ .activeInKeyWindow, .inVisibleRect, .mouseMoved ],
											 owner: self,
											 userInfo: nil)

		self.trackingArea = newTrackingArea
		self.addTrackingArea(newTrackingArea)
	}

	@discardableResult
	public override func becomeFirstResponder() -> Bool {
        if window?.isKeyWindow ?? false {
            registerHotKeys()
        }

        return true
    }

	public override func resignFirstResponder() -> Bool {
        deregisterHotKeys()
		releaseHeldKeys()

        return true
    }

	public override func resetCursorRects() {
		discardCursorRects()

		addCursorRect(visibleRect, cursor: currentCursor)
	}

	public override var frame: NSRect {
		get {
			super.frame
		}
		set {
			super.frame = newValue

			frameSizeDidChange(newValue.size)
		}
	}

	public override func mouseMoved(with event: NSEvent) { handleMouseMoved(with: event) }

	public override func mouseDown(with event: NSEvent) { handleMouseDown(with: event) }
	public override func mouseDragged(with event: NSEvent) { handleMouseDragged(with: event) }
	public override func mouseUp(with event: NSEvent) { handleMouseUp(with: event) }

	public override func rightMouseDown(with event: NSEvent) { handleRightMouseDown(with: event) }
	public override func rightMouseDragged(with event: NSEvent) { handleRightMouseDragged(with: event) }
	public override func rightMouseUp(with event: NSEvent) { handleRightMouseUp(with: event) }

	public override func otherMouseDown(with event: NSEvent) { handleOtherMouseDown(with: event) }
	public override func otherMouseUp(with event: NSEvent) { handleOtherMouseUp(with: event) }
	public override func otherMouseDragged(with event: NSEvent) { handleOtherMouseDragged(with: event) }

	public override func scrollWheel(with event: NSEvent) { handleScrollWheel(with: event) }

	public override func keyDown(with event: NSEvent) { handleKeyDown(with: event) }
	public override func keyUp(with event: NSEvent) { handleKeyUp(with: event) }
	public override func flagsChanged(with event: NSEvent) { handleFlagsChanged(with: event) }
	public override func performKeyEquivalent(with event: NSEvent) -> Bool { return handlePerformKeyEquivalent(with: event) }
}

// MARK: - Positions
private extension VNCCAFramebufferView {
    struct UInt16Point {
        let x: UInt16
        let y: UInt16

        init(x: UInt16, y: UInt16) {
            self.x = x
            self.y = y
        }

        init(_ point: CGPoint) {
            self.x = .init(point.x)
            self.y = .init(point.y)
        }
    }

    func scaledContentRelativePosition(of event: NSEvent) -> UInt16Point? {
		let viewRelativePosition = viewRelativePosition(of: event)

		let contentRect = contentRect

		guard contentRect.contains(viewRelativePosition) else {
            return nil
        }

		let scaledPosition = CGPoint(x: (viewRelativePosition.x - contentRect.origin.x) / scaleRatio,
									 y: (viewRelativePosition.y - contentRect.origin.y) / scaleRatio)

        let scaledPositionUInt16 = UInt16Point(scaledPosition)

        return scaledPositionUInt16
	}

	func viewRelativePosition(of event: NSEvent) -> CGPoint {
		var position = convert(event.locationInWindow, from: nil)
		position.y = bounds.size.height - position.y

		return position
	}
}

// MARK: - Mouse Input
extension VNCCAFramebufferView {
	func handleMouseMoved(with event: NSEvent) {
		guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseMove(x: position.x, y: position.y)
	}

	func handleMouseDown(with event: NSEvent) {
		window?.makeFirstResponder(self)
		becomeFirstResponder()

        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.left,
                                   x: position.x, y: position.y)
	}

	func handleMouseDragged(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.left,
                                   x: position.x, y: position.y)
	}

	func handleMouseUp(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonUp(.left,
                                 x: position.x, y: position.y)
	}

	func handleRightMouseDown(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.right,
                                   x: position.x, y: position.y)
	}

	func handleRightMouseDragged(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.right,
                                   x: position.x, y: position.y)
	}

	func handleRightMouseUp(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonUp(.right,
                                 x: position.x, y: position.y)
	}

	func handleOtherMouseDown(with event: NSEvent) {
		guard isMiddleButton(event: event) else { return }

        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.middle,
                                   x: position.x, y: position.y)
	}

	func handleOtherMouseDragged(with event: NSEvent) {
		guard let connection,
              isMiddleButton(event: event),
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.middle,
                                   x: position.x, y: position.y)
	}

	func handleOtherMouseUp(with event: NSEvent) {
		guard let connection,
              isMiddleButton(event: event),
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonUp(.middle,
                                 x: position.x, y: position.y)
	}

	func handleScrollWheel(with event: NSEvent) {
		guard let position = scaledContentRelativePosition(of: event) else { return }

		let scrollDelta = CGPoint(x: event.scrollingDeltaX,
								  y: event.scrollingDeltaY)

		handleScrollWheel(scrollDelta: scrollDelta,
						  hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
                          mousePositionX: position.x,
                          mousePositionY: position.y)
	}

	func isMiddleButton(event: NSEvent) -> Bool {
		let isIt = event.buttonNumber == 2

		return isIt
	}
}

// MARK: - Keyboard Input
extension VNCCAFramebufferView {
	func handleKey(event: NSEvent?) {
		guard let event else { return }

		if event.type == .keyDown {
			handleKeyDown(with: event)
		} else if event.type == .keyUp {
			handleKeyUp(with: event)
		}
	}

	/// A key goes down as what it types now (`keyCodesFrom(event:)`), and is remembered by its key
	/// code with the connection (its `heldKeyCodes`), so that it comes up as it went down even where
	/// another view takes this one's place on the connection meanwhile -- and, where Shift is
	/// significant to the key (`VNCKeyCode.isShiftSignificant(cgKeyCode:)`), with the event's Shift.
	/// An auto-repeat sends what the key types now too, letting go of what its press sent first where
	/// that, or the Shift remembered, has changed (HeldKeyCodes). A repeat is no new key: it is worked
	/// out without the view's dead-key bookkeeping, which it leaves as it is. A modifier goes as the
	/// connection's `modifierKeyCodeMapping` maps it (`mappingModifier`), remembered so; and one whose
	/// key another held key sent already is not sent again (`heldElsewhere`).
	func handleKeyDown(with event: NSEvent?) {
		guard let event,
              let connection else {
			return
		}

		if modifiersForgotten,
		   event.type == .keyDown {
			handleFlagsChanged(with: event)
		}

		let shift = event.modifierFlags.contains(.shift)
			&& VNCKeyCode.isShiftSignificant(cgKeyCode: CGKeyCode(event.keyCode))

		let keys = connection.heldKeyCodes.keyDown(event.keyCode,
												   isARepeat: event.isARepeat,
												   shift: shift) {
			mappingModifier(event.isARepeat
								? VNCKeyCode.keyCodesFrom(event: event,
														  charactersWithoutDeadKeys: charactersWithoutDeadKeys(event))
								: keyCodesFrom(event: event),
							of: event,
							on: connection)
		}

		for keyCode in keys.released where !heldElsewhere(keyCode, by: event, on: connection) {
			connection.keyUp(keyCode)
		}

		for keyCode in keys.pressed where !heldElsewhere(keyCode, by: event, on: connection) {
			connection.keyDown(keyCode)
		}
	}

	/// A key comes up as exactly what its key-down sent, whatever it would type now, whichever view
	/// on the connection saw it go down; a key none did -- held across a reconnect, a new connection
	/// -- as its `charactersIgnoringModifiers`, as every key-up was before, a modifier as the
	/// connection's `modifierKeyCodeMapping` maps it now. A modifier's key that another held key
	/// still holds is not let go of (`heldElsewhere`).
	func handleKeyUp(with event: NSEvent?) {
		guard let event,
              let connection else {
			return
		}

		let keyCodes = connection.heldKeyCodes.keyUp(event.keyCode) {
			mappingModifier(keyCodesIgnoringModifiersFrom(event: event),
							of: event,
							on: connection)
		}

		for keyCode in keyCodes where !heldElsewhere(keyCode, by: event, on: connection) {
			connection.keyUp(keyCode)
		}
	}

	/// A key let go of while Command is held: AppKit does not dispatch its key-up to the window, so
	/// `keyUp(with:)` never sees it, and a key this view sent down with Command held -- the C of
	/// Command-C, which goes to the server as Control-C where the connection maps Command to Control --
	/// would stay held on the server, which repeats it until the key is pressed again or the
	/// connection ends. Seen with Bodholdt Viewer 1.2's candidate against the Bodholdt Linux server
	/// (2026-11-15: X autorepeat typing "ccc...", the server's XTest keyboard holding the key until the
	/// viewer disconnected), with the mapping and without it. So the view watches key-ups ahead of AppKit's
	/// dispatch (a local monitor, `addKeyUpMonitor()`) and takes one itself where it is for this view
	/// (its window's, the view the first responder: `isForThisView`), Command is held, and its key went
	/// down here (`HeldKeyCodes.isHeld(_:)`): it lets go of the key as `handleKeyUp(with:)` does, and
	/// returns nil, so that the event goes no further and is never handled twice. Any other key-up is
	/// returned as it came: a key a menu's key equivalent took never went down here, and goes as before.
	func keyUpWithCommandHeld(_ event: NSEvent,
							  isForThisView: Bool) -> NSEvent? {
		guard isForThisView,
			  event.type == .keyUp,
			  event.modifierFlags.contains(.command),
			  let connection,
			  connection.heldKeyCodes.isHeld(event.keyCode) else {
			return event
		}

		handleKeyUp(with: event)

		return nil
	}

	func handleFlagsChanged(with event: NSEvent) {
		// Before the events below: each goes through handleKeyDown(with:), which would otherwise catch up again.
		modifiersForgotten = false

		let currentFlags = event.modifierFlags
		let lastFlags = lastModifierFlags

		let modifiers = KeyboardModifiers(currentFlags: currentFlags,
										  lastFlags: lastFlags)

		lastModifierFlags = currentFlags

		let events = modifiers.events

		for event in events {
			handleKey(event: event)
		}
	}

	func handlePerformKeyEquivalent(with event: NSEvent) -> Bool {
        // swiftlint:disable:next control_statement
		guard (settings.inputMode == .forwardKeyboardShortcutsEvenIfInUseLocally || settings.inputMode == .forwardAllKeyboardShortcutsAndHotKeys),
			  let window,
			  (window.firstResponder == window || window.firstResponder == self) else {
			return false
		}

		let flags = event.modifierFlags

        guard flags.contains(.shift) ||
              flags.contains(.control) ||
              flags.contains(.option) ||
              flags.contains(.command) else {
            return false
        }

		handleKeyDown(with: event)
		handleKeyUp(with: event)

		return true
	}

	/// What a key event types: its `characters` (Shift and Caps Lock applied) where that is the
	/// key's own character -- its `charactersIgnoringModifiers`, or what it types at its Shift and
	/// Caps Lock with no dead key pending (`charactersWithoutDeadKeys`) within Latin-1's keysyms; or
	/// with Command, Control or Option held, for a dead key, for the key after one, and where
	/// `characters` carries a pending dead key, a character beyond Latin-1 or a control character,
	/// its `charactersIgnoringModifiers`
	/// (`VNCKeyCode.keyCodesFrom(cgKeyCode:characters:charactersIgnoringModifiers:charactersWithoutDeadKeys:modifierFlags:completingDeadKey:)`).
	/// Every key but a modifier says whether it is a dead key, for the key after it.
	func keyCodesFrom(event: NSEvent) -> [VNCKeyCode] {
		let keys = VNCKeyCode.keyCodesFrom(event: event,
										   charactersWithoutDeadKeys: charactersWithoutDeadKeys(event),
										   completingDeadKey: lastKeyWasDeadKey)

		if !VNCKeyCode.isModifier(cgKeyCode: CGKeyCode(event.keyCode)) {
			lastKeyWasDeadKey = VNCKeyCode.isDeadKey(characters: event.characters,
													 charactersIgnoringModifiers: event.charactersIgnoringModifiers)
		}

		return logIfUnconvertable(keys,
								  event: event)
	}

	/// A key event as its `charactersIgnoringModifiers`, whatever the modifiers.
	func keyCodesIgnoringModifiersFrom(event: NSEvent) -> [VNCKeyCode] {
		logIfUnconvertable(VNCKeyCode.keyCodesIgnoringModifiersFrom(event: event),
						   event: event)
	}

	/// A modifier key's keys (`VNCKeyCode.isModifier(cgKeyCode:)`) as the connection's
	/// `modifierKeyCodeMapping` maps them; any other key's, and every key's while there is no mapping,
	/// as they are.
	func mappingModifier(_ keys: [VNCKeyCode],
						 of event: NSEvent,
						 on connection: VNCConnection) -> [VNCKeyCode] {
		guard let mapping = connection.modifierKeyCodeMapping,
			  VNCKeyCode.isModifier(cgKeyCode: CGKeyCode(event.keyCode)) else {
			return keys
		}

		return keys.map(mapping)
	}

	/// Whether a modifier key's `key` (`VNCKeyCode.isModifier(cgKeyCode:)`) is held on the server by
	/// another key the connection holds (`HeldKeyCodes.holds(_:besides:)`), so that this key's press
	/// is not sent again and its release lets nothing go: with `modifierKeyCodeMapping` mapping
	/// Command to Control, the Control key and the Command key on one side both send Control, and a
	/// server keeps one key held for a keysym -- a second down is a repeat, and the first up lets it
	/// go, with the other key still held. So the keysym goes down with the first of the two and up
	/// with the last. Any other key, and every modifier with no mapping -- no two of which share a
	/// keysym -- as before.
	func heldElsewhere(_ key: VNCKeyCode,
					   by event: NSEvent,
					   on connection: VNCConnection) -> Bool {
		VNCKeyCode.isModifier(cgKeyCode: CGKeyCode(event.keyCode))
			&& connection.heldKeyCodes.holds(key, besides: event.keyCode)
	}

	private func logIfUnconvertable(_ keys: [VNCKeyCode],
									event: NSEvent) -> [VNCKeyCode] {
		if keys.isEmpty {
			connection?.logger.logError("Ignoring unconvertable key press (Key Code: \(event.keyCode))")
		}

		return keys
	}
}

// MARK: - Hot Keys
private extension VNCCAFramebufferView {
    func registerHotKeys() {
        guard settings.inputMode == .forwardAllKeyboardShortcutsAndHotKeys else {
            return
        }

        deregisterHotKeys()

        // This requires Accessibilty permissions which can be requested using `VNCAccessibilityUtils`
        self.previousHotKeyMode = PushSymbolicHotKeyMode(.init(kHIHotKeyModeAllDisabled))
    }

    func deregisterHotKeys() {
        if let previousHotKeyMode = previousHotKeyMode {
            PopSymbolicHotKeyMode(previousHotKeyMode)
        }

        self.previousHotKeyMode = nil
    }
}

// MARK: - Rendering
private extension VNCCAFramebufferView {
    func configureFallbackLayer(_ layer: CALayer) {
        layer.contentsScale = 1
        layer.contentsGravity = .center
        layer.contentsFormat = .RGBA8Uint
        layer.minificationFilter = .trilinear
        layer.magnificationFilter = .trilinear
    }

    func canUseMetal(for framebuffer: VNCFramebuffer?) -> Bool {
        guard isMetalEnabled,
              let framebuffer,
              let surface = framebuffer.ioSurface else {
            return false
        }

        let isAligned = self.isSurfaceAligned(surface)
        
        return isAligned
    }
    
    func isSurfaceAligned(_ surface: IOSurface) -> Bool {
        let bytesPerRow = surface.bytesPerRow
        let isAligned = bytesPerRow % 16 == 0
        
        return isAligned
    }

    func setMetalLayerActive(_ isActive: Bool) {
        isMetalActive = isActive
        metalLayer?.isHidden = !isActive
    }

    func updateImage(_ image: CGImage?) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let layer else {
                return
            }

            layer.contents = image
        }
    }

    func requestRender() {
        guard self.isMetalActive else {
            updateImage(self.framebuffer?.cgImage)
            
            return
        }

        guard self.commandQueue != nil,
              self.metalLayer != nil else {
            return
        }
        
        let renderSemaphore = self.renderSemaphore

        // One render at a time, but none lost: a change that arrives while a render is in flight
        // is marked pending, and that render is followed by another. It used to be dropped, and
        // the last change of a burst -- a dragged window's final position -- stayed off the
        // screen, leaving pieces of the window behind, until something else changed (owner,
        // 2026-12-08: "choppiness when dragging around the finder window").
        renderPendingLock.lock()
        isRenderPending = true
        renderPendingLock.unlock()

        guard renderSemaphore.wait(timeout: .now()) == .success else {
            return
        }

        // Cleared here, where the framebuffer is read for this render: a change after this
        // point marks it pending again.
        renderPendingLock.lock()
        isRenderPending = false
        renderPendingLock.unlock()

        let framebuffer = self.framebuffer
        let framebufferSize = self.framebufferSize

        self.renderQueue.async { [weak self] in
            guard let self else {
                renderSemaphore.signal()

                return
            }

            self.renderIOSurface(framebuffer: framebuffer,
                                 framebufferSize: framebufferSize)

            renderSemaphore.signal()

            // After the signal, so a change that found the render in flight is never stranded:
            // either it is seen pending here, or its own request gets the semaphore.
            self.renderPendingLock.lock()
            let isPending = self.isRenderPending
            self.renderPendingLock.unlock()

            if isPending {
                self.requestRender()
            }
        }
    }

    func renderIOSurface(framebuffer: VNCFramebuffer?,
                         framebufferSize: CGSize) {
        guard let metalLayer,
              let commandQueue,
              let framebuffer else {
            return
        }

        let width = Int(framebufferSize.width)
        let height = Int(framebufferSize.height)

        guard width > 0,
              height > 0 else {
            return
        }

        // The newest snapshot, when there is one of this size; else the surface itself (the first
        // picture, or one shown before any update has finished).
        snapshotLock.lock()

        var snapshot: MTLTexture?

        if let latestSnapshot,
           snapshotSize == framebufferSize {
            snapshot = snapshotTextures[latestSnapshot]
            presentingSnapshot = latestSnapshot
        }

        snapshotLock.unlock()

        defer {
            if snapshot != nil {
                snapshotLock.lock()
                presentingSnapshot = nil
                snapshotLock.unlock()
            }
        }

        guard let ioSurfaceTexture = snapshot ?? ensureIOSurfaceTexture(surface: framebuffer.ioSurface,
                                                                        size: framebufferSize) else {
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                
                self.setMetalLayerActive(false)
                
                if let layer {
                    self.configureFallbackLayer(layer)
                    self.frameSizeDidChange(self.bounds.size)
                }
                
                self.updateImage(framebuffer.cgImage)
            }
            
            return
        }

        guard let drawable = metalLayer.nextDrawable() else {
            return
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let blitEncoder = commandBuffer.makeBlitCommandEncoder() else {
            return
        }
        
        let zeroOrigin = MTLOrigin(x: 0,
                                   y: 0,
                                   z: 0)
        
        // No more than both textures hold: the drawable's size follows a resize on the main
        // thread, and may lag the framebuffer's for a render.
        let sourceSize = MTLSize(width: min(width, ioSurfaceTexture.width, drawable.texture.width),
                                 height: min(height, ioSurfaceTexture.height, drawable.texture.height),
                                 depth: 1)

        blitEncoder.copy(from: ioSurfaceTexture,
                         sourceSlice: 0,
                         sourceLevel: 0,
                         sourceOrigin: zeroOrigin,
                         sourceSize: sourceSize,
                         to: drawable.texture,
                         destinationSlice: 0,
                         destinationLevel: 0,
                         destinationOrigin: zeroOrigin)

        blitEncoder.endEncoding()
        
        commandBuffer.present(drawable)
        commandBuffer.commit()

        // A snapshot stays the render's until the copy from it is done.
        if snapshot != nil {
            commandBuffer.waitUntilCompleted()
        }
    }

    /// Copies the framebuffer, as the last whole update left it, into a texture of the view's own,
    /// and waits for the copy. False when the view is not rendering with Metal, or the surface
    /// cannot be read; the render then reads the framebuffer as before.
    func takeSnapshot(of framebuffer: VNCFramebuffer) -> Bool {
        guard isMetalActive,
              let metalDevice,
              let commandQueue,
              let surface = framebuffer.ioSurface,
              isSurfaceAligned(surface) else {
            return false
        }

        let size = framebuffer.size.cgSize
        let width = Int(size.width)
        let height = Int(size.height)

        guard width > 0,
              height > 0 else {
            return false
        }

        snapshotLock.lock()

        if snapshotSourceSurface !== surface ||
            snapshotSize != size ||
            snapshotSourceTexture == nil {
            let sourceDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
                                                                            width: width,
                                                                            height: height,
                                                                            mipmapped: false)
            sourceDescriptor.usage = [ .shaderRead ]
            sourceDescriptor.storageMode = .shared

            let snapshotDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
                                                                              width: width,
                                                                              height: height,
                                                                              mipmapped: false)
            snapshotDescriptor.usage = [ .shaderRead ]
            snapshotDescriptor.storageMode = .private

            snapshotSourceTexture = metalDevice.makeTexture(descriptor: sourceDescriptor,
                                                            iosurface: surface,
                                                            plane: 0)
            snapshotTextures = (0..<3).compactMap { _ in metalDevice.makeTexture(descriptor: snapshotDescriptor) }
            snapshotSourceSurface = surface
            snapshotSize = size
            latestSnapshot = nil
            // A render reading a texture of the old size holds it; none of the new is being read.
            presentingSnapshot = nil
        }

        guard let source = snapshotSourceTexture,
              snapshotTextures.count == 3,
              let target = (0..<3).first(where: { $0 != latestSnapshot && $0 != presentingSnapshot }) else {
            snapshotLock.unlock()

            return false
        }

        let destination = snapshotTextures[target]

        snapshotLock.unlock()

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let blitEncoder = commandBuffer.makeBlitCommandEncoder() else {
            return false
        }

        blitEncoder.copy(from: source,
                         sourceSlice: 0,
                         sourceLevel: 0,
                         sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                         sourceSize: MTLSize(width: width, height: height, depth: 1),
                         to: destination,
                         destinationSlice: 0,
                         destinationLevel: 0,
                         destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blitEncoder.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        snapshotLock.lock()
        latestSnapshot = target
        snapshotLock.unlock()

        return true
    }

    func ensureIOSurfaceTexture(surface: IOSurface?,
                                size: CGSize) -> MTLTexture? {
        guard let surface,
              self.isSurfaceAligned(surface),
              let metalDevice else {
            return nil
        }

        if self.currentIOSurface !== surface ||
            self.currentIOSurfaceSize != size ||
            self.ioSurfaceTexture == nil {
            let width = Int(size.width)
            let height = Int(size.height)

            guard width > 0,
                  height > 0 else {
                return nil
            }

            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
                                                                      width: width,
                                                                      height: height,
                                                                      mipmapped: false)
            
            descriptor.usage = [ .shaderRead ]
            descriptor.storageMode = .shared

            self.ioSurfaceTexture = metalDevice.makeTexture(descriptor: descriptor,
                                                            iosurface: surface,
                                                            plane: 0)
            
            self.currentIOSurface = surface
            self.currentIOSurfaceSize = size
        }

        return self.ioSurfaceTexture
    }

    func frameSizeDidChange(_ size: CGSize) {
        if isMetalActive {
            updateMetalLayerLayout()
        } else {
            updateFallbackLayerLayout()
        }
    }
    
    func updateMetalLayerLayout() {
        guard let metalLayer else {
            return
        }

        let targetFrame: CGRect

        if settings.isScalingEnabled {
            targetFrame = self.contentRect
        } else {
            let origin = CGPoint(x: (bounds.size.width - framebufferSize.width) / 2.0,
                                 y: (bounds.size.height - framebufferSize.height) / 2.0)
            
            targetFrame = CGRect(origin: origin,
                                 size: framebufferSize)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        
        metalLayer.frame = targetFrame
        metalLayer.drawableSize = framebufferSize
        
        CATransaction.commit()
    }

    func updateFallbackLayerLayout() {
        guard settings.isScalingEnabled,
              let layer else {
            return
        }

        // `.resizeAspect` in both directions. The `.center` this used to pick
        // when the view was larger than the framebuffer was the fallback path's
        // own refusal to enlarge, and it would have disagreed with `contentRect`
        // -- and so with where clicks land -- now that `scaleRatio` enlarges.
        layer.contentsGravity = .resizeAspect
    }
}

extension VNCCAFramebufferView: DisplayLinkDelegate {
	func displayLinkDidUpdate(_ displayLink: DisplayLink) {
		requestRender()
	}
}

extension VNCCAFramebufferView: VNCConnectionDelegate {
    // Handle directly
    public func connection(
        _ connection: VNCConnection,
        didUpdateFramebuffer framebuffer: VNCFramebuffer,
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16
    ) {
        // NOTE: If we ever take the updatedRegion into consideration, we will likely need to flip the coordinates on macOS

        guard !settings.useDisplayLink,
              displayLink == nil else {
            return
        }

        // An update's regions are reported together once it is decoded: the last renders them all.
        guard framebuffer.batchNotification != .earlierRegion else {
            return
        }

        snapshotQueue.sync {
            _ = self.takeSnapshot(of: framebuffer)
        }

        requestRender()
    }

    // Handle directly
    public func connection(
        _ connection: VNCConnection,
        didUpdateCursor cursor: VNCCursor
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.currentCursor = cursor.nsCursor
        }
    }
    
    // Passthrough
    public func connection(
        _ connection: VNCConnection,
        stateDidChange connectionState: VNCConnection.ConnectionState
    ) {
        guard let delegate else {
            return
        }
        
        delegate.connection(
            connection,
            stateDidChange: connectionState
        )
    }
    
    // Passthrough
    public func connection(
        _ connection: VNCConnection,
        credentialFor authenticationType: VNCAuthenticationType,
        completion: @escaping ((any VNCCredential)?) -> Void
    ) {
        guard let delegate else {
            completion(nil)
            
            return
        }
        
        delegate.connection(
            connection,
            credentialFor: authenticationType,
            completion: completion
        )
    }
    
    // Passthrough
    public func connection(
        _ connection: VNCConnection,
        didCreateFramebuffer framebuffer: VNCFramebuffer
    ) {
        guard let delegate else {
            return
        }

        delegate.connection(
            connection,
            didCreateFramebuffer: framebuffer
        )
    }
    
    // Passthrough
    public func connection(
        _ connection: VNCConnection,
        didResizeFramebuffer framebuffer: VNCFramebuffer
    ) {
        guard let delegate else {
            return
        }

        delegate.connection(
            connection,
            didResizeFramebuffer: framebuffer
        )
    }
}
#endif
