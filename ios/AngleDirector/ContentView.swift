import PhotosUI
import SwiftUI

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var coach = LiveCoach()
    @StateObject private var vm = DirectorViewModel()
    @ObservedObject private var spend = Spend.shared
    @ObservedObject private var server = ServerStatus.shared

    @State private var showSettings = false
    @State private var showLibrary = false
    @State private var openViewerAfterLibrary = false
    @ObservedObject private var library = LibraryStore.shared
    @AppStorage("liveCues") private var liveCues = true          // real-time suggestions on/off
    @AppStorage("showDebug") private var showDebug = false        // Vision boxes (Settings)
    @AppStorage("autoGenerate") private var autoGenerate = true   // start previews at the shutter (Settings)
    @AppStorage("captureMode") private var captureMode = CaptureMode.photo.rawValue  // Photo or Video (stories)

    private var mode: CaptureMode { CaptureMode(rawValue: captureMode) ?? .photo }

    static let accent = Color(red: 1.0, green: 0.83, blue: 0.3)
    private var accent: Color { Self.accent }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            cameraLayer.ignoresSafeArea()

            // Ghost: the selected AI preview over the live camera, to match against.
            if let ghost = vm.ghostImage {
                FillImage(image: ghost)
                    .ignoresSafeArea()
                    .opacity(vm.ghostOpacity)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            ThirdsGrid().ignoresSafeArea().allowsHitTesting(false)

            if showDebug {
                DebugOverlay(geometry: coach.geometry).ignoresSafeArea().allowsHitTesting(false)
            }

            if coach.motionAvailable {
                LevelIndicator(roll: coach.roll).allowsHitTesting(false)
            }

            if vm.flash { Color.white.ignoresSafeArea().allowsHitTesting(false) }

            VStack(spacing: 10) {
                topBar
                if liveCues {
                    CuePill(cue: coach.cue, accent: accent) { zoom in camera.setZoom(zoom) }
                }
                if !vm.status.isEmpty {
                    Text(vm.status)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .shadow(radius: 3)
                }
                Spacer()
                bottomPanel
            }

            if camera.permissionDenied {
                Text("Camera access is off.\nEnable it in Settings → Angle Director.")
                    .multilineTextAlignment(.center)
                    .padding()
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: vm.selectedID)
        .animation(.spring(duration: 0.35), value: coach.cue)
        .animation(.spring(duration: 0.3), value: vm.cardsCollapsed)
        .animation(.spring(duration: 0.3), value: vm.storiesCollapsed)
        .animation(.spring(duration: 0.3), value: vm.storyBusy)
        .animation(.spring(duration: 0.3), value: liveCues)
        .onAppear {
            camera.start()
            coach.start(camera: camera)
            coach.cuesEnabled = liveCues
        }
        .onChange(of: liveCues) { coach.cuesEnabled = liveCues }
        .onChange(of: vm.selectedID) {
            coach.setTarget(vm.selectedCard?.tip, ghost: vm.ghostImage)
        }
        .onChange(of: vm.busy) {
            coach.cloudPaused = vm.busy || vm.posesBusy // previews get both fal slots; on-device cues keep running
        }
        .onChange(of: vm.posesBusy) {
            coach.cloudPaused = vm.busy || vm.posesBusy
        }
        .fullScreenCover(item: $vm.poseDemo) { card in PoseDemoView(card: card, original: vm.lastPhoto) }
        .fullScreenCover(isPresented: $vm.viewerOpen) {
            // Starting a generation takes you back to the camera; it runs in the tray above the shutter.
            PhotoViewer(vm: vm, accent: accent, mode: mode,
                        onGenerate: { vm.viewerOpen = false; generateNow(collapsed: false) },
                        onMakeStory: { vm.viewerOpen = false; makeStoryNow() })
        }
        .fullScreenCover(isPresented: $showLibrary, onDismiss: {
            if openViewerAfterLibrary {
                openViewerAfterLibrary = false
                vm.viewerOpen = true
            }
        }) {
            LibraryView { entry in
                vm.restore(entry)
                openViewerAfterLibrary = true
            }
        }
        // The story player opens from whichever screen is on top: here, or the photo viewer when it's open.
        .fullScreenCover(item: Binding(get: { vm.viewerOpen ? nil : vm.storyPlayer }, set: { vm.storyPlayer = $0 })) { clip in
            StoryPlayerView(clip: clip)
        }
        .task { await server.keepChecking() }
        .sheet(isPresented: $showSettings, onDismiss: { Task { await server.refresh() } }) { SettingsSheet() }
    }

    private func makeStoryNow() {
        let type = coach.typeOverride ?? coach.shootType
        let forced = coach.typeOverride != nil
        Task { await vm.makeStory(type: type, forced: forced) }
    }

    /// The shoot type to plan for: the user's pick, else what the live coach detected.
    private func generateNow(collapsed: Bool) {
        let type = coach.typeOverride ?? coach.shootType
        let forced = coach.typeOverride != nil
        Task { await vm.generate(type: type, forced: forced, collapsed: collapsed) }
    }

    @ViewBuilder private var cameraLayer: some View {
        #if targetEnvironment(simulator)
        if let frame = camera.simulatedFrame { FillImage(image: frame) } else { Color.black }
        #else
        CameraPreview(session: camera.session)
        #endif
    }

    // MARK: - Top bar: settings · what we're shooting · live suggestions on/off

    private var topBar: some View {
        VStack(spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 10) {
                    RoundIcon(systemName: "gearshape", size: 40) { showSettings = true }
                    Button {
                        showLibrary = true
                    } label: {
                        Image(systemName: "square.grid.2x2.fill")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .glassCircle()
                            .overlay(alignment: .topTrailing) {
                                if !library.entries.isEmpty {
                                    Text("\(library.entries.count)")
                                        .font(.caption2.bold()).foregroundStyle(.black)
                                        .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                                        .background(accent, in: Capsule())
                                        .offset(x: 4, y: -4)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Library of past generations")
                }
                Spacer(minLength: 0)
                ShootTypeSelector(detected: coach.shootType, selected: coach.typeOverride) { coach.setTypeOverride($0) }
                Spacer(minLength: 0)
                Button {
                    liveCues.toggle()
                } label: {
                    Image(systemName: liveCues ? "text.bubble.fill" : "text.bubble")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(liveCues ? accent : .white.opacity(0.7))
                        .frame(width: 40, height: 40)
                        .glassCircle()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(liveCues ? "Turn off live suggestions" : "Turn on live suggestions")
            }
            HStack(spacing: 6) {
                ServerBadge(state: server.state)
                Text(String(format: "$%.4f · %@", spend.dollars, liveCues ? coach.cloudStatus : "suggestions off"))
                    .font(.caption2.monospacedDigit())
                    .lineLimit(1)
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    // MARK: - Story (Video mode)

    private var storyButton: some View {
        Button {
            if !vm.storyBusy { makeStoryNow() }
        } label: {
            HStack(spacing: 8) {
                if vm.storyBusy {
                    ProgressView().tint(.black)
                    Text(vm.storyStatus.isEmpty ? "Making your story…" : vm.storyStatus).lineLimit(1)
                } else if !vm.storyStatus.isEmpty {
                    Image(systemName: "arrow.clockwise")
                    Text(vm.storyStatus).lineLimit(1)
                } else {
                    Image(systemName: "film.stack")
                    Text("Make a 5 s story")
                }
            }
            .font(.headline)
            .padding(.horizontal, 20)
            .frame(height: 48)
            .background(accent, in: Capsule())
            .foregroundStyle(.black)
        }
        .padding(.horizontal, 20)
    }

    /// Video mode: the story being rendered and the ones made this session, above the shutter. Collapsible.
    @ViewBuilder private var storiesTray: some View {
        let clips = Array(vm.stories.reversed())
        if vm.storyBusy || !clips.isEmpty {
            if vm.storiesCollapsed {
                Button {
                    vm.storiesCollapsed = false
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.up")
                        Text(vm.storyBusy ? "Story · rendering…" : "Stories · \(clips.count) ready")
                        if vm.storyBusy { ProgressView().tint(.white).scaleEffect(0.7) }
                    }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 16).frame(height: 38).glassCapsule()
                }
                .accessibilityLabel("Show stories")
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Text("Stories").font(.subheadline.bold())
                        if vm.storyBusy {
                            ProgressView().tint(.white).scaleEffect(0.8)
                            Text(vm.storyStatus).font(.caption).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                        }
                        Spacer()
                        Button {
                            vm.storiesCollapsed = true
                        } label: {
                            Image(systemName: "chevron.down").font(.subheadline.bold()).foregroundStyle(.white)
                                .frame(width: 36, height: 36).glassCircle()
                        }
                        .accessibilityLabel("Hide stories")
                    }
                    .padding(.horizontal, 16)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            if vm.storyBusy {
                                StoryTile(poster: vm.storyPoster, label: nil, rendering: true)
                            }
                            ForEach(clips) { clip in
                                Button { vm.storyPlayer = clip } label: {
                                    StoryTile(poster: clip.poster, label: clip.moveLabel, rendering: false)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Play story: \(clip.title)")
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    // MARK: - Preview cards: tabs, hide/show

    private var cardsHeader: some View {
        HStack(spacing: 10) {
            if vm.poses.isEmpty {
                Text("Angles").font(.subheadline.bold())
            } else {
                Picker("Previews", selection: Binding(
                    get: { vm.tab },
                    set: { tab in
                        if tab == .poses { Task { await vm.showPoses() } } else { vm.tab = .angles }
                    })) {
                    ForEach(DirectorViewModel.Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 190)
            }
            if vm.busy || vm.posesBusy { ProgressView().tint(.white).scaleEffect(0.8) }
            Spacer()
            Button {
                vm.cardsCollapsed = true
            } label: {
                Image(systemName: "chevron.down").font(.subheadline.bold()).foregroundStyle(.white)
                    .frame(width: 36, height: 36).glassCircle()
            }
            .accessibilityLabel("Hide previews")
        }
        .padding(.horizontal, 16)
    }

    private var collapsedCardsBar: some View {
        Button {
            vm.cardsCollapsed = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.up")
                Text("Previews · \(vm.readyCount)/\(vm.totalCount) ready")
                if vm.busy || vm.posesBusy { ProgressView().tint(.white).scaleEffect(0.7) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(height: 38)
            .glassCapsule()
        }
        .accessibilityLabel("Show previews")
    }

    // MARK: - Bottom panel

    private var bottomPanel: some View {
        VStack(spacing: 12) {
            if mode == .video {
                storiesTray
            } else if !vm.cards.isEmpty {
                if vm.cardsCollapsed {
                    collapsedCardsBar.transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    VStack(spacing: 8) {
                        cardsHeader
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                if vm.tab == .angles {
                                    ForEach(vm.cards) { card in
                                        PreviewCard(title: card.tip.title, image: card.image, ms: card.ms, failed: card.failed != nil,
                                                    isSelected: vm.selectedID == card.id, accent: accent)
                                            .onTapGesture { vm.toggle(card) }
                                    }
                                } else {
                                    ForEach(vm.poses) { card in
                                        PreviewCard(title: card.pose.title, image: card.image, ms: card.ms, failed: card.failed != nil,
                                                    waiting: !card.started, isSelected: false, accent: accent)
                                            .onTapGesture { vm.openPose(card) }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }

            if vm.selectedID != nil {
                HStack(spacing: 10) {
                    Image(systemName: "circle.lefthalf.filled").foregroundStyle(.secondary)
                    Slider(value: $vm.ghostOpacity, in: 0...0.8).tint(accent)
                    if let score = coach.matchScore {
                        Text("Match \(Int(score * 100))%")
                            .font(.caption.monospacedDigit().bold())
                            .foregroundStyle(score > 0.75 ? .green : .white)
                    }
                }
                .padding(.horizontal, 24)
            }

            if mode == .video, vm.lastPhoto != nil, !vm.storyBusy, vm.showStoryPrompt || !vm.storyStatus.isEmpty {
                storyButton.transition(.scale.combined(with: .opacity))
            }

            if camera.zoomPresets.count > 1 {
                ZoomRow(presets: camera.zoomPresets, current: camera.displayZoom, accent: accent) { camera.setZoom($0) }
            }

            HStack {
                // The last photo: opens it full screen, with "Generate better angles" and before/after.
                Button {
                    vm.viewerOpen = true
                } label: {
                    Group {
                        if let photo = vm.lastPhoto {
                            Image(uiImage: photo).resizable().scaledToFill()
                        } else {
                            Image(systemName: "photo.on.rectangle").font(.title3).foregroundStyle(.white.opacity(0.8))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Color.white.opacity(0.12))
                        }
                    }
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.6), lineWidth: 1))
                    .overlay(alignment: .topTrailing) {
                        if vm.busy || vm.storyBusy { ProgressView().tint(.white).scaleEffect(0.6).padding(2) }
                    }
                }
                .accessibilityLabel(vm.lastPhoto == nil ? "Choose a photo" : "Open the last photo")

                Spacer()

                Button {
                    Task {
                        await vm.shoot(camera: camera)
                        if mode == .video {
                            vm.showStoryPrompt = true // a story costs ~$0.40, so it waits for your tap
                        } else if autoGenerate {
                            // Start planning + rendering right away, hidden: by the time you open the photo,
                            // the previews are already on their way.
                            generateNow(collapsed: true)
                        }
                    }
                } label: {
                    Circle()
                        .strokeBorder(.white, lineWidth: 4)
                        .background(Circle().fill(mode == .video ? Color.red : .white.opacity(0.85)).padding(mode == .video ? 12 : 7))
                        .overlay {
                            if mode == .video { Image(systemName: "sparkles").font(.title3.bold()).foregroundStyle(.white) }
                        }
                        .frame(width: 78, height: 78)
                        .animation(.spring(duration: 0.25), value: mode)
                }
                .accessibilityLabel(mode == .video ? "Take the photo for a story" : "Take photo")

                Spacer()

                // Flip between the back camera and the selfie camera.
                RoundIcon(systemName: "arrow.triangle.2.circlepath.camera", size: 52) { camera.flip() }
                    .accessibilityLabel(camera.position == .back ? "Switch to the front camera" : "Switch to the back camera")
            }
            .padding(.horizontal, 28)

            ModeSwitch(mode: mode) { captureMode = $0.rawValue }
        }
        .padding(.top, 24)
        .padding(.bottom, 8)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .center).ignoresSafeArea())
    }
}

/// A 9:16 story thumbnail in the camera tray: a play badge when ready, a spinner while it renders.
struct StoryTile: View {
    let poster: UIImage?
    let label: String?
    let rendering: Bool

    var body: some View {
        ZStack {
            if let poster {
                Image(uiImage: poster).resizable().scaledToFill()
            } else {
                Color.white.opacity(0.1)
            }
            if rendering {
                Color.black.opacity(0.45)
                ProgressView().tint(.white)
            } else {
                Image(systemName: "play.circle.fill").font(.title).foregroundStyle(.white).shadow(radius: 3)
            }
        }
        .frame(width: 76, height: 135)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.7), lineWidth: 1))
        .overlay(alignment: .bottom) {
            if let label {
            Text(label).font(.caption2.bold()).foregroundStyle(.white).lineLimit(1)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(.black.opacity(0.6), in: Capsule()).padding(5)
            }
        }
    }
}

// MARK: - Server badge: never demo MOCK data by accident

struct ServerBadge: View {
    let state: ServerStatus.State
    var body: some View {
        let (text, color): (String, Color) = {
            switch state {
            case .checking: return ("…", .gray)
            case .live: return ("LIVE", .green)
            case .mock: return ("MOCK", .orange)
            case .offline: return ("OFFLINE", .red)
            }
        }()
        Text(text)
            .font(.system(size: 9, weight: .heavy))
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(color.opacity(0.85), in: Capsule())
            .foregroundStyle(.black)
    }
}

// MARK: - Cue pill

struct CuePill: View {
    let cue: Cue
    let accent: Color
    let onZoom: (CGFloat) -> Void

    var body: some View {
        let tappable = cue.kind == .zoom && cue.zoom != nil
        Button {
            if let zoom = cue.zoom { onZoom(zoom) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: cue.icon)
                    .font(.headline)
                    .foregroundStyle(cue.kind == .ok ? .green : accent)
                Text(cue.text)
                    .font(.headline)
                    .foregroundStyle(.white)
                if tappable {
                    Text("TAP").font(.caption2.bold()).foregroundStyle(.black)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(accent, in: Capsule())
                }
                if cue.source == .cloud {
                    Image(systemName: "sparkle").font(.caption2).foregroundStyle(.white.opacity(0.6))
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .glassCapsule()
        }
        .buttonStyle(.plain)
        .disabled(!tappable)
        .id(cue.text)
        .transition(.asymmetric(insertion: .scale(scale: 0.9).combined(with: .opacity), removal: .opacity))
        .accessibilityLabel(cue.text)
    }
}

// MARK: - Preview card (image + short title only: the picture is the guidance)

struct PreviewCard: View {
    let title: String
    let image: UIImage?
    let ms: Double?
    let failed: Bool
    var waiting = false // not started yet (poses render when their tab opens)
    let isSelected: Bool
    let accent: Color

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if failed {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise.circle").font(.title2)
                        Text("Timed out or failed\nTap to retry").font(.caption2).multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.white.opacity(0.75))
                } else if waiting {
                    Image(systemName: "figure.stand").font(.largeTitle).foregroundStyle(.white.opacity(0.4))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: 132, height: 176)
            .background(Color.white.opacity(0.08))
            .clipped()

            Text(title)
                .font(.caption.bold())
                .lineLimit(2)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(6)
        }
        .overlay(alignment: .topTrailing) {
            if let ms {
                Text(String(format: "%.1fs", ms / 1000))
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(isSelected ? accent : .white.opacity(0.2), lineWidth: isSelected ? 3 : 1))
    }
}


// MARK: - What are we shooting? (top bar; replaces the app name)

struct ShootTypeSelector: View {
    let detected: ShootType?
    let selected: ShootType?        // nil = Auto
    let onSelect: (ShootType?) -> Void

    var body: some View {
        HStack(spacing: 2) {
            segment(label: "Auto", icon: "wand.and.stars", isOn: selected == nil) { onSelect(nil) }
            ForEach(ShootType.allCases) { type in
                // In Auto, the detected type gets a soft highlight so you can see what the app thinks.
                segment(label: type.label, icon: type.icon, isOn: selected == type,
                        isDetected: selected == nil && detected == type) { onSelect(type) }
            }
        }
        .padding(3)
        .glassCapsule()
    }

    private func segment(label: String, icon: String, isOn: Bool, isDetected: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.caption2)
                if isOn || isDetected { Text(label).font(.caption.weight(.semibold)).lineLimit(1) }
            }
            .foregroundStyle(isOn ? .black : .white)
            .padding(.horizontal, isOn || isDetected ? 10 : 9)
            .frame(height: 32)
            .background {
                if isOn { Capsule().fill(ContentView.accent) }
                else if isDetected { Capsule().strokeBorder(ContentView.accent, lineWidth: 1.5) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label + (isOn ? ", selected" : isDetected ? ", detected" : ""))
    }
}

// MARK: - Before / after: drag the divider across the picture

struct BeforeAfterView: View {
    let before: UIImage
    let after: UIImage
    var afterLabel = "AFTER"
    @State private var split: CGFloat = 0.5

    var body: some View {
        GeometryReader { geo in
            let rect = Self.fitRect(for: after.size, in: geo.size)
            ZStack(alignment: .topLeading) {
                Image(uiImage: after).resizable().scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                // The original, shown left of the divider.
                Image(uiImage: before).resizable().scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: rect.minX + rect.width * split)
                    }
                // Divider + handle
                let x = rect.minX + rect.width * split
                Rectangle().fill(.white).frame(width: 2, height: rect.height)
                    .offset(x: x - 1, y: rect.minY)
                Image(systemName: "arrow.left.and.right")
                    .font(.caption.bold()).foregroundStyle(.black)
                    .frame(width: 34, height: 34).background(.white, in: Circle())
                    .offset(x: x - 17, y: rect.midY - 17)
                label("BEFORE").offset(x: rect.minX + 10, y: rect.minY + 10)
                label(afterLabel).frame(width: rect.width - 20, alignment: .trailing)
                    .offset(x: rect.minX + 10, y: rect.minY + 10)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                split = min(1, max(0, (g.location.x - rect.minX) / max(rect.width, 1)))
            })
        }
        .accessibilityElement()
        .accessibilityLabel("Before and after comparison")
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.caption2.bold()).padding(.horizontal, 8).padding(.vertical, 4)
            .background(.black.opacity(0.6), in: Capsule()).foregroundStyle(.white)
    }

    /// Where an aspect-fit image of `size` lands inside `box`.
    static func fitRect(for size: CGSize, in box: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: box) }
        let scale = min(box.width / size.width, box.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }
}

