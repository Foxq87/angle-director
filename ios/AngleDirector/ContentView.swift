import PhotosUI
import SwiftUI

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var coach = LiveCoach()
    @StateObject private var vm = DirectorViewModel()
    @ObservedObject private var spend = Spend.shared
    @ObservedObject private var server = ServerStatus.shared
    @State private var pickedItem: PhotosPickerItem?

    @State private var showDebug = false
    @State private var showSettings = false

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
                CuePill(cue: coach.cue, accent: accent) { zoom in camera.setZoom(zoom) }
                ShootTypeChip(type: coach.shootType, isOverride: coach.typeOverride != nil) { coach.setTypeOverride($0) }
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
        .animation(.spring(duration: 0.35), value: vm.showGeneratePrompt)
        .animation(.spring(duration: 0.35), value: coach.cue)
        .animation(.spring(duration: 0.3), value: vm.cardsCollapsed)
        .onAppear {
            camera.start()
            coach.start(camera: camera)
        }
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
        .task { await server.keepChecking() }
        .sheet(isPresented: $showSettings, onDismiss: { Task { await server.refresh() } }) { SettingsSheet() }
        .onChange(of: pickedItem) {
            guard let item = pickedItem else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    vm.usePicked(image)
                }
                pickedItem = nil
            }
        }
    }

    @ViewBuilder private var cameraLayer: some View {
        #if targetEnvironment(simulator)
        if let frame = camera.simulatedFrame { FillImage(image: frame) } else { Color.black }
        #else
        CameraPreview(session: camera.session)
        #endif
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            RoundIcon(systemName: "gearshape") { showSettings = true }
            Spacer()
            VStack(spacing: 1) {
                HStack(spacing: 6) {
                    (Text("Angle").bold() + Text("Director").bold().foregroundColor(accent)).font(.subheadline)
                    ServerBadge(state: server.state)
                }
                Text(String(format: "$%.4f · %d calls · %@", spend.dollars, spend.calls, coach.cloudStatus))
                    .font(.caption2.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
            PhotosPicker(selection: $pickedItem, matching: .images) {
                Image(systemName: "photo.on.rectangle")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .accessibilityLabel("Use a photo from the library")
            RoundIcon(systemName: showDebug ? "eye.fill" : "eye") { showDebug.toggle() }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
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
            if !vm.cards.isEmpty {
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

            if vm.showGeneratePrompt {
                Button {
                    Task { await vm.generate(type: coach.typeOverride ?? coach.shootType, forced: coach.typeOverride != nil) }
                } label: {
                    Label("Generate better angles", systemImage: "sparkles")
                        .font(.headline)
                        .padding(.horizontal, 20)
                        .frame(height: 48)
                        .background(accent, in: Capsule())
                        .foregroundStyle(.black)
                }
                .transition(.scale.combined(with: .opacity))
            }

            ZoomRow(presets: camera.zoomPresets, current: camera.displayZoom, accent: accent) { camera.setZoom($0) }

            HStack {
                Button {
                    if vm.lastPhoto != nil { vm.showGeneratePrompt.toggle() }
                } label: {
                    Group {
                        if let photo = vm.lastPhoto {
                            Image(uiImage: photo).resizable().scaledToFill()
                        } else {
                            Color.white.opacity(0.12)
                        }
                    }
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.6), lineWidth: 1))
                }

                Spacer()

                Button {
                    Task { await vm.shoot(camera: camera) }
                } label: {
                    Circle()
                        .strokeBorder(.white, lineWidth: 4)
                        .background(Circle().fill(.white.opacity(0.85)).padding(7))
                        .frame(width: 78, height: 78)
                }
                .accessibilityLabel("Take photo")

                Spacer()

                Group {
                    if vm.busy {
                        ProgressView().tint(.white).frame(width: 52, height: 52)
                    } else if !vm.cards.isEmpty {
                        RoundIcon(systemName: "xmark", size: 52) { vm.clear() }
                    } else {
                        Color.clear.frame(width: 52, height: 52)
                    }
                }
            }
            .padding(.horizontal, 28)
        }
        .padding(.top, 24)
        .padding(.bottom, 8)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .center).ignoresSafeArea())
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
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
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

// MARK: - Shoot type chip (auto-detected; tap to set it yourself)

struct ShootTypeChip: View {
    let type: ShootType?
    let isOverride: Bool
    let onSelect: (ShootType?) -> Void
    // State-driven dialog: a SwiftUI Menu gets dismissed by the camera UI's constant re-renders.
    @State private var choosing = false

    var body: some View {
        Button {
            print("[ui] shoot type chip tapped")
            choosing = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: type?.icon ?? "viewfinder")
                Text(type?.label ?? "Detecting…")
                Text(isOverride ? "· set" : "· auto").foregroundStyle(.white.opacity(0.6))
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .glassCapsule()
        }
        .buttonStyle(.plain)
        .confirmationDialog("What are you shooting?", isPresented: $choosing, titleVisibility: .visible) {
            Button("Auto (detect it)") { onSelect(nil) }
            ForEach(ShootType.allCases) { t in
                Button(t.label) { onSelect(t) }
            }
        }
        .accessibilityLabel("Shoot type: \(type?.label ?? "detecting"). Tap to change")
    }
}

// MARK: - Pose demo (full screen: turn the phone around and show your subject)

struct PoseDemoView: View {
    let card: DirectorViewModel.PoseCard
    let original: UIImage?
    @Environment(\.dismiss) private var dismiss
    @State private var showOriginal = false

    var body: some View {
        VStack(spacing: 0) {
            // The picture gets all the room above the text, so nothing covers the person.
            Group {
                if let image = showOriginal ? original : card.image {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                Text(showOriginal ? "BEFORE" : "SHOW THIS TO YOUR SUBJECT")
                    .font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.6), in: Capsule()).padding(12)
            }
            VStack(spacing: 10) {
                Text(card.pose.title).font(.largeTitle.bold())
                Text(card.pose.prompt).font(.body).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85))
                HStack(spacing: 12) {
                    Button {
                        showOriginal.toggle()
                    } label: {
                        Label(showOriginal ? "Show pose" : "Before", systemImage: "arrow.left.arrow.right")
                            .padding(.horizontal, 16).frame(height: 44).glassCapsule()
                    }
                    Button {
                        dismiss()
                    } label: {
                        Text("Done").bold().padding(.horizontal, 24).frame(height: 44)
                            .background(ContentView.accent, in: Capsule()).foregroundStyle(.black)
                    }
                }
                .foregroundStyle(.white)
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
                    Text(zoom < 1 ? ".5" : "\(Int(zoom))" + (selected ? "x" : ""))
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
