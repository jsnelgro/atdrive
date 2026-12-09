import ATDriveCore
import ATDriveMacSupport
import Observation
import SwiftUI
import os

/// The devices of an encrypted drive (#113), for the menu and Settings: which hold the keys, which
/// are asking for them, and approving one, as `atdrive devices approve` does: compare the new
/// device's code, approve, then show this Mac's code for the new device to compare. Checked every
/// minute, and every few seconds while the menu or Settings is open.
@MainActor @Observable
final class DevicesModel {
    /// Where approving a device has got to.
    enum Review: Equatable {
        /// Its request code, to compare with what it shows.
        case comparing(code: String)
        case approving
        /// Approved: this Mac's code, for it to compare before it takes the keys.
        case approved(code: String)
    }

    /// Every device of the drive: none if it isn't encrypted.
    private(set) var devices: [DeviceInfo] = []
    private(set) var encrypted = false
    /// Devices being approved, by ID.
    private(set) var reviews: [String: Review] = [:]
    /// Devices whose request is being removed, by ID.
    private(set) var removing: Set<String> = []
    private(set) var message: String?

    /// Devices waiting to be approved, and those just approved whose code is still to be compared.
    var toReview: [DeviceInfo] {
        devices.filter { device in
            guard !device.isThisDevice else { return false }
            if case .approved = reviews[device.id] { return true }
            return !device.approved
        }
    }

    /// The joined drive (the app model's, once signed in).
    @ObservationIgnored var makeDrive: (() async -> JoinedDrive?)?
    /// The devices as listed when their code was shown: approving uses that key, the one compared,
    /// whatever the record says by then.
    @ObservationIgnored private var compared: [String: DeviceInfo] = [:]
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var lastRefresh: Date?
    private let logger = Logger(subsystem: Log.subsystem, category: "devices")

    /// How often to check while nothing that shows devices is open.
    static let interval: Duration = .seconds(60)
    /// How often while the menu or Settings is open.
    static let watching: Duration = .seconds(5)

    func start() {
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: DevicesModel.interval)
            }
        }
    }

    /// Checks every few seconds until cancelled (its view goes away).
    func watch() async {
        while !Task.isCancelled {
            await refresh(force: true)
            try? await Task.sleep(for: DevicesModel.watching)
        }
    }

    /// Checks again, unless it just did. `force`: even so.
    func refresh(force: Bool = false) async {
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 4 { return }
        if let refreshing { return await refreshing.value }
        let task = Task { await self.load() }
        refreshing = task
        await task.value
        refreshing = nil
    }

    private func load() async {
        guard let joined = await makeDrive?() else {
            devices = []
            encrypted = false
            reviews = [:]
            compared = [:]
            return
        }
        lastRefresh = Date()
        do {
            let listed = try await joined.home.devices()
            if listed != devices { devices = listed }
            encrypted = true
        } catch DriveAccessError.notEncrypted {
            devices = []
            encrypted = false
        } catch {
            // Keep showing what was there: the next check may work.
            logger.error("listing devices failed: \(String(describing: error), privacy: .public)")
            return
        }
        // A request that went away (removed, or approved elsewhere) isn't being compared any more.
        for (id, review) in reviews where review != .approving {
            if case .approved = review { continue }
            if !toReview.contains(where: { $0.id == id }) {
                reviews[id] = nil
                compared[id] = nil
            }
        }
    }

    /// Shows a waiting device's code, to compare with the one it shows.
    func review(_ device: DeviceInfo) async {
        guard let joined = await makeDrive?() else { return }
        message = nil
        do {
            reviews[device.id] = .comparing(code: try joined.home.requestCode(for: device))
            compared[device.id] = device
        } catch {
            message = String(describing: error)
        }
    }

    /// The codes matched: gives the device the drive's keys, then shows this Mac's code.
    func approve(_ id: String) async {
        guard let device = compared[id], let joined = await makeDrive?() else { return }
        reviews[id] = .approving
        message = nil
        do {
            try await joined.home.approve(device)
            reviews[id] = .approved(code: try joined.home.approvalCode(for: device))
            logger.notice("approved device \(device.id, privacy: .public)")
        } catch {
            reviews[id] = nil
            compared[id] = nil
            message = String(describing: error)
        }
        await refresh(force: true)
    }

    /// Not approving it (the codes differ, or the user changed their mind), or done comparing.
    func dismiss(_ id: String) {
        reviews[id] = nil
        compared[id] = nil
    }

    /// Removes a waiting device's request. Nothing changes about the drive's keys: it never had
    /// them.
    func removeRequest(_ device: DeviceInfo) async {
        guard !device.approved, let joined = await makeDrive?() else { return }
        removing.insert(device.id)
        message = nil
        defer { removing.remove(device.id) }
        do {
            try await joined.home.remove(device.id, recoveryKey: nil)
            dismiss(device.id)
        } catch {
            message = String(describing: error)
        }
        await refresh(force: true)
    }

    func dismissMessage() { message = nil }
}