// MARK: - Photo viewer (tap the thumbnail): the shot, Generate, and before/after per preview

struct PhotoViewer: View {
    @ObservedObject var vm: DirectorViewModel
    let accent: Color
    var mode: CaptureMode = .photo
    let onGenerate: () -> Void
    var onMakeStory: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var pickedItem: PhotosPickerItem?
    @State private var compareID: UUID?   // a preview (angle or pose) shown against the original
    @State private var savedID: UUID?     // last preview saved to Photos (only when you ask)

    private struct Result: Identifiable { let id: UUID; let title: String; let image: UIImage?; let isPose: Bool; let failed: Bool }

    private var results: [Result] {
        guard vm.hasPreviewsForPhoto else { return [] }
        return vm.cards.map { Result(id: $0.id, title: $0.tip.title, image: $0.image, isPose: false, failed: $0.failed != nil) }
            + vm.poses.filter(\.started).map { Result(id: $0.id, title: $0.pose.title, image: $0.image, isPose: true, failed: $0.failed != nil) }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40).glassCircle()
                }
                Spacer()
                PhotosPicker(selection: $pickedItem, matching: .images) {
                    Label("Photos", systemImage: "photo.on.rectangle").font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).frame(height: 40).glassCapsule()
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)

            // The photo, or a preview against it.
            Group {
                if let photo = vm.lastPhoto {
                    if let id = compareID, let item = results.first(where: { $0.id == id }), let image = item.image {
                        BeforeAfterView(before: photo, after: image, afterLabel: item.title.uppercased())
                    } else {
                        Image(uiImage: photo).resizable().scaledToFit()
                    }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "camera").font(.largeTitle)
                        Text("Take a photo, or pick one from the library.").foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if vm.lastPhoto != nil {
                if mode == .video { storyBottom } else { bottom }
            }
        }
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .fullScreenCover(item: $vm.storyPlayer) { clip in StoryPlayerView(clip: clip) }
        .onChange(of: pickedItem) {
            guard let item = pickedItem else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    compareID = nil
                    vm.usePicked(image)
                }
                pickedItem = nil
            }
        }
    }

    /// Video mode: make a 5 s story from this photo, or replay the ones already made.
    @ViewBuilder private var storyBottom: some View {
        VStack(spacing: 10) {
            if !vm.storiesForPhoto.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(vm.storiesForPhoto) { clip in
                            Button { vm.storyPlayer = clip } label: {
                                ZStack {
                                    Image(uiImage: clip.poster).resizable().scaledToFill()
                                        .frame(width: 72, height: 128).clipShape(RoundedRectangle(cornerRadius: 10))
                                    Image(systemName: "play.circle.fill").font(.title).foregroundStyle(.white)
                                }
                                .overlay(alignment: .bottom) {
                                    Text(clip.moveLabel).font(.caption2.bold()).padding(4)
                                        .background(.black.opacity(0.6), in: Capsule()).padding(4)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            Button(action: { if !vm.storyBusy { onMakeStory() } }) {
                HStack(spacing: 8) {
                    if vm.storyBusy { ProgressView().tint(.black) } else { Image(systemName: "film.stack") }
                    Text(vm.storyBusy ? (vm.storyStatus.isEmpty ? "Making your story…" : vm.storyStatus)
                                      : vm.storiesForPhoto.isEmpty ? "Make a 5 s story" : "Make another story")
                        .lineLimit(1)
                }
                .font(.headline).padding(.horizontal, 22).frame(height: 50)
                .background(accent, in: Capsule()).foregroundStyle(.black)
            }
            .padding(.horizontal, 20)
            Text("Vertical 9:16 · the app picks the camera move for this shot").font(.caption).foregroundStyle(.white.opacity(0.6))
        }
        .padding(.bottom, 10)
    }

    @ViewBuilder private var bottom: some View {
        if !vm.hasPreviewsForPhoto {
            Button(action: onGenerate) {
                Label("Generate better angles", systemImage: "sparkles")
                    .font(.headline).padding(.horizontal, 22).frame(height: 50)
                    .background(accent, in: Capsule()).foregroundStyle(.black)
            }
            .padding(.bottom, 12)
        } else {
            VStack(spacing: 8) {
                HStack {
                    Text(compareID == nil ? "Tap a preview to compare it with your photo" : "Drag across the picture to compare")
                        .font(.caption).foregroundStyle(.white.opacity(0.75))
                    Spacer()
                    if vm.busy || vm.posesBusy { ProgressView().tint(.white).scaleEffect(0.8) }
                    if !vm.poses.isEmpty, vm.poses.contains(where: { !$0.started }) {
                        Button {
                            Task { await vm.showPoses() }
                        } label: {
                            Label("Poses", systemImage: "figure.stand").font(.caption.bold())
                                .padding(.horizontal, 10).frame(height: 30).background(accent, in: Capsule()).foregroundStyle(.black)
                        }
                    }
                }
                .padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(results) { item in
                            PreviewCard(title: (item.isPose ? "Pose · " : "") + item.title, image: item.image, ms: nil,
                                        failed: item.failed, isSelected: compareID == item.id, accent: accent)
                                .scaleEffect(0.8).frame(width: 106, height: 141)
                                .onTapGesture {
                                    if item.image != nil {
                                        compareID = (compareID == item.id ? nil : item.id)
                                    } else if item.failed {
                                        if let card = vm.cards.first(where: { $0.id == item.id }) { vm.retry(card) }
                                        else if let pose = vm.poses.first(where: { $0.id == item.id }) { vm.openPose(pose) }
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                if let id = compareID, let item = results.first(where: { $0.id == id }), let image = item.image {
                    Button {
                        Task { savedID = await DirectorViewModel.save(image) ? id : nil }
                    } label: {
                        Label(savedID == id ? "Saved to Photos" : "Save to Photos",
                              systemImage: savedID == id ? "checkmark" : "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(height: 36).glassCapsule()
                    }
                    .buttonStyle(.plain)
                    .disabled(savedID == id)
                }
                if let id = compareID, let card = vm.cards.first(where: { $0.id == id }), card.image != nil {
                    Button {
                        if vm.selectedID != id { vm.toggle(card) }
                        vm.tab = .angles          // show the chosen angle on the camera screen
                        vm.cardsCollapsed = false
                        dismiss()
                    } label: {
                        Label("Match this angle", systemImage: "camera.viewfinder")
                            .font(.headline).padding(.horizontal, 20).frame(height: 46)
                            .background(accent, in: Capsule()).foregroundStyle(.black)
                    }
                }
            }
            .padding(.bottom, 8)
        }
    }
}

// MARK: - Pose demo (full screen: turn the phone around and show your subject)

struct PoseDemoView: View {
    let card: DirectorViewModel.PoseCard
    let original: UIImage?
    @Environment(\.dismiss) private var dismiss
    @State private var comparing = false

    var body: some View {
        VStack(spacing: 0) {
            // The picture gets all the room above the text, so nothing covers the person.
            Group {
                if comparing, let original, let pose = card.image {
                    BeforeAfterView(before: original, after: pose, afterLabel: "POSE")
                } else if let image = card.image {
                    Image(uiImage: image).resizable().scaledToFit()
                        .overlay(alignment: .topLeading) {
                            Text("SHOW THIS TO YOUR SUBJECT")
                                .font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 5)
                                .background(.black.opacity(0.6), in: Capsule()).padding(12)
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 10) {
                Text(card.pose.title).font(.largeTitle.bold())
                Text(card.pose.prompt).font(.body).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85))
                HStack(spacing: 12) {
                    Button {
                        comparing.toggle()
                    } label: {
                        Label(comparing ? "Pose only" : "Compare", systemImage: comparing ? "figure.stand" : "rectangle.split.2x1")
                            .padding(.horizontal, 16).frame(height: 44).glassCapsule()
                    }
                    Button {
                        dismiss()
                    } label: {
                        Text("Done").bold().padding(.horizontal, 24).frame(height: 44)
                            .background(ContentView.accent, in: Capsule()).foregroundStyle(.black)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden()
    }
}

// MARK: - Small pieces

struct ZoomRow: View {
    static func label(_ zoom: CGFloat) -> String {
        if zoom < 1 { return String(format: ".%d", Int((zoom * 10).rounded())) }
        return zoom == zoom.rounded() ? "\(Int(zoom))" : String(format: "%.1f", zoom)
    }

    let presets: [CGFloat]
    let current: CGFloat
    let accent: Color
    let onSelect: (CGFloat) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(presets, id: \.self) { zoom in
                let selected = abs(zoom - current) < 0.01
                Button {
                    onSelect(zoom)
                } label: {
                    Text(Self.label(zoom) + (selected ? "x" : ""))
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(selected ? accent : .white)
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.45), in: Circle())
                }
            }
        }
        .padding(4)
        .background(.black.opacity(0.25), in: Capsule())
    }
}

struct RoundIcon: View {
    let systemName: String
    var size: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .glassCircle()
        }
        .buttonStyle(.plain)
    }
}

/// Aspect-fill image that matches the camera preview's framing.
struct FillImage: View {
    let image: UIImage
    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
        }
    }
}

struct ThirdsGrid: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width, h = geo.size.height
                for i in 1...2 {
                    let x = w * CGFloat(i) / 3, y = h * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: h))
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: w, y: y))
                }
            }
            .stroke(.white.opacity(0.22), lineWidth: 1)
        }
    }
}

