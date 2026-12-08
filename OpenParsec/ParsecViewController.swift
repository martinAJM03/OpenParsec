import Foundation
import UIKit
import ParsecSDK
import QuartzCore
import GameController
import os

protocol ParsecPlayground {
	init(viewController: UIViewController, updateImage: @escaping () -> Void)
	var renderView: UIView { get }
	func viewDidLoad()
	func cleanUp()
	func updateSize(width: CGFloat, height: CGFloat)
}

class ParsecViewController: UIViewController, UIScrollViewDelegate, ParsecTouchInputDelegate {
	var glkView: ParsecPlayground!
	var gamePadController: GamepadController!
	var touchController: TouchController!
	var u: UIImageView?
	var externalPlaceholder: UIView?
	var externalControls: UIView?
	var lastImg: CGImage?
    var lastMouseX: Int32 = -1
    var lastMouseY: Int32 = -1
    var lastCursorHidden: Bool = false
	var zoomEnabled = false
	var appliedRenderScale: CGFloat = 0       // last contentScaleFactor applied (avoids redundant reallocations)
	let maxRenderScale: CGFloat = 6.0         // cap on drawable density
	var clickHoldActive = false        // left button held via long-press or tap-then-drag
	var tapDragCandidate = false
	var tapDragActive = false
	var suppressSingleFingerTap = false
	var lastTapTime: CFTimeInterval?
	var lastTapScreen: CGPoint = .zero
	let tapDragInterval: CFTimeInterval = 0.3
	let tapDragRadius: CGFloat = 44.0
	// Flick-to-glide momentum (cursor glide can be disabled in Settings).
	var momentumLink: CADisplayLink?
	var cursorMomentumActive = false
	var scrollMomentumActive = false
	var edgeScrollActive = false
	var edgeScrollPoint: CGPoint = .zero
	var edgeScrollLastTick: CFTimeInterval = 0
	let edgeScrollMargin: CGFloat = 44.0
	let edgeScrollMaxSpeed: CGFloat = 900.0
	var cursorVelocity: CGPoint = .zero     // content points / sec
	var scrollVelocity: Float = 0.0         // wheel units / sec
	var lastCursorMoveTime: CFTimeInterval = 0
	var lastScrollMoveTime: CFTimeInterval = 0
	let flingMinSpeed: CGFloat = 80.0       // min release speed (content pts/sec) to start a cursor glide
	let cursorStopSpeed: CGFloat = 40.0     // end the glide below this speed (lower = gentler, less abrupt)
	let cursorDecayPerSec: Double = 0.08    // fraction of speed left after 1s (bigger = longer glide)
	let scrollStartSpeed: Float = 800.0     // min release speed (wheel units/sec) to start a scroll glide
	let scrollStopSpeed: Float = 200.0
	let scrollDecayPerSec: Double = 0.004
	// A left click fires only if the finger barely moved (else it's a cursor nudge).
	var cursorDidMoveThisTouch = false
	var singleTouchStartScreen: CGPoint = .zero
	let tapMoveSlop: CGFloat = 4.0          // finger movement (pts) above which a touch is a drag, not a tap
	let staleTouchThreshold: TimeInterval = 1.5   // a touch idle this long vs an actively-moving one is a ghost
	let staleMoveSlop: CGFloat = 24.0        // the moving finger must travel this far before a ghost is swept
	var twoFingerDidMove = false            // true once a 2-finger gesture became a pinch/scroll (suppresses right-click)

	var mouseSensitivity: Float { Float(SettingsHandler.mouseSensitivity) }
	// Two-finger scroll-wheel accumulation, kept separate from cursor movement.
	var lastScrollTranslation: CGPoint = .zero
	var accumulatedScrollY: Float = 0.0
	var scrollWheelSpeed: Float { Float(SettingsHandler.scrollSensitivity) * 2.3 }

	// Input-driven cursor + viewport state (manual touch handling via TouchOverlayView).
	var touchOverlay: TouchOverlayView!
	var cursorContentPos: CGPoint = .zero
	var isDragging = false
	var twoFingerResidual = false       // leftover finger after a 2-finger gesture; inert until full lift
	var activeTouches: [UITouch] = []   // ordered; first two drive pinch / scroll
	var touchOrigins: [UITouch: CGPoint] = [:]   // begin location per touch, for ghost-sweep movement test

	enum TwoFingerMode { case undecided, zoom, scroll }
	var twoFingerMode: TwoFingerMode = .undecided
	var startPinchDistance: CGFloat = 0
	var lastPinchDistance: CGFloat = 0
	var startTwoFingerMidpoint: CGPoint = .zero
	var lastTwoFingerMidpoint: CGPoint = .zero

	var keyboardAccessoriesView: UIView?
	var keyboardHeight: CGFloat = 0.0
	var keyboardVisible: Bool = false
	var pinnedToKeyboard = false
	var onKeyboardCoversPicture: (() -> Void)?
	private var panHandle: UIImageView?
	private var keyScrollView: UIScrollView?
	private var keyBarDone: UIButton?
	private var panStartOffset: CGPoint = .zero
	private var keyboardCoversPicture: Bool { keyboardHeight > 0 && !pinnedToKeyboard }
	var onKeyboardVisibilityChanged: ((Bool) -> Void)?
	var onMenuEdgeSwipe: (() -> Void)?
	var menuEdgeSwipe: UIScreenEdgePanGestureRecognizer?
	var menuEdgeSwipeRight: UIScreenEdgePanGestureRecognizer?
	var scrollView: UIScrollView!
	var contentView: UIView!
	var lastLaidOutWidth: CGFloat = 0
	var lastLaidOutHeight: CGFloat = 0
	var lastDisplayScale: CGFloat = 0
	var displayScale: CGFloat { max(1, view.window?.screen.nativeScale ?? view.traitCollection.displayScale) }

	override var prefersPointerLocked: Bool {
		return true
	}

	var onPointerNotCaptured: (() -> Void)?
	private var pointerHintShown = false

	override var prefersHomeIndicatorAutoHidden: Bool {
		return true
	}

	init() {
		super.init(nibName: nil, bundle: nil)

		let update: () -> Void = { [weak self] in self?.updateImage() }
		let metal = SettingsHandler.renderer == .metal ? ParsecMetalViewController(viewController: self, updateImage: update) : nil
		if let metal = metal, metal.metalRenderer != nil {
			self.glkView = metal
			CParsec.runningRenderer = .metal
			appNote("[renderer] metal")
		} else {
			CParsec.runningRenderer = .opengl
			appNote("[renderer] opengl")
			if metal != nil {
				os_log("%{public}@", log: sdkLog, type: .error, "metal could not start, using opengl")
			}
			self.glkView = ParsecGLKViewController(viewController: self, updateImage: update)
		}

		self.gamePadController = GamepadController()
		self.touchController = TouchController()
	}

	required init?(coder: NSCoder) {
		fatalError("init(coder:) has not been implemented")
	}

	deinit {
		ExternalDisplayManager.shared.streamControllerDidDisappear(self)
	}

	func computeRenderScale() -> CGFloat {
		let nativeScale = displayScale
		guard scrollView.zoomScale > 1.01 else { return nativeScale }
		let vw = glkView.renderView.bounds.width
		let vh = glkView.renderView.bounds.height
		let sw = CGFloat(CParsec.hostWidth)
		let sh = CGFloat(CParsec.hostHeight)
		guard vw > 0, vh > 0, sw > 0, sh > 0 else { return nativeScale }
		// Match the drawable to the source so zoom stays crisp without rendering wasted pixels.
		let needed = max(sw / vw, sh / vh)
		return min(maxRenderScale, max(nativeScale, needed))
	}

	func updateRenderScale() {
		// An external display sets its own density; the phone's density must not override it.
		guard !isOnExternalDisplay else { return }
		let target = computeRenderScale()
		if abs(target - appliedRenderScale) > 0.01 {
			appliedRenderScale = target
			DispatchQueue.main.async { [weak self] in
				self?.glkView.renderView.contentScaleFactor = target
			}
		}
	}

	func updateImage() {
		updateRenderScale()
        // Optimization: Snap current valus
        let currentMouseX = CParsec.mouseInfo.mouseX
        let currentMouseY = CParsec.mouseInfo.mouseY
        let currentHidden = CParsec.mouseInfo.cursorHidden
        let currentImg = CParsec.mouseInfo.cursorImg

        // Skip if nothing changed
        if currentMouseX == lastMouseX &&
           currentMouseY == lastMouseY &&
           currentHidden == lastCursorHidden &&
           currentImg == lastImg {
            return
        }

        lastMouseX = currentMouseX
        lastMouseY = currentMouseY
        lastCursorHidden = currentHidden

		if currentImg != nil && !currentHidden {
			// The phone shows no picture while the TV has it, so no cursor there either.
			u?.isHidden = externalDisplaySize != nil
			if lastImg != currentImg {
				u!.image = UIImage(cgImage: currentImg!)
				lastImg = currentImg!
			}

			// While dragging, the touch handler owns the cursor position and viewport (smooth,
			// input-driven). When idle, follow the host's reported cursor so host- or keyboard-
			// driven moves are reflected and any prediction drift is corrected.
			if !isDragging && !clickHoldActive && !cursorMomentumActive {
				let fingerSet = SettingsHandler.cursorMode == .direct
					&& abs(cursorContentPos.x - CGFloat(currentMouseX)) < 1
					&& abs(cursorContentPos.y - CGFloat(currentMouseY)) < 1
				cursorContentPos = CGPoint(x: CGFloat(currentMouseX), y: CGFloat(currentMouseY))
				positionCursorOverlay()
				if scrollView.zoomScale > 1.0 {
					if !fingerSet {
						centerViewportOnCursorPos()
						positionCursorOverlay()
					}
				} else {
					// Not zoomed: keep the cursor above the on-screen keyboard.
					keepCursorAboveKeyboard()
				}
			}
		} else {
			u?.isHidden = true
		}
	}

