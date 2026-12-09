import UIKit

/// Puts the Parsec picture on the TV when the device sends to an AirPlay display
/// (a Roku TV, an Apple TV, anything that offers a separate AirPlay screen).
///
/// iOS mirrors the phone screen, notch and Dynamic Island included, unless the app
/// claims the `windowExternalDisplayNonInteractive` scene role and fills it with its
/// own window. This class keeps track of that window and moves the stream's render
/// view into it, so the computer screen reaches the TV untouched while the phone keeps
/// the touch, keyboard and menu controls.
final class ExternalDisplayManager {
	static let shared = ExternalDisplayManager()

	/// The stream view controller whose picture belongs on the TV. Weak: the stream
	/// screen owns it and the manager only follows it.
	weak var streamController: ParsecViewController?

	private(set) var window: UIWindow?
	private(set) var displaySize: CGSize?
	private(set) var displayScale: CGFloat = 1

	/// Keeps the scene accessory live while the app runs.
	private var accessoryRegistration: AnyObject?
	/// The object that took the registration; it must stay alive too.
	private var accessoryRegistrar: AnyObject?

	/// The cursor drawn over the TV picture. The stream carries no cursor of its own.
	private var tvCursor: UIImageView?
	private var cursorTimer: Timer?

	var isActive: Bool { window != nil }

	private init() {}

	/// Tells the system that this app wants the AirPlay display, the way RPCS3 does it.
	///
	/// Up to iOS 26 the role in Info.plist was enough. From iOS 27 an app gets the
	/// display only after it registers a scene accessory, so this asks for one.
	///
	/// The call goes through the Objective-C runtime on purpose: the Xcode on the
	/// build machines has no iOS 27 SDK, so the typed API is not there to compile.
	/// On iOS 26 and earlier the class does not exist and this does nothing.
	func registerAccessory(from viewController: UIViewController) {
		guard accessoryRegistration == nil else { return }
		guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 else { return }
		guard let accessoryClass: AnyClass = NSClassFromString("UISceneAccessory") else { return }

		let makeSelector = NSSelectorFromString("externalNonInteractiveSceneAccessoryWithConfiguration:")
		let registerSelector = NSSelectorFromString("registerSceneAccessory:")
		// Both calls use their exact C signatures. A guessed signature can stop the app.
		typealias MakeAccessory = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
		typealias RegisterAccessory = @convention(c) (AnyObject, Selector, AnyObject) -> Void

		guard let makeMethod = class_getClassMethod(accessoryClass, makeSelector) else {
			appNote("[airplay] no accessory factory")
			return
		}

		// The typed role needs iOS 16; the app supports iOS 15, so use its string value.
		let role = UISceneSession.Role(rawValue: "UIWindowSceneSessionRoleExternalDisplayNonInteractive")
		let configuration = UISceneConfiguration(name: "External Display", sessionRole: role)
		configuration.delegateClass = ExternalDisplaySceneDelegate.self

		let make = unsafeBitCast(method_getImplementation(makeMethod), to: MakeAccessory.self)
		guard let accessory = make(accessoryClass as AnyObject, makeSelector, configuration) else {
			appNote("[airplay] accessory is nil")
			return
		}

		// The registrar lives on the scene; take the first object that accepts it.
		var candidates: [AnyObject] = []
		if let scene = viewController.viewIfLoaded?.window?.windowScene {
			if let registrar = objectValue(of: scene, named: "sceneAccessoryRegistrar") {
				candidates.append(registrar)
			}
			candidates.append(scene)
			candidates.append(scene.session)
		}
		candidates.append(viewController)

		for candidate in candidates {
			guard (candidate as? NSObject)?.responds(to: registerSelector) == true,
				  let method = class_getInstanceMethod(object_getClass(candidate), registerSelector) else { continue }
			let register = unsafeBitCast(method_getImplementation(method), to: RegisterAccessory.self)
			register(candidate, registerSelector, accessory)
			accessoryRegistration = accessory
			accessoryRegistrar = candidate
			appNote("[airplay] scene accessory registered with \(type(of: candidate))")
			return
		}
		appNote("[airplay] no object took the scene accessory")
	}

	/// Reads an object value by selector name, with an exact signature.
	private func objectValue(of object: AnyObject, named name: String) -> AnyObject? {
		let selector = NSSelectorFromString(name)
		guard (object as? NSObject)?.responds(to: selector) == true,
			  let method = class_getInstanceMethod(object_getClass(object), selector) else { return nil }
		typealias Getter = @convention(c) (AnyObject, Selector) -> AnyObject?
		return unsafeBitCast(method_getImplementation(method), to: Getter.self)(object, selector)
	}

