import SwiftUI
import RealityKit
import GLTFKit2
import Combine
import UniformTypeIdentifiers

struct ViewerView: View {
    let url: URL?
    @State private var playback: AnimationPlayback?
    @State private var directory: URL?
    @State private var choosingFolder = false
    @State private var failure: String?
    @State private var camera: OrbitCamera?

    var body: some View {
        ZStack {
            if let playback {
                SceneView(playback: playback, camera: camera)
                    .gesture(DragGesture().onChanged { camera?.drag($0.translation) }
                        .onEnded { _ in camera?.endDrag() }, including: camera == nil ? .subviews : .all)
                    .simultaneousGesture(MagnifyGesture().onChanged { camera?.zoom($0.magnification) }
                        .onEnded { _ in camera?.endZoom() }, including: camera == nil ? .subviews : .all)
                    .overlay(alignment: .bottom) {
                        if !playback.clips.isEmpty {
                            PlaybackControls(playback: playback)
                        }
                    }
            } else if let failure {
                ContentUnavailableView {
                    Label("Unable to Open Model", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Choose Resource Folder…") { choosingFolder = true }
                }
            } else {
                ProgressView("Loading Model…")
            }
        }
        .frame(minWidth: 520, minHeight: 360)
        .toolbar {
            Button("Focus on Scene", systemImage: "scope") { camera?.reset() }
                .keyboardShortcut("f")
                .disabled(camera == nil)
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            do { directory = try result.get() }
            catch { failure = error.localizedDescription }
        }
        .task(id: directory) { await load(directory: directory) }
    }

    @MainActor private func load(directory: URL?) async {
        guard let url else {
            failure = "Missing document URL."
            return
        }
        failure = nil
        let accessed = directory?.startAccessingSecurityScopedResource() == true
        defer { if accessed { directory?.stopAccessingSecurityScopedResource() } }
        do {
            let asset = try await GLTFDocument.load(url: url, directory: directory)
            guard !Task.isCancelled else { return }
            guard let scene = asset.defaultScene ?? asset.scenes.first else {
                failure = "This model contains no scenes."
                return
            }
            let root = GLTFRealityKitLoader.convert(scene: scene, asset: asset)
            camera = selectCamera(in: root, scene: scene, asset: asset) ? nil : OrbitCamera()
            playback = AnimationPlayback(root: root)
        } catch {
            failure = error.localizedDescription
            if (error as NSError).code == GLTFErrorCodeIOError && directory == nil {
                failure = "Choose the folder containing the model and its referenced files."
                choosingFolder = true
            }
        }
    }

    @MainActor private func selectCamera(in root: Entity, scene: GLTFScene, asset: GLTFAsset) -> Bool {
        guard !asset.cameras.isEmpty else { return false }
        var cameras = [GLTFCamera: Entity]()

        func collect(_ nodes: [GLTFNode], under parent: Entity) {
            // The loader appends node children after any generated mesh or splat entities.
            for (node, entity) in zip(nodes, parent.children.suffix(nodes.count)) {
                if let camera = node.camera {
                    if cameras[camera] == nil {
                        cameras[camera] = entity
                    }
                    entity.components.remove(PerspectiveCameraComponent.self)
                }
                collect(node.childNodes, under: entity)
            }
        }
        collect(scene.nodes, under: root)

        // Keep the camera on its original node so animation paths remain valid.
        for camera in asset.cameras {
            guard let entity = cameras[camera] else { continue }
            if let perspective = camera.perspective {
                entity.components.set(PerspectiveCameraComponent(near: camera.zNear, far: camera.zFar,
                    fieldOfViewInDegrees: perspective.yFOV * 180 / .pi))
                return true
            }
            #if compiler(>=6.0)
            if #available(macOS 15, *), let projection = camera.orthographic {
                var component = OrthographicCameraComponent()
                component.near = camera.zNear
                component.far = camera.zFar
                component.scaleDirection = .vertical
                component.scale = 2 * projection.yMag
                entity.components.set(component)
                return true
            }
            #endif
        }
        return false
    }
}

@MainActor
private final class OrbitCamera {
    let entity = PerspectiveCamera()
    private var angles = SIMD2<Float>.zero
    private var previous = CGSize.zero
    private var distance: Float = 3
    private var magnification: CGFloat = 1

    func reset() {
        angles = .zero
        distance = 3
        update()
    }

    func drag(_ translation: CGSize) {
        angles.x -= Float(translation.width - previous.width) * 0.01
        angles.y = min(1.55, max(-1.55, angles.y + Float(translation.height - previous.height) * 0.01))
        previous = translation
        update()
    }

    func endDrag() { previous = .zero }

    func zoom(_ value: CGFloat) {
        scaleDistance(by: Float(magnification / value))
        magnification = value
    }

    func scaleDistance(by factor: Float) {
        distance = min(50, max(0.1, distance * factor))
        update()
    }

    func endZoom() { magnification = 1 }

    private func update() {
        let direction = SIMD3(sin(angles.x) * cos(angles.y), sin(angles.y), cos(angles.x) * cos(angles.y))
        entity.look(at: .zero, from: direction * distance, relativeTo: nil)
    }
}

private final class ModelARView: ARView {
    weak var orbitCamera: OrbitCamera?

    override func scrollWheel(with event: NSEvent) {
        guard let orbitCamera, event.scrollingDeltaY != 0 else {
            super.scrollWheel(with: event)
            return
        }
        // Precision devices report pixels, conventional wheels report lines.
        let sensitivity: Float = event.hasPreciseScrollingDeltas ? 0.005 : 0.1
        orbitCamera.scaleDistance(by: exp(-Float(event.scrollingDeltaY) * sensitivity))
    }
}

// ARView provides a RealityKit surface on macOS 14.
private struct SceneView: NSViewRepresentable {
    let playback: AnimationPlayback
    let camera: OrbitCamera?

    final class Coordinator {
        var updates: Cancellable?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ARView {
        let view = ModelARView(frame: .zero)
        view.orbitCamera = camera
        view.environment.background = .color(NSColor(named: "BackgroundColor") ?? .windowBackgroundColor)
        let anchor = AnchorEntity(world: .zero)
        if let camera {
            let model = Entity()
            model.addChild(playback.root)
            let bounds = model.visualBounds(relativeTo: model)
            let radius = length(bounds.extents) / 2
            if radius.isFinite && radius > 0 {
                model.scale = SIMD3(repeating: 1 / radius)
                model.position = -bounds.center / radius
            }
            anchor.addChild(model)
            anchor.addChild(camera.entity)
        } else {
            anchor.addChild(playback.root)
        }
        let light = DirectionalLight()
        light.light.intensity = 1800
        light.look(at: .zero, from: [1, 2, 2], relativeTo: nil)
        anchor.addChild(light)
        view.scene.addAnchor(anchor)
        camera?.reset()
        if !playback.clips.isEmpty {
            playback.select(0, play: false)
            context.coordinator.updates = view.scene.subscribe(to: SceneEvents.Update.self) { [weak playback] event in
                playback?.update(event.deltaTime)
            }
        }
        return view
    }

    func updateNSView(_ view: ARView, context: Context) {}
}