	func applyFrameRate() {
		let fps = SettingsHandler.preferredFramesPerSecond == 0 ? UIScreen.main.maximumFramesPerSecond : SettingsHandler.preferredFramesPerSecond
		(glkView as? ParsecMetalViewController)?.metalView.preferredFramesPerSecond = fps
		(glkView as? ParsecGLKViewController)?.glkViewController.preferredFramesPerSecond = fps
	}

	override func viewDidLoad() {
		// ScrollView Setup
		scrollView = UIScrollView(frame: view.bounds)
		scrollView.delegate = self
		scrollView.minimumZoomScale = 1.0
		scrollView.maximumZoomScale = 5.0
		scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
		// The scroll view is a programmatically-driven zoom/pan container only. Every touch is
		// owned by touchOverlay (created below); the scroll view's own gestures are disabled so
		// they can never race with or swallow our cursor / pinch / scroll handling.
		scrollView.panGestureRecognizer.isEnabled = false
		scrollView.pinchGestureRecognizer?.isEnabled = false
		scrollView.isScrollEnabled = false
		scrollView.bouncesZoom = false
		view.addSubview(scrollView)

        // ContentView
		contentView = UIView(frame: view.bounds)
		scrollView.addSubview(contentView)
		scrollView.contentSize = view.bounds.size

        // Initialize GLKView
		glkView.viewDidLoad()

		// Move GLKView to ContentView
		// glkView.viewDidLoad() adds the view to 'view', we need to move it.
		glkView.renderView.removeFromSuperview()
		contentView.addSubview(glkView.renderView)

		if #available(iOS 15.0, *) {
			if SettingsHandler.enablePiP {
				if let parsecGLK = glkView as? ParsecGLKViewController, let eaglContext = parsecGLK.eaglContext {
					PictureInPictureManager.shared.setup(sourceView: view, glContext: eaglContext)
				} else if glkView is ParsecMetalViewController {
					PictureInPictureManager.shared.setup(sourceView: view, glContext: nil)
				}
			}
		}

		touchController.viewDidLoad()
		gamePadController.viewDidLoad()

		// Touch overlay: a transparent sibling ON TOP of the scroll view (and above the gamepad /
		// touch controllers) that captures every raw touch and routes it deterministically
		// (1 finger = cursor, 2 fingers = pinch / scroll). Added before the cursor image and the
		// keyboard toolbar so those stay on top of it.
		touchOverlay = TouchOverlayView(frame: view.bounds)
		touchOverlay.backgroundColor = .clear
		touchOverlay.isMultipleTouchEnabled = true
		touchOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
		touchOverlay.inputDelegate = self
		view.addSubview(touchOverlay)

		// Cursor is a screen-space overlay ON TOP of everything (not inside the scroll view), so the
		// zoom transform never scales it - keeping it crisp and a constant on-screen size.
		u = UIImageView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
		u!.isUserInteractionEnabled = false
		view.addSubview(u!)

		setNeedsUpdateOfPrefersPointerLocked()

		let pointerInteraction = UIPointerInteraction(delegate: self)
		view.addInteraction(pointerInteraction)

		view.isMultipleTouchEnabled = true
		view.isUserInteractionEnabled = true

		// All gestures (cursor, pinch-zoom, two-finger scroll) are handled in the
		// ParsecTouchInputDelegate methods below, driven by touchOverlay's raw touches.