	func sceneDidConnect(_ windowScene: UIWindowScene) {
		// Called again on foreground and activation; only build the window once.
		if window?.windowScene === windowScene {
			displaySize = windowScene.screen.bounds.size
			displayScale = max(1, windowScene.screen.nativeScale)
			placeStream()
			return
		}
		let root = ExternalDisplayViewController()
		let window = UIWindow(windowScene: windowScene)
		window.rootViewController = root
		window.backgroundColor = .black
		// Never take key status away from the phone's window.
		window.isHidden = false
		self.window = window
		self.displaySize = windowScene.screen.bounds.size
		self.displayScale = max(1, windowScene.screen.nativeScale)
		appNote("[airplay] connected \(Int(displaySize?.width ?? 0))x\(Int(displaySize?.height ?? 0))")
		placeStream()
		NotificationCenter.default.addObserver(self,
											 selector: #selector(sceneDidActivate(_:)),
											 name: UIScene.didActivateNotification,
											 object: windowScene)
		// The TV reports its final size a moment after the scene connects.
		scheduleRefresh()
	}

	@objc private func sceneDidActivate(_ note: Notification) {
		guard let scene = note.object as? UIWindowScene, scene === window?.windowScene else { return }
		placeStream()
		scheduleRefresh()
	}

	private func scheduleRefresh() {
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.placeStream() }
	}

	func sceneDidDisconnect(_ windowScene: UIWindowScene) {
		guard window?.windowScene === windowScene else { return }
		NotificationCenter.default.removeObserver(self, name: UIScene.didActivateNotification, object: windowScene)
		streamController?.showOnDevice()
		stopCursor()
		window?.isHidden = true
		window = nil
		displaySize = nil
		displayScale = 1
		appNote("[airplay] disconnected")
	}

	/// Re-evaluates where the picture should live, e.g. when the stream starts or ends.
	func refresh() {
		placeStream()
	}

	func streamControllerDidDisappear(_ controller: ParsecViewController) {
		guard streamController === controller else { return }
		controller.showOnDevice()
		streamController = nil
		rootController?.setStreaming(false)
		stopCursor()
	}

	private var rootController: ExternalDisplayViewController? {
		return window?.rootViewController as? ExternalDisplayViewController
	}

	private func placeStream() {
		guard let root = rootController, let size = displaySize else {
			streamController?.showOnDevice()
			stopCursor()
			return
		}
		guard let controller = streamController else {
			root.setStreaming(false)
			stopCursor()
			return
		}
		controller.showOnExternalDisplay(in: root.view, size: size, scale: displayScale)
		root.setStreaming(true)
		startCursor(in: root.view)
	}

	// MARK: - Cursor on the TV

	/// The stream has no pointer of its own, so the app draws one over the picture.
	private func startCursor(in host: UIView) {
		let cursor: UIImageView
		if let existing = tvCursor {
			cursor = existing
		} else {
			let fresh = UIImageView()
			fresh.isUserInteractionEnabled = false
			fresh.isHidden = true
			host.addSubview(fresh)
			tvCursor = fresh
			cursor = fresh
		}
		if cursor.superview !== host {
			cursor.removeFromSuperview()
			host.addSubview(cursor)
		}
		host.bringSubviewToFront(cursor)
		if cursorTimer == nil {
			let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.updateCursor() }
			RunLoop.main.add(timer, forMode: .common)
			cursorTimer = timer
		}
		updateCursor()
	}

	private func stopCursor() {
		cursorTimer?.invalidate()
		cursorTimer = nil
		tvCursor?.removeFromSuperview()
		tvCursor = nil
	}

	private func updateCursor() {
		guard let cursor = tvCursor, let size = displaySize, streamController != nil else { return }
		let info = CParsec.mouseInfo
		guard !info.cursorHidden, let image = info.cursorImg else {
			cursor.isHidden = true
			return
		}
		// The host sends the pointer as a small picture. Scale it to the TV picture size.
		let hostWidth = max(1, CGFloat(CParsec.hostWidth))
		let pictureScale = size.width / hostWidth
		let factor = max(0.05, pictureScale * max(1, CGFloat(SettingsHandler.cursorScale)))
		if cursor.image?.cgImage !== image {
			cursor.image = UIImage(cgImage: image)
		}
		let width = CGFloat(info.cursorWidth) * factor
		let height = CGFloat(info.cursorHeight) * factor
		let hotX = CGFloat(info.cursorHotX) * factor
		let hotY = CGFloat(info.cursorHotY) * factor
		// Follow the position the host client keeps for the pointer, in TV points. The
		// trackpad in TV mode sends movement only, so the controller's own position is stale.
		let spot = CGPoint(x: CGFloat(info.mouseX), y: CGFloat(info.mouseY))
		cursor.frame = CGRect(x: spot.x - hotX, y: spot.y - hotY, width: width, height: height)
		cursor.isHidden = false
	}
}

