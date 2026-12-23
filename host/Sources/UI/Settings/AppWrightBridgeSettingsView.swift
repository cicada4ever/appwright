import SwiftUI

struct AppWrightBridgeSettingsView: View {
    let bridge: AppWrightBridge
    @State private var workerURL = ""
    @State private var token = ""

    var body: some View {
        Form {
            Section {
                TextField("https://your-worker.workers.dev", text: $workerURL)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                SecureField("Bridge token", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Connect") { bridge.saveConfiguration(workerURL: workerURL, token: token) }
                    .disabled(workerURL.isEmpty || token.isEmpty)
                if !bridge.workerURL.isEmpty {
                    Button("Disconnect", role: .destructive) { bridge.disconnect() }
                }
            } footer: {
                Text("Enter the Worker URL and BRIDGE_TOKEN configured in Cloudflare. The token is stored in this iPhone's Keychain.")
            }
            Section("Connection") {
                LabeledContent("Status", value: bridge.isConnected ? "Connected" : "Not connected")
                if let error = bridge.lastError { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("AppWright Bridge")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            workerURL = bridge.workerURL
            token = bridge.bridgeToken
        }
    }
}