		// Add tap gesture recognizer for single-finger touch
		let singleFingerTapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleSingleFingerTap(_:)))
		singleFingerTapGestureRecognizer.numberOfTouchesRequired = 1
		singleFingerTapGestureRecognizer.allowedTouchTypes = [0, 2]
		// Let the overlay see the real touch end so no phantom finger lingers.
		singleFingerTapGestureRecognizer.cancelsTouchesInView = false
		singleFingerTapGestureRecognizer.delaysTouchesEnded = false
		view.addGestureRecognizer(singleFingerTapGestureRecognizer)

		// Add tap gesture recognizer for two-finger touch
		let twoFingerTapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
		twoFingerTapGestureRecognizer.numberOfTouchesRequired = 2
		twoFingerTapGestureRecognizer.allowedTouchTypes = [0]
		twoFingerTapGestureRecognizer.cancelsTouchesInView = false
		twoFingerTapGestureRecognizer.delaysTouchesEnded = false
		view.addGestureRecognizer(twoFingerTapGestureRecognizer)
		//		view.frame = CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: UIScreen.main.bounds.height)
		//		view.backgroundColor = UIColor(red: 0x66, green: 0xcc, blue: 0xff, alpha: 1.0)

		let threeFingerTapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleThreeFinderTap(_:)))
		threeFingerTapGestureRecognizer.numberOfTouchesRequired = 3
		threeFingerTapGestureRecognizer.allowedTouchTypes = [0]
		threeFingerTapGestureRecognizer.cancelsTouchesInView = false
		threeFingerTapGestureRecognizer.delaysTouchesEnded = false
		view.addGestureRecognizer(threeFingerTapGestureRecognizer)

		let longPressGestureRecognizer = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
		longPressGestureRecognizer.numberOfTouchesRequired = 1
		longPressGestureRecognizer.allowedTouchTypes = [0, 2]
		longPressGestureRecognizer.allowableMovement = 40
		// Don't cancel the overlay's touch, so the click-hold button can be released on lift.
		longPressGestureRecognizer.cancelsTouchesInView = false
		view.addGestureRecognizer(longPressGestureRecognizer)

		menuEdgeSwipe = addMenuEdgeSwipe(.left)
		menuEdgeSwipeRight = addMenuEdgeSwipe(.right)

		NotificationCenter.default.addObserver(
			self,
			selector: #selector(keyboardWillShow),
			name: UIResponder.keyboardWillShowNotification,
			object: nil
		)
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(inputWasReleased),
			name: NSNotification.Name("ParsecInputReleased"),
			object: nil
		)

		NotificationCenter.default.addObserver(
			self,
			selector: #selector(keyboardWillHide),
			name: UIResponder.keyboardWillHideNotification,
			object: nil
		)

		// Backgrounding / Control Center / system alerts can orphan touches; flush on resign.
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(appWillResignActive),
			name: UIApplication.willResignActiveNotification,
			object: nil
		)

		ExternalDisplayManager.shared.streamController = self
		ExternalDisplayManager.shared.refresh()
	}

	override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
		super.viewWillTransition(to: size, with: coordinator)
		coordinator.animate(alongsideTransition: { [weak self] _ in
			self?.view.setNeedsLayout()
		}, completion: { [weak self] _ in
			self?.view.setNeedsLayout()
		})
	}

	override func viewDidLayoutSubviews() {
		super.viewDidLayoutSubviews()
		guard scrollView != nil else { return }
		let size = view.bounds.size
		let scale = displayScale
		guard size.width > 0, size.height > 0,
			size.width != lastLaidOutWidth || size.height != lastLaidOutHeight || scale != lastDisplayScale else { return }
		// Folding and window resizing can change the viewport while it is zoomed.
		// Release input and reset the old transform before fitting the new bounds.
		flushAllTouches()
		scrollView.setZoomScale(1, animated: false)
		scrollView.contentOffset = .zero
		lastLaidOutWidth = size.width
		lastLaidOutHeight = size.height
		lastDisplayScale = scale
		contentView.frame = CGRect(origin: .zero, size: size)
		scrollView.contentSize = size
		if let tv = externalDisplaySize {
			// The picture lives on the TV, whose own layout drives its size and aspect.
			CParsec.setFrame(tv.width, tv.height, max(1, glkView.renderView.contentScaleFactor))
		} else {
			glkView.updateSize(width: size.width, height: size.height)
			updateRenderScale()
			CParsec.setFrame(size.width, size.height, scale)
		}
		positionCursorOverlay()
		clearToolbarModifiers(sendToHost: true)
		keyboardAccessoriesView = nil
		if keyboardVisible { reloadInputViews() }
	}

	override func viewDidAppear(_ animated: Bool) {
		super.viewDidAppear(animated)
		UIApplication.shared.isIdleTimerDisabled = true
		if let parent = parent {
			parent.setChildForHomeIndicatorAutoHidden(self)
			parent.setChildViewControllerForPointerLock(self)
		}
		NotificationCenter.default.addObserver(self, selector: #selector(pointerLockMayChange), name: UIPointerLockState.didChangeNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(pointerLockMayChange), name: .GCMouseDidConnect, object: nil)
		pointerLockMayChange()
		if keyboardVisible {
			becomeFirstResponder()
		}
		// (Pinch-to-zoom is driven manually via touchOverlay; the scroll view's pinch stays off.)
		if SettingsHandler.clipboardSync {
			ClipboardSync.shared.start()
		}
	}

	override func viewWillDisappear(_ animated: Bool) {
		super.viewWillDisappear(animated)
		UIApplication.shared.isIdleTimerDisabled = false
		flushAllTouches()
		ClipboardSync.shared.stop()
		ExternalDisplayManager.shared.streamControllerDidDisappear(self)
		if let parent = parent {
			parent.setChildForHomeIndicatorAutoHidden(nil)
			parent.setChildViewControllerForPointerLock(nil)
		}
		NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillShowNotification, object: nil)
		NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillHideNotification, object: nil)
		NotificationCenter.default.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
		NotificationCenter.default.removeObserver(self, name: UIPointerLockState.didChangeNotification, object: nil)
		NotificationCenter.default.removeObserver(self, name: .GCMouseDidConnect, object: nil)
	}
	
	
	private var repeatTimer: Timer?
	private var repeatKeyCode: Int = -1
	private var optCmdRemapActive = false
	private var altKeyHeld = false

	override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
		for press in presses {
			guard let key = press.key else { continue }

			if key.keyCode == .keyboardLeftAlt || key.keyCode == .keyboardRightAlt {
				altKeyHeld = true
			}

			if SettingsHandler.optionAsCommand && !isModifierKey(key.keyCode) && (altKeyHeld || key.modifierFlags.contains(.alternate)) {
				if !optCmdRemapActive {
					CParsec.sendKeyboardMessage(keyCode: 226, pressed: false)
					CParsec.sendKeyboardMessage(keyCode: 230, pressed: false)
					CParsec.sendKeyboardMessage(keyCode: 227, pressed: true)
					optCmdRemapActive = true
				}
				let code = KeyCodeTranslators.uiKeyCodeToInt(key: key.keyCode)
				CParsec.sendKeyboardMessage(keyCode: UInt32(code), pressed: true)
				startKeyRepeat(keyCode: code)
				continue
			}

			CParsec.sendKeyboardMessage(event:KeyBoardKeyEvent(input: press.key, isPressBegin: true))

			if !isModifierKey(key.keyCode) {
				startKeyRepeat(keyCode: KeyCodeTranslators.uiKeyCodeToInt(key: key.keyCode))
			}
		}
	}

	override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
		for press in presses {
			guard let key = press.key else { continue }

			if optCmdRemapActive {
				if key.keyCode == .keyboardLeftAlt || key.keyCode == .keyboardRightAlt {
					altKeyHeld = false
					CParsec.sendKeyboardMessage(keyCode: 227, pressed: false)
					optCmdRemapActive = false
					continue
				}
				if !isModifierKey(key.keyCode) {
					let code = KeyCodeTranslators.uiKeyCodeToInt(key: key.keyCode)
					CParsec.sendKeyboardMessage(keyCode: UInt32(code), pressed: false)
					if code == repeatKeyCode { stopKeyRepeat() }
					continue
				}
			}

			if key.keyCode == .keyboardLeftAlt || key.keyCode == .keyboardRightAlt {
				altKeyHeld = false
			}

			CParsec.sendKeyboardMessage(event:KeyBoardKeyEvent(input: press.key, isPressBegin: false))

			let code = KeyCodeTranslators.uiKeyCodeToInt(key: key.keyCode)
			if code == repeatKeyCode {
				stopKeyRepeat()
			}
		}
	}

	override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
		// iOS sends this instead of pressesEnded when a press is interrupted (e.g. backgrounding
		// mid-hold) — without cleanup the host keeps keys held (stuck paste, stuck modifier).
		CParsec.sendReleaseMessage()
		resetKeyState()
	}

	private func startKeyRepeat(keyCode: Int) {
		stopKeyRepeat()
		repeatKeyCode = keyCode

		repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
			MainActor.assumeIsolated {
				guard let self = self else { return }
				self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.033, repeats: true) { [weak self] _ in
					MainActor.assumeIsolated {
						guard let self = self else { return }
						CParsec.sendKeyboardMessage(keyCode: UInt32(self.repeatKeyCode), pressed: false)
						CParsec.sendKeyboardMessage(keyCode: UInt32(self.repeatKeyCode), pressed: true)
					}
				}
			}
		}
	}

	private func stopKeyRepeat() {
		repeatTimer?.invalidate()
		repeatTimer = nil
		repeatKeyCode = -1
	}

	func resetKeyState() {
		stopKeyRepeat()
		optCmdRemapActive = false
		altKeyHeld = false
	}

	private func isModifierKey(_ keyCode: UIKeyboardHIDUsage) -> Bool {
		switch keyCode {
		case .keyboardLeftControl, .keyboardLeftShift, .keyboardLeftAlt, .keyboardLeftGUI,
			 .keyboardRightControl, .keyboardRightShift, .keyboardRightAlt, .keyboardRightGUI,
			 .keyboardCapsLock:
			return true
		default:
			return false
		}
	}

	@objc func keyboardWillShow(notification: NSNotification) {
		if let keyboardFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
			let keyboardFrameInView = view.convert(keyboardFrame, from: (view.window?.screen ?? UIScreen.main).coordinateSpace)
			let scrollFrameInView = scrollView.convert(scrollView.bounds, to: view)
			let intersection = scrollFrameInView.intersection(keyboardFrameInView)
			let coversBottomEdge = !intersection.isNull && intersection.maxY >= scrollFrameInView.maxY - 1
			let height = coversBottomEdge ? intersection.height : 0
			keyboardHeight = height
            keyboardVisible = true

            // Allow scrolling past current bottom to see hidden content
            scrollView.contentInset.bottom = height

			if scrollView.zoomScale <= 1.0, let shift = pictureShiftAboveKeyboard(height - accessoryClearBand) {
				pinnedToKeyboard = true
				updatePanHandle()
				scrollView.contentInset.top = max(0, -shift)
				scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: shift), animated: true)
				onKeyboardVisibilityChanged?(true)
				return
			}
			var baseY = scrollView.contentOffset.y
			if pinnedToKeyboard {
				pinnedToKeyboard = false
				scrollView.contentInset.top = 0
				baseY = 0
			}
			updatePanHandle()
			if height > 0 && SettingsHandler.cursorMode == .direct {
				onKeyboardCoversPicture?()
			}
			if SettingsHandler.cursorMode == .direct {
				let bottomY = max(0, scrollView.contentSize.height - scrollView.bounds.height + height)
				scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: bottomY), animated: true)
				onKeyboardVisibilityChanged?(true)
				return
			}

            // Automatic scroll up only if mouse is in the bottom half of the screen
            let mouseY = CGFloat(CParsec.mouseInfo.mouseY)
            let screenMidY = view.bounds.height / 2.1

            if mouseY > screenMidY {
                 let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height + height)
                 let newOffsetY = min(maxOffsetY, baseY + height / 1.25)

                 scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: newOffsetY), animated: true)

            } else if baseY != scrollView.contentOffset.y {
				scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: baseY), animated: true)
			}
		}
		onKeyboardVisibilityChanged?(true)
	}

	var accessoryClearBand: CGFloat {
		keyboardAccessoriesView?.subviews.first?.frame.minY ?? 0
	}

	func pictureShiftAboveKeyboard(_ keyboard: CGFloat) -> CGFloat? {
		let w = view.bounds.width, h = view.bounds.height
		guard keyboard > 0, CParsec.hostWidth > 0, CParsec.hostHeight > 0 else { return nil }
		let picture = min(h, w * CGFloat(CParsec.hostHeight / CParsec.hostWidth))
		guard picture <= h - keyboard else { return nil }
		return keyboard - (h - picture) / 2
	}

	func updatePanHandle() {
		setPanHandleVisible(keyboardCoversPicture && SettingsHandler.cursorMode == .direct)
	}

	func setPanHandleVisible(_ visible: Bool) {
		guard let handle = panHandle else { return }
		handle.isHidden = !visible
		setPanHandleAxes()
		layoutKeyBar()
	}

	func setPanHandleAxes() {
		guard let handle = panHandle, !handle.isHidden else { return }
		let zoomed = scrollView.zoomScale > 1.01
		let label = zoomed ? "Move screen in any direction" : "Move screen up or down"
		guard handle.accessibilityLabel != label else { return }
		handle.image = UIImage(systemName: zoomed ? "arrow.up.and.down.and.arrow.left.and.right" : "arrow.up.and.down")
		handle.accessibilityLabel = label
	}

	func layoutKeyBar() {
		guard let handle = panHandle, let keys = keyScrollView, let bar = keys.superview else { return }
		let inset = bar.safeAreaInsets
		handle.frame.origin.x = 4 + inset.left
		let left = (handle.isHidden ? 8 : 48) + inset.left
		keys.frame = CGRect(x: left, y: 0, width: bar.bounds.width - 72 - left - inset.right, height: 44)
		keyBarDone?.frame.origin.x = bar.bounds.width - 70 - inset.right
	}

	@objc func handlePanHandle(_ gesture: UIPanGestureRecognizer) {
		if gesture.state == .began {
			panStartOffset = scrollView.contentOffset
		}
		let t = gesture.translation(in: view)
		let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
		let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
		let x = min(max(0, panStartOffset.x - t.x), maxX)
		let y = min(max(-scrollView.contentInset.top, panStartOffset.y - t.y), maxY)
		scrollView.setContentOffset(CGPoint(x: x, y: y), animated: false)
		positionCursorOverlay()
	}

	@objc func handlePanHandleDoubleTap(_ gesture: UITapGestureRecognizer) {
		let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
		let y: CGFloat = scrollView.contentOffset.y < maxY / 2 ? maxY : 0
		scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: true)
	}

	@objc func keyboardWillHide(notification: NSNotification) {
		let shownHeight = keyboardHeight
		keyboardHeight = 0.0
        keyboardVisible = false
		setPanHandleVisible(false)
		if pinnedToKeyboard {
			pinnedToKeyboard = false
			scrollView.contentInset = .zero
			scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: 0), animated: true)
			onKeyboardVisibilityChanged?(false)
			return
		}

        // Restore inset
        scrollView.contentInset.bottom = 0

        // Transform cleanup (just in case)
        view.transform = .identity

        // Automatic scroll down in landscape mode (reverse of show)
        if view.bounds.width > view.bounds.height {
             // We subtract, but clamp to 0 (or valid range)
			let newOffsetY = max(0, scrollView.contentOffset.y - shownHeight)
             // Or maybe just clamp to valid range without forcing a subtract?
             // User said "bajar la altura", implying a reverse scroll.
             scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: newOffsetY), animated: true)
        }
		onKeyboardVisibilityChanged?(false)
	}

}

extension ParsecViewController: UIGestureRecognizerDelegate {

