import Foundation
import Observation
import Security
import UIKit
import AgentKit
import EditRunKit

/// Command relay between AppWright and the AppWright MCP Worker.
/// Commands are executed against ProjectStore and ProjectBuilding; no agent/model is involved.
@MainActor
@Observable
final class AppWrightBridge {
    private(set) var isConnected = false
    private(set) var lastError: String?
    private(set) var workerURL: String
    private(set) var bridgeToken: String

    private let store: ProjectStore
    private let builder: any ProjectBuilding
    private let agentChats: AgentChatRegistry
    private let launcher: GuestLauncher?
    private var pollTask: Task<Void, Never>?
    private let session = URLSession(configuration: .ephemeral)
    private static let keychainService = "studio.blackpaw.appwright.bridge"

    init(store: ProjectStore, builder: any ProjectBuilding, agentChats: AgentChatRegistry, launcher: GuestLauncher?) {
        self.store = store
        self.builder = builder
        self.agentChats = agentChats
        self.launcher = launcher
        workerURL = Self.readSecret("worker-url") ?? ""
        bridgeToken = Self.readSecret("bridge-token") ?? ""
    }

    func saveConfiguration(workerURL rawURL: String, token rawToken: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "https", url.host != nil else {
            lastError = "Enter your HTTPS Cloudflare Worker URL."
            return
        }
        guard token.count >= 32 else {
            lastError = "Enter the full bridge token (at least 32 characters)."
            return
        }
        pollTask?.cancel()
        pollTask = nil
        workerURL = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        bridgeToken = token
        Self.writeSecret(workerURL, account: "worker-url")
        Self.writeSecret(bridgeToken, account: "bridge-token")
        lastError = nil
        start()
    }

    func disconnect() {
        pollTask?.cancel()
        pollTask = nil
        isConnected = false
        Self.deleteSecret("worker-url")
        Self.deleteSecret("bridge-token")
        workerURL = ""
        bridgeToken = ""
        lastError = nil
    }

    func start() {
        guard pollTask == nil, !workerURL.isEmpty, !bridgeToken.isEmpty else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.pollOnce()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func pollOnce() async {
        guard !bridgeToken.isEmpty else {
            isConnected = false
            lastError = "Configure the bridge token in Settings."
            return
        }
        guard let url = URL(string: workerURL + "/bridge/poll") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \\(bridgeToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                isConnected = false
                lastError = "Worker connection failed."
                return
            }
            isConnected = true
            lastError = nil
            let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let command = payload?["command"] as? [String: Any],
                  let id = command["id"] as? String,
                  let name = command["name"] as? String,
                  let args = command["arguments"] as? [String: Any] else { return }
            let result = await execute(name: name, arguments: args)
            await sendResult(id: id, result: result)
        } catch {
            isConnected = false
            lastError = error.localizedDescription
        }
    }

    private func sendResult(id: String, result: [String: Any]) async {
        guard let url = URL(string: workerURL + "/bridge/result"),
              let body = try? JSONSerialization.data(withJSONObject: ["id": id, "result": result]) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(bridgeToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (_, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                lastError = "Couldn't return the command result to the Worker."
                return
            }
        } catch { lastError = error.localizedDescription }
    }

