import SwiftUI
import UniformTypeIdentifiers
#if canImport(MessageUI)
import MessageUI
#endif
#if os(macOS)
import AppKit
#endif

/// Settings rows for the crash reports `CrashDiagnosticsStore` keeps: Send diagnostics and Clear.
///
/// Send diagnostics opens a Mail message to the app's support address with the reports attached as one JSON
/// file. Where Mail is not set up it opens the share sheet with the same file instead. Nothing leaves the device
/// unless the person sends it from there.
struct CrashDiagnosticsSection: View {
    let store: CrashDiagnosticsStore
    var header: LocalizedStringKey = "Crash reports"
    /// Runs after Clear, for an app that keeps another copy of the payloads.
    var onClear: (() -> Void)?

    @State private var count = 0
    @State private var confirmsClear = false
    @State private var failure: String?
    #if os(iOS)
    @State private var mail: CrashDiagnosticsMail?
    #endif

    var body: some View {
        Section {
            sendRow
                .onAppear(perform: refresh)
                .onReceive(NotificationCenter.default.publisher(for: CrashDiagnosticsStore.didChange)) { _ in
                    refresh()
                }
                .alert("Diagnostics", isPresented: failureBinding) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(failure ?? "")
                }
                #if os(iOS)
                .sheet(item: $mail) { mail in
                    CrashDiagnosticsMailView(mail: mail).ignoresSafeArea()
                }
                #endif
            if count > 0 {
                Button("Clear", role: .destructive) { confirmsClear = true }
                    .accessibilityIdentifier("crash-diagnostics.clear")
                    .confirmationDialog("Clear", isPresented: $confirmsClear, titleVisibility: .hidden) {
                        Button("Clear", role: .destructive) {
                            store.clear()
                            onClear?()
                        }
                        Button("Cancel", role: .cancel) {}
                    }
            }
        } header: {
            Text(header)
        } footer: {
            Text("Reports stay on this device until you send them. Host names, user names, file paths and tokens are removed first.")
        }
    }

    // MARK: Send row

    @ViewBuilder private var sendRow: some View {
        if count == 0 {
            LabeledContent {
                Text("No reports yet")
            } label: {
                Label("Send diagnostics", systemImage: "stethoscope")
            }
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("crash-diagnostics.send")
        } else if canComposeMail {
            Button(action: composeMail) { sendLabel }
                .accessibilityIdentifier("crash-diagnostics.send")
        } else {
            ShareLink(
                item: CrashDiagnosticsFile(store: store),
                subject: Text(subject),
                message: Text(messageBody),
                preview: SharePreview(previewTitle)
            ) { sendLabel }
                .accessibilityIdentifier("crash-diagnostics.send")
        }
    }

    private var sendLabel: some View {
        LabeledContent {
            Text(count, format: .number)
        } label: {
            Label("Send diagnostics", systemImage: "stethoscope")
        }
    }

    private var previewTitle: String { "\(store.configuration.appName) diagnostics" }

    private var subject: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return "\(store.configuration.appName) diagnostics \(version)".trimmingCharacters(in: .whitespaces)
    }

    private var messageBody: String {
        "The attached file holds the crash, hang and memory reports \(store.configuration.appName) saved on this "
            + "device. Host names, user names, file paths and tokens were removed before they were saved."
    }

    private var failureBinding: Binding<Bool> {
        Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
    }

    private func refresh() {
        count = store.reportCount
    }

    // MARK: Mail

    private var canComposeMail: Bool {
        #if os(iOS)
        MFMailComposeViewController.canSendMail()
        #elseif os(macOS)
        NSSharingService(named: .composeEmail) != nil
        #else
        false
        #endif
    }

    private func composeMail() {
        let file: URL
        do {
            file = try store.writeExportFile()
        } catch {
            failure = error.localizedDescription
            return
        }
        #if os(iOS)
        mail = CrashDiagnosticsMail(
            recipient: store.configuration.supportAddress, subject: subject, body: messageBody, file: file)
        #elseif os(macOS)
        guard let service = NSSharingService(named: .composeEmail) else { return }
        service.recipients = [store.configuration.supportAddress]
        service.subject = subject
        service.perform(withItems: [messageBody, file])
        #endif
    }
}

/// The export as a file for the share sheet, written only when the person picks a destination.
nonisolated struct CrashDiagnosticsFile: Transferable {
    let store: CrashDiagnosticsStore

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { file in
            SentTransferredFile(try file.store.writeExportFile())
        }
    }
}

#if os(iOS)
nonisolated struct CrashDiagnosticsMail: Identifiable {
    let id = UUID()
    let recipient: String
    let subject: String
    let body: String
    let file: URL
}

/// The system Mail compose sheet with the diagnostics file attached.
struct CrashDiagnosticsMailView: UIViewControllerRepresentable {
    let mail: CrashDiagnosticsMail
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(finish: { [dismiss] in dismiss() }) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.mailComposeDelegate = context.coordinator
        controller.setToRecipients([mail.recipient])
        controller.setSubject(mail.subject)
        controller.setMessageBody(mail.body, isHTML: false)
        if let data = try? Data(contentsOf: mail.file) {
            controller.addAttachmentData(data, mimeType: "application/json", fileName: mail.file.lastPathComponent)
        }
        return controller
    }

    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        private let finish: @MainActor @Sendable () -> Void

        init(finish: @escaping @MainActor @Sendable () -> Void) { self.finish = finish }

        nonisolated func mailComposeController(
            _ controller: MFMailComposeViewController,
            didFinishWith result: MFMailComposeResult,
            error: Error?
        ) {
            // MessageUI calls its delegate on the main thread.
            let finish = self.finish
            MainActor.assumeIsolated { finish() }
        }
    }
}
#endif

extension CrashDiagnosticsStore {
    /// Tescam's crash, hang and exit reports, started at launch and sent only from Settings.
    static let shared = CrashDiagnosticsStore(configuration: .init(
        appName: "Tescam",
        supportAddress: "contact+tescam@magrathean.uk"))
}