	func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
		return true
	}

	// the delay stops a direct mode swipe from clicking at the edge first
	private func addMenuEdgeSwipe(_ edge: UIRectEdge) -> UIScreenEdgePanGestureRecognizer {
		let edgeSwipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleMenuEdgeSwipe(_:)))
		edgeSwipe.edges = edge
		edgeSwipe.maximumNumberOfTouches = 1
		edgeSwipe.allowedTouchTypes = [0]
		edgeSwipe.delaysTouchesBegan = true
		edgeSwipe.isEnabled = false
		view.addGestureRecognizer(edgeSwipe)
		return edgeSwipe
	}

	// left brings back a hidden menu button, slide over owns the right edge
	func updateMenuEdgeSwipe(menuHidden: Bool) {
		menuEdgeSwipe?.isEnabled = menuHidden || SettingsHandler.menuSwipeEdge == .left
		menuEdgeSwipeRight?.isEnabled = SettingsHandler.menuSwipeEdge == .right
	}

	// switching it off mid swipe would hand the held touch to the stream
	@objc private func handleMenuEdgeSwipe(_ gestureRecognizer: UIScreenEdgePanGestureRecognizer) {
		switch gestureRecognizer.state {
		case .began:
			flushAllTouches()
			onMenuEdgeSwipe?()
		case .ended, .cancelled, .failed:
			updateMenuEdgeSwipe(menuHidden: false)
		default:
			break
		}
	}

	@objc func handlePinchGesture(_ gestureRecognizer: UIPinchGestureRecognizer) {
		// Pinch is handled by UIScrollView
	}

	// MARK: - Manual touch handling (ParsecTouchInputDelegate)
	// touchOverlay delivers raw touches here. One finger drives the mouse cursor; two fingers are
	// classified once per gesture into either pinch-zoom or host scroll-wheel (never both), so the
	// gestures never fight. No UIScrollView gesture recognizer is in the loop.

	func parsecTouchesUpdated(_ touches: Set<UITouch>, moved: Bool) {
		let oldCount = activeTouches.count
		// Rebuild from the event each time (keeping order) so a cancelled touch can't leave a stale one.
		var ordered = activeTouches.filter { touches.contains($0) }
		for t in touches where !ordered.contains(t) {
			ordered.append(t)
			touchOrigins[t] = t.location(in: view)
		}
		// Sweep a ghost (an OS-dropped lift lingering as .stationary) only while another finger actively
		// moves - a resting or just-tapped finger is never swept, so taps and held fingers stay safe.
		var sweptGhost = false
		if ordered.count >= 2 && !clickHoldActive,
		   let newest = ordered.max(by: { $0.timestamp < $1.timestamp }) {
			let origin = touchOrigins[newest] ?? newest.location(in: view)
			let here = newest.location(in: view)
			if hypot(here.x - origin.x, here.y - origin.y) > staleMoveSlop {
				let fresh = ordered.filter { newest.timestamp - $0.timestamp < staleTouchThreshold }
				if fresh.count < ordered.count { ordered = fresh; sweptGhost = true }
			}
		}
		activeTouches = ordered
		touchOrigins = touchOrigins.filter { activeTouches.contains($0.key) }
		if sweptGhost && activeTouches.count == 1 {
			// Recover the surviving finger as a live cursor instead of inert two-finger residual.
			stopMomentum()
			twoFingerResidual = false
			twoFingerMode = .undecided
			startCursor()
		} else if activeTouches.count != oldCount {
			handleTouchCountChange(old: oldCount, new: activeTouches.count)
		}
		if moved { handleActiveTouchesMoved() }
	}

	private func handleTouchCountChange(old: Int, new: Int) {
		edgeScrollActive = false
		if new > old { stopMomentum() }   // any new finger cancels an in-progress glide
		if new == 0 {
			let flingCursor = (old == 1) && isDragging && !twoFingerResidual && !clickHoldActive && !suppressSingleFingerTap
			let flingScroll = (old >= 2) && (twoFingerMode == .scroll)
			releaseClickHoldIfNeeded()   // defensive: the left button must never stay stuck down
			endCursorIfNeeded()
			isDragging = false
			twoFingerResidual = false
			twoFingerMode = .undecided
			if flingCursor { startCursorMomentum() }
			if flingScroll { startScrollMomentum() }
		} else if new == 1 {
			if old >= 2 {
				// Leftover finger after a two-finger gesture: stay inert until full lift so it
				// doesn't jump the cursor.
				if twoFingerMode == .scroll { startScrollMomentum() }
				twoFingerResidual = true
				twoFingerMode = .undecided
			} else if old == 0 {
				startCursor()
			}
		} else if new >= 2 {
			lastTapTime = nil
			tapDragCandidate = false
			suppressSingleFingerTap = true
			releaseClickHoldIfNeeded()   // can't keep the button held during a two-finger gesture
			if isDragging { endCursorIfNeeded(); isDragging = false }
			beginTwoFinger()
		}
	}

	private func beginClickHold() {
		guard !clickHoldActive else { return }
		stopMomentum()
		suppressSingleFingerTap = true
		lastTapTime = nil
		clickHoldActive = true
		CParsec.sendMouseClickMessage(ParsecMouseButton.init(rawValue: 1), true)
	}

	private func releaseClickHoldIfNeeded() {
		tapDragCandidate = false
		tapDragActive = false
		if clickHoldActive {
			CParsec.sendMouseClickMessage(ParsecMouseButton.init(rawValue: 1), false)
			clickHoldActive = false
		}
	}

	@objc private func appWillResignActive() { flushAllTouches() }

	// Drop all touch state and release any held button so nothing sticks when backgrounded.
	private func flushAllTouches() {
		stopMomentum()
		releaseClickHoldIfNeeded()
		endCursorIfNeeded()
		isDragging = false
		twoFingerResidual = false
		twoFingerMode = .undecided
		activeTouches = []
		touchOrigins = [:]
		lastTapTime = nil
		suppressSingleFingerTap = true
	}

	func parsecTouchesCancelled() { flushAllTouches() }

	private func startCursor() {
		isDragging = true
		twoFingerResidual = false
		cursorDidMoveThisTouch = false
		singleTouchStartScreen = activeTouches.first?.location(in: view) ?? .zero
		suppressSingleFingerTap = false
		// Only a real preceding click arms the second touch. A second stationary tap
		// still clicks normally; movement turns it into a held-button drag.
		tapDragCandidate = SettingsHandler.tapToDrag && (SettingsHandler.cursorMode == .touchpad || isOnExternalDisplay) && lastTapTime.map {
			CACurrentMediaTime() - $0 <= tapDragInterval
				&& hypot(singleTouchStartScreen.x - lastTapScreen.x,
						 singleTouchStartScreen.y - lastTapScreen.y) <= tapDragRadius
		} == true
		lastTapTime = nil
		if SettingsHandler.cursorMode == .direct {
			if let t = activeTouches.first {
				cursorContentPos = clampToContent(clientPoint(t.location(in: view)))
				CParsec.sendMousePosition(Int32(cursorContentPos.x), Int32(cursorContentPos.y))
				positionCursorOverlay()
			}
			CParsec.sendMouseClickMessage(ParsecMouseButton.init(rawValue: 1), true)
		}
	}

	private func endCursorIfNeeded() {
		if isDragging && SettingsHandler.cursorMode == .direct {
			CParsec.sendMouseClickMessage(ParsecMouseButton.init(rawValue: 1), false)
		}
	}

	private func beginTwoFinger() {
		twoFingerMode = .undecided
		twoFingerDidMove = false
		accumulatedScrollY = 0.0
		let d = twoFingerDistanceAndMidpoint()
		startPinchDistance = d.distance
		lastPinchDistance = d.distance
		startTwoFingerMidpoint = d.midpoint
		lastTwoFingerMidpoint = d.midpoint
	}

	private func twoFingerDistanceAndMidpoint() -> (distance: CGFloat, midpoint: CGPoint) {
		let pts = activeTouches.prefix(2).map { $0.location(in: view) }
		guard pts.count == 2 else { return (0, pts.first ?? .zero) }
		let dx = pts[1].x - pts[0].x
		let dy = pts[1].y - pts[0].y
		let mid = CGPoint(x: (pts[0].x + pts[1].x) / 2, y: (pts[0].y + pts[1].y) / 2)
		return (hypot(dx, dy), mid)
	}

	private func handleActiveTouchesMoved() {
		if (isDragging || clickHoldActive), !twoFingerResidual, activeTouches.count == 1, let t = activeTouches.first {
			moveCursor(with: t)
		} else if activeTouches.count >= 2 {
			handleTwoFinger()
		}
	}

	private func moveCursor(with t: UITouch) {
		let zoom = scrollView.zoomScale
		let loc = t.location(in: view)
		let prev = t.previousLocation(in: view)
		if hypot(loc.x - singleTouchStartScreen.x, loc.y - singleTouchStartScreen.y) > tapMoveSlop {
			cursorDidMoveThisTouch = true
			if tapDragCandidate && SettingsHandler.cursorMode == .touchpad {
				tapDragCandidate = false
				tapDragActive = true
				beginClickHold() // button-down must precede the first drag movement
			}
		}

		if isOnExternalDisplay {
			// The picture is on the TV, so the phone is a trackpad: send finger deltas.
			// An absolute position would be wrong here, because the phone and the TV
			// have different sizes and the host cursor is not drawn on the phone.
			if tapDragCandidate && SettingsHandler.tapToDrag {
				tapDragCandidate = false
				tapDragActive = true
				beginClickHold()   // tap, then drag = hold the left button and move
			}
			let s = CGFloat(mouseSensitivity)
			let dx = Int32(((loc.x - prev.x) * s).rounded())
			let dy = Int32(((loc.y - prev.y) * s).rounded())
			if dx != 0 || dy != 0 {
				CParsec.sendMouseDelta(dx, dy)
			}
			return
		}

		if CParsec.mouseInfo.mousePositionRelative {
			// Host has captured the pointer (e.g. a game): send true relative motion instead.
			let s = CGFloat(mouseSensitivity) / zoom
			CParsec.sendMouseDelta(Int32((loc.x - prev.x) * s), Int32((loc.y - prev.y) * s))
			return
		}

		if SettingsHandler.cursorMode == .direct {
			cursorContentPos = clampToContent(clientPoint(loc))
		} else {
			// Relative finger movement, predicted locally; sensitivity scales down with zoom so the
			// cursor tracks the visible finger.
			let s = CGFloat(mouseSensitivity) / zoom
			let dcx = (loc.x - prev.x) * s
			let dcy = (loc.y - prev.y) * s
			cursorContentPos = clampToContent(CGPoint(x: cursorContentPos.x + dcx, y: cursorContentPos.y + dcy))
			// Smoothed velocity so a quick flick keeps gliding after the finger lifts.
			let now = CACurrentMediaTime()
			let dt = CGFloat(now - lastCursorMoveTime)
			if dt > 0.0005 && dt < 0.1 {
				cursorVelocity = CGPoint(x: cursorVelocity.x * 0.4 + (dcx / dt) * 0.6,
										 y: cursorVelocity.y * 0.4 + (dcy / dt) * 0.6)
			}
			lastCursorMoveTime = now
		}
		// Command the host to the ABSOLUTE predicted position (not a delta) so the host cursor can't
		// crawl behind network round-trips - clicks always land where the cursor is drawn.
		CParsec.sendMousePosition(Int32(cursorContentPos.x), Int32(cursorContentPos.y))
		if SettingsHandler.cursorMode == .direct {
			edgeScrollPoint = loc
			if cursorDidMoveThisTouch && edgeScrollVelocity(at: loc) != .zero {
				if !edgeScrollActive { edgeScrollLastTick = 0 }
				edgeScrollActive = true
				ensureMomentumLink()
			}
		} else {
			centerViewportOnCursorPos()
			positionCursorOverlay()
			keepCursorAboveKeyboard()
		}
		positionCursorOverlay()
	}

	private func handleTwoFinger() {
		let d = twoFingerDistanceAndMidpoint()
		if twoFingerMode == .undecided {
			let distDelta = abs(d.distance - startPinchDistance)
			let midDelta = hypot(d.midpoint.x - startTwoFingerMidpoint.x, d.midpoint.y - startTwoFingerMidpoint.y)
			let deadZone: CGFloat = 12.0
			if distDelta > deadZone || midDelta > deadZone {
				// Zoom belongs to the phone picture; with the picture on the TV, pinch scrolls.
				twoFingerMode = (distDelta > midDelta && zoomEnabled && externalDisplaySize == nil) ? .zoom : .scroll
				twoFingerDidMove = true
			}
		}
		switch twoFingerMode {
		case .zoom:
			if lastPinchDistance > 0 {
				applyZoom(to: scrollView.zoomScale * (d.distance / lastPinchDistance), anchorInView: d.midpoint)
			}
		case .scroll:
			let deltaY = Float(d.midpoint.y - lastTwoFingerMidpoint.y)
			let direction: Float = SettingsHandler.reverseScrollDirection ? -1.0 : 1.0
			let contribution = deltaY * scrollWheelSpeed * direction
			accumulatedScrollY += contribution
			let intScrollY = Int32(accumulatedScrollY)
			if intScrollY != 0 {
				CParsec.sendWheelMsg(x: 0, y: intScrollY)
				accumulatedScrollY -= Float(intScrollY)
			}
			// Track scroll velocity for a little post-flick momentum.
			let snow = CACurrentMediaTime()
			let sdt = Float(snow - lastScrollMoveTime)
			if sdt > 0.0005 && sdt < 0.1 {
				scrollVelocity = scrollVelocity * 0.4 + (contribution / sdt) * 0.6
			}
			lastScrollMoveTime = snow
		case .undecided:
			break
		}
		lastPinchDistance = d.distance
		lastTwoFingerMidpoint = d.midpoint
	}

	private func startCursorMomentum() {
		guard !clickHoldActive, SettingsHandler.cursorMomentum, SettingsHandler.cursorMode == .touchpad, !CParsec.mouseInfo.mousePositionRelative, !isOnExternalDisplay else { return }
		guard CACurrentMediaTime() - lastCursorMoveTime < 0.06 else { return }   // finger was still moving at release
		guard hypot(cursorVelocity.x, cursorVelocity.y) > flingMinSpeed else { return }
		// Less glide when zoomed out: at 1x the cursor crosses the screen instead of panning the view.
		let glideScale = min(1.0, 0.3 + 0.7 * (scrollView.zoomScale - 1.0))
		cursorVelocity.x *= glideScale
		cursorVelocity.y *= glideScale
		cursorMomentumActive = true
		ensureMomentumLink()
	}

	private func startScrollMomentum() {
		guard CACurrentMediaTime() - lastScrollMoveTime < 0.06 else { return }
		guard abs(scrollVelocity) > scrollStartSpeed else { return }
		scrollMomentumActive = true
		ensureMomentumLink()
	}

	private func ensureMomentumLink() {
		if momentumLink == nil {
			let link = CADisplayLink(target: self, selector: #selector(momentumTick(_:)))
			link.add(to: .main, forMode: .common)
			momentumLink = link
		}
	}

	func stopMomentum() {
		cursorMomentumActive = false
		scrollMomentumActive = false
		edgeScrollActive = false
		cursorVelocity = .zero
		scrollVelocity = 0
		momentumLink?.invalidate()
		momentumLink = nil
	}

	@objc func momentumTick(_ link: CADisplayLink) {
		let dt = CGFloat(link.targetTimestamp - link.timestamp)
		if dt <= 0 { return }
		var stillActive = false

		// Stop an existing cursor glide too if the setting changes mid-flight.
		if !SettingsHandler.cursorMomentum || clickHoldActive {
			cursorMomentumActive = false
			cursorVelocity = .zero
		}
		if cursorMomentumActive {
			let decay = CGFloat(pow(cursorDecayPerSec, Double(dt)))
			cursorVelocity.x *= decay
			cursorVelocity.y *= decay
			let before = cursorContentPos
			cursorContentPos = clampToContent(CGPoint(x: cursorContentPos.x + cursorVelocity.x * dt,
													  y: cursorContentPos.y + cursorVelocity.y * dt))
			if !CParsec.mouseInfo.mousePositionRelative {
				CParsec.sendMousePosition(Int32(cursorContentPos.x), Int32(cursorContentPos.y))
			}
			centerViewportOnCursorPos()
			positionCursorOverlay()
			let stalled = abs(cursorContentPos.x - before.x) < 0.05 && abs(cursorContentPos.y - before.y) < 0.05
			if hypot(cursorVelocity.x, cursorVelocity.y) < cursorStopSpeed || stalled {
				cursorMomentumActive = false
			} else {
				stillActive = true
			}
		}

		if scrollMomentumActive {
			scrollVelocity *= Float(pow(scrollDecayPerSec, Double(dt)))
			accumulatedScrollY += scrollVelocity * Float(dt)
			let i = Int32(accumulatedScrollY)
			if i != 0 {
				CParsec.sendWheelMsg(x: 0, y: i)
				accumulatedScrollY -= Float(i)
			}
			if abs(scrollVelocity) < scrollStopSpeed {
				scrollMomentumActive = false
			} else {
				stillActive = true
			}
		}

		if edgeScrollActive {
			let elapsed = edgeScrollLastTick > 0 ? min(CGFloat(link.timestamp - edgeScrollLastTick), 0.1) : dt
			edgeScrollLastTick = link.timestamp
			if stepEdgeScroll(elapsed) {
				stillActive = true
			} else {
				edgeScrollActive = false
			}
		}

		if !stillActive { stopMomentum() }
	}

	// Manually zoom the scroll view around a screen-space anchor (the pinch midpoint), keeping the
	// content point under the anchor fixed. Replaces the scroll view's own pinch recognizer.
	private func applyZoom(to targetScale: CGFloat, anchorInView anchor: CGPoint) {
		let oldZoom = scrollView.zoomScale
		let newZoom = min(max(targetScale, scrollView.minimumZoomScale), scrollView.maximumZoomScale)
		guard abs(newZoom - oldZoom) > 0.0001 else { return }
		let off = scrollView.contentOffset
		let contentX = (anchor.x + off.x) / oldZoom
		let contentY = (anchor.y + off.y) / oldZoom
		scrollView.zoomScale = newZoom
		setPanHandleAxes()
		if pinnedToKeyboard {
			pinnedToKeyboard = false
			scrollView.contentInset.top = 0
			updatePanHandle()
		}
		var newOff = CGPoint(x: contentX * newZoom - anchor.x, y: contentY * newZoom - anchor.y)
		let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
		let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
		newOff.x = min(max(0, newOff.x), maxX)
		newOff.y = min(max(0, newOff.y), maxY)
		scrollView.setContentOffset(newOff, animated: false)
		// Park the cursor at the viewport centre after zooming so a later drag doesn't snap the view.
		let bottomInset = keyboardVisible ? keyboardHeight : 0.0
		let centerX = (scrollView.bounds.width / 2 + scrollView.contentOffset.x) / newZoom
		let centerY = ((scrollView.bounds.height - bottomInset) / 2 + scrollView.contentOffset.y) / newZoom
		cursorContentPos = clampToContent(CGPoint(x: centerX, y: centerY))
		if !CParsec.mouseInfo.mousePositionRelative {
			CParsec.sendMousePosition(Int32(cursorContentPos.x), Int32(cursorContentPos.y))
		}
		positionCursorOverlay()
	}

	@objc private func pointerLockMayChange() {
		DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.checkPointerLock() }
	}

	private func checkPointerLock() {
		guard !pointerHintShown, UIDevice.current.userInterfaceIdiom == .pad, GCMouse.current != nil,
			  let scene = view.window?.windowScene, scene.activationState == .foregroundActive,
			  view.window?.rootViewController?.presentedViewController == nil,
			  scene.pointerLockState?.isLocked != true else { return }
		pointerHintShown = true
		appNote("[input] mouse connected, pointer not locked")
		onPointerNotCaptured?()
	}

	private var streamPointSize: CGSize { externalDisplaySize ?? view.bounds.size }

	private func clampToContent(_ p: CGPoint) -> CGPoint {
		let size = streamPointSize
		return CGPoint(x: min(max(0, p.x), size.width), y: min(max(0, p.y), size.height))
	}

	// Maps a touch on the phone to the stream's coordinate space. While the TV has the
	// picture the phone's whole surface stands in for it, letterboxed to the TV's aspect.
	private func clientPoint(_ point: CGPoint) -> CGPoint {
		guard let target = externalDisplaySize else { return contentView.convert(point, from: view) }
		let screen = view.bounds.size
		guard target.width > 0, target.height > 0, screen.width > 0, screen.height > 0 else { return point }
		let scale = min(screen.width / target.width, screen.height / target.height)
		guard scale > 0 else { return point }
		let insetX = (screen.width - target.width * scale) / 2
		let insetY = (screen.height - target.height * scale) / 2
		return CGPoint(x: (point.x - insetX) / scale, y: (point.y - insetY) / scale)
	}

	// Places the cursor overlay at the cursor's content position projected into screen space,
	// drawn at full Cursor Scale (no zoom division) so it stays crisp and constant-sized.
	func positionCursorOverlay() {
		guard externalDisplaySize == nil else {
			u?.isHidden = true
			return
		}
		guard let u = u else { return }
		let zoom = scrollView.zoomScale
		let off = scrollView.contentOffset
		let screenX = cursorContentPos.x * zoom - off.x
		let screenY = cursorContentPos.y * zoom - off.y
		let cs = CGFloat(SettingsHandler.cursorScale)
		let hotX = CGFloat(CParsec.mouseInfo.cursorHotX) * cs
		let hotY = CGFloat(CParsec.mouseInfo.cursorHotY) * cs
		let w = CGFloat(CParsec.mouseInfo.cursorWidth) * cs
		let h = CGFloat(CParsec.mouseInfo.cursorHeight) * cs
		u.frame = CGRect(x: screenX - hotX, y: screenY - hotY, width: w, height: h)
	}

	// MARK: - External display (AirPlay / TV)

	/// True while the stream picture is hosted by an external display instead of this phone.
	var isOnExternalDisplay: Bool {
		guard isViewLoaded, let host = glkView?.renderView.superview else { return false }
		return host !== contentView
	}

	/// Size of the TV picture in its own points; nil when the picture is on the phone.
	var externalDisplaySize: CGSize? {
		guard isOnExternalDisplay, let host = glkView.renderView.superview else { return nil }
		return host.bounds.size
	}

	/// Size and density the stream is drawn at, used for the requested client resolution.
	var streamGeometry: (width: CGFloat, height: CGFloat, scale: CGFloat) {
		if let size = externalDisplaySize {
			return (size.width, size.height, max(1, glkView.renderView.contentScaleFactor))
		}
		return (view.bounds.width, view.bounds.height, displayScale)
	}

	/// Hands the picture to the TV; the phone keeps the touch, keyboard and menu controls.
	func showOnExternalDisplay(in host: UIView, size: CGSize, scale: CGFloat) {
		guard isViewLoaded, let renderView = glkView?.renderView else { return }
		guard size.width > 0, size.height > 0 else { return }
		if renderView.superview === host {
			applyExternalFrame(size: size, scale: scale)
			return
		}
		flushAllTouches()
		scrollView.setZoomScale(1, animated: false)
		scrollView.contentOffset = .zero
		renderView.removeFromSuperview()
		renderView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
		renderView.contentScaleFactor = max(1, scale)
		renderView.frame = CGRect(origin: .zero, size: size)
		host.addSubview(renderView)
		applyExternalFrame(size: size, scale: scale)
		u?.isHidden = true
		showExternalPlaceholder()
		// A controller that was already on when the TV took the picture must send to this session too.
		gamePadController?.rescan()
		appNote("[airplay] picture on external display \(Int(size.width))x\(Int(size.height))")
	}

	/// Brings the picture back to the phone's stream view.
	func showOnDevice() {
		guard isViewLoaded, let renderView = glkView?.renderView, let contentView = contentView else { return }
		guard renderView.superview !== contentView else {
			hideExternalPlaceholder()
			return
		}
		renderView.removeFromSuperview()
		renderView.autoresizingMask = []
		renderView.contentScaleFactor = displayScale
		let size = view.bounds.size
		renderView.frame = CGRect(origin: .zero, size: size)
		contentView.addSubview(renderView)
		glkView.updateSize(width: size.width, height: size.height)
		CParsec.setFrame(size.width, size.height, displayScale)
		hideExternalPlaceholder()
		updateRenderScale()
		positionCursorOverlay()
		appNote("[airplay] picture back on the phone")
	}

	private func applyExternalFrame(size: CGSize, scale: CGFloat) {
		glkView.updateSize(width: size.width, height: size.height)
		CParsec.setFrame(size.width, size.height, max(1, scale))
	}

	/// Press and release a mouse button where the host cursor is now. Used by the phone
	/// trackpad, which moves the cursor with deltas and never sends a position for a click.
	private func clickAtHostCursor(_ button: ParsecMouseButton) {
		CParsec.sendMouseClickMessage(button, true)
		DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
			CParsec.sendMouseClickMessage(button, false)
		}
	}

	@objc private func toggleKeyboardFromTVBar() {
		setKeyboardVisible(!keyboardVisible)
	}

	private func showExternalPlaceholder() {
		let box: UIView
		if let existing = externalPlaceholder {
			box = existing
		} else {
			let container = UIView()
			container.backgroundColor = .clear
			container.isUserInteractionEnabled = false
			container.autoresizingMask = [.flexibleWidth, .flexibleHeight]

			let icon = UIImageView(image: UIImage(systemName: "airplayvideo"))
			icon.tintColor = .white
			icon.contentMode = .scaleAspectFit
			icon.translatesAutoresizingMaskIntoConstraints = false
			icon.heightAnchor.constraint(equalToConstant: 44).isActive = true

			let title = UILabel()
			title.text = "Playing on the TV"
			title.textColor = .white
			title.font = .systemFont(ofSize: 17, weight: .semibold)
			title.textAlignment = .center

			let subtitle = UILabel()
			subtitle.text = "The computer screen is on the TV. This phone is a trackpad: drag to move, tap to click."
			subtitle.textColor = UIColor.white.withAlphaComponent(0.6)
			subtitle.font = .systemFont(ofSize: 13)
			subtitle.textAlignment = .center
			subtitle.numberOfLines = 0

			let stack = UIStackView(arrangedSubviews: [icon, title, subtitle])
			stack.axis = .vertical
			stack.spacing = 10
			stack.alignment = .center
			stack.translatesAutoresizingMaskIntoConstraints = false
			container.addSubview(stack)
			NSLayoutConstraint.activate([
				stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
				stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
				stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 32),
				stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -32),
			])
			externalPlaceholder = container
			box = container
		}
		box.frame = view.bounds
		if box.superview == nil {
			view.insertSubview(box, at: 0)
		}
		box.isHidden = false
		showExternalControls()
	}

	private func hideExternalPlaceholder() {
		externalPlaceholder?.isHidden = true
		externalControls?.removeFromSuperview()
	}

	/// Trackpad bar on the phone: a hint line and the button that opens the keyboard.
	private func showExternalControls() {
		let bar = externalControls ?? makeExternalControls()
		externalControls = bar
		let width = min(max(280, view.bounds.width - 32), 420)
		let height: CGFloat = 104
		let bottomInset = view.safeAreaInsets.bottom
		bar.frame = CGRect(x: (view.bounds.width - width) / 2,
						   y: view.bounds.height - height - 20 - bottomInset,
						   width: width,
						   height: height)
		bar.autoresizingMask = [.flexibleTopMargin, .flexibleLeftMargin, .flexibleRightMargin]
		if bar.superview == nil {
			view.addSubview(bar)   // above touchOverlay, so its buttons take their own taps
		}
		bar.isHidden = false
	}

	private func makeExternalControls() -> UIView {
		let bar = UIView()
		bar.backgroundColor = UIColor(white: 0.08, alpha: 0.94)
		bar.layer.cornerRadius = 18
		bar.layer.shadowColor = UIColor.black.cgColor
		bar.layer.shadowOpacity = 0.4
		bar.layer.shadowRadius = 12
		bar.layer.shadowOffset = CGSize(width: 0, height: 4)

		let hint = UILabel()
		hint.text = "Drag to move  ·  tap to click  ·  two fingers to scroll"
		hint.textColor = UIColor.white.withAlphaComponent(0.75)
		hint.font = .systemFont(ofSize: 12)
		hint.textAlignment = .center
		hint.numberOfLines = 2

		let keyboard = UIButton(type: .system)
		keyboard.setTitle("Keyboard", for: .normal)
		keyboard.setImage(UIImage(systemName: "keyboard"), for: .normal)
		keyboard.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
		keyboard.tintColor = .white
		keyboard.setTitleColor(.white, for: .normal)
		keyboard.backgroundColor = UIColor.white.withAlphaComponent(0.16)
		keyboard.layer.cornerRadius = 12
		keyboard.addTarget(self, action: #selector(toggleKeyboardFromTVBar), for: .touchUpInside)

		let stack = UIStackView(arrangedSubviews: [hint, keyboard])
		stack.axis = .vertical
		stack.spacing = 10
		stack.alignment = .fill
		stack.translatesAutoresizingMaskIntoConstraints = false
		bar.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
			stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -14),
			stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 14),
			stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -14),
			keyboard.heightAnchor.constraint(equalToConstant: 40),
		])
		return bar
	}

	@objc func handleSingleFingerTap(_ gestureRecognizer: UITapGestureRecognizer) {
		// Only click if the finger stayed put; a moved finger was a cursor nudge, not a tap.
		if cursorDidMoveThisTouch || suppressSingleFingerTap || clickHoldActive { return }
		if isOnExternalDisplay {
			// Trackpad tap: click where the host cursor already is, do not move it first.
			guard UIApplication.shared.applicationState == .active,
				  ParsecBackgroundManager.shared.hasActiveConnection else { return }
			clickAtHostCursor(MOUSE_L)
			lastTapTime = CACurrentMediaTime()
			lastTapScreen = gestureRecognizer.location(in: view)
			return
		}
		if SettingsHandler.cursorMode == .direct { return }
		let location = gestureRecognizer.location(in: gestureRecognizer.view)
		let adjustedLocation = clientPoint(location)
		touchController.onTap(typeOfTap: 1, location: adjustedLocation)
		lastTapTime = CACurrentMediaTime()
		lastTapScreen = gestureRecognizer.location(in: view)
	}

	@objc func handleTwoFingerTap(_ gestureRecognizer: UITapGestureRecognizer) {
		// A two-finger TAP is a right click; if the fingers moved (pinch/scroll) it wasn't a tap.
		if twoFingerDidMove { return }
		// dont leak a right-click to the host while backgrounding (app switch) or after a disconnect
		guard UIApplication.shared.applicationState == .active,
			  ParsecBackgroundManager.shared.hasActiveConnection else { return }

		if isOnExternalDisplay {
			// Trackpad two-finger tap: right click at the host cursor.
			clickAtHostCursor(MOUSE_R)
			return
		}

		let location: CGPoint
		switch SettingsHandler.rightClickPosition {
		case .firstFinger:
			location = gestureRecognizer.location(ofTouch: 0, in: gestureRecognizer.view)
			case .secondFinger:
			location = gestureRecognizer.location(ofTouch: 1, in: gestureRecognizer.view)
		default:
			location = gestureRecognizer.location(in: gestureRecognizer.view)
		}

		let adjustedLocation = clientPoint(location)
		touchController.onTap(typeOfTap: 3, location: adjustedLocation)
	}

	@objc func handleThreeFinderTap(_ gestureRecognizer: UITapGestureRecognizer) {
		setKeyboardVisible(!keyboardVisible)
	}

	@objc func handleLongPress(_ gestureRecognizer: UIGestureRecognizer) {
		guard SettingsHandler.cursorMode == .touchpad || isOnExternalDisplay else { return }
		switch gestureRecognizer.state {
		case .began:
			// Click-and-hold (file drag): hold the left button; the overlay keeps moving the cursor.
			guard activeTouches.count == 1, !twoFingerResidual else { return }
			beginClickHold()
		case .ended, .cancelled, .failed:
			// A long-press recognizer can fail when a quick tap-drag moves beyond
			// its slop. Only the raw touch lift/cancel owns that drag's release.
			if !tapDragActive && clickHoldActive { releaseClickHoldIfNeeded() }
		default:
			break
		}
	}

    // UIScrollViewDelegate
	func viewForZooming(in scrollView: UIScrollView) -> UIView? {
		return contentView
	}

	func scrollViewDidScroll(_ scrollView: UIScrollView) {
		positionCursorOverlay()
	}

	func scrollViewDidZoom(_ scrollView: UIScrollView) {
		// Centering is handled on cursor movement (updateImage) and at the end of a pinch.
	}

	func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
		centerViewportOnCursorPos()
	}

	func keepCursorAboveKeyboard() {
		guard scrollView.zoomScale <= 1.0, keyboardVisible, scrollView.contentInset.bottom > 0, !pinnedToKeyboard,
			  SettingsHandler.cursorMode != .direct, let cursor = u, !cursor.isHidden else { return }
		let visibleBottom = view.bounds.height - keyboardHeight
		let margin = min(50, max(0, (visibleBottom - cursor.frame.height) / 2 - 1))
		let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
		var target = scrollView.contentOffset.y
		if cursor.frame.maxY > visibleBottom - margin {
			target += cursor.frame.maxY - (visibleBottom - margin)
		} else if cursor.frame.minY < margin {
			target -= margin - cursor.frame.minY
		}
		target = min(max(0, target), maxOffsetY)
		guard target != scrollView.contentOffset.y else { return }
		scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: target), animated: false)
		positionCursorOverlay()
	}

	// Slides the viewport so the host cursor stays centered on screen while zoomed in,
	// clamped so the cursor can still reach the true edges of the host screen.
	func centerViewportOnCursorPos() {
		guard scrollView.zoomScale > 1.0 else { return }
		let zoom = scrollView.zoomScale
		let bottomInset = keyboardVisible ? keyboardHeight : 0.0
		let visibleWidth = view.bounds.width
		let visibleHeight = view.bounds.height - bottomInset
		let cursorX = cursorContentPos.x * zoom
		let cursorY = cursorContentPos.y * zoom
		var targetX = cursorX - visibleWidth / 2
		var targetY = cursorY - visibleHeight / 2
		let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
		let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + bottomInset)
		targetX = min(max(0, targetX), maxX)
		targetY = min(max(0, targetY), maxY)
		scrollView.setContentOffset(CGPoint(x: targetX, y: targetY), animated: false)
	}

	private func edgeScrollVelocity(at p: CGPoint) -> CGPoint {
		guard scrollView.zoomScale > 1.0 else { return .zero }
		let visibleHeight = view.bounds.height - (keyboardVisible ? keyboardHeight : 0.0)
		func axis(_ v: CGFloat, _ length: CGFloat) -> CGFloat {
			if v < edgeScrollMargin {
				return -min(1, (edgeScrollMargin - v) / edgeScrollMargin) * edgeScrollMaxSpeed
			}
			if v > length - edgeScrollMargin {
				return min(1, (v - (length - edgeScrollMargin)) / edgeScrollMargin) * edgeScrollMaxSpeed
			}
			return 0
		}
		return CGPoint(x: axis(p.x, view.bounds.width), y: axis(p.y, visibleHeight))
	}

	private func stepEdgeScroll(_ dt: CGFloat) -> Bool {
		let v = edgeScrollVelocity(at: edgeScrollPoint)
		guard v != .zero, !CParsec.mouseInfo.mousePositionRelative else { return false }
		let bottomInset = keyboardVisible ? keyboardHeight : 0.0
		let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
		let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + bottomInset)
		let off = scrollView.contentOffset
		let next = CGPoint(x: min(max(0, off.x + v.x * dt), maxX), y: min(max(0, off.y + v.y * dt), maxY))
		guard next != off else { return false }
		scrollView.setContentOffset(next, animated: false)
		cursorContentPos = clampToContent(contentView.convert(edgeScrollPoint, from: view))
		CParsec.sendMousePosition(Int32(cursorContentPos.x), Int32(cursorContentPos.y))
		positionCursorOverlay()
		return true
	}

	func setZoomEnabled(_ enabled: Bool) {
		// Pinch is driven manually in touchOverlay; just gate it with this flag.
		zoomEnabled = enabled
		guard !enabled, scrollView.zoomScale > 1.0 else { return }
		UIView.animate(withDuration: 0.25, animations: {
			self.scrollView.zoomScale = 1.0
			self.scrollView.contentOffset = .zero
		}, completion: { _ in
			self.positionCursorOverlay()
		})
	}

}

