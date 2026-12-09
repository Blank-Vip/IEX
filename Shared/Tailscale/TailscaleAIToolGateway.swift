import Foundation

enum TailscaleAIToolGateway {
    static let definitions = [
        AgentToolDefinition(
            name: "tailscale_status",
            description: "读取 Ze 的 Tailscale 节点状态、本机地址及可见设备。",
            parameters: ["tool_title": AgentToolParam(type: .string, description: "显示给用户的简短操作标题")],
            required: ["tool_title"],
            propertyOrdering: ["tool_title"]
        ),
        AgentToolDefinition(
            name: "tailscale_configure",
            description: "创建或更新 Ze 的本机 Tailscale 配置并启动节点。需要登录时，引导用户前往设置中的 Tailscale 页面完成授权。",
            parameters: [
                "tool_title": AgentToolParam(type: .string, description: "显示给用户的简短操作标题"),
                "hostname": AgentToolParam(type: .string, description: "可选的专用网络设备名，使用字母、数字和连字符"),
                "accept_routes": AgentToolParam(type: .boolean, description: "是否接受其他设备发布的子网路由"),
                "exit_node_dns": AgentToolParam(type: .boolean, description: "是否通过出口节点解析普通域名"),
                "exit_node_fail_closed": AgentToolParam(type: .boolean, description: "出口节点离线时是否阻断经过该节点的连接"),
                "exit_node_ip": AgentToolParam(type: .string, description: "可选的出口节点 Tailscale IP，传空字符串则关闭"),
            ],
            required: ["tool_title"],
            propertyOrdering: ["tool_title", "hostname", "accept_routes", "exit_node_ip", "exit_node_dns", "exit_node_fail_closed"]
        ),
        AgentToolDefinition(
            name: "tailscale_delete_config",
            description: "删除这台设备在 Ze 中的 Tailscale 配置与身份。用户在应用内确认后执行。",
            parameters: ["tool_title": AgentToolParam(type: .string, description: "显示给用户的简短操作标题")],
            required: ["tool_title"],
            propertyOrdering: ["tool_title"]
        ),
    ]

    struct Result {
        let output: String
        let success: Bool
    }

    @MainActor
    static func execute(name: String, arguments: [String: Any]) async -> Result {
        let manager = TailscaleManager.shared
        do {
            switch name {
            case "tailscale_status":
                return Result(output: try await manager.agentStatusJSON(), success: true)
            case "tailscale_configure":
                let hostname = (arguments["hostname"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let acceptRoutes = arguments["accept_routes"] as? Bool
                let exitNodeIP = arguments["exit_node_ip"] as? String
                try await manager.configure(
                    hostname: hostname, acceptRoutes: acceptRoutes, exitNodeIP: exitNodeIP,
                    exitNodeDNS: arguments["exit_node_dns"] as? Bool,
                    exitNodeFailClosed: arguments["exit_node_fail_closed"] as? Bool
                )
                if !manager.configuration.enabled { try await manager.start() }
                let snapshot = try await manager.agentStatusJSON()
                let message = String(localized: "Tailscale configuration saved.")
                let settings = String(localized: "Open Tailscale settings")
                return Result(output: "\(message) [\(settings)](ze://settings/tailscale)\n\(snapshot)", success: true)
            case "tailscale_delete_config":
                try await manager.deleteConfiguration()
                return Result(output: String(localized: "Local Tailscale identity and configuration removed."), success: true)
            default:
                return Result(output: String(localized: "Unknown Tailscale action."), success: false)
            }
        } catch {
            return Result(output: String(format: String(localized: "Tailscale operation failed: %@"), error.localizedDescription), success: false)
        }
    }

}
