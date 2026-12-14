import Foundation

/// 统一自动化指令：同时服务于 sidelinker:// URL Scheme、CLI 远程控制以及快捷指令 AppIntents
enum AutomationCommand: Equatable, Sendable {
    case remoteOn(presetID: String?, portrait: Bool?)
    case remoteOff
    case remoteToggle
    case remoteSetPreset(id: String)
    case remoteRotate
    case sidecarConnect(policy: SidecarConnectionPolicy?)
    case sidecarDisconnect
    case openSettings

    static func parse(url: URL) -> AutomationCommand? {
        guard url.scheme?.lowercased() == "sidelinker",
              let host = url.host?.lowercased() else {
            return nil
        }
        let pathParts = url.pathComponents.filter { $0 != "/" }
        let action = pathParts.first?.lowercased() ?? ""
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []

        func queryValue(_ name: String) -> String? {
            queryItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
        }

        func parseBool(_ raw: String?) -> Bool? {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
            if ["1", "true", "yes", "on", "portrait"].contains(raw) { return true }
            if ["0", "false", "no", "off", "landscape"].contains(raw) { return false }
            return nil
        }

        switch host {
        case "remote":
            switch action {
            case "on":
                return .remoteOn(presetID: queryValue("preset"), portrait: parseBool(queryValue("portrait")))
            case "off":
                return .remoteOff
            case "toggle", "":
                return .remoteToggle
            case "preset":
                let id = pathParts.dropFirst().first ?? queryValue("id") ?? queryValue("preset")
                guard let id, !id.isEmpty else { return nil }
                return .remoteSetPreset(id: id)
            case "rotate":
                return .remoteRotate
            default:
                return nil
            }
        case "sidecar":
            switch action {
            case "connect", "":
                let rawPolicy = queryValue("policy")?.lowercased()
                let policy: SidecarConnectionPolicy? = switch rawPolicy {
                case "wired", "wiredonly": .wiredOnly
                case "preferwired", "wireless": .preferWired
                default: nil
                }
                return .sidecarConnect(policy: policy)
            case "disconnect":
                return .sidecarDisconnect
            default:
                return nil
            }
        case "settings":
            return .openSettings
        default:
            return nil
        }
    }

    func toURL() -> URL {
        var components = URLComponents()
        components.scheme = "sidelinker"
        switch self {
        case .remoteOn(let presetID, let portrait):
            components.host = "remote"
            components.path = "/on"
            var items: [URLQueryItem] = []
            if let presetID { items.append(URLQueryItem(name: "preset", value: presetID)) }
            if let portrait { items.append(URLQueryItem(name: "portrait", value: portrait ? "1" : "0")) }
            if !items.isEmpty { components.queryItems = items }
        case .remoteOff:
            components.host = "remote"
            components.path = "/off"
        case .remoteToggle:
            components.host = "remote"
            components.path = "/toggle"
        case .remoteSetPreset(let id):
            components.host = "remote"
            components.path = "/preset"
            components.queryItems = [URLQueryItem(name: "id", value: id)]
        case .remoteRotate:
            components.host = "remote"
            components.path = "/rotate"
        case .sidecarConnect(let policy):
            components.host = "sidecar"
            components.path = "/connect"
            if let policy {
                components.queryItems = [URLQueryItem(name: "policy", value: policy.rawValue)]
            }
        case .sidecarDisconnect:
            components.host = "sidecar"
            components.path = "/disconnect"
        case .openSettings:
            components.host = "settings"
        }
        return components.url!
    }
}