extension ParsecViewController: UIPointerInteractionDelegate {
	func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
		return UIPointerStyle.hidden()
	}

	func pointerInteraction(_ inter: UIPointerInteraction, regionFor request: UIPointerRegionRequest, defaultRegion: UIPointerRegion) -> UIPointerRegion? {
		let loc = request.location
		if let iv = view!.hitTest(loc, with: nil) {
			let rect = view!.convert(iv.bounds, from: iv)
			let region = UIPointerRegion(rect: rect, identifier: iv.tag)
			return region
		}
		return nil
	}

}

class KeyboardButton: UIButton {
	let keyText: String
	let isToggleable: Bool
	var isOn = false

	required init(keyText: String, isToggleable: Bool) {
		self.keyText = keyText
		self.isToggleable = isToggleable
		super.init(frame: .zero)
		addTarget(self, action: #selector(handleTouchDown), for: .touchDown)
		addTarget(self, action: #selector(handleTouchUp), for: [.touchUpInside, .touchDragExit, .touchCancel])

	}

	required init?(coder: NSCoder) {
		fatalError("init(coder:) has not been implemented")
	}

	// Add a press-down animation for feedback
	@objc private func handleTouchDown() {
		self.alpha = 0.5
	}

	// Restore to normal state when touch ends
	@objc private func handleTouchUp() {
		UIView.animate(withDuration: 0.2) {
			self.alpha = 1.0
		}
	}
}

// MARK: - Virtual Keyboard
extension ParsecViewController: UIKeyInput, UITextInputTraits {
	var hasText: Bool {
		return true
	}

	var keyboardType: UIKeyboardType {
		get {
			return .asciiCapable
		}
		set {

		}
	}

	// passthrough keyboard: send raw input, dont let iOS autocorrect / smart-substitute / inject text
	var autocorrectionType: UITextAutocorrectionType {
		get { .no }
		set { }
	}
	var spellCheckingType: UITextSpellCheckingType {
		get { .no }
		set { }
	}
	var smartQuotesType: UITextSmartQuotesType {
		get { .no }
		set { }
	}
	var smartDashesType: UITextSmartDashesType {
		get { .no }
		set { }
	}
	var smartInsertDeleteType: UITextSmartInsertDeleteType {
		get { .no }
		set { }
	}
	var autocapitalizationType: UITextAutocapitalizationType {
		get { .none }
		set { }
	}

	override var canBecomeFirstResponder: Bool {
		return true
	}

	@discardableResult
	override func resignFirstResponder() -> Bool {
		let resigned = super.resignFirstResponder()
		if resigned {
			clearToolbarModifiers(sendToHost: ParsecBackgroundManager.shared.hasActiveConnection)
		}
		return resigned
	}

	func insertText(_ text: String) {
		CParsec.sendVirtualKeyboardInput(text: text)
	}

	func deleteBackward() {
		CParsec.sendVirtualKeyboardInput(text: "BACKSPACE")
	}

    // copied from moonlight https://github.com/moonlight-stream/moonlight-ios/blob/022352c1667788d8626b659d984a290aa5c25e17/Limelight/Input/StreamView.m#L393
	override var inputAccessoryView: UIView? {

		if let keyboardAccessoriesView {
			return keyboardAccessoriesView
		}
        // Refactored to UIView with autoresizing mask for better landscape support
        // Using frame-based layout for the container to avoid constraint conflicts with keyboard
		let containerView = AccessoryContainerView(frame: CGRect(x: 0, y: 0, width: self.view.bounds.width, height: 94))
        containerView.autoresizingMask = [.flexibleWidth]
        containerView.backgroundColor = .clear

		// Use a simple UIView instead of UIToolbar to avoid constraint conflicts
		let toolbarBackground = UIView(frame: CGRect(x: 0, y: 50, width: containerView.bounds.width, height: 44))
		toolbarBackground.autoresizingMask = [.flexibleWidth, .flexibleTopMargin]
		toolbarBackground.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.9)

		let scrollView = UIScrollView(frame: CGRect(x: 8, y: 0, width: toolbarBackground.bounds.width - 80, height: 44))
		scrollView.autoresizingMask = [.flexibleWidth]
		scrollView.showsHorizontalScrollIndicator = false

		let buttonStackView = UIStackView()
		buttonStackView.axis = .horizontal
		buttonStackView.distribution = .equalSpacing
		buttonStackView.alignment = .center
		buttonStackView.spacing = 8
		buttonStackView.translatesAutoresizingMaskIntoConstraints = false

		let shiftBarButton = createKeyboardButton(displayText: "⇧", keyText: "SHIFT", isToggleable: true)
		let windowsBarButton = createKeyboardButton(displayText: "⌘", keyText: "LGUI", isToggleable: true)
		let tabBarButton = createKeyboardButton(displayText: "⇥", keyText: "TAB", isToggleable: false)
		let escapeBarButton = createKeyboardButton(displayText: "esc", keyText: "UIKeyInputEscape", isToggleable: false)
		let controlBarButton = createKeyboardButton(displayText: "⌃", keyText: "CONTROL", isToggleable: true)
		let altBarButton = createKeyboardButton(displayText: "⌥", keyText: "LALT", isToggleable: true)
		let deleteBarButton = createKeyboardButton(displayText: "Del", keyText: "DELETE", isToggleable: false)
		let f1Button = createKeyboardButton(displayText: "F1", keyText: "F1", isToggleable: false)
		let f2Button = createKeyboardButton(displayText: "F2", keyText: "F2", isToggleable: false)
		let f3Button = createKeyboardButton(displayText: "F3", keyText: "F3", isToggleable: false)
		let f4Button = createKeyboardButton(displayText: "F4", keyText: "F4", isToggleable: false)
		let f5Button = createKeyboardButton(displayText: "F5", keyText: "F5", isToggleable: false)
		let f6Button = createKeyboardButton(displayText: "F6", keyText: "F6", isToggleable: false)
		let f7Button = createKeyboardButton(displayText: "F7", keyText: "F7", isToggleable: false)
		let f8Button = createKeyboardButton(displayText: "F8", keyText: "F8", isToggleable: false)
		let f9Button = createKeyboardButton(displayText: "F9", keyText: "F9", isToggleable: false)
		let f10Button = createKeyboardButton(displayText: "F10", keyText: "F10", isToggleable: false)
		let f11Button = createKeyboardButton(displayText: "F11", keyText: "F11", isToggleable: false)
		let f12Button = createKeyboardButton(displayText: "F12", keyText: "F12", isToggleable: false)
		let upButton = createKeyboardButton(displayText: "↑", keyText: "UP", isToggleable: false)
		let downButton = createKeyboardButton(displayText: "↓", keyText: "DOWN", isToggleable: false)
		let leftButton = createKeyboardButton(displayText: "←", keyText: "LEFT", isToggleable: false)
		let rightButton = createKeyboardButton(displayText: "→", keyText: "RIGHT", isToggleable: false)

		let buttons = [tabBarButton, shiftBarButton, controlBarButton, altBarButton, windowsBarButton, escapeBarButton, f1Button, f2Button, f3Button, f4Button, f5Button, f6Button, f7Button, f8Button, f9Button, f10Button, f11Button, f12Button, deleteBarButton, upButton, downButton, leftButton, rightButton]

		for button in buttons {
			buttonStackView.addArrangedSubview(button)
		}

		scrollView.addSubview(buttonStackView)

		// Set constraints for the stack view inside the scroll view
		NSLayoutConstraint.activate([
			buttonStackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
			buttonStackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
			buttonStackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
			buttonStackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
			buttonStackView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
		])

		// Done button with frame-based layout
		let doneButton = UIButton(type: .system)
		doneButton.frame = CGRect(x: toolbarBackground.bounds.width - 70, y: 0, width: 60, height: 44)
		doneButton.autoresizingMask = [.flexibleLeftMargin]
		doneButton.setTitle("Done", for: .normal)
		doneButton.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)

		let handle = UIImageView(image: UIImage(systemName: "arrow.up.and.down"))
		handle.frame = CGRect(x: 4, y: 0, width: 40, height: 44)
		handle.contentMode = .center
		handle.tintColor = .label
		handle.isUserInteractionEnabled = true
		handle.isHidden = true
		handle.isAccessibilityElement = true
		handle.accessibilityLabel = "Move screen up or down"
		handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(handlePanHandle(_:))))
		let handleDoubleTap = UITapGestureRecognizer(target: self, action: #selector(handlePanHandleDoubleTap(_:)))
		handleDoubleTap.numberOfTapsRequired = 2
		handle.addGestureRecognizer(handleDoubleTap)
		panHandle = handle
		keyScrollView = scrollView
		keyBarDone = doneButton
		containerView.onLayout = { [weak self] in self?.layoutKeyBar() }

		toolbarBackground.addSubview(scrollView)
		toolbarBackground.addSubview(handle)
		toolbarBackground.addSubview(doneButton)

		containerView.addSubview(toolbarBackground)

		keyboardAccessoriesView = containerView
		return containerView
	}

	func createKeyboardButton(displayText: String, keyText: String, isToggleable: Bool) -> UIButton {
		let button = KeyboardButton(keyText: keyText, isToggleable: isToggleable)

		// Set the image and button properties
		button.setTitle(displayText, for: .normal)
		button.titleLabel?.font = .systemFont(ofSize: 10)
		button.frame = CGRect(x: 0, y: 0, width: 36, height: 36)
		button.titleLabel?.frame = CGRect(x: 0, y: 0, width: 30, height: 30)
		if let label = button.titleLabel {
			label.textAlignment = .center
		}
		button.backgroundColor = .black
		button.layer.cornerRadius = 3.0

		button.titleLabel?.contentMode = .scaleAspectFit

		// Set target and action for button
		button.addTarget(self, action: #selector(toolbarButtonClicked(_:)), for: .touchUpInside)

		return button
	}

	@objc private func inputWasReleased() {
		flushAllTouches()
		clearToolbarModifiers(sendToHost: false)
	}

	private func clearToolbarModifiers(sendToHost: Bool) {
		guard let bar = keyboardAccessoriesView else { return }
		for button in toolbarButtons(in: bar) where button.isOn {
			button.isOn = false
			button.backgroundColor = .black
			if sendToHost {
				CParsec.sendVirtualKeyboardInput(text: button.keyText, isOn: false)
			}
		}
	}

	private func toolbarButtons(in view: UIView) -> [KeyboardButton] {
		let own = (view as? KeyboardButton).map { [$0] } ?? []
		return own + view.subviews.flatMap { toolbarButtons(in: $0) }
	}

	@objc func toolbarButtonClicked(_ sender: KeyboardButton) {
		let isToggleable = sender.isToggleable
		var isOn = sender.isOn

		if isToggleable {
			isOn.toggle()
			if isOn {
				sender.backgroundColor = .lightGray
			} else {
				sender.backgroundColor = .black
			}
		}

		sender.isOn = isOn
		let keyText = sender.keyText

		if isToggleable {
			if isOn {
				CParsec.sendVirtualKeyboardInput(text: keyText, isOn: true)
			} else {
				CParsec.sendVirtualKeyboardInput(text: keyText, isOn: false)
			}
		} else {
			CParsec.sendVirtualKeyboardInput(text: keyText)
		}

	}

	@objc func doneTapped() {
		// Resign first responder to dismiss the keyboard
		resignFirstResponder()
	}

	// CRITICAL: This is the robust way to show the keyboard.
    // 1. Dispatch async to ensure view is attached to window.
    // 2. call reloadInputViews() to ensure updated accessory view (especially for rotation).
    // 3. call becomeFirstResponder().
    // 4. Do NOT simplify this to a synchronous call, or it will fail in some race conditions.
	func setKeyboardVisible(_ visible: Bool) {
		keyboardVisible = visible
		if visible {
            DispatchQueue.main.async {
                self.reloadInputViews()
                let success = self.becomeFirstResponder()
                if !success {
                   // Fallback: try again? or just log (can't log).
                   // Maybe ensure user interaction is on on window?
                }
            }
		} else {
			resignFirstResponder()
		}
	}

}

