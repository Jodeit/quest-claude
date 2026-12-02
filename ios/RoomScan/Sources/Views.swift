import QuickLook
import RoomPlan
import SwiftUI
import simd

struct HomeView: View {
    @EnvironmentObject private var settings: ServerSettings
    @EnvironmentObject private var library: ScanLibrary
    @State private var showSettings = false
    @State private var session: ScanSession?
    @State private var homePlan: URL?
    @State private var homeDollhouse: [SavedScan]?
    @State private var homeError: String?
    @State private var feedback: [URL] = FeedbackRecorder.sessions()

    var body: some View {
        NavigationStack {
            List {
                if !RoomCaptureSession.isSupported {
                    Section {
                        Label("This device can't scan rooms. RoomPlan needs an iPhone Pro or iPad Pro with LiDAR.",
                              systemImage: "exclamationmark.triangle")
                    }
                }
                Section {
                    // One tap into the camera; the room is named on the scan screen, if at all.
                    Button(action: start) { ScanHero(first: library.scans.isEmpty) }
                        .buttonStyle(PressScale())
                        .disabled(!RoomCaptureSession.isSupported)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                // (The server's settings are behind the gear at the top: as a row of their own here they
                // were more prominent than an organizer's quick visit needs.)
                if !library.homes.isEmpty {
                    Section("Homes") {
                        ForEach(library.homes, id: \.first!.id) { rooms in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(rooms.map(\.name).joined(separator: " · ")).font(.subheadline)
                                HStack(spacing: 20) {
                                    Button {
                                        do { homePlan = try library.homePlan(rooms) } catch {
                                            homeError = "Couldn't draw the home plan: \(error.localizedDescription)"
                                        }
                                    } label: { Label("Home plan", systemImage: "house") }
                                    Button {
                                        homeDollhouse = rooms
                                    } label: { Label("Home 3D", systemImage: "cube.transparent") }
                                }
                                .buttonStyle(.borderless)
                                .font(.caption)
                            }
                        }
                        if let homeError { Text(homeError).font(.caption).foregroundStyle(.red) }
                    }
                }
                // Feedback sessions go with their scans now (a "Feedback" tag, shared from the scan's menu);
                // only those with no scan (a scan cancelled, say) are listed on their own.
                let unlinked = feedback.filter { dir in !library.scans.contains { $0.feedbackFolder == dir } }
                if !unlinked.isEmpty {
                    FeedbackSessionsSection(sessions: Binding(get: { unlinked }, set: { _ in feedback = FeedbackRecorder.sessions() }))
                }
                Section("Scans") {
                    if library.scans.isEmpty {
                        Text("Nothing scanned yet.").foregroundStyle(.secondary)
                    }
                    ForEach(library.scans) { scan in
                        ScanRow(scan: scan)
                    }
                    .onDelete { offsets in
                        offsets.map { library.scans[$0] }.forEach(library.delete)
                        feedback = FeedbackRecorder.sessions()  // else its session lingered, listed as scanless
                    }
                }
            }
            .navigationTitle("RoomScan")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                            .accessibilityLabel(settings.client == nil ? "Settings: no server set" : "Settings: \(serverLabel)")
                    }
                }
            }
            .quickLookPreview($homePlan)
            .fullScreenCover(isPresented: Binding(get: { homeDollhouse != nil }, set: { if !$0 { homeDollhouse = nil } })) {
                if let rooms = homeDollhouse { DollhouseView(scans: rooms) }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .fullScreenCover(item: $session, onDismiss: { feedback = FeedbackRecorder.sessions() }) { s in
                ScanScreen(session: s) { session = nil }
            }
        }
    }

    private var serverLabel: String {
        let host = settings.client?.base.host ?? ""
        return settings.liveUpdates ? "Live to \(host)" : "Sending to \(host)"
    }

    private func start() {
        // "Room 3": a placeholder the scan screen offers to replace (tap the name).
        let taken = Set(library.scans.map(\.name))
        var n = library.scans.count + 1
        while taken.contains("Room \(n)") { n += 1 }
        session = ScanSession(name: "Room \(n)", settings: settings, library: library)
    }
}

/// The home screen's way in: big, bright, and saying what happens next.
struct ScanHero: View {
    let first: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().fill(.white.opacity(0.22)).frame(width: 60, height: 60)
                Image(systemName: "viewfinder")
                    .font(.system(size: 28, weight: .semibold))
                    .symbolEffect(.pulse, isActive: enabled)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(first ? "Scan your first room" : "Scan a room").font(.title3.weight(.bold))
                Text("Walk round the edge with the phone up. A couple of minutes; it tells you where to point.")
                    .font(.subheadline)
                    .opacity(0.9)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.headline).opacity(0.8)
        }
        .foregroundStyle(.white)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: enabled ? [Color(red: 0.16, green: 0.45, blue: 1), Color(red: 0.42, green: 0.25, blue: 0.95)]
                                           : [.gray, .gray.opacity(0.7)],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

