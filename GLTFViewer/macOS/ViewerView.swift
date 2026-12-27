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
    @State private var orbit = OrbitCamera()
    @State private var cameras: [SceneCamera] = []
    @State private var selection: Int?

    private var camera: OrbitCamera? {
        playback != nil && selection == nil ? orbit : nil
    }

    var body: some View {
        ZStack {
            if let playback {
                SceneView(playback: playback, orbit: orbit, selected: selection.map { cameras[$0] })
                    .id(ObjectIdentifier(playback))
                    .gesture(DragGesture().onChanged { camera?.drag($0.translation) }
                        .onEnded { _ in camera?.endDrag() }, including: camera == nil ? .subviews : .all)
                    .simultaneousGesture(MagnifyGesture().onChanged { camera?.zoom($0.magnification) }
                        .onEnded { _ in camera?.endZoom() }, including: camera == nil ? .subviews : .all)
                    .overlay(alignment: .topTrailing) {
                        if !cameras.isEmpty {
                            Picker("Camera", selection: $selection) {
                                Text("Orbit Camera").tag(Int?.none)
                                ForEach(cameras.indices, id: \.self) { index in
                                    Text(cameras[index].name).tag(Optional(index))
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(width: 180)
                            .padding()
                        }
                    }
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
            let root = GLTFRealityKitLoader.convert(scene: scene,
                                                    asset: asset,
                                                    options: [.alphaBlendedMaterialsWriteDepth : true])
            selection = nil
            cameras = SceneCamera.collect(in: root)
            playback = AnimationPlayback(root: root)
        } catch {
            failure = error.localizedDescription
            if (error as NSError).code == GLTFErrorCodeIOError && directory == nil {
                failure = "Choose the folder containing the model and its referenced files."
                choosingFolder = true
            }
        }
    }
}

@MainActor
private struct SceneCamera {
    let entity: Entity
    let name: String
    let setActive: (Bool) -> Void

    static func collect(in root: Entity) -> [SceneCamera] {
        var cameras: [SceneCamera] = []

        // Toggle only the projection component so animated nodes and their children stay live.
        func capture<C: Component>(_ type: C.Type, on entity: Entity) {
            guard let component = entity.components[type] else { return }
            entity.components.remove(type)
            let number = cameras.count + 1
            let name = entity.name.isEmpty ? "Camera \(number)" : "\(number). \(entity.name)"
            cameras.append(SceneCamera(entity: entity, name: name) { active in
                if active {
                    entity.components.set(component)
                } else {
                    entity.components.remove(type)
                }
            })
        }

        func visit(_ entity: Entity) {
            capture(PerspectiveCameraComponent.self, on: entity)
            #if compiler(>=6.0)
            if #available(macOS 15, *) {
                capture(OrthographicCameraComponent.self, on: entity)
            }
            #endif
            for child in entity.children { visit(child) }
        }
        visit(root)
        return cameras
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
    let orbit: OrbitCamera
    let selected: SceneCamera?

    @MainActor final class Coordinator {
        let anchor = AnchorEntity(world: .zero)
        let model = Entity()
        var framing = Transform()
        var active: SceneCamera?
        var updates: Cancellable?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ModelARView {
        let view = ModelARView(frame: .zero)
        view.environment.background = .color(NSColor(named: "BackgroundColor") ?? .windowBackgroundColor)
        let anchor = context.coordinator.anchor
        let model = context.coordinator.model
        model.addChild(playback.root)
        let bounds = model.visualBounds(relativeTo: model)
        let radius = length(bounds.extents) / 2
        if radius.isFinite && radius > 0 {
            context.coordinator.framing.scale = SIMD3(repeating: 1 / radius)
            context.coordinator.framing.translation = -bounds.center / radius
        }
        model.transform = context.coordinator.framing
        anchor.addChild(model)
        anchor.addChild(orbit.entity)
        view.orbitCamera = orbit
        let light = DirectionalLight()
        light.light.intensity = 1800
        light.look(at: .zero, from: [1, 2, 2], relativeTo: nil)
        anchor.addChild(light)
        view.scene.addAnchor(anchor)
        orbit.reset()
        if !playback.clips.isEmpty {
            playback.select(0, play: false)
            context.coordinator.updates = view.scene.subscribe(to: SceneEvents.Update.self) { [weak playback] event in
                playback?.update(event.deltaTime)
            }
        }
        return view
    }

    func updateNSView(_ view: ModelARView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.active?.entity !== selected?.entity else { return }
        coordinator.active?.setActive(false)
        coordinator.active = selected
        if let selected {
            view.orbitCamera = nil
            orbit.entity.removeFromParent()
            // Scene cameras use the asset's original units for clipping and orthographic scale.
            coordinator.model.transform = Transform()
            selected.setActive(true)
        } else {
            coordinator.model.transform = coordinator.framing
            coordinator.anchor.addChild(orbit.entity)
            view.orbitCamera = orbit
        }
    }
}
