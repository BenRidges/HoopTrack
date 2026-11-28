// HoopTrackTests/LiveOrientationTests.swift
// The live screen works in either landscape hold: the camera turns with the
// phone so the picture (and the tracker's "up") stays upright, and the hoop
// search starts again. Plus choosing a hoop by tapping it.
import XCTest
@testable import HoopTrack

@MainActor
final class LiveOrientationTests: XCTestCase {

    private var services: AppServices!

    override func setUp() async throws {
        services = AppServices(container: try HoopTrackStore.makeInMemoryContainer())
    }

    override func tearDown() async throws {
        services = nil
    }

    func test_cameraRotation_followsTheInterface() {
        // The rear sensor is landscape with the camera top-left when the
        // interface is landscape-right: 0°. The other hold needs 180°.
        XCTAssertEqual(LiveOrientation.camera(for: .landscapeRight), .landscape)
        XCTAssertEqual(LiveOrientation.camera(for: .landscapeLeft), .landscapeRight)
        XCTAssertEqual(CameraOrientation.landscape.videoRotationAngle, 0)
        XCTAssertEqual(CameraOrientation.landscapeRight.videoRotationAngle, 180)
    }

    func test_turningThePhone_restartsTheHoopSearch() async throws {
        let (vm, pipeline) = try await liveModel()
        let hoop = CGRect(x: 0.45, y: 0.7, width: 0.1, height: 0.1)
        vm.pipelineHoopChanged(.tracking(hoopRect: hoop))
        vm.pipelineOtherHoops([CGRect(x: 0.1, y: 0.6, width: 0.04, height: 0.04)])
        let other: CameraOrientation = vm.cameraOrientation == .landscape ? .landscapeRight : .landscape

        vm.orientationChanged(to: other)
        XCTAssertEqual(vm.cameraOrientation, other)
        XCTAssertEqual(pipeline.reorients, 1)
        // Left to the pipeline: clearing it here would let a "tracking"
        // published before the turn count as finding the hoop again.
        XCTAssertEqual(vm.hoopRect, hoop)
        XCTAssertEqual(vm.hoopStatus, .tracking)
        XCTAssertEqual(vm.otherHoops.count, 1)
        // The pipeline then publishes the restarted search; a late
        // "tracking" from before the turn doesn't count as finding it.
        vm.pipelineHoopChanged(.tracking(hoopRect: hoop))
        vm.pipelineHoopChanged(.looking)
        vm.pipelineOtherHoops([])
        XCTAssertEqual(vm.hoopStatus, .searching)
        XCTAssertNil(vm.hoopRect)
        XCTAssertTrue(vm.otherHoops.isEmpty)

        vm.orientationChanged(to: other)
        XCTAssertEqual(pipeline.reorients, 1, "no turn, nothing to do")
    }

    func test_tappingAnotherHoop_tracksIt() async throws {
        let (vm, pipeline) = try await liveModel()
        let near = CGRect(x: 0.45, y: 0.6, width: 0.1, height: 0.1)
        let far = CGRect(x: 0.1, y: 0.7, width: 0.04, height: 0.04)
        vm.pipelineHoopChanged(.tracking(hoopRect: near))
        vm.pipelineOtherHoops([far])

        vm.chooseHoop(far)
        XCTAssertEqual(pipeline.picks, [far])
        XCTAssertEqual(vm.hoopRect, far)
        XCTAssertEqual(vm.hoopStatus, .tracking)
        XCTAssertTrue(vm.otherHoops.isEmpty, "until the pipeline lists what's left")
    }

    private func liveModel() async throws -> (LiveSessionViewModel, RecordingPipeline) {
        services.cameraService.permissionStatus = .denied
        let vm = LiveSessionViewModel(namedDrill: nil, dataService: services.dataService,
                                      coordinator: services.coordinator, camera: services.cameraService,
                                      haptics: services.hapticService, options: .none, announcer: nil)
        await vm.start(showDetectionBoxes: false)
        let pipeline = RecordingPipeline()
        vm.useForTesting(pipeline: pipeline)
        return (vm, pipeline)
    }
}

/// Records turns and picks.
nonisolated private final class RecordingPipeline: ShotPipelineControl, @unchecked Sendable {
    var isPaused = false
    private(set) var reorients = 0
    private(set) var picks: [CGRect] = []
    func stop() async -> [DetectedShot] { [] }
    func reorient() { reorients += 1 }
    func preferHoop(_ rect: CGRect) { picks.append(rect) }
}
