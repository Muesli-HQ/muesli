import AppKit
import Security
import SwiftUI

/// Available in the preview bundle or explicitly enabled DevC/alpha builds. Account checks send no meeting content.
struct PlusPreviewShareView: View {
    static var enabled: Bool {
        isEnabled(bundleIdentifier: Bundle.main.bundleIdentifier, info: Bundle.main.infoDictionary ?? [:])
    }

    static func isEnabled(bundleIdentifier: String?, info: [String: Any]) -> Bool {
        if bundleIdentifier == "com.muesli.plus.preview" { return true }
        guard info["MuesliPlusPreviewEnabled"] as? Bool == true else { return false }
        return bundleIdentifier == "com.muesli.dev.c"
            || (bundleIdentifier == "com.muesli.app" && info["MuesliReleaseChannel"] as? String == "alpha")
    }
    var onShared: (URL, [String], Date) -> Void
    @Environment(\.dismiss) private var dismiss
    private struct NoteSnapshot {
        let title: String
        let summary: String
        let transcript: String
    }
    // Capture the saved note once when the sheet opens. The preview never edits or reserializes it.
    @State private var note: NoteSnapshot
    private var title: String { note.title }
    private var summary: String { note.summary }
    private var transcript: String { note.transcript }
    @State private var previewTranscript = false
    @State private var recipients = SharingRecipientInput()
    @State private var includeTranscript = false
    @State private var accepted = false
    @State private var uploading = false
    @ObservedObject private var session = PlusPreviewAccount.shared
    private var busy: Bool { uploading || session.busy }
    @State private var attempted = false
    private var account: String? { session.email }
    private var token: String? { session.token }
    private var termsVersion: String? { session.termsVersion }
    @State private var message = ""
    @State private var sharedURL: URL?
    @State private var requestID = UUID().uuidString

