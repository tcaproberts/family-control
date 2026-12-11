import LocalAuthentication
import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        switch model.role {
        case nil:
            WelcomeView()
        case .parent:
            if model.requireFaceID && !model.faceIDUnlocked {
                FaceIDLockView()
            } else {
                ParentHomeView()
            }
        case .kid:
            if model.authStatus == .approved {
                KidHomeView()
            } else {
                ScreenTimeSetupView()
            }
        }
    }
}

struct WelcomeView: View {
    @State private var pairing: DeviceRole?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                Image(systemName: "checklist.checked")
                    .font(.system(size: 64))
                    .foregroundStyle(.tint)
                Text("Family Control")
                    .font(.largeTitle.bold())
                Text("Apps stay locked until chores are done and a parent approves. Screens also lock at bedtime.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Whose device is this?").font(.headline)
                Button {
                    pairing = .parent
                } label: {
                    Label("A parent's phone", systemImage: "person.fill.checkmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Button {
                    pairing = .kid
                } label: {
                    Label("A kid's device", systemImage: "figure.child").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(24)
            .navigationDestination(item: $pairing) { role in PairView(role: role) }
        }
    }
}

extension DeviceRole: Identifiable { var id: String { rawValue } }

/// A full-width filled button that sits in its own Form/List section, so it reads as a
/// button and never as part of the text field, toggle, or picker above it.
struct ActionButton: View {
    let title: String
    var systemImage: String? = nil
    var role: ButtonRole? = nil
    var prominent = true
    var busy = false
    let action: () -> Void

    var body: some View {
        let button = Button(role: role, action: action) {
            Group {
                if busy {
                    ProgressView()
                } else if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
            }
            .font(.headline)
            .frame(maxWidth: .infinity)
        }
        .controlSize(.large)

        Group {
            if prominent {
                button.buttonStyle(.borderedProminent)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }
}

struct PairView: View {
    @EnvironmentObject var model: AppModel
    let role: DeviceRole
    @State private var code = ""

    var body: some View {
        Form {
            Section {
                TextField("XXXX-XXXX", text: $code)
                    .font(.title2.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
            } header: {
                Text("Pairing code")
            } footer: {
                Text(role == .kid
                     ? "On a parent's phone: open Family Control, tap the kid's name, then \"Add a device\"."
                     : "Ask a parent who already has the app for a code (Settings → Add a parent), or use the setup code from the laptop.")
            }
            Section {
                ActionButton(title: "Pair this device", systemImage: "link", busy: model.busy) {
                    Task { _ = await model.pair(code: code, as: role) }
                }
                .disabled(code.filter(\.isLetter).count + code.filter(\.isNumber).count < 8 || model.busy)
            }
            if let err = model.lastError {
                Text(err).foregroundStyle(.red)
            }
        }
        .navigationTitle(role == .kid ? "Kid's device" : "Parent's phone")
    }
}

struct ScreenTimeSetupView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "hourglass")
                .font(.system(size: 56))
                .foregroundStyle(.tint)
            Text("Allow Screen Time")
                .font(.title.bold())
            Text("Paired as \(model.deviceName). Family Control needs Screen Time permission to lock apps on this device.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                Task { await model.authorize(child: true) }
            } label: {
                Label("Allow (kid in Family Sharing)", systemImage: "person.2.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Text("A parent confirms with their Apple ID on this device.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("Test on my own device") {
                Task { await model.authorize(child: false) }
            }
            if let err = model.lastError {
                Text(err).font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(24)
    }
}

/// Parent phone lock: Face ID (or the phone's passcode as a fallback).
struct FaceIDLockView: View {
    @EnvironmentObject var model: AppModel
    @State private var failed = false

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "faceid").font(.system(size: 64)).foregroundStyle(.tint)
            Text("Family Control is locked").font(.title2.bold())
            if failed { Text("Didn't match. Try again.").foregroundStyle(.secondary) }
            Spacer()
            Button {
                Task { await unlock() }
            } label: {
                Text("Unlock with Face ID").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(24)
        .task { await unlock() }
    }

    private func unlock() async {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            model.faceIDUnlocked = true   // no Face ID or passcode set: don't lock the parent out
            return
        }
        do {
            model.faceIDUnlocked = try await ctx.evaluatePolicy(.deviceOwnerAuthentication,
                                                                 localizedReason: "Open the parent controls")
        } catch {
            failed = true
        }
    }
}

// MARK: - Shared pieces

struct StatusBanner: View {
    let reason: LockReason?
    var pendingText: String?
    var dayPass = false
    var gateTitle: String?

    var body: some View {
        let (text, symbol, color): (String, String, Color) = {
            switch reason {
            case .none: return dayPass ? ("Day Pass. Enjoy!", "ticket.fill", .purple) : ("Unlocked. Enjoy!", "lock.open.fill", .green)
            case .bedtime: return ("Bedtime. Screens are off.", "moon.stars.fill", .indigo)
            case .paused: return ("Paused for family time", "pause.circle.fill", .orange)
            case .routine: return (pendingText ?? "\(gateTitle ?? "Routine") chores first", pendingText == nil ? "checklist" : "hourglass", pendingText == nil ? .red : .blue)
            case .choresDue: return (pendingText ?? "Chores first", pendingText == nil ? "lock.fill" : "hourglass", pendingText == nil ? .red : .blue)
            case .timeUp: return ("Screen time is up for today", "hourglass", .gray)
            }
        }()
        Label(text, systemImage: symbol)
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding()
            .background(color, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Loads a chore photo from the server with this device's token.
struct RemotePhoto: View {
    let key: String
    var fit = false            // show the whole photo instead of filling the frame
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                if fit { Image(uiImage: image).resizable().scaledToFit() } else { Image(uiImage: image).resizable().scaledToFill() }
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .task(id: key) {
            if let data = try? await API.shared.photo(key), let img = UIImage(data: data) {
                image = img
            } else {
                failed = true
            }
        }
    }
}

/// The camera only: no photo-library picks, so proof photos are taken now.
struct CameraPicker: UIViewControllerRepresentable {
    let onPhoto: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ p: CameraPicker) { parent = p }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { parent.onPhoto(img) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