struct ScanRow: View {
    @EnvironmentObject private var settings: ServerSettings
    @EnvironmentObject private var library: ScanLibrary
    let scan: SavedScan
    @State private var sending = false
    @State private var planPreview: URL?
    @State private var planError: String?
    @State private var showProducts = false
    @State private var showNames = false
    @State private var bundleURL: URL?
    @State private var makingTwin = false
    @State private var makingSplat = false
    @State private var showDollhouse = false
    @State private var showMeasurements = false
    @State private var rebuilding = false
    @State private var renaming = false
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The room itself, in 3D, rather than a row of icons (the owner); tap it to open it. Across the
            // row: 112 points wide was too small to tell the rooms apart.
            Button { showDollhouse = true } label: {
                ScanThumbnail(scan: scan).frame(maxWidth: .infinity).frame(height: 170)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(scan.name) in 3D")
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(scan.name).font(.headline)
                    Text(scan.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    Text("\(scan.walls) walls · \(scan.objects) objects" + (scan.meshTriangles != nil ? " · detailed 3D" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        if scan.uploaded {
                            Label("Sent", systemImage: "checkmark.icloud").foregroundStyle(.green)
                        }
                        // The feedback session recorded with this scan, if there was one.
                        if scan.feedbackFolder != nil {
                            Label("Feedback", systemImage: "waveform").foregroundStyle(.purple)
                        }
                    }
                    .font(.caption2.weight(.semibold))
                }
                Spacer(minLength: 0)
                Menu {
                    if !scan.uploaded, settings.client != nil {
                        Button {
                            Task { await upload() }
                        } label: { Label(sending ? "Sending…" : "Send to the server", systemImage: "icloud.and.arrow.up") }
                        .disabled(sending)
                    }
                    Button {
                        do { planPreview = try library.plan(for: scan) } catch {
                            planError = "Couldn't draw the plan: \(error.localizedDescription)"
                        }
                    } label: { Label("Plan (PDF)", systemImage: "ruler") }
                    Button {
                        showDollhouse = true
                    } label: { Label("3D", systemImage: "cube.transparent") }
                    Button {
                        showProducts = true
                    } label: { Label("Products", systemImage: "shippingbox") }
                    if let feedback = scan.feedbackFolder {
                        Button {
                            do { bundleURL = try FeedbackRecorder.zip(feedback) } catch {
                                planError = "Couldn't zip the feedback session: \(error.localizedDescription)"
                            }
                        } label: { Label("Share feedback session (.zip)", systemImage: "waveform") }
                    }
                    Button {
                        newName = scan.name
                        renaming = true
                    } label: { Label("Rename…", systemImage: "pencil") }
                    Divider()
                    Button {
                        showNames = true
                    } label: { Label("Name spots…", systemImage: "tag") }
                    Button {
                        showMeasurements = true
                    } label: { Label("Measurements…", systemImage: "ruler") }
                    Button {
                        do { bundleURL = try library.bundle(scan) } catch {
                            planError = "Couldn't zip the scan: \(error.localizedDescription)"
                        }
                    } label: { Label("Share scan bundle (.zip)", systemImage: "archivebox") }
                    Button {
                        makingTwin = true
                        let scan = scan, lib = library
                        Task {
                            let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                                Result { try TwinExport.make(scan, library: lib) }
                            }.value
                            makingTwin = false
                            switch result {
                            case let .success(url): bundleURL = url
                            case let .failure(error): planError = "Couldn't make the team twin: \(error.localizedDescription)"
                            }
                        }
                    } label: { Label(makingTwin ? "Making the team twin…" : "Share for team twin (.zip)", systemImage: "person.3") }
                    .disabled(makingTwin)
                    if library.hasFrames(scan) {
                        Button {
                            makingSplat = true
                            let scan = scan, lib = library
                            Task {
                                let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                                    Result { try SplatExport.make(scan, library: lib) }
                                }.value
                                makingSplat = false
                                switch result {
                                case let .success(url): bundleURL = url
                                case let .failure(error): planError = "Couldn't make the splat set: \(error.localizedDescription)"
                                }
                            }
                        } label: { Label(makingSplat ? "Making the splat set…" : "Share for splat training (.zip)",
                                         systemImage: "sparkles") }
                        .disabled(makingSplat)
                        Button {
                            Task {
                                rebuilding = true
                                defer { rebuilding = false }
                                do { try await library.rebuildElevations(scan) } catch {
                                    planError = "Couldn't rebuild the elevations: \(error.localizedDescription)"
                                }
                            }
                        } label: { Label(rebuilding ? "Rebuilding elevations…" : "Rebuild elevations",
                                         systemImage: "square.3.layers.3d") }
                        .disabled(rebuilding)
                    }
                    ShareLink(item: library.jsonURL(scan)) { Label("Scan (RoomPlan JSON)", systemImage: "doc") }
                    if library.hasUSDZ(scan) {
                        ShareLink(item: library.usdzURL(scan)) { Label("3D model (USDZ)", systemImage: "cube") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3)
                        .frame(width: 36, height: 36)
                        .accessibilityLabel("Actions for \(scan.name)")
                }
            }
            .buttonStyle(.borderless)
            if let err = scan.uploadError ?? planError {
                Text(err).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
        .quickLookPreview($planPreview)  // its share button sends the PDF on (Mail, AirDrop, Files)
        .sheet(isPresented: $showProducts) { ProductsView(scan: scan) }
        .sheet(isPresented: $showNames) { SpotNamesView(scan: scan) }
        .alert("Rename room", isPresented: $renaming) {
            TextField("Pantry", text: $newName)
            Button("Save") { library.rename(scan, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $bundleURL) { url in ShareSheet(items: [url]) }
        .fullScreenCover(isPresented: $showDollhouse) { DollhouseView(scans: [scan]) }
        .sheet(isPresented: $showMeasurements) { MeasurementsView(scan: scan) }
    }

    private func upload() async {
        guard let client = settings.client else { return }
        sending = true
        defer { sending = false }
        var s = scan
        do {
            let body = try library.json(for: scan)
            if let id = s.serverScanID {
                try await client.update(id, body, live: false)
            } else {
                s.serverScanID = try await client.create(body, name: s.name, live: false)
            }
            s.uploadError = nil
        } catch {
            s.uploadError = error.localizedDescription
        }
        library.update(s)
    }
}

struct ScanScreen: View {
    @ObservedObject var session: ScanSession
    let close: () -> Void
    @State private var flash = false
    @State private var confirmDone = false
    @State private var confirmFinish3D = false
    @State private var viewing3D: SavedScan?
    @State private var tapeUnit: ScanSession.UnitCheck?
    /// A unit tapped in the 3D preview: detail it, or tape it.
    @State private var pickedUnit: ScanSession.UnitCheck?
    @State private var spotName = ""
    @State private var askNext = false
    @State private var askRename = false
    @State private var nextName = ""
    @State private var renameText = ""
    @AppStorage(Dollhouse.sizesKey) private var showSizes = false

    /// The camera is live: the RoomPlan scan, or the photo-real pass after it.
    private var live: Bool { session.phase == .scanning || session.meshPassRunning }

    var body: some View {
        ZStack(alignment: .bottom) {
            RoomCaptureRepresentable(controller: session.controller)
                .ignoresSafeArea()
            if session.phase.isDone, !session.meshPassRunning, let scan = session.savedScan {
                // The room as captured, in 3D with its sizes, to look for gaps before leaving (in place of
                // RoomPlan's gray render). Redrawn once the wall photos are in.
                // In the space above the panel: full screen, most of it sat behind the panel.
                GeometryReader { geo in
                    RoomPreview(scan: scan,
                                version: "\(scan.id)-\(session.elevationNote == nil)-\(session.checklist.map(\.label))-\(session.detailed.count)",
                                units: session.checklist, detailed: session.detailed) { unit in
                        session.recorder?.event("tap", ["button": "Unit in 3D", "unit": unit.target.label])
                        pickedUnit = unit
                    }
                        .frame(height: geo.size.height * 0.62)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .ignoresSafeArea()
            }
            if session.addingSpot {
                // What Mark corner measures from: the middle of the screen.
                ZStack {
                    Circle().stroke(.white, lineWidth: 2).frame(width: 28, height: 28)
                    Rectangle().fill(.white).frame(width: 2, height: 44)
                    Rectangle().fill(.white).frame(width: 44, height: 2)
                }
                .shadow(color: .black.opacity(0.6), radius: 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
            Color.white.opacity(flash ? 0.6 : 0).ignoresSafeArea().allowsHitTesting(false)
                .onChange(of: session.photoCount) { flashOnce() }
            if live, !session.detailing, let coverage = session.coverage {
                CoverageMap(snapshot: coverage)
                    .padding()
                    // Below RoomPlan's own instruction ("Move farther away", top centre), which the
                    // map covered half of; the photo-real pass has no RoomPlan instructions.
                    .padding(.top, session.meshPassRunning ? 0 : 64)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if session.meshPassRunning, let stop = session.stop {
                StopRing(progress: stop)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            VStack(spacing: 10) {
                if live, let tip {
                    HintCard(tip: tip)
                        .id(tip.text)
                        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
                }
                panel
            }
            .animation(.snappy, value: tip?.text)
            .frame(maxWidth: 440)
            .padding()
        }
        .animation(.easeInOut(duration: 0.25), value: session.coverage == nil)
        // While scanning, beside the view; on the saved screen, up top, clear of the panel (it sat over the
        // spots list's Detail and Tape buttons).
        .overlay(alignment: live ? .trailing : .topTrailing) {
            if let rec = session.recorder {
                FeedbackControls(recorder: rec).padding(.trailing, 12)
                    .padding(.bottom, live ? 120 : 0).padding(.top, live ? 0 : 90)
            }
        }
        // Sizes on the camera view: walls' lengths, units' width × depth × height. Left side, middle:
        // clear of RoomPlan's instructions (top), the map (top right) and the stop ring (top left).
        .overlay(alignment: .leading) {
            if live {
                Button {
                    showSizes.toggle()
                    session.recorder?.event("tap", ["button": showSizes ? "Show sizes" : "Hide sizes"])
                } label: {
                    Image(systemName: showSizes ? "ruler.fill" : "ruler")
                        .font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48)
                        .background(showSizes ? AnyShapeStyle(Color.yellow.opacity(0.85)) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
                        .foregroundStyle(showSizes ? .black : .primary)
                }
                .accessibilityLabel(showSizes ? "Hide sizes" : "Show sizes")
                .padding(.leading, 12)
            }
        }
        .onAppear {
            session.controller.showSizes = showSizes
        }
        .onChange(of: showSizes) { _, on in session.controller.showSizes = on }
        .onAppear { session.recorder?.startScreens() }
        .onDisappear { session.recorder?.finish() }
        .onChange(of: tip?.text) { _, text in session.recorder?.hint(text) }
        // A tick each time RoomPlan finds something new: the scan answering back.
        .sensoryFeedback(.increase, trigger: session.counts) { old, new in new.total > old.total }
        .alert("Name the next room", isPresented: $askNext) {
            TextField("Kitchen", text: $nextName)
            Button("Scan") {
                let n = nextName.trimmingCharacters(in: .whitespaces)
                session.nextRoom(named: n.isEmpty ? "Room \(session.roomsSaved + 1)" : n)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Walk straight there with the phone up: keeping the camera going is what lets the rooms "
                 + "line up on the home plan.")
        }
        .alert("Name this room", isPresented: $askRename) {
            TextField("Living room", text: $renameText)
            Button("Save") { session.rename(to: renameText) }
            Button("Cancel", role: .cancel) {}
        }
        .fullScreenCover(item: $viewing3D) { scan in DollhouseView(scans: [scan]) }
        .onChange(of: viewing3D == nil) { _, closed in
            if closed { session.controller.resumeCamera() } else { session.controller.pauseCamera() }
        }
        .alert("Rename spot", isPresented: Binding(get: { session.nameSpot != nil }, set: { if !$0 { session.nameSpot = nil } })) {
            TextField("Shoe shelf", text: $spotName)
            Button("Save") {
                if let spot = session.nameSpot { session.renameAddedSpot(spot.id, to: spotName) }
                spotName = ""
                session.nameSpot = nil
            }
            Button("Cancel", role: .cancel) { spotName = ""; session.nameSpot = nil }
        } message: {
            Text("As the report will call it.")
        }
        // A sheet, not a confirmation dialog: on the saved screen that showed as a popover near the bottom
        // edge, and its last button (Remove spot) fell off the screen ("I didn't see an easy way to remove a spot").
        .sheet(item: $pickedUnit) { unit in
            let spot = session.addedSpot(for: unit)
            VStack(spacing: 10) {
                Text(unit.label).font(.headline).lineLimit(2).multilineTextAlignment(.center).padding(.bottom, 4)
                Button {
                    session.recorder?.event("tap", ["button": "Detail", "unit": unit.target.label])
                    pickedUnit = nil
                    session.startDetailing(from: unit)
                } label: {
                    Label(session.detailed.contains(unit.object) ? "Detail again" : "Detail", systemImage: "viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    session.recorder?.event("tap", ["button": "Tape", "unit": unit.target.label])
                    pickedUnit = nil
                    // After this sheet has gone: one sheet can't come up while another is going.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { tapeUnit = unit }
                } label: {
                    Label("Tape measurements", systemImage: "ruler").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                if let spot {
                    HStack(spacing: 10) {
                        Button {
                            session.recorder?.event("tap", ["button": "Rename spot", "unit": unit.target.label])
                            pickedUnit = nil
                            spotName = spot.name
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { session.nameSpot = spot }
                        } label: {
                            Label("Rename", systemImage: "pencil").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        Button(role: .destructive) {
                            session.recorder?.event("tap", ["button": "Remove spot", "unit": unit.target.label])
                            pickedUnit = nil
                            session.removeAddedSpot(spot.id)
                        } label: {
                            Label("Remove spot", systemImage: "trash").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .controlSize(.large)
            .padding(20)
            .presentationDetents([.height(spot == nil ? 210 : 270)])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $tapeUnit) { unit in
            if let scan = session.savedScan { MeasurementsView(scan: scan, only: unit.object) }
        }
    }

    private var panel: some View {
        VStack(spacing: 12) {
            header
            CountChips(counts: session.counts)
            if !session.serverStatus.isEmpty {
                Text(session.serverStatus).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let note = session.elevationNote, !session.meshPassRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            if session.savedLooksIncomplete, !session.meshPassRunning, let outline = session.outline {
                Label(incompleteNote(outline), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.leading)
            }
            if session.phase.isDone, !session.meshPassRunning {
                BeforeYouLeave(session: session) { tapeUnit = $0 }
            }
            if session.phase.isDone, !session.meshPassRunning, !session.previews.isEmpty {
                SpotPreviews(session: session)
            }
            controls
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 8) {
            StatusDot(phase: session.phase, meshPass: session.meshPassRunning)
            if session.phase == .scanning || session.phase == .processing
                || (session.phase.isDone && !session.meshPassRunning && !session.detailing) {
                // Scans start with a made-up name; tap it to name the room (after the save too).
                Button {
                    session.recorder?.event("tap", ["button": "Rename"])
                    renameText = session.name.hasPrefix("Room ") ? "" : session.name
                    askRename = true
                } label: {
                    HStack(spacing: 6) {
                        Text(title).font(.headline).lineLimit(1)
                        Image(systemName: "pencil").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Names the room")
            } else {
                Text(title).font(.headline).lineLimit(2)
            }
            Spacer(minLength: 8)
            if session.phase == .scanning {
                Text(session.startedAt, style: .timer)
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
            } else if session.phase == .processing {
                ProgressView()
            }
        }
    }

    @ViewBuilder private var controls: some View {
        switch session.phase {
        case .scanning:
            HStack(spacing: 12) {
                RoundIconButton(symbol: "xmark", label: "Cancel scan") {
                    session.recorder?.event("tap", ["button": "Cancel"])
                    session.cancel()
                    close()
                }
                Spacer(minLength: 0)
                ShutterButton(count: session.photoCount) {
                    session.recorder?.event("tap", ["button": "Photo"])
                    Task { await shoot() }
                }
                Spacer(minLength: 0)
                Button {
                    session.recorder?.event("tap", ["button": "Done", "weakWalls": session.coverage?.weakWalls ?? 0,
                                                    "closed": session.outline?.closed ?? false])
                    // Only an unclosed room is worth a question in the quick pass; thin wall photos aren't.
                    if !(session.outline?.closed ?? false) {
                        confirmDone = true
                    } else {
                        session.finish()
                    }
                } label: {
                    Label("Done", systemImage: "checkmark")
                        .font(.headline)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.green)
                .confirmationDialog(doneQuestion, isPresented: $confirmDone, titleVisibility: .visible) {
                    Button("Keep scanning", role: .cancel) { session.recorder?.event("tap", ["button": "Keep scanning"]) }
                    Button("Finish anyway") {
                        session.recorder?.event("tap", ["button": "Finish anyway"])
                        session.finish()
                    }
                }
            }
        case .processing:
            Text("Hold on while RoomPlan tidies up the walls.").font(.caption).foregroundStyle(.secondary)
        case .done where session.detailing:
            HStack(spacing: 10) {
                Button {
                    session.recorder?.event("tap", ["button": "Skip spot"])
                    session.skipDetail()
                } label: { Label(session.addingSpot ? "Cancel" : "Skip", systemImage: session.addingSpot ? "xmark" : "forward.end") }
                    .buttonStyle(.bordered)
                if session.addingSpot {
                    // Traced along its front edge, a point at each end and corner ("more like tracing the
                    // shelf with a polyline"): two end marks only fitted a straight shelf.
                    if session.tracePoints > 0 {
                        Button { session.undoTracePoint() } label: { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Undo point")
                    }
                    Button {
                        session.recorder?.event("tap", ["button": "Add point"])
                        session.addTracePoint()
                    } label: { Label("Add point", systemImage: "scope") }
                        .buttonStyle(.borderedProminent)
                    if session.tracePoints >= 2 {
                        Button { session.finishTrace() } label: {
                            Label("Finish", systemImage: "checkmark").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 4)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    }
                } else {
                    // A unit RoomPlan missed ("Didn't catch the shelf on the right"): stand in front of it.
                    Button {
                        session.recorder?.event("tap", ["button": "Add spot"])
                        session.startAddingSpot()
                    } label: { Label("Add spot", systemImage: "plus") }
                        .buttonStyle(.bordered)
                }
                if !session.addingSpot {  // Finish ends a trace
                    Button {
                        session.recorder?.event("tap", ["button": "Done detailing"])
                        session.finishDetailing()
                    } label: {
                        Label("Done", systemImage: "checkmark").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
            }
            .buttonBorderShape(.capsule)
        case .done where session.meshPassRunning:
            Button {
                let weak = session.coverage?.weakWalls ?? 0
                session.recorder?.event("tap", ["button": "Finish detailed 3D", "weakWalls": weak])
                // A session finished at 41% with all four walls red and nothing said: ask, as Done does.
                if weak > 0 { confirmFinish3D = true } else { session.finishMeshPass() }
            } label: {
                Label("Finish detailed 3D", systemImage: "checkmark").font(.headline).frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.green)
            .confirmationDialog(finish3DQuestion, isPresented: $confirmFinish3D, titleVisibility: .visible) {
                Button("Keep going", role: .cancel) { session.recorder?.event("tap", ["button": "Keep going"]) }
                Button("Finish anyway") {
                    session.recorder?.event("tap", ["button": "Finish detailed 3D anyway"])
                    session.finishMeshPass()
                }
            }
        case .done where session.savedLooksIncomplete:
            // A room that doesn't close: scanning it again comes first, not moving on (nor a
            // photo-real pass of half a room). The incomplete scan stays in the library.
            HStack(spacing: 10) {
                Button("Close") {
                    session.recorder?.event("tap", ["button": "Close"])
                    close()
                }.buttonStyle(.bordered)
                Button {
                    session.recorder?.event("tap", ["button": "Next room"])
                    nextName = ""
                    askNext = true
                } label: { Label("Next room", systemImage: "arrow.right") }
                    .buttonStyle(.bordered)
                Button {
                    session.recorder?.event("tap", ["button": "Scan again"])
                    session.nextRoom(named: session.name)
                } label: { Label("Scan again", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(.borderedProminent)
            }
            .buttonBorderShape(.capsule)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        case .done:
            HStack(spacing: 10) {
                Button("Close") {
                    session.recorder?.event("tap", ["button": "Close"])
                    close()
                }.buttonStyle(.bordered)
                if session.checklist.contains(where: { !session.detailed.contains($0.object) }) {
                    // After the quick pass, the units: detail the ones where product goes (the list
                    // above has a Detail per unit; this starts at the first not done and goes round).
                    Button {
                        session.recorder?.event("tap", ["button": "Detail spots"])
                        session.startDetailing()
                    } label: { Label("Detail spots", systemImage: "scope") }
                        .buttonStyle(.bordered)
                } else if session.savedScan?.meshTriangles != nil {
                    // Once the pass is done, the result: a session started the pass again 6 s after
                    // finishing it, apparently looking for it (the status line said "Open 3D", a
                    // button only the library row had).
                    Button {
                        session.recorder?.event("tap", ["button": "View 3D"])
                        viewing3D = session.savedScan
                    } label: { Label("View 3D", systemImage: "cube.transparent") }
                        .buttonStyle(.bordered)
                } else {
                    Button {
                        session.recorder?.event("tap", ["button": "Detailed 3D"])
                        session.startMeshPass()
                    } label: { Label("Detailed 3D", systemImage: "cube.transparent") }
                        .buttonStyle(.bordered)
                        .accessibilityHint("Walk the room again to capture a detailed, photo-textured 3D model")
                }
                Button {
                    session.recorder?.event("tap", ["button": "Next room"])
                    nextName = ""
                    askNext = true
                } label: { Label("Next room", systemImage: "arrow.right") }
                    .buttonStyle(.borderedProminent)
            }
            .buttonBorderShape(.capsule)
            .font(.subheadline.weight(.semibold))
            // Three buttons on a 402-point screen: "Detailed 3D" wrapped to two lines. Shrink a little instead.
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        default:
            Button("Close", action: close).buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
    }

    /// What to tell the person right now: the capture hint, else the coverage one, else a first step.
    private var tip: ScanTip? {
        guard live else { return nil }
        if session.detailing {
            // Tracking and blur warnings first; otherwise the step for the unit being detailed.
            if let warning = session.hint { return ScanTip(warning) }
            guard let step = session.detailText else { return nil }
            let done = step.hasSuffix(" done.")
            return ScanTip(step, symbol: done ? "checkmark.seal.fill" : "scope", tint: done ? .green : .cyan)
        }
        if let text = session.hint ?? session.coverage?.hint { return ScanTip(text) }
        if session.meshPassRunning {
            // The same job the spot ring and its hints then walk through: spot by spot.
            return ScanTip("Stand still about a metre from a wall and turn slowly all the way round. The ring shows how far.",
                           symbol: "cube.transparent", tint: .cyan)
        }
        // Not at the very start: RoomPlan shows its own "Move device to start" coaching then, and two
        // sets of instructions at once read as noise. Only if no wall has turned up after a while.
        if session.counts.walls == 0, session.slowStart {
            return ScanTip("No walls yet: stand a couple of metres from a wall, point at it, and walk slowly along the edge of the room.",
                           symbol: "figure.walk", tint: .blue)
        }
        return nil
    }

    private func shoot() async { _ = await session.takePhoto() }

    /// A flash on every photo, whether from the button, Camera Control or a volume button.
    private func flashOnce() {
        flash = true
        withAnimation(.easeOut(duration: 0.3)) { flash = false }
    }

    private var doneQuestion: String {
        var parts: [String] = []
        if let o = session.outline, !o.closed {
            parts.append(o.walls < 3
                ? "Only \(o.walls) wall\(o.walls == 1 ? "" : "s") found so far: the room isn't closed yet."
                : "The walls don't close round the room yet, so a side may still be missing.")
        } else if session.outline == nil {
            parts.append("No walls found yet.")
        }
        return parts.joined(separator: " ")
    }

    private var finish3DQuestion: String {
        let n = session.coverage?.weakWalls ?? 0
        return "\(n) wall\(n == 1 ? " is" : "s are") still red or orange on the map: the detailed 3D will have holes "
            + "there. Stopping at a spot about a metre from \(n == 1 ? "it" : "each") fills them in."
    }

    private func incompleteNote(_ o: Outline.Check) -> String {
        (o.walls < 3 ? "Only \(o.walls) wall\(o.walls == 1 ? "" : "s") found" : "The walls don't close round the room")
            + ": this looks like part of the room. Scan again to get all of it."
    }

    private var title: String {
        switch session.phase {
        case .scanning: return session.meshPassRunning ? "Detailed 3D" : session.name
        case .done where session.addingSpot:
            return "Add a spot"
        case .done where session.detailing:
            let p = session.detailPosition
            return "\(session.detailCurrent?.label ?? "Detail")" + (p.count > 1 ? " (\(p.index) of \(p.count))" : "")
        case .processing: return "Processing \(session.name)…"
        case .done: return session.meshPassRunning ? "Detailed 3D" : "Saved \(session.name)"
        case let .failed(message): return message
        case .cancelled: return "Cancelled"
        }
    }
}

/// One line of guidance with an icon that says what kind it is: warnings in orange and pulsing,
/// progress in green, a direction in blue.
struct ScanTip: Equatable {
    var text: String
    var symbol: String
    var tint: Color
    var urgent = false

    init(_ text: String, symbol: String, tint: Color, urgent: Bool = false) {
        self.text = text
        self.symbol = symbol
        self.tint = tint
        self.urgent = urgent
    }

    /// From the wording of CaptureHints' and Coverage's messages.
    init(_ text: String) {
        func has(_ s: String) -> Bool { text.localizedCaseInsensitiveContains(s) }
        let look: (String, Color, Bool)
        if has("slow down") { look = ("tortoise.fill", .orange, true) }
        else if has("finger") { look = ("hand.raised.fill", .orange, true) }
        else if has("dark") { look = ("lightbulb.fill", .yellow, true) }
        else if has("tracking") || has("losing its place") || has("finding its place") || has("more detail") {
            look = ("exclamationmark.triangle.fill", .orange, true)
        }
        else if has("good.") || has("well covered") || has("whole room") { look = ("checkmark.seal.fill", .green, false) }
        else if has("all the way round") || has("tilt") { look = ("arrow.up.and.down.circle.fill", .cyan, false) }
        else if has("turn slowly") { look = ("arrow.triangle.2.circlepath", .cyan, false) }
        else if has("storage") { look = ("archivebox.fill", .purple, false) }
        else if has("floor") { look = ("arrow.down.to.line", .blue, false) }
        else if has("wall") { look = ("viewfinder", .blue, false) }
        else { look = ("sparkles", .blue, false) }
        self.init(text, symbol: look.0, tint: look.1, urgent: look.2)
    }
}

struct HintCard: View {
    let tip: ScanTip

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: tip.symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(tip.tint)
                .symbolEffect(.pulse, isActive: tip.urgent)
                .frame(width: 30)
            Text(tip.text)
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(tip.tint.opacity(tip.urgent ? 0.8 : 0.35), lineWidth: tip.urgent ? 2 : 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// What RoomPlan has found, as chips that count up (and light up once there's one).
struct CountChips: View {
    let counts: ScanSession.Counts

    var body: some View {
        HStack(spacing: 8) {
            chip(counts.walls, "square.split.2x1", "wall")
            chip(counts.doors, "door.left.hand.closed", "door")
            chip(counts.windows, "window.vertical.closed", "window")
            chip(counts.objects, "sofa", "object")
        }
        .animation(.snappy, value: counts)
    }

    private func chip(_ n: Int, _ symbol: String, _ noun: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.caption.weight(.semibold))
            Text("\(n)").font(.subheadline.weight(.bold).monospacedDigit())
                .contentTransition(.numericText(value: Double(n)))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .foregroundStyle(n > 0 ? Color.primary : Color.secondary)
        .background(n > 0 ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.07), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(n) \(noun)\(n == 1 ? "" : "s")")
    }
}

/// Red and breathing while the camera records, green once saved.
struct StatusDot: View {
    let phase: ScanSession.Phase
    let meshPass: Bool

    var body: some View {
        let recording = phase == .scanning || meshPass
        Image(systemName: "circle.fill")
            .font(.system(size: 10))
            .foregroundStyle(recording ? Color.red : phase.isDone ? Color.green : Color.secondary)
            .symbolEffect(.pulse, isActive: recording)
            .accessibilityHidden(true)
    }
}

struct RoundIconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .background(Color.primary.opacity(0.1), in: Circle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(label)
    }
}

/// A camera-app shutter: the photo button is the one you reach for while scanning.
struct ShutterButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 4).frame(width: 70, height: 70)
                Circle().fill(.white).frame(width: 56, height: 56)
                Image(systemName: "camera.fill").font(.title3).foregroundStyle(.black)
            }
            .overlay(alignment: .topTrailing) {
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .contentTransition(.numericText(value: Double(count)))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 4, y: -2)
                }
            }
            .animation(.snappy, value: count)
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(count == 0 ? "Take photo" : "Take photo, \(count) taken")
    }
}

struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// After a scan: the storage units that still need a close-up photo, and the ones whose shelf edges
/// the LiDAR mesh could not confirm.
struct BeforeYouLeave: View {
    @ObservedObject var session: ScanSession
    /// Opens the tape sheet for one unit.
    var onTape: (ScanSession.UnitCheck) -> Void = { _ in }

    /// Compact: the units are in the 3D model above now, tinted and tappable (the owner wanted the spots
    /// in the model and the space at the bottom back). Here, only how far along it is and the way to
    /// add a unit RoomPlan missed ("it keeps missing the shelf across the right").
    var body: some View {
        let n = session.checklist.count
        let done = session.checklist.filter { session.detailed.contains($0.object) || $0.hasPhoto }.count
        VStack(alignment: .leading, spacing: 8) {
            Text(n == 0 ? "The scan found no shelving or cabinets. Add any it missed."
                 : "\(n) spot\(n == 1 ? "" : "s"), \(done) detailed. Tap one in the model to detail or tape it.")
                .font(.caption).foregroundStyle(.secondary)
            // A unit the scan missed: the camera comes up and it's placed where the person stands facing it.
            Button {
                session.recorder?.event("tap", ["button": "Add a spot it missed"])
                session.startAddingSpot()
            } label: { Label("Add a spot it missed", systemImage: "plus.circle") }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The room from above beside the spots list: its walls, each unit numbered as in the list (green once
/// detailed), and where the scan started, turned so the way in points up the page, as the person faced.
struct SpotsMap: View {
    let walls: [(SIMD2<Float>, SIMD2<Float>)]
    let entry: simd_float4x4?
    let units: [ScanSession.UnitCheck]
    let done: Set<Int>

    var body: some View {
        Canvas { ctx, size in
            // Turn so the way in is up: the entry's forward (x, z) maps to (0, -1) on screen.
            var f = SIMD2<Float>(0, -1)
            if let e = entry {
                let v = SIMD2(-e.columns.2.x, -e.columns.2.z)
                if simd_length(v) > 1e-3 { f = simd_normalize(v) }
            }
            let right = SIMD2(-f.y, f.x)  // top view, x right and z toward the viewer: the right of f
            func turned(_ p: SIMD2<Float>) -> SIMD2<Float> { SIMD2(simd_dot(p, right), -simd_dot(p, f)) }
            let pts = walls.flatMap { [turned($0.0), turned($0.1)] } + units.flatMap { $0.footprint.map(turned) }
            guard let first = pts.first else { return }
            let lo = pts.dropFirst().reduce(first) { simd_min($0, $1) }, hi = pts.dropFirst().reduce(first) { simd_max($0, $1) }
            let span = Swift.max(hi.x - lo.x, hi.y - lo.y, 0.5)
            let k = CGFloat(Float(Swift.min(size.width, size.height) - 12) / span)
            let off = CGPoint(x: (size.width - CGFloat(hi.x - lo.x) * k) / 2, y: (size.height - CGFloat(hi.y - lo.y) * k) / 2)
            func pt(_ p: SIMD2<Float>) -> CGPoint {
                let q = turned(p)
                return CGPoint(x: off.x + CGFloat(q.x - lo.x) * k, y: off.y + CGFloat(q.y - lo.y) * k)
            }
            for w in walls {
                var p = Path(); p.move(to: pt(w.0)); p.addLine(to: pt(w.1))
                ctx.stroke(p, with: .color(.white), lineWidth: 2)
            }
            for (n, u) in units.enumerated() where u.footprint.count == 4 {
                var p = Path(); p.addLines(u.footprint.map(pt)); p.closeSubpath()
                let colour: Color = done.contains(u.object) || u.hasPhoto ? .green : .orange
                ctx.fill(p, with: .color(colour.opacity(0.5)))
                let c = u.footprint.reduce(SIMD2<Float>(0, 0), +) / 4
                ctx.draw(Text("\(n + 1)").font(.system(size: 9, weight: .bold)).foregroundStyle(.white), at: pt(c))
            }
            if let e = entry {
                // Where the scan started, a small arrow pointing the way the person faced.
                let at = pt(SIMD2(e.columns.3.x, e.columns.3.z))
                var p = Path()
                p.move(to: CGPoint(x: at.x, y: at.y - 6)); p.addLine(to: CGPoint(x: at.x - 4, y: at.y + 4))
                p.addLine(to: CGPoint(x: at.x + 4, y: at.y + 4)); p.closeSubpath()
                ctx.fill(p, with: .color(.cyan))
            }
        }
        .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Map of the room with the spots numbered")
    }
}

struct SettingsView: View {
    @EnvironmentObject private var settings: ServerSettings
    @Environment(\.dismiss) private var dismiss
    @State private var check: String?
    @State private var checking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://192.168.1.20:8765", text: $settings.serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Bearer token", text: $settings.token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("roomscan server")
                } footer: {
                    Text("Start it with: roomscan serve --http 0.0.0.0:8765 (on the Quest, a Mac or a PC). "
                         + "It prints its address and token.")
                }
                Section {
                    Toggle("Record feedback sessions", isOn: $settings.recordFeedback)
                } footer: {
                    Text("Each scan also records what you saw (the app's screen, about once a second), what the app did "
                         + "and what you say with the microphone button, on one timeline. With the server set, it streams "
                         + "there as you go, for a Claude connected to it to follow; it's also kept on this phone to share "
                         + "from the home screen.")
                }
                Section {
                    Toggle("Send while scanning", isOn: $settings.liveUpdates)
                } footer: {
                    Text("An LLM watching the server sees the room build up and can tell you what's missing. "
                         + "Off: only the finished scan is sent.")
                }
                Section {
                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text("Test connection")
                            if checking { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(settings.client == nil || checking)
                    if let check { Text(check).font(.callout) }
                }
            }
            .navigationTitle("Server")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func test() async {
        guard let client = settings.client else { return }
        checking = true
        defer { checking = false }
        do {
            let n = try await client.scanCount()
            check = "Connected. The server has \(n) scan\(n == 1 ? "" : "s")."
        } catch {
            check = error.localizedDescription
        }
    }
}

/// On the scan screen while a feedback session records: a REC badge with the screens kept, and a
/// hold-to-talk button; what's heard shows beside it as it's said.
struct FeedbackControls: View {
    @ObservedObject var recorder: FeedbackRecorder
    @State private var pressedAt = Date.distantPast
    @State private var endingTap = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "record.circle").foregroundStyle(.red).symbolEffect(.pulse)
                Text(recorder.screensAllowed == false ? "REC · no screen" : "REC \(recorder.screenCount)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                if let live = recorder.live {
                    // Streaming to the roomscan server: green while sends get through.
                    Image(systemName: live ? "dot.radiowaves.left.and.right" : "wifi.exclamationmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(live ? .green : .orange)
                        .accessibilityLabel(live ? "Streaming to the server" : "Not reaching the server; saved on the phone")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            if recorder.listening, !recorder.heard.isEmpty {
                Text(recorder.heard)
                    .font(.footnote)
                    .padding(8)
                    .frame(maxWidth: 220, alignment: .trailing)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
            Image(systemName: recorder.listening ? "mic.fill" : "mic")
                .font(.title2.weight(.semibold))
                .foregroundStyle(recorder.listening ? .white : .primary)
                .frame(width: 56, height: 56)
                .background(recorder.listening ? AnyShapeStyle(Color.red) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
                .scaleEffect(recorder.listening ? 1.12 : 1)
                .animation(.snappy, value: recorder.listening)
                // Hold to talk, or tap to start and tap again to stop: a session had five taps in a row
                // come out as empty notes (0.1-0.7 s) before one was held long enough.
                .onLongPressGesture(minimumDuration: 0.05, maximumDistance: 80, perform: {}, onPressingChanged: { pressing in
                    if pressing {
                        if recorder.listening {
                            // A tap while a tapped note runs ends it.
                            recorder.endNote()
                            endingTap = true
                        } else {
                            recorder.beginNote()
                            pressedAt = Date()
                        }
                    } else {
                        if endingTap { endingTap = false; return }
                        // A quick tap leaves it listening until the next tap; a hold ends on release.
                        if Date().timeIntervalSince(pressedAt) >= 0.5 { recorder.endNote() }
                    }
                })
                .sensoryFeedback(.start, trigger: recorder.listening) { _, new in new }
                .accessibilityLabel(recorder.listening ? "Tap to stop" : "Tap or hold to say what you think")
                .accessibilityHint("Recorded with the screen at this moment, for feedback")
        }
    }
}

/// The recorded feedback sessions, to share (zipped) or delete.
struct FeedbackSessionsSection: View {
    @Binding var sessions: [URL]
    @State private var shareURL: URL?
    @State private var error: String?

    var body: some View {
        Section {
            if sessions.isEmpty {
                Text("None yet. The next scan records one.").foregroundStyle(.secondary)
            }
            ForEach(sessions, id: \.self) { dir in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(dir)).font(.subheadline)
                        Text(summary(dir)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        do { shareURL = try FeedbackRecorder.zip(dir) } catch { self.error = error.localizedDescription }
                    } label: { Label("Share", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderless)
                }
            }
            .onDelete { offsets in
                for i in offsets { try? FileManager.default.removeItem(at: sessions[i]) }
                sessions = FeedbackRecorder.sessions()
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("Feedback without a scan")
        } footer: {
            Text("Share one (.zip) to show how a scan went: the screen, what the app did and what you said.")
        }
        .sheet(item: $shareURL) { url in ShareSheet(items: [url]) }
    }

    private func title(_ dir: URL) -> String {
        let name = dir.lastPathComponent
        let parts = name.split(separator: "-", maxSplits: 2).map(String.init)
        guard parts.count >= 2, let date = Self.stamp.date(from: parts[0] + "-" + parts[1]) else { return name }
        let room = parts.count > 2 ? parts[2].replacingOccurrences(of: "-", with: " ") : ""
        return "\(room.isEmpty ? "Scan" : room) · \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    private func summary(_ dir: URL) -> String {
        let screens = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("screens").path).count) ?? 0
        let notes = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("notes").path).count) ?? 0
        let lines = ((try? String(contentsOf: dir.appendingPathComponent("timeline.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n")
        let seconds = lines.last.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["t"] as? Double ?? 0
        return "\(Int(seconds / 60))m \(Int(seconds) % 60)s · \(screens) screens · \(notes) notes"
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()
}
