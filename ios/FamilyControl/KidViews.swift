import FamilyControls
import SwiftUI

struct KidHomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var cameraFor: ChoreDTO?
    @State private var gateCameraFor: GateChoreDTO?
    @State private var showSettings = false

    private var submission: Submission? { model.kidState?.submission }

    private var pendingText: String? {
        if let r = model.routine {
            let g = r.gates.first { $0.slot == model.state.currentGate()?.slot }
            return g?.status == "pending" ? "Waiting for a parent" : nil
        }
        return submission?.status == "pending" ? "Waiting for a parent" : nil
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    StatusBanner(reason: model.state.lockReason(), pendingText: pendingText,
                                 dayPass: model.state.dayPassActive(), gateTitle: model.state.currentGate()?.title)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    if let end = model.state.countdownEnd() {
                        HStack {
                            Label("Screens lock in", systemImage: "timer")
                            Spacer()
                            Text(timerInterval: Date.now...max(end, .now), countsDown: true)
                                .monospacedDigit().bold()
                        }
                        .foregroundStyle(.orange)
                    }
                    if model.state.inFallbackGate(), let gate = model.state.currentGate() {
                        // No word from the server for over a week: this gate comes from the saved weekly
                        // pattern and can't be cleared until the server is back.
                        Label("No connection. Following the saved schedule until \(gate.end.formatted(date: .omitted, time: .shortened)).",
                              systemImage: "wifi.slash")
                            .foregroundStyle(.secondary)
                    }
                    if DailyTime.counting(model.state), let left = model.state.minutesLeft(),
                       let allowance = model.state.allowanceToday() {
                        HStack {
                            Label(DailyTime.isTablet ? "PC and iPad time left today" : "Screen time left today", systemImage: "hourglass")
                            Spacer()
                            Text("\(left) of \(allowance) min").monospacedDigit().bold()
                        }
                        .foregroundStyle(left == 0 ? .secondary : .primary)
                    }
                    if let bonus = model.kidState?.screenTime?.bonusMinutes ?? model.kidState?.bonusMinutes, bonus > 0 {
                        Label("+\(bonus) bonus minutes today!", systemImage: "star.fill")
                            .foregroundStyle(.yellow)
                    }
                    if let earned = model.kidState?.anytime?.earnedMinutes, earned > 0 {
                        Label("+\(earned) minutes earned from extra chores", systemImage: "sparkles")
                            .foregroundStyle(.green)
                    }
                }

                if let r = model.routine {
                    KidRoutineSections(routine: r, onCamera: { gateCameraFor = $0 })
                } else {
                    dailyChores
                }

                if let anytime = model.kidState?.anytime, !anytime.chores.isEmpty {
                    KidAnytimeSection(anytime: anytime)
                }

                if let err = model.lastError {
                    Section { Text(err).foregroundStyle(.red) }
                }
            }
            .navigationTitle(model.kidState?.kid.name ?? "Family Control")
            .refreshable { await model.refresh() }
            .toolbar {
                Button {
                    showSettings = true
                } label: {
                    Label("Parent settings", systemImage: "gearshape")
                }
            }
            .sheet(item: $cameraFor) { chore in
                CameraPicker { img in Task { await model.attachPhoto(img, to: chore) } }
                    .ignoresSafeArea()
            }
            .sheet(item: $gateCameraFor) { chore in
                CameraPicker { img in Task { await model.attachPhoto(img, toGateChore: chore.id) } }
                    .ignoresSafeArea()
            }
            .sheet(isPresented: $showSettings) { KidDeviceSettingsGate() }
        }
    }

    /// The single daily list, for kids without scheduled routines.
    @ViewBuilder private var dailyChores: some View {
        if let sub = submission, sub.status == "sent_back", let note = sub.note {
            Section("Sent back") {
                Label(note, systemImage: "arrow.uturn.backward.circle.fill").foregroundStyle(.orange)
            }
        }

        Section("Today's chores") {
            if model.kidState?.chores.isEmpty ?? true {
                Text("No chores yet. A parent adds them in their app.").foregroundStyle(.secondary)
            }
            ForEach(model.kidState?.chores ?? []) { chore in
                ChoreRow(chore: chore, onCamera: { cameraFor = chore })
            }
        }
        .disabled(model.state.approved || model.state.dayPassActive() || submission?.status == "pending")

        Section {
            if model.state.dayPassActive() && !model.state.approved {
                Label("Day Pass: no chores needed today", systemImage: "ticket.fill").foregroundStyle(.purple)
            } else if model.state.approved {
                Label("Approved\(model.kidState?.approvedBy.map { " by \($0)" } ?? "")", systemImage: "hand.thumbsup.fill")
                    .foregroundStyle(.green)
            } else if submission?.status == "pending" {
                Label("Sent. Waiting for a parent.", systemImage: "hourglass")
            } else {
                Button {
                    Task { await model.submit() }
                } label: {
                    if model.busy { ProgressView() } else { Text("Send to a parent") }
                }
                .disabled(!model.readyToSend || model.busy)
            }
        }
    }
}

