// LandscapeHostingController.swift
// UIHostingController subclass that puts LiveSessionView in landscape,
// either way round, and reports which way (LiveOrientation) so the camera
// can turn with the screen. Sets the OrientationLock flag and requests
// rotation.

import SwiftUI
import UIKit

final class LandscapeHostingController<Content: View>: UIHostingController<Content> {
    deinit {} // Keep: see "Explicit deinit" in CLAUDE.md

    /// Watches the scene's interface orientation (iOS 16+ makes
    /// effectiveGeometry key-value observable; a 180° turn doesn't change the
    /// view's size, so the size-transition callbacks can't be relied on).
    private var geometryObservation: NSKeyValueObservation?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .landscape
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        // Whichever way round the phone already is. UIDeviceOrientation's
        // landscapeRight is the interface's landscapeLeft (port on the left).
        UIDevice.current.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        OrientationLock.mode = .landscape
        Orientation.request(.landscape, from: view.window?.windowScene)
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // The window and its scene exist from here: report the orientation
        // before the session starts its camera, where possible.
        if let scene = view.window?.windowScene {
            LiveOrientation.report(scene.effectiveGeometry.interfaceOrientation)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // `view.window` is often still nil in viewWillAppear for an embedded
        // controller; ask again now that it's on screen.
        Orientation.request(.landscape, from: view.window?.windowScene)
        guard let scene = view.window?.windowScene else { return }
        LiveOrientation.report(scene.effectiveGeometry.interfaceOrientation)
        // UIKit changes scene geometry on the main thread.
        geometryObservation = scene.observe(\.effectiveGeometry, options: [.new]) { scene, _ in
            MainActor.assumeIsolated {
                LiveOrientation.report(scene.effectiveGeometry.interfaceOrientation)
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        geometryObservation = nil
        Orientation.restorePortrait()
    }
}

/// Which way round the live session's picture is.
///
/// The rear camera's sensor is landscape with the port on the right, so with
/// the interface in landscapeRight frames come out upright at 0°, and in
/// landscapeLeft (port on the left) they must be turned 180°. CameraService
/// and the preview follow `current`; LiveSessionViewModel listens for
/// `didChange` and, when the picture turns mid-session, starts the hoop
/// search again (everything measured in the old picture is upside down).
@MainActor
enum LiveOrientation {
    static let didChange = Notification.Name("HoopTrack.LiveOrientation.didChange")

    /// The camera rotation that keeps frames upright for `interface`.
    nonisolated static func camera(for interface: UIInterfaceOrientation) -> CameraOrientation {
        interface == .landscapeLeft ? .landscapeRight : .landscape
    }

    /// The last landscape orientation reported (landscape-right before any).
    private(set) static var current: CameraOrientation = .landscape

    /// Records a new interface orientation; posts `didChange` when the
    /// camera has to turn. Portrait (mid-rotation) is ignored.
    static func report(_ interface: UIInterfaceOrientation) {
        guard interface.isLandscape else { return }
        let camera = camera(for: interface)
        guard camera != current else { return }
        current = camera
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}

/// SwiftUI view that presents its content inside a LandscapeHostingController.
/// Use as the content of a `.fullScreenCover`.
struct LandscapeContainer<Content: View>: UIViewControllerRepresentable {

    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeUIViewController(context: Context) -> LandscapeHostingController<Content> {
        LandscapeHostingController(rootView: content)
    }

    func updateUIViewController(_ uiViewController: LandscapeHostingController<Content>, context: Context) {
        uiViewController.rootView = content
    }
}
