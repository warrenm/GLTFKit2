import RealityKit
import SwiftUI

@MainActor @Observable
final class AnimationPlayback {
    enum Mode { case all, one, once }

    let root: Entity
    let clips: [AnimationResource]
    var mode = Mode.one
    private(set) var index = 0
    private(set) var time = 0.0
    private(set) var playing = false
    private var controller: AnimationPlaybackController?
    var duration: Double { clips[index].definition.duration }

    init(root: Entity) {
        self.root = root
        clips = root.availableAnimations.filter { $0.definition.duration.isFinite && $0.definition.duration > 0 }
    }

    func select(_ index: Int, play: Bool = true) {
        controller?.stop()
        self.index = index
        // Drive a paused controller with scene time so scrubbing and playback share a clock.
        controller = root.playAnimation(clips[index], startsPaused: true)
        seek(0)
        playing = play
    }

    func seek(_ seconds: Double) {
        playing = false
        time = seconds
        controller?.time = seconds
    }

    func toggle() {
        if time >= duration { select(index) }
        else { playing.toggle() }
    }

    func update(_ delta: Double) {
        guard playing else { return }
        time += delta
        if time >= duration {
            switch mode {
            case .once:
                seek(duration)
                return
            case .one:
                time.formTruncatingRemainder(dividingBy: duration)
            case .all:
                select((index + 1) % clips.count)
                return
            }
        }
        controller?.time = time
    }
}

struct PlaybackControls: View {
    @Bindable var playback: AnimationPlayback

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker("Animation", selection: Binding(get: { playback.index }, set: { playback.select($0) })) {
                    ForEach(playback.clips.indices, id: \.self) { index in
                        Text(playback.clips[index].name ?? "Animation \(index + 1)").tag(index)
                    }
                }
                Picker("Repeat", selection: $playback.mode) {
                    Text("Loop All").tag(AnimationPlayback.Mode.all)
                    Text("Loop One").tag(AnimationPlayback.Mode.one)
                    Text("Play Once").tag(AnimationPlayback.Mode.once)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            .labelsHidden()
            HStack {
                Button(action: playback.toggle) {
                    Label(playback.playing ? "Pause" : "Play", systemImage: playback.playing ? "pause.fill" : "play.fill")
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut(.space, modifiers: [])
                Text(playback.time, format: .number.precision(.fractionLength(2)))
                Slider(value: Binding(get: { playback.time }, set: playback.seek), in: 0...playback.duration)
                    .accessibilityLabel("Animation time")
                Text(playback.duration, format: .number.precision(.fractionLength(2)))
            }
            .monospacedDigit()
        }
        .padding()
        .frame(maxWidth: 480)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding()
    }
}
