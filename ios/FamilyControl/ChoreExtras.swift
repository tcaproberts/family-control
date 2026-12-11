import SwiftUI
import UIKit

// Two chore settings that sit on the chore chart's chore screen:
//  - Repeat: S M T W T F S circles, like the Clock app's alarm Repeat row. A chore picked for some
//    weekdays shows only on those days, on top of its day types (school day, weekend, holiday).
//  - What done right looks like: a parent's photo of the chore finished. AI photo review compares
//    the kid's photo with it, and the kid can see it when the parent turns that on.

enum Weekdays {
    /// 0 = Sunday, the server's numbering (and Calendar's weekday - 1).
    static let all = Array(0...6)

    /// nil for every day (nothing or everything picked), else the picks in order.
    static func normalized(_ days: [Int]?) -> [Int]? {
        guard let days else { return nil }
        let s = all.filter { days.contains($0) }
        return s.isEmpty || s.count == 7 ? nil : s
    }

    static func letter(_ d: Int) -> String { Calendar.current.veryShortWeekdaySymbols[d] }
    static func short(_ d: Int) -> String { Calendar.current.shortWeekdaySymbols[d] }
    static func long(_ d: Int) -> String { Calendar.current.weekdaySymbols[d] }

    /// "Every day", "Every Wednesday", "Weekdays", "Weekends", or "Mon, Wed, Fri".
    static func title(_ days: [Int]?) -> String {
        guard let s = normalized(days) else { return "Every day" }
        if s == [1, 2, 3, 4, 5] { return "Weekdays" }
        if s == [0, 6] { return "Weekends" }
        if s.count == 1 { return "Every \(long(s[0]))" }
        return s.map(short).joined(separator: ", ")
    }

    /// For the chart's row caption: nil when it's every day.
    static func note(_ days: [Int]?) -> String? { normalized(days) == nil ? nil : title(days) }
}

/// The Repeat row and its seven day circles. Nothing picked = every day.
struct WeekdayCircles: View {
    @Binding var days: [Int]?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Repeat")
                Spacer()
                Text(Weekdays.title(days)).foregroundStyle(.secondary)
            }
            HStack(spacing: 0) {
                ForEach(Weekdays.all, id: \.self) { d in
                    let on = Weekdays.normalized(days)?.contains(d) ?? false
                    Button {
                        var s = Set(Weekdays.normalized(days) ?? [])
                        if on { s.remove(d) } else { s.insert(d) }
                        days = Weekdays.normalized(Array(s))
                    } label: {
                        Text(Weekdays.letter(d))
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 36, height: 36)
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .background(Circle().fill(on ? Color.accentColor : Color(.tertiarySystemFill)))
                    }
                    .buttonStyle(.borderless)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(Weekdays.long(d))
                    .accessibilityValue(on ? "Picked" : "Not picked")
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// The camera or the photo library, for a parent's "done right" photo.
struct ImagePicker: UIViewControllerRepresentable {
    let source: UIImagePickerController.SourceType
    let onPhoto: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = UIImagePickerController.isSourceTypeAvailable(source) ? source : .photoLibrary
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: ImagePicker
        init(_ p: ImagePicker) { parent = p }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { parent.onPhoto(img) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

private struct PickerSource: Identifiable {
    let source: UIImagePickerController.SourceType
    var id: Int { source.rawValue }
}

/// "What done right looks like" on the chore screen: the photo, take or choose one, remove it,
/// and whether the kid can see it. The photo uploads as soon as it's picked; the chart's Save puts
/// it on the chore.
struct ReferencePhotoSection: View {
    @Binding var photo: String?
    @Binding var showKids: Bool
    let photoRequired: Bool
    @State private var picking: PickerSource?
    @State private var uploading = false
    @State private var error: String?

    var body: some View {
        Section {
            if uploading {
                HStack { ProgressView(); Text("Uploading…").foregroundStyle(.secondary) }
            } else if let photo {
                RemotePhoto(key: photo)
                    .frame(maxWidth: .infinity)
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("Done-right photo")
            }
            Button {
                picking = PickerSource(source: .camera)
            } label: {
                Label(photo == nil ? "Take photo" : "Take a new photo", systemImage: "camera")
            }
            .disabled(uploading)
            Button {
                picking = PickerSource(source: .photoLibrary)
            } label: {
                Label("Choose from library", systemImage: "photo.on.rectangle")
            }
            .disabled(uploading)
            if photo != nil {
                Toggle("Kids can see it", isOn: $showKids)
                Button("Remove photo", role: .destructive) { photo = nil }
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("What done right looks like")
        } footer: {
            if photo == nil {
                Text("Optional. Add a photo of this chore done right. Photo review compares the kid's photo with it.")
            } else if photoRequired {
                Text(showKids ? "Photo review compares the kid's photo with this one, and the kid can open it from the chore."
                              : "Photo review compares the kid's photo with this one. Only parents see it.")
            } else {
                Text(showKids ? "The kid can open it from the chore. Turn on Photo required to have photo review use it."
                              : "Turn on Photo required to have photo review use it, or let the kids see it.")
            }
        }
        .sheet(item: $picking) { p in
            ImagePicker(source: p.source) { img in Task { await upload(img) } }
                .ignoresSafeArea()
        }
    }

    private func upload(_ img: UIImage) async {
        guard let jpeg = img.resizedJPEG(maxSide: 1280, quality: 0.7) else { return }
        uploading = true
        defer { uploading = false }
        do {
            photo = try await API.shared.uploadReferencePhoto(jpeg)
            error = nil
        } catch {
            self.error = "Couldn't upload the photo. \(error.localizedDescription)"
        }
    }
}

/// On a kid's chore: opens the parent's "done right" photo.
struct DoneRightButton: View {
    let key: String
    let title: String
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Label("See how it should look", systemImage: "photo")
                .font(.caption)
        }
        .buttonStyle(.borderless)
        .sheet(isPresented: $showing) {
            NavigationStack {
                RemotePhoto(key: key, fit: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showing = false } }
                    }
            }
        }
    }
}

/// For a parent checking a kid's photo: the chore's "done right" photo beside it, small.
struct DoneRightThumb: View {
    let key: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Done right looks like").font(.caption).foregroundStyle(.secondary)
            RemotePhoto(key: key)
                .frame(width: 120, height: 90)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Done-right photo for this chore")
    }
}

extension AppModel {
    /// A chore's "done right" photo, for parents reviewing a kid's photo. Shared chores have none.
    func referencePhoto(choreId: String) -> String? {
        guard !choreId.hasPrefix("s:") else { return nil }
        for k in family?.kids ?? [] {
            for c in (k.routineChores ?? []) + (k.dailyChores ?? k.chores) where c.id == choreId {
                return c.refPhoto
            }
        }
        return nil
    }
}