/// Optional extra chores: never needed to unlock or to send chores to a parent. "I did it" asks a
/// parent to approve the chore's minutes of screen time, once a day per chore.
struct KidAnytimeSection: View {
    let anytime: AnytimeDTO

    var body: some View {
        Section {
            ForEach(anytime.chores) { chore in
                AnytimeKidRow(chore: chore)
            }
        } header: {
            Text("Anytime chores (optional)")
        } footer: {
            Text("Extra chores you can do whenever you like. They don't count toward unlocking. Tap “I did it” and a parent can approve it for more screen time.")
        }
    }
}

private struct AnytimeKidRow: View {
    @EnvironmentObject var model: AppModel
    let chore: AnytimeChoreDTO

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(chore.title)
                Text("+\(chore.minutes) min").font(.caption).foregroundStyle(.secondary)
                if let t = chore.today, t.status == "sent_back" {
                    Label(t.note ?? "Sent back. Take another look.", systemImage: "arrow.uturn.backward.circle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            switch chore.today?.status ?? "" {
            case "pending":
                Label("Waiting", systemImage: "hourglass").font(.subheadline).foregroundStyle(.blue)
            case "approved":
                Label("Earned", systemImage: "star.fill").font(.subheadline).foregroundStyle(.green)
            default:
                Button("I did it") { Task { await model.doAnytime(chore) } }
                    .buttonStyle(.bordered)
                    .disabled(model.busy)
            }
        }
    }
}

struct ChoreRow: View {
    @EnvironmentObject var model: AppModel
    let chore: ChoreDTO
    let onCamera: () -> Void

    var body: some View {
        let done = model.isDone(chore)
        let needsPhoto = model.photoNeeded(chore)
        let photoKey = model.state.photoKeys[chore.id]
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    if needsPhoto && photoKey == nil { onCamera() } else { model.toggle(chore) }
                } label: {
                    Label(chore.title, systemImage: done ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(done ? .green : .primary)
                }
                .buttonStyle(.plain)
                if let ref = chore.refPhoto, chore.showRef == true {
                    DoneRightButton(key: ref, title: chore.title)
                }
            }
            Spacer()
            if needsPhoto {
                if model.uploading.contains(chore.id) {
                    ProgressView()
                } else if let photoKey {
                    RemotePhoto(key: photoKey)
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .onTapGesture(perform: onCamera)
                } else {
                    Button(action: onCamera) {
                        Label("Photo", systemImage: "camera.fill")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }
}

// MARK: - Parent settings on the kid's device (PIN)

struct KidDeviceSettingsGate: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var pin = ""
    @State private var unlocked = false
    @State private var wrong = false

    var body: some View {
        if unlocked {
            KidDeviceSettings()
        } else {
            NavigationStack {
                Form {
                    Section {
                        SecureField(model.hasPin ? "Parent PIN" : "Create a parent PIN (4+ digits)", text: $pin)
                            .keyboardType(.numberPad)
                        if wrong { Text("Wrong PIN").foregroundStyle(.red) }
                    } footer: {
                        Text(model.hasPin ? "" : "Pick a PIN the kids don't know. It protects the app list on this device.")
                    }
                    Section {
                        ActionButton(title: model.hasPin ? "Unlock" : "Save PIN") { submitPin() }
                            .disabled(model.hasPin ? pin.isEmpty : pin.count < 4)
                    }
                }
                .navigationTitle("Parent settings")
                .toolbar { Button("Close") { dismiss() } }
            }
        }
    }

    private func submitPin() {
        if !model.hasPin {
            guard pin.count >= 4 else { return }
            model.setPin(pin)
            unlocked = true
        } else if model.checkPin(pin) {
            unlocked = true
        } else {
            wrong = true
            pin = ""
        }
    }
}

struct KidDeviceSettings: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var showAlwaysPicker = false
    @State private var confirmUnpair = false

