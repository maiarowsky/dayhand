import DayhandCore
import DayhandLocalization
import SwiftUI

/// Connect to a server with a one-time code from `dayhand pair` (or a `dayhand://pair` / `helm://pair` link).
struct ConnectView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var working = false
    @State private var error: String?
    /// The plan of another server, while the user is asked whether to replace it.
    @State private var replace: PlanReplace?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Connect to your server")).font(.title2).bold()
            Text(tr("On a computer signed in to your server, run dayhand pair and type the code it shows, or open the link it prints. The code works once, for 10 minutes."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField(tr("Server address"), text: $address, prompt: Text(verbatim: "https://<name>.convex.site"))
                TextField(tr("Pairing code"), text: $code, prompt: Text(verbatim: "XXXX-XXXX-XXXX"))
                    .onSubmit { connect() }
            }
            .formStyle(.grouped)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.overdue)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(tr("Not Now, Use Dayhand Offline")) {
                    model.useOffline = true
                    dismiss()
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(tr("Connect")) { connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || address.isEmpty || code.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            address = model.connectPrefill?.serverUrl ?? model.lastServerUrl ?? ""
            code = model.connectPrefill?.code ?? ""
        }
        .confirmationDialog(
            tr("Replace the plan on this Mac?"),
            isPresented: Binding(get: { replace != nil }, set: { if !$0 { replace = nil } }),
            presenting: replace
        ) { replace in
            Button(tr("Replace and Connect"), role: .destructive) { connect(agreed: replace) }
            Button(tr("Cancel"), role: .cancel) {}
        } message: { replace in
            Text(Self.question(replace))
        }
    }

    private func connect(agreed: PlanReplace? = nil) {
        guard !working else { return }
        working = true
        error = nil
        Task {
            let outcome = await model.connect(address: address, code: code, agreed: agreed)
            working = false
            switch outcome {
            case .connected: break
            case .failed(let reason): error = Self.message(reason)
            case .replacesPlan(let plan): replace = plan
            }
        }
    }

    /// What goes from this Mac, what the old server never got and how to keep it, as the Android app asks.
    static func question(_ replace: PlanReplace) -> String {
        let old = hostAndPort(replace.oldServer)
        let new = hostAndPort(replace.newServer)
        let tasks = tr("\(replace.tasks) tasks")
        var parts = replace.onlyCopies
            ? [
                tr("This Mac holds the plan of \(old). Connecting to \(new) replaces it with the plan there and removes \(tasks) from this Mac."),
                tr("This server no longer has some of these tasks. The only copy is on this Mac, and connecting to another server deletes it."),
            ]
            : [tr("This Mac holds the plan of \(old). Connecting to \(new) replaces it with the plan there and removes \(tasks) from this Mac. What reached \(old) stays there.")]
        if replace.projects > 0 { parts.append(tr("Projects removed from this Mac: \(replace.projects) (including their notes).")) }
        if replace.pending > 0 {
            let changes = tr("\(replace.pending) changes")
            parts.append(tr("\(changes) not sent to \(old) yet will be lost."))
        }
        if !replace.onlyCopies { parts.append(tr("To keep them, connect to \(old) again.")) }
        return parts.joined(separator: "\n\n")
    }

    private static func hostAndPort(_ url: String) -> String {
        guard let components = URLComponents(string: url), let host = components.host else { return url }
        return components.port.map { "\(host):\($0)" } ?? host
    }

    /// The reasons in words, as the Android Connect screen says them.
    static func message(_ error: ConnectError) -> String {
        switch error {
        case .badAddress: return tr("That is not a server address. It looks like https://<name>.convex.site.")
        case .badCode: return tr("A pairing code has 12 letters and digits, like E6M8-FE02-XSNT.")
        case .invalidCode: return tr("The code is wrong, used or expired. Run dayhand pair again for a new one.")
        case .rateLimited(let seconds):
            let wait = seconds.map { secs in secs >= 60 ? tr("\((secs + 59) / 60) min") : tr("\(secs) s") } ?? tr("a few minutes")
            return tr("Too many wrong codes on this server. Try again in \(wait).")
        case .unreachable: return tr("The server cannot be reached. Check the address and the network.")
        case .notDayhand: return tr("Something answered at that address, but it is not a Dayhand server.")
        case .serverError: return tr("The server has a problem. Try again later.")
        case .storage: return tr("The sign-in could not be saved in the Keychain.")
        case .planChanged: return tr("The plan on this Mac changed while connecting, so nothing was cleared. Connect again with a new code.")
        }
    }
}