protocol ParsecTouchInputDelegate: AnyObject {
	// Called on every touch change with the authoritative set of currently-active touches.
	func parsecTouchesUpdated(_ activeTouches: Set<UITouch>, moved: Bool)
	func parsecTouchesCancelled()
}

// A transparent overlay that owns every raw touch and forwards it to the controller. Sitting on
// top of (not inside) the scroll view, it gives deterministic, unfiltered touch delivery with no
// UIScrollView gesture races - the controller decides 1-finger cursor vs 2-finger pinch / scroll.
class TouchOverlayView: UIView {
	weak var inputDelegate: ParsecTouchInputDelegate?

	// Forward the live touch set (excluding ended/cancelled) on every event. External mouse /
	// trackpad input arrives as indirect-pointer touches but is handled entirely by GCMouse, so it's
	// dropped here — otherwise it warps the direct-mode cursor and fights touchpad-mode drags.
	private func forward(_ event: UIEvent?, moved: Bool) {
		let active = (event?.allTouches ?? []).filter { touch in
			guard touch.phase != .ended && touch.phase != .cancelled else { return false }
			if #available(iOS 13.4, *), touch.type == .indirectPointer { return false }
			return true
		}
		inputDelegate?.parsecTouchesUpdated(active, moved: moved)
	}
	override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { forward(event, moved: false) }
	override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { forward(event, moved: true) }
	override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { forward(event, moved: false) }
	override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { inputDelegate?.parsecTouchesCancelled() }
}

final class AccessoryContainerView: UIView {
	var onLayout: (() -> Void)?

	override func layoutSubviews() {
		super.layoutSubviews()
		onLayout?()
	}

	override func safeAreaInsetsDidChange() {
		super.safeAreaInsetsDidChange()
		setNeedsLayout()
	}

	override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
		subviews.contains { $0.frame.contains(point) }
	}
}