    private func execute(name: String, arguments: [String: Any]) async -> [String: Any] {
        let updatesProject = ["rename_project", "delete_project", "write_file", "delete_file", "set_app_icon",
                              "write_asset", "delete_asset", "replace_project_files"].contains(name)
        let updatesProjects = ["create_project", "rename_project", "delete_project", "set_app_icon"].contains(name)
        if updatesProject, let id = arguments["project_id"] as? String {
            NotificationCenter.default.post(name: .appWrightBridgeProjectWillChange, object: id)
        }
        defer {
            if updatesProject, let id = arguments["project_id"] as? String {
                NotificationCenter.default.post(name: .appWrightBridgeProjectChanged, object: id)
            }
            if updatesProjects {
                NotificationCenter.default.post(name: .appWrightBridgeProjectsChanged, object: nil)
            }
        }
        do {
            if updatesProject, let id = try? projectID(arguments), agentChats.isRunning(projectID: id) {
                throw BridgeError.projectBusy
            }
            switch name {
            case "device_status":
                return ["connected": true, "device": "AppWright", "projects": store.list().projects.count]
            case "list_projects":
                return ["projects": store.list().projects.map { ["id": $0.id.uuidString, "name": $0.name, "bundle_id": $0.bundleID, "files": $0.fileOrder] }]
            case "create_project":
                let project = try store.create(name: try string("name", arguments))
                return ["id": project.id.uuidString, "name": project.name, "files": project.fileOrder]
            case "rename_project":
                let id = try projectID(arguments)
                let project = try store.rename(id, to: string("name", arguments))
                return ["id": project.id.uuidString, "name": project.name]
            case "delete_project":
                guard arguments["confirm"] as? Bool == true else { throw BridgeError.confirmationRequired }
                let id = try projectID(arguments)
                guard !agentChats.isRunning(projectID: id) else { throw BridgeError.projectBusy }
                if let model = builder as? ProjectBuildModel {
                    try await ProjectDeletion.delete(projectID: id, store: store, launcher: model.launcher)
                } else {
                    try store.delete(id)
                }
                agentChats.discard(projectID: id)
                return ["deleted": true]
            case "list_files":
                let id = try projectID(arguments)
                let project = try store.load(id)
                return ["project": project.name, "files": project.fileOrder,
                        "assets": store.assetStore(for: id).list().map(\.name)]
            case "list_assets":
                let id = try projectID(arguments)
                return ["assets": store.assetStore(for: id).list().map { ["path": $0.name, "bytes": $0.bytes, "kind": String(describing: $0.kind)] }]
            case "read_asset":
                let id = try projectID(arguments)
                let path = try string("path", arguments)
                let data = try store.assetStore(for: id).read(name: path, limit: 1_048_576)
                return ["path": path, "base64": data.base64EncodedString()]
            case "write_asset":
                let id = try projectID(arguments)
                let path = try string("path", arguments)
                guard let encoded = arguments["base64"] as? String,
                      let data = Data(base64Encoded: encoded), data.count <= 1_048_576 else {
                    throw BridgeError.invalidAssetData
                }
                try store.assetStore(for: id).write(name: path, data: data)
                return ["written": path, "bytes": data.count]
            case "delete_asset":
                guard arguments["confirm"] as? Bool == true else { throw BridgeError.confirmationRequired }
                let id = try projectID(arguments)
                let path = try string("path", arguments)
                try store.assetStore(for: id).delete(name: path)
                return ["deleted": path]
            case "export_project":
                let id = try projectID(arguments)
                let project = try store.load(id)
                var totalBytes = 0
                let files = try project.fileOrder.map { path -> [String: String] in
                    let contents = try store.read(file: path, in: id)
                    totalBytes += contents.utf8.count
                    guard totalBytes <= 1_000_000 else { throw BridgeError.invalidFileSet }
                    return ["path": path, "contents": contents]
                }
                return ["id": project.id.uuidString, "name": project.name, "bundle_id": project.bundleID, "files": files]
            case "replace_project_files":
                guard arguments["confirm"] as? Bool == true else { throw BridgeError.confirmationRequired }
                let id = try projectID(arguments)
                guard let incoming = arguments["files"] as? [[String: Any]], !incoming.isEmpty, incoming.count <= 100 else {
                    throw BridgeError.invalidFileSet
                }
                var validated: [(String, String)] = []
                var seen = Set<String>()
                var totalBytes = 0
                for item in incoming {
                    let path = try safeSourcePath(["path": item["path"] ?? ""])
                    try ProjectStore.validateFileName(path, existing: [], reserved: store.reservedFileNames)
                    guard let contents = item["contents"] as? String, seen.insert(path.lowercased()).inserted else {
                        throw BridgeError.invalidFileSet
                    }
                    totalBytes += contents.utf8.count
                    guard totalBytes <= 1_000_000 else { throw BridgeError.invalidFileSet }
                    validated.append((path, contents))
                }
                let existing = try store.load(id).fileOrder
                for path in existing where !seen.contains(path.lowercased()) { _ = try store.deleteFile(id, name: path) }
                for (path, contents) in validated {
                    var current = try store.load(id).fileOrder
                    if let oldName = current.first(where: { $0.caseInsensitiveCompare(path) == .orderedSame }) {
                        if oldName != path {
                            _ = try store.renameFile(id, from: oldName, to: path)
                            current = try store.load(id).fileOrder
                        }
                        try store.write(file: path, contents: contents, in: id)
                    } else {
                        _ = try store.addFile(id, name: path, contents: contents)
                    }
                }
                return ["updated": validated.count, "deleted": existing.count - validated.filter { existing.contains($0.0) }.count]
            case "read_file":
                let id = try projectID(arguments)
                let path = try safeSourcePath(arguments)
                let project = try store.load(id)
                guard project.fileOrder.contains(path) else { throw BridgeError.fileNotFound(path) }
                return ["path": path, "contents": try store.read(file: path, in: id)]
            case "write_file":
                let id = try projectID(arguments)
                let path = try safeSourcePath(arguments)
                let contents = try string("contents", arguments)
                let project = try store.load(id)
                if project.fileOrder.contains(path) {
                    try store.write(file: path, contents: contents, in: id)
                } else {
                    _ = try store.addFile(id, name: path, contents: contents)
                }
                return ["written": path]
            case "delete_file":
                guard arguments["confirm"] as? Bool == true else { throw BridgeError.confirmationRequired }
                let id = try projectID(arguments)
                let path = try safeSourcePath(arguments)
                _ = try store.deleteFile(id, name: path)
                return ["deleted": path]
            case "set_app_icon":
                let id = try projectID(arguments)
                let tintName = try string("tint", arguments)
                guard let tint = AppTint(rawValue: tintName) else { throw BridgeError.invalidTint }
                var project = try store.load(id)
                if let name = arguments["name"] as? String, !name.isEmpty { project = try store.rename(id, to: name) }
                project = try store.setIcon(id, AppIcon(symbol: string("symbol", arguments), tint: tint))
                return ["name": project.name, "symbol": project.icon.symbol, "tint": project.icon.tint.rawValue]
            case "capture_screenshot":
                guard let launcher, let raw = await launcher.captureRunningScreenshot(),
                      let image = UIImage(data: raw) else { throw BridgeError.screenshotUnavailable }
                let pixelWidth = image.cgImage?.width ?? Int(image.size.width * image.scale)
                let pixelHeight = image.cgImage?.height ?? Int(image.size.height * image.scale)
                let ratio = min(1.0, sqrt(1_150_000.0 / Double(max(pixelWidth * pixelHeight, 1))))
                let size = CGSize(width: CGFloat(max(1, Int(Double(pixelWidth) * ratio))),
                                  height: CGFloat(max(1, Int(Double(pixelHeight) * ratio))))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let renderer = UIGraphicsImageRenderer(size: size, format: format)
                let jpeg = renderer.jpegData(withCompressionQuality: 0.72) { _ in
                    image.draw(in: CGRect(origin: .zero, size: size))
                }
                return ["mime_type": "image/jpeg", "base64": jpeg.base64EncodedString()]
            case "build_project":
                let project = try store.load(projectID(arguments))
                let report = await builder.build(project) { _ in }
                return ["project": project.name, "succeeded": report.succeeded,
                        "failure": report.failureMessage ?? "",
                        "diagnostics": report.diagnostics.map { ["file": $0.file ?? "", "line": $0.line, "column": $0.column, "message": $0.message] }]
            default:
                throw BridgeError.unknownCommand
            }
        } catch {
            return ["error": error.localizedDescription]
        }
    }