    init(title: String, summary: String, transcript: String, onShared: @escaping (URL, [String], Date) -> Void = { _, _, _ in }) {
        self.onShared = onShared
        _note = State(initialValue: NoteSnapshot(title: title, summary: summary, transcript: transcript))
    }
    private var emails: [String] { recipients.emails }
    private var validRecipients: Bool { recipients.isReady }
    private var composing: Bool { session.sharingAccess == .ready && sharedURL == nil }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Share meeting").font(MuesliTheme.title2())
                Spacer()
                Text("Plus Preview").foregroundStyle(.secondary)
                Button("Close") {
                    session.cancelSignIn()
                    dismiss()
                }.disabled(busy && !session.isSigningIn)
            }
            if let sharedURL {
                SharingSuccessView(url: sharedURL, recipients: emails)
            } else if !composing {
                accessCard
            } else {
                Text(
                    "A copy will leave this Mac. Only invited people who sign in can read it. Your local meeting stays unchanged."
                )
                .font(.callout).foregroundStyle(.secondary)
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                    .textSelection(.enabled)
                VStack(alignment: .leading, spacing: 8) {
                    if includeTranscript {
                        Picker("Preview", selection: $previewTranscript) {
                            Text("Notes").tag(false)
                            Text("Transcript").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    Group {
                        if includeTranscript && previewTranscript {
                            ScrollView {
                                Text(transcript)
                                    .font(MuesliTheme.reading())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                            }
                        } else {
                            MeetingNotesView(markdown: summary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MuesliTheme.backgroundBase)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .frame(minHeight: 120, maxHeight: .infinity)
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Include transcript", isOn: $includeTranscript)
                    Text("Invite people").font(.callout.bold())
                    SharingRecipientField(input: $recipients)
                    Text("Audio and attachments are never included.").font(.caption).foregroundStyle(.secondary)
                    Toggle(
                        "I accept the sharing test terms and confirm this is fictional, non-confidential test content.",
                        isOn: $accepted
                    )
                    .font(.caption)
                    Link("Sharing test terms", destination: URL(string: "https://notes.muesli.works/sharing-terms")!)
                        .font(.caption)
                    Text(
                        session.subscriptionBacked
                            ? "Shared copies stay available while subscribed, followed by a 30-day grace period. Local and cloud copies are independent."
                            : "Preview copies expire after seven days. Local and cloud copies are independent."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                .disabled(busy || attempted)
                if let account {
                    Text("Sharing from: \(account)").font(.caption)
                }
                if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
                if !session.message.isEmpty { Text(session.message).font(.callout).foregroundStyle(.secondary) }
                HStack {
                    Button("Sign out", systemImage: "person.crop.circle.badge.xmark") { session.signOut() }.disabled(busy)
                    Spacer()
                    Button("Upload and invite", systemImage: "square.and.arrow.up") { upload() }
                        .buttonStyle(SharingPrimaryButtonStyle())
                        .disabled(
                            busy || attempted || !accepted || !validRecipients
                                || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || (summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && (!includeTranscript
                                        || transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                        )
                    if busy { ProgressView().controlSize(.small) }
                }
            }
        }.padding(24).frame(width: composing || sharedURL != nil ? 620 : 450, height: composing ? 680 : (sharedURL != nil ? 260 : nil))
            .task { session.refresh() }
            .onDisappear { session.cancelSignIn() }
    }
    private var accessCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch session.sharingAccess {
            case .checking:
                HStack { ProgressView().controlSize(.small); Text("Checking sharing access…") }
            case .signedOut:
                Label("Share with muesli Plus", systemImage: "person.2")
                    .font(MuesliTheme.title3())
                Text("Sharing requires a Plus subscription or tester access. Sign in with your invited email.")
                Button("Sign in or create an account") { session.signIn() }
                    .buttonStyle(.borderedProminent).disabled(busy)
            case .inviteOnly:
                Label("Sharing is invite-only", systemImage: "envelope")
                    .font(MuesliTheme.headline())
                Text("This account hasn’t been invited to share yet. You can still read notes shared with you.")
                    .font(MuesliTheme.body())
                if let account { Text(account).font(MuesliTheme.callout()).foregroundStyle(.secondary) }
                Button("Sign out") { session.signOut() }
                    .buttonStyle(SharingSecondaryButtonStyle()).disabled(busy)
            case .needsSubscription:
                Text("Subscribe to share").font(MuesliTheme.title3())
                if let account { Text("Signed in as \(account)").textSelection(.enabled) }
                Text("muesli Plus is $2.99/month. This preview uses test checkout; you won’t be charged.")
                Button("Continue to checkout") { session.subscribe() }
                    .buttonStyle(.borderedProminent).disabled(busy)
            case .unavailable:
                Text("Sharing access unavailable").font(MuesliTheme.title3())
                Button("Check again") { session.refresh() }.buttonStyle(.borderedProminent).disabled(busy)
            case .ready:
                EmptyView()
            }
            if !session.message.isEmpty { Text(session.message).font(MuesliTheme.callout()) }
        }
        .font(MuesliTheme.body())
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(MuesliTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(MuesliTheme.surfaceBorder).allowsHitTesting(false) }
        .tint(MuesliTheme.accent)
    }

    private func upload() {
        guard Self.enabled, !busy, !attempted, accepted, validRecipients, let token, let termsVersion, account != nil, session.canShare else { return }
        // This is the sole content-bearing network call, reachable only from the explicit button.
        uploading = true
        attempted = true
        message = ""
        Task { @MainActor in
            defer { uploading = false }
            do {
                let snapshot: [String: Any] = ["title": title, "summary": summary,
                    "transcript": includeTranscript ? transcript : "", "recipients": emails,
                    "confirmed": true, "accepted": true, "termsVersion": termsVersion, "requestId": requestID]
                let result = try await PlusPreviewClient.call("upload", token: token, body: snapshot)
                guard let link = result["url"] as? String, let url = URL(string: link), url.scheme == "https",
                    url.host == "notes.muesli.works"
                else {
                    throw PlusPreviewClient.Failure(status: 0, message: "Check Shared notes to confirm the result.")
                }
                guard let expiresAt = result["expiresAt"] as? Double else {
                    throw PlusPreviewClient.Failure(status: 0, message: "Check Shared notes to confirm the result.")
                }
                onShared(url, emails, Date(timeIntervalSince1970: expiresAt))
                sharedURL = url
                NSWorkspace.shared.open(url)
            } catch {
                message =
                    error.localizedDescription
                    + " Check Shared notes before retrying; an interrupted request may have completed."
            }
        }
    }
}

private struct SharingSuccessView: View {
    let url: URL
    let recipients: [String]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var copied = false

    var body: some View {
        VStack(spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Color(hex: 0x15803D), in: Circle())
                    .scaleEffect(appeared ? 1 : 0.7)
                    .opacity(appeared ? 1 : 0)
                    .accessibilityHidden(true)
                Text("Shared").font(.title.bold())
            }
            Text("Shared with " + recipients.joined(separator: ", ")).font(.callout).lineLimit(2).textSelection(.enabled)
            HStack(spacing: 12) {
                Button("Open note", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(url) }
                    .buttonStyle(SharingPrimaryButtonStyle())
                Button(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "link") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
                .buttonStyle(SharingSecondaryButtonStyle())
                Button("Manage access", systemImage: "person.2") {
                    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                    components?.fragment = "permissions"
                    if let destination = components?.url { NSWorkspace.shared.open(destination) }
                }
                .buttonStyle(SharingSecondaryButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.65)) {
                appeared = true
            }
        }
    }
}

struct SharingSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.titleAndIcon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(hex: configuration.isPressed ? 0x4B5563 : 0x374151),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.3)))
    }
}

struct SharingPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.titleAndIcon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Color(hex: 0x2563EB).opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4),
                in: RoundedRectangle(cornerRadius: 6))
    }
}

enum PlusPreviewClient {
    struct Failure: LocalizedError {
        let status: Int
        let message: String
        var errorDescription: String? { message }
    }
    // Ephemeral transport deliberately avoids the browser's cookies and a disk response cache.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
    static func call(_ path: String, token: String? = nil, body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://notes.muesli.works/api/preview/" + path)!)
        request.timeoutInterval = 30
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Failure(status: 0, message: "Could not reach Muesli sharing.")
        }
        let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(http.statusCode) else {
            throw Failure(
                status: http.statusCode, message: result["error"] as? String ?? "Could not reach Muesli sharing.")
        }
        return result
    }
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.muesli.plus.preview") + ".sharing",
            kSecAttrAccount as String: "device",
        ]
    }
    static func readToken() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
    static func clearToken() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure(status: 0, message: "Could not remove the connection from Keychain.")
        }
    }
    static func saveToken(_ token: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else {
            throw Failure(status: 0, message: "Could not save the connection in Keychain.")
        }
        var q = query
        q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else {
            throw Failure(status: 0, message: "Could not save the connection in Keychain.")
        }
    }
}