    var body: some View {
        NavigationStack {
            Form {
                if let apps = model.kidState?.apps, apps.list(model.lockMode) != nil || apps.updatedBy != nil {
                    Section {
                        LabeledContent("Picked on a parent phone",
                                       value: AppModel.counts(Shields.loadParentSelection(model.lockMode)).summary)
                        if let by = apps.updatedBy { Text("Last changed by \(by)").font(.caption).foregroundStyle(.secondary) }
                    } footer: {
                        Text("Parents can change the lock mode and app list from their phone. This device locks those apps together with the ones picked below.")
                    }
                }
                Section {
                    Picker("When locked", selection: $model.lockMode) {
                        Text("Block chosen apps").tag(LockMode.blockChosen)
                        Text("Allow only chosen").tag(LockMode.allowOnlyChosen)
                    }
                    .pickerStyle(.segmented)
                    let s = model.selection
                    Text("\(s.applicationTokens.count) apps, \(s.categoryTokens.count) categories, \(s.webDomainTokens.count) websites")
                        .foregroundStyle(.secondary)
                } header: {
                    Text("What gets locked on this device")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.lockMode == .blockChosen
                             ? "Only the apps you pick are locked. Leave Messages, school apps, and medical apps (like Loop or Dexcom) unchecked."
                             : "Everything is locked except the apps you pick. Pick Loop, Dexcom, Messages, and any others to keep open. Phone, Settings, and emergency calls always work.")
                        Text("Can't find an app? Type its name in the search field at the top of the list, or look in the Other category. Ticking a whole category covers every app in it. Apps you build and install yourself (like Loop, Trio, or LoopFollow) never appear in Apple's list. After locking, open each medical app to check it still works.")
                    }
                }
                Section {
                    ActionButton(title: model.lockMode == .blockChosen ? "Choose apps to block" : "Choose apps to allow",
                                 systemImage: "apps.iphone") { showPicker = true }
                    if model.lockMode == .allowOnlyChosen && Shields.allowListEmpty(.allowOnlyChosen) {
                        Label("Nothing is picked, so this device won't lock any apps. Pick the apps to keep open.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    let a = model.alwaysAllowed
                    LabeledContent("Always allowed", value: "\(a.applicationTokens.count) apps, \(a.webDomainTokens.count) websites")
                    ActionButton(title: "Choose apps that never lock", systemImage: "cross.case") { showAlwaysPicker = true }
                        .familyActivityPicker(headerText: "Never lock these apps", isPresented: $showAlwaysPicker, selection: $model.alwaysAllowed)
                } header: {
                    Text("Health and safety")
                } footer: {
                    Text("These apps stay open during every lock (chores, pauses, bedtime) in both modes, and nothing a parent changes remotely removes them. Pick medical apps such as Dexcom or another CGM app. Search for Loop by name in Apple's list. If an app doesn't show up there, lock the device once and open that app to check it still works.")
                }
                Section {
                    Button("Unpair this device", role: .destructive) { confirmUnpair = true }
                } footer: {
                    Text("Removes this device from Family Control and unlocks everything.")
                }
            }
            .navigationTitle("This device")
            .toolbar { Button("Done") { dismiss() } }
            .familyActivityPicker(isPresented: $showPicker, selection: $model.selection)
            .confirmationDialog("Unpair this device?", isPresented: $confirmUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) {
                    Task {
                        await model.unpair()
                        dismiss()
                    }
                }
            }
        }
    }
}