    private func projectID(_ args: [String: Any]) throws -> UUID {
        guard let raw = args["project_id"] as? String, let id = UUID(uuidString: raw) else { throw BridgeError.invalidProjectID }
        return id
    }

    private func safeSourcePath(_ args: [String: Any]) throws -> String {
        let path = try string("path", args)
        guard !path.contains("/"), !path.contains("\\"),
              path.hasSuffix(".swift"), !path.hasPrefix("."), !path.contains("..") else {
            throw BridgeError.invalidPath
        }
        return path
    }

    private func string(_ key: String, _ args: [String: Any]) throws -> String {
        guard let value = args[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BridgeError.missingArgument(key)
        }
        return value
    }

    private enum BridgeError: LocalizedError {
        case missingArgument(String), invalidProjectID, invalidPath, fileNotFound(String), invalidTint
        case confirmationRequired, unknownCommand, invalidAssetData, invalidFileSet, projectBusy, screenshotUnavailable
        var errorDescription: String? {
            return switch self {
            case .missingArgument(let key): "Missing argument: \(key)"
            case .invalidProjectID: "Invalid project ID."
            case .invalidPath: "Only plain Swift source file names are supported."
            case .fileNotFound(let path): "File not found: \(path)"
            case .invalidTint: "Unsupported tint. Use one of AppWright's named tints."
            case .confirmationRequired: "Set confirm=true to approve this destructive action."
            case .unknownCommand: "Unknown command."
            case .invalidAssetData: "Asset data must be valid base64 and no larger than 1 MB."
            case .invalidFileSet: "The source file set is invalid or exceeds 100 files."
            case .projectBusy: "This project has an active AI-agent request. Stop it in AppWright before deleting or replacing its files."
            case .screenshotUnavailable: "No running AppWright guest is available to capture."
            }
        }
    }

    private static func readSecret(_ account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: keychainService,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func writeSecret(_ value: String, account: String) {
        let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: keychainService,
                                  kSecAttrAccount as String: account]
        let data = Data(value.utf8)
        let status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = key
            item[kSecValueData as String] = data
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    private static func deleteSecret(_ account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: keychainService,
                       kSecAttrAccount as String: account] as CFDictionary)
    }
}


extension Notification.Name {
    static let appWrightBridgeProjectsChanged = Notification.Name("AppWrightBridgeProjectsChanged")
    static let appWrightBridgeProjectWillChange = Notification.Name("AppWrightBridgeProjectWillChange")
    static let appWrightBridgeProjectChanged = Notification.Name("AppWrightBridgeProjectChanged")
}