/// A short line that stays level with the world; turns yellow when the phone is level.
struct LevelIndicator: View {
    let roll: Double
    var body: some View {
        let level = abs(roll) < 1.5
        HStack(spacing: 0) {
            Rectangle().frame(width: 36, height: 2)
            Rectangle().frame(width: 40, height: 2).opacity(0)
            Rectangle().frame(width: 36, height: 2)
        }
        .foregroundStyle(level ? ContentView.accent : .white.opacity(0.7))
        .rotationEffect(.degrees(level ? 0 : -roll))
        .animation(.linear(duration: 0.1), value: roll)
    }
}

/// Shows what the on-device Vision models see (eye button). Useful in the demo.
struct DebugOverlay: View {
    let geometry: SceneGeometry
    var body: some View {
        GeometryReader { geo in
            let frame = Self.feedRect(in: geo.size)
            ZStack(alignment: .topLeading) {
                if let s = geometry.subject {
                    Rectangle()
                        .stroke(.green, lineWidth: 2)
                        .frame(width: s.width * frame.width, height: s.height * frame.height)
                        .offset(x: frame.minX + s.minX * frame.width, y: frame.minY + s.minY * frame.height)
                }
                if let f = geometry.face {
                    Rectangle()
                        .stroke(.yellow, lineWidth: 2)
                        .frame(width: f.width * frame.width, height: f.height * frame.height)
                        .offset(x: frame.minX + f.minX * frame.width, y: frame.minY + f.minY * frame.height)
                }
            }
        }
    }