/// Approving one device: its code to compare, then this Mac's. For the menu and Settings.
struct DeviceReviewView: View {
    let device: DeviceInfo
    var model: DevicesModel

    var body: some View {
        switch model.reviews[device.id] {
        case .comparing(let code):
            VStack(alignment: .leading, spacing: 6) {
                Text("“\(device.name)” shows a code. Approve it only if it's this one:")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                CodeText(code)
                HStack {
                    Button("Doesn't Match") { model.dismiss(device.id) }
                    Spacer()
                    Button("Same Code, Approve") { Task { await model.approve(device.id) } }
                        .keyboardShortcut(.defaultAction)
                }
                .controlSize(.small)
            }
        case .approving:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Approving…").font(.caption).foregroundStyle(.secondary)
            }
        case .approved(let code):
            VStack(alignment: .leading, spacing: 6) {
                Text("Approved. “\(device.name)” now asks whether this Mac's code is:")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                CodeText(code)
                Text("If it shows another, it was given keys that aren't your drive's, and should refuse them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Done") { model.dismiss(device.id) }
                        .controlSize(.small)
                }
            }
        case nil:
            EmptyView()
        }
    }
}

/// A 20-digit pairing code, large enough to compare at a glance.
struct CodeText: View {
    let code: String

    init(_ code: String) { self.code = code }

    var body: some View {
        Text(code)
            .font(.system(.title3, design: .monospaced))
            .textSelection(.enabled)
    }
}

/// The menu's list of devices asking to join the drive.
struct WaitingDevicesSection: View {
    var model: DevicesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Asking to join your drive")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(model.toReview) { device in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "laptopcomputer.and.iphone")
                            .font(.title3)
                            .foregroundStyle(.tint)
                            .frame(width: 22)
                        Text(device.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if model.reviews[device.id] == nil {
                            if model.removing.contains(device.id) {
                                ProgressView().controlSize(.small)
                            } else {
                                Button {
                                    Task { await model.removeRequest(device) }
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .help("Remove its request")
                                Button("Approve…") { Task { await model.review(device) } }
                                    .controlSize(.small)
                                    .help("Compare its code, then give it the drive's keys")
                            }
                        }
                    }
                    DeviceReviewView(device: device, model: model)
                }
            }
            if let message = model.message {
                Callout(text: message) { model.dismissMessage() }
            }
        }
    }
}

/// Settings' list of the drive's devices: approving the waiting ones, removing the others.
struct DevicesSection: View {
    var model: DevicesModel
    var encryption: EncryptionModel

    var body: some View {
        Section("Devices") {
            ForEach(model.devices) { device in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                            Text(
                                device.isThisDevice
                                    ? "This Mac" : device.approved ? "Has the drive's keys" : "Waiting for approval"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        actions(for: device)
                    }
                    DeviceReviewView(device: device, model: model)
                }
            }
            if let message = model.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await model.watch() }
    }

    @ViewBuilder private func actions(for device: DeviceInfo) -> some View {
        if device.isThisDevice || model.reviews[device.id] != nil {
            EmptyView()
        } else if model.removing.contains(device.id) {
            ProgressView().controlSize(.small)
        } else if device.approved {
            Button("Remove…") { encryption.requestRemoval(of: device) }
                .disabled(encryption.working || encryption.pendingRemoval != nil)
        } else {
            HStack {
                Button("Remove") { Task { await model.removeRequest(device) } }
                Button("Approve…") { Task { await model.review(device) } }
            }
        }
    }
}