/// Black, full screen host for the stream render view on the TV.
final class ExternalDisplayViewController: UIViewController {
	private let idleView = UIView()

	override func viewDidLoad() {
		super.viewDidLoad()
		view.backgroundColor = .black

		// The TV shows this until a stream gives it a picture.
		idleView.isUserInteractionEnabled = false
		idleView.translatesAutoresizingMaskIntoConstraints = false

		let icon = UIImageView(image: UIImage(named: "IconTransparent") ?? UIImage(systemName: "airplayvideo"))
		icon.tintColor = .white
		icon.contentMode = .scaleAspectFit
		icon.translatesAutoresizingMaskIntoConstraints = false
		icon.heightAnchor.constraint(equalToConstant: 96).isActive = true

		let title = UILabel()
		title.text = "OpenParsec"
		title.textColor = .white
		title.font = .systemFont(ofSize: 28, weight: .semibold)
		title.textAlignment = .center

		let subtitle = UILabel()
		subtitle.text = "Start a stream on your phone and it will play here."
		subtitle.textColor = UIColor.white.withAlphaComponent(0.6)
		subtitle.font = .systemFont(ofSize: 16)
		subtitle.textAlignment = .center
		subtitle.numberOfLines = 0

		let stack = UIStackView(arrangedSubviews: [icon, title, subtitle])
		stack.axis = .vertical
		stack.spacing = 16
		stack.alignment = .center
		stack.translatesAutoresizingMaskIntoConstraints = false
		idleView.addSubview(stack)
		view.addSubview(idleView)
		NSLayoutConstraint.activate([
			idleView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			idleView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			idleView.topAnchor.constraint(equalTo: view.topAnchor),
			idleView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
			stack.centerXAnchor.constraint(equalTo: idleView.centerXAnchor),
			stack.centerYAnchor.constraint(equalTo: idleView.centerYAnchor),
			stack.leadingAnchor.constraint(greaterThanOrEqualTo: idleView.leadingAnchor, constant: 48),
			stack.trailingAnchor.constraint(lessThanOrEqualTo: idleView.trailingAnchor, constant: -48),
		])
	}

	func setStreaming(_ streaming: Bool) {
		idleView.isHidden = streaming
	}
}

/// Scene delegate for the external display session role.
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
	func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
		guard let windowScene = scene as? UIWindowScene else { return }
		ExternalDisplayManager.shared.sceneDidConnect(windowScene)
	}

	func sceneWillEnterForeground(_ scene: UIScene) {
		// Some receivers hand the scene over late; the manager ignores repeat calls.
		guard let windowScene = scene as? UIWindowScene else { return }
		ExternalDisplayManager.shared.sceneDidConnect(windowScene)
	}

	func sceneDidBecomeActive(_ scene: UIScene) {
		guard let windowScene = scene as? UIWindowScene else { return }
		ExternalDisplayManager.shared.sceneDidConnect(windowScene)
	}

	func sceneDidDisconnect(_ scene: UIScene) {
		guard let windowScene = scene as? UIWindowScene else { return }
		ExternalDisplayManager.shared.sceneDidDisconnect(windowScene)
	}
}

/// Help line on the phone. It says if iOS gave the AirPlay screen to this app, so a
/// failed handoff can be read off the phone screen instead of a log.
final class AirPlayStatusBadge {
	static let shared = AirPlayStatusBadge()

	private var label: UILabel?
	private var timer: Timer?

	private init() {}

	func install(in window: UIWindow) {
		guard label == nil else { return }
		let text = UILabel()
		text.font = .systemFont(ofSize: 11, weight: .medium)
		text.textColor = UIColor.white.withAlphaComponent(0.85)
		text.backgroundColor = UIColor.black.withAlphaComponent(0.55)
		text.textAlignment = .center
		text.numberOfLines = 2
		text.isUserInteractionEnabled = false
		text.clipsToBounds = true
		text.layer.cornerRadius = 11
		text.translatesAutoresizingMaskIntoConstraints = false
		window.addSubview(text)
		NSLayoutConstraint.activate([
			text.centerXAnchor.constraint(equalTo: window.centerXAnchor),
			text.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 4),
			text.widthAnchor.constraint(lessThanOrEqualTo: window.widthAnchor, constant: -24),
		])
		label = text
		update()
		timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.update() }
	}

	@objc private func update() {
		guard let label = label else { return }
		let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
		let external = scenes.filter { $0.session.role.rawValue.lowercased().contains("external") }
		if let size = ExternalDisplayManager.shared.displaySize {
			label.text = " AirPlay screen \(Int(size.width))x\(Int(size.height)) "
		} else {
			label.text = " AirPlay: no TV screen · iOS \(UIDevice.current.systemVersion) · scenes \(scenes.count), tv \(external.count) "
		}
	}
}