    /// The 3:4 camera feed, aspect-filled into the screen.
    static func feedRect(in size: CGSize) -> CGRect {
        let aspect: CGFloat = 3.0 / 4.0
        var w = size.width, h = size.width / aspect
        if h < size.height { h = size.height; w = h * aspect }
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }
}

struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var url = UserDefaults.standard.string(forKey: "serverURL") ?? ""
    @ObservedObject private var server = ServerStatus.shared
    @AppStorage("autoGenerate") private var autoGenerate = true
    @AppStorage("showDebug") private var showDebug = false

    private var statusText: String {
        switch server.state {
        case .checking: return "Checking…"
        case .live: return "LIVE (real fal calls)"
        case .mock: return "MOCK (canned data)"
        case .offline(let why): return "Offline: \(why)"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://xxxx.trycloudflare.com", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Server URL")
                } footer: {
                    Text("Optional. Leave empty: the app tries your Mac's server, then the cloud server.")
                }
                Section("Server") {
                    LabeledContent("Status", value: statusText)
                    if !server.activeHost.isEmpty { LabeledContent("Using", value: server.activeHost) }
                    if let m = server.models {
                        LabeledContent("Live cues", value: m.live ?? "-")
                        LabeledContent("Director", value: m.director ?? "-")
                        LabeledContent("Previews", value: m.preview ?? "-")
                    }
                    Button("Check again") { Task { await server.refresh() } }
                }
                Section {
                    Toggle("Start previews at the shutter", isOn: $autoGenerate)
                    Toggle("Show what Vision sees", isOn: $showDebug)
                } footer: {
                    Text("Starting at the shutter makes previews appear much sooner; it costs about $0.035 per photo even if you don't open them.")
                }
                Section("Session") {
                    LabeledContent("Session id", value: String(API.sessionID.prefix(8)))
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        UserDefaults.standard.set(url.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "serverURL")
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Liquid Glass on iOS 26+, material before that

extension View {
    @ViewBuilder func glassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(.black.opacity(0.35)), in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
        }
    }

    @ViewBuilder func glassCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(.black.opacity(0.2)), in: Circle())
        } else {
            self.background(.ultraThinMaterial, in: Circle())
        }
    }
}

// MARK: - Photo / Video switch (under the shutter, like the iOS Camera app: tap a word or swipe)

enum CaptureMode: String { case photo, video }

struct ModeSwitch: View {
    let mode: CaptureMode
    let onChange: (CaptureMode) -> Void

    var body: some View {
        HStack(spacing: 22) {
            item("PHOTO", .photo)
            item("VIDEO", .video)
        }
        .font(.footnote.weight(.bold))
        .padding(.horizontal, 16)
        .frame(height: 34)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 20).onEnded { g in
            if g.translation.width < -20 { onChange(.video) } else if g.translation.width > 20 { onChange(.photo) }
        })
    }

    private func item(_ title: String, _ value: CaptureMode) -> some View {
        Button { onChange(value) } label: {
            Text(title)
                .foregroundStyle(mode == value ? ContentView.accent : .white.opacity(0.8))
                .padding(.vertical, 6)
                .overlay(alignment: .bottom) {
                    if mode == value { Circle().fill(ContentView.accent).frame(width: 5, height: 5).offset(y: 4) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title.capitalized + (mode == value ? ", selected" : ""))
    }
}
