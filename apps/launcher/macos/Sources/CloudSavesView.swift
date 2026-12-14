#if os(iOS) && OPENMW_USE_SAVESPACE
    import SwiftUI
    import UIKit

    /// Logs this device in to a SaveSpace server for cloud saves (docs/savespace.md). The game syncs its saves with the
    /// server while it runs; the login is kept in SaveSpace's folder in the app container, where the game reads it.
    final class CloudSavesModel: ObservableObject {
        @Published var server = ""
        @Published var username = ""
        @Published var password = ""
        @Published var deviceName = UIDevice.current.name
        @Published private(set) var loggedInServer = ""
        @Published private(set) var loggedInUser = ""
        @Published private(set) var busy = false
        @Published private(set) var status = ""

        var isLoggedIn: Bool { !loggedInServer.isEmpty }

        init() { refresh() }

        /// A client for the game's saves folder, as the engine creates it (game id and file patterns included).
        private static func makeClient() -> OpaquePointer? {
            let saves = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("openmw/saves")
            let pattern = strdup("*/*.omwsave")
            defer { free(pattern) }
            let patterns: [UnsafePointer<CChar>?] = [UnsafePointer(pattern)]
            return savespace_client_new(nil, "openmw", saves.path, patterns, patterns.count)
        }

        func refresh() {
            guard let client = Self.makeClient() else { return }
            defer { savespace_client_free(client) }
            loggedInServer = String(cString: savespace_server(client))
            loggedInUser = String(cString: savespace_username(client))
        }

        /// Runs blocking SaveSpace calls off the main thread; work returns the status line to show.
        private func run(_ work: @escaping (OpaquePointer) -> String) {
            busy = true
            status = ""
            DispatchQueue.global(qos: .userInitiated).async {
                var message = "SaveSpace could not start."
                if let client = Self.makeClient() {
                    message = work(client)
                    savespace_client_free(client)
                }
                DispatchQueue.main.async {
                    self.busy = false
                    self.status = message
                    self.refresh()
                }
            }
        }

        private static func error(_ client: OpaquePointer) -> String {
            String(cString: savespace_last_error(client))
        }

        func logIn() {
            let (server, username, password, device) = (
                server.trimmingCharacters(in: .whitespaces), username.trimmingCharacters(in: .whitespaces),
                password, deviceName.trimmingCharacters(in: .whitespaces)
            )
            run { client in
                guard savespace_login(client, server, username, password, device.isEmpty ? nil : device) == 0 else {
                    return "Could not log in: \(Self.error(client))"
                }
                var result = savespace_sync_result()
                guard savespace_sync(client, &result) == 0 else {
                    return "Logged in, but the first sync failed: \(Self.error(client))"
                }
                return "Logged in. \(Self.describe(result))"
            }
            self.password = ""
        }

        func syncNow() {
            run { client in
                var result = savespace_sync_result()
                guard savespace_sync(client, &result) == 0 else { return "Sync failed: \(Self.error(client))" }
                return Self.describe(result)
            }
        }

        func logOut() {
            run { client in
                savespace_logout(client) == 0 ? "Logged out." : "Logged out here: \(Self.error(client))"
            }
        }

        private static func describe(_ r: savespace_sync_result) -> String {
            var parts: [String] = []
            if r.downloaded > 0 { parts.append("\(r.downloaded) downloaded") }
            if r.uploaded > 0 { parts.append("\(r.uploaded) uploaded") }
            if r.deleted_local + r.deleted_remote > 0 { parts.append("\(r.deleted_local + r.deleted_remote) deleted") }
            if r.conflicts > 0 { parts.append("\(r.conflicts) kept as conflict copies") }
            return parts.isEmpty ? "Saves are up to date." : "Saves synced: " + parts.joined(separator: ", ") + "."
        }
    }

    struct CloudSavesView: View {
        @StateObject private var model = CloudSavesModel()

        var body: some View {
            Form {
                if model.isLoggedIn {
                    Section("Account") {
                        LabeledContent("Server", value: model.loggedInServer)
                        LabeledContent("Account", value: model.loggedInUser)
                        Button("Sync Now") { model.syncNow() }
                        Button("Log Out", role: .destructive) { model.logOut() }
                    }
                } else {
                    Section {
                        TextField("Server URL", text: $model.server, prompt: Text("https://saves.example.com"))
                            .keyboardType(.URL)
                            .textContentType(.URL)
                        TextField("Username", text: $model.username)
                            .textContentType(.username)
                        SecureField("Password", text: $model.password)
                            .textContentType(.password)
                        TextField("Device Name", text: $model.deviceName)
                        Button("Log In") { model.logIn() }
                            .disabled(model.server.isEmpty || model.username.isEmpty || model.password.isEmpty)
                    } header: {
                        Text("SaveSpace Server")
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }

                if model.busy {
                    ProgressView()
                } else if !model.status.isEmpty {
                    Text(model.status)
                }

                Section {
                } footer: {
                    Text(
                        "While OpenMW runs, saves made here are uploaded within seconds, and saves made on your other "
                            + "devices appear in the Load menu. If a save changed on two devices, both are kept."
                    )
                }
            }
            .disabled(model.busy)
        }
    }
#endif
