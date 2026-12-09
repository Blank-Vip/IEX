import Foundation

// MARK: - Tool Definitions (Canonical)

extension AIChatViewModel {

    /// Keep tool registration and the tool handler on the exact model selected
    /// for the request, rather than the potentially stale UI model selection.
    var activeModelHasNativeVision: Bool {
        let model = resolveCurrentEntry()?.model ?? selectedModel
        return model.capabilities.supportedModalities.contains(.imageInput)
    }

    // MARK: - Tool Definitions (Canonical)

    func makeAgentTools() -> [AgentToolDefinition] {
        // [T-memory-toggle-gates-injection-and-tools-ios] memory_get and
        // memory_write are conditionally registered. When the per-session
        // toggle is off, drop both tool definitions so the LLM never sees
        // them. The system prompt also switches to a "memory disabled"
        // wording (see baseSystemPrompt below) so the model can correctly
        // tell the user to re-enable memory via /memory or Settings.
        let includeMemoryTools = memoryEnabled
        var tools: [AgentToolDefinition] = [
            AgentToolDefinition(
                name: "shell_execute",
                description: "Execute a command in an isolated Linux process (iSH/Alpine Linux). The command runs via /bin/sh -c with stdout and stderr captured separately via pipes. Each invocation spawns a fresh process — there is no shared terminal session. Default timeout is 15 minutes.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Install Python data analysis packages', 'List files in home directory'). Use the same language as the user."),
                    "command": AgentToolParam(type: .string, description: "The shell command to execute. Supports multi-line commands directly — no special escaping needed. Keep under 1000 chars; for longer scripts, write to a file with file_write first, then run it."),
                    "timeout": AgentToolParam(type: .integer, description: "Timeout in seconds (default: 900). Use a larger value for long-running commands like package installs."),
                    "delay": AgentToolParam(type: .integer, description: "Delay in seconds before execution begins. The tool blocks the agent flow during this wait WITHOUT occupying the iSH shell, so other concurrent tasks can use it. Use this instead of sleep commands to avoid resource contention."),
                ],
                required: ["tool_title", "command"],
                propertyOrdering: ["tool_title", "command", "timeout", "delay"]
            ),
            AgentToolDefinition(
                name: "ask_user",
                description: "Show an interactive question card and pause the agent until the user answers every question. Use this whenever the user must choose, clarify, or confirm something. There is no always-allow or remembered approval. If the user does not answer before timeout, the tool returns confirmed=false and status=unconfirmed; never infer or choose on the user's behalf. For structured cards, `questions` is a JSON-encoded array of 1-8 objects with question, optional unique id, options (strings or {label, description}), multi_select, or type=confirm with impact/risk. Confirmation cards expose Cancel/Allow; read answers[].decision, since confirmed only means answered. Legacy newline-separated `Question || Option A | Option B` remains accepted.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise title shown on the question card."),
                    "questions": AgentToolParam(type: .string, description: "JSON-encoded array, e.g. [{\"question\":\"Choose features\",\"options\":[\"Search\",\"Export\"],\"multi_select\":true}]. For approval use {\"type\":\"confirm\",\"question\":\"Exact action?\",\"impact\":\"Consequence\",\"risk\":\"medium\"}. Maximum 8 questions with unique ids. Legacy one-question-per-line `Question || A | B` also works."),
                    "timeout_seconds": AgentToolParam(type: .integer, description: "Optional timeout in seconds. Default 900. On timeout the result is unconfirmed."),
                ],
                required: ["tool_title", "questions"],
                propertyOrdering: ["tool_title", "questions", "timeout_seconds"]
            ),
            AgentToolDefinition(
                name: "file_read",
                description: "Read a local file or a read-only remote-disk:// address returned by remote_disk_list. Media downloads return a local path for read_image. Faster than shell_execute for reading files — no shell overhead. Returns file content with metadata. Rejects binary files.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Read Python script contents', 'Check system configuration file'). Use the same language as the user."),
                    "path": AgentToolParam(type: .string, description: "Absolute Linux path to read (e.g. /var/ze/workspace/data.csv)"),
                    "offset": AgentToolParam(type: .integer, description: "1-based line number to start reading from (default: 1). Ignored when direction is 'tail'."),
                    "lines": AgentToolParam(type: .integer, description: "Maximum number of lines to return (default: all lines up to max_length)"),
                    "max_length": AgentToolParam(type: .integer, description: "Maximum character length of returned content (default: 15000)"),
                    "direction": AgentToolParam(type: .string, description: "Read direction: 'head' (from start, default) or 'tail' (from end of file)"),
                ],
                required: ["tool_title", "path"],
                propertyOrdering: ["tool_title", "path", "offset", "lines", "direction", "max_length"]
            ),
            AgentToolDefinition(
                name: "file_write",
                description: "Write content to a file on the Linux filesystem. Faster than shell_execute for writing files. Creates the file if it doesn't exist. Use append mode to add to existing files.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Create Python statistics script', 'Write configuration file'). Use the same language as the user."),
                    "path": AgentToolParam(type: .string, description: "Absolute Linux path to write (e.g. /root/test.txt)"),
                    "content": AgentToolParam(type: .string, description: "The text content to write to the file"),
                    "append": AgentToolParam(type: .boolean, description: "If true, append to existing file instead of overwriting (default: false)"),
                    "create_dirs": AgentToolParam(type: .boolean, description: "If true, create parent directories if they don't exist (default: false)"),
                ],
                required: ["tool_title", "path", "content"],
                propertyOrdering: ["tool_title", "path", "content", "append", "create_dirs"]
            ),
            AgentToolDefinition(
                name: "file_edit",
                description: "Make targeted edits to an existing file using exact string replacement. ALWAYS use file_read first to see the current file contents before editing. Prefer file_edit over file_write when modifying existing files — only the changed part needs to be specified. The old_string must match exactly one location in the file (including whitespace/indentation), unless replace_all is true.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Fix typo in Python script', 'Update config value'). Use the same language as the user."),
                    "path": AgentToolParam(type: .string, description: "Absolute Linux path to the file to edit (e.g. /root/script.py)"),
                    "old_string": AgentToolParam(type: .string, description: "The exact text to find in the file. Must match precisely including whitespace and indentation. Must be unique in the file unless replace_all is true."),
                    "new_string": AgentToolParam(type: .string, description: "The replacement text. Use empty string to delete old_string."),
                    "replace_all": AgentToolParam(type: .boolean, description: "If true, replace ALL occurrences of old_string (default: false)"),
                ],
                required: ["tool_title", "path", "old_string", "new_string"],
                propertyOrdering: ["tool_title", "path", "old_string", "new_string", "replace_all"]
            ),
            AgentToolDefinition(
                name: "browser_use",
                description: "Control a web browser with up to 3 tabs. Do NOT use this tool for ze:// action URLs (open_terminal, views, settings) — those are app deep links, use Markdown links in chat instead. The browser supports both web URLs and ze:// resource URLs. Use ze:// URLs to preview session files (e.g. navigate to ze://workspace/index.html). Sub-resources (JS, CSS, images, fonts) referenced via ze:// absolute paths or relative paths within HTML pages resolve correctly. Use navigate to open URLs, screenshot to see the page (returns an image), click/type to interact with elements, get_text/get_readable to extract content, scroll to navigate long pages, scroll_and_collect to scroll through infinite-scroll/virtual-rendered pages (like Twitter/X timelines) and accumulate unique content items across scroll positions in a single call, find_elements to discover interactive elements, get_page_info for page metadata, get_backbone to get a structural overview of the page DOM as a simplified tree, fetch to download files/resources using the page's session (returns metadata and a ze:// URL), new_tab to open an additional tab, close_tab to close a tab, and list_tabs to see all open tabs. Use set_viewport with viewport_width + viewport_height to override the viewport for the current session (e.g. before screenshotting a 1920×1080 HTML composition that would otherwise be cropped to the phone viewport); pass reset=true to drop the session override and fall back to the global browser setting. Use get_cookies to retrieve cookies for the current page URL / current site root domain only (including HttpOnly cookies). get_cookies supports optional 'keyword' (filter by cookie name) and 'fuzzy' (true=contains match, false=exact match, default true). It returns only a summary and an offload env file path — raw cookie values are NOT included in the tool response. To reuse cookies in shell commands: `. /var/ze/offloads/env_cookies_xxx.sh && command`. You may define alias variables when needed. Use set_cookies to write cookies into the current page's cookie store via the native cookie store (so even HttpOnly cookies, which JS cannot set, land). Pass a 'cookies' array of objects, each with name + value (required) and optional domain (defaults to the current page host), path (defaults to '/'), secure, http_only, and expires (Unix timestamp in seconds; omit for a session cookie). Use wait_for_dom_stable to wait until the page DOM stops changing (useful after navigation or interactions that trigger async data loading — polls every 0.5s, resolves when mutation rate gradient is stable for 3+ intervals, default timeout 10s). Use tab_id to target a specific tab (defaults to the most recently used tab).",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Open Wikipedia homepage', 'Take screenshot of current page'). Use the same language as the user."),
                    "action": AgentToolParam(type: .string, description: "The browser action to perform", enumValues: BrowserAction.allCases.filter { $0 != .requestTakeover }.map(\.rawValue)),
                    "url": AgentToolParam(type: .string, description: "URL to navigate to (for navigate action) or resource to download (for fetch action)"),
                    "selector": AgentToolParam(type: .string, description: "CSS selector for targeting elements (click, type, get_text, scroll, hover, find_elements). For scroll: specify a scrollable container to scroll (e.g. 'div.timeline'); if omitted, auto-detects the best scrollable element."),
                    "text": AgentToolParam(type: .string, description: "Text to type (for type action)"),
                    "coordinate_x": AgentToolParam(type: .integer, description: "X coordinate for click (alternative to selector)"),
                    "coordinate_y": AgentToolParam(type: .integer, description: "Y coordinate for click (alternative to selector)"),
                    "direction": AgentToolParam(type: .string, description: "Scroll direction", enumValues: ["up", "down"]),
                    "amount": AgentToolParam(type: .integer, description: "Scroll amount in pixels (default: 500)"),
                    "script": AgentToolParam(type: .string, description: "JavaScript code to execute (for execute_js action). The script runs inside an async function wrapper — `await` and top-level `return` are both supported (e.g. `var r = await fetch(url); return await r.json()`)."),
                    "user_agent": AgentToolParam(type: .string, description: "User agent profile to switch to", enumValues: ["desktop_safari", "mobile_safari"]),
                    "max_depth": AgentToolParam(type: .integer, description: "Maximum tree depth for get_backbone (default: 5)"),
                    "scroll_count": AgentToolParam(type: .integer, description: "Number of scroll steps for scroll_and_collect (default: 10, max: 20). Each step scrolls by 'amount' pixels and waits for new content."),
                    "item_selector": AgentToolParam(type: .string, description: "CSS selector for individual content items in scroll_and_collect (e.g. 'article', '[data-testid=\"tweet\"]'). If omitted, auto-detects repeated elements."),
                    "tab_id": AgentToolParam(type: .integer, description: "Target tab ID (optional, defaults to most recently used tab). Use list_tabs to see available tabs."),
                    "keywords": AgentToolParam(type: .string, description: "Filter cookies by name (for get_cookies). A space-separated string or array of strings. With fuzzy=true (default), ALL keywords must appear in the cookie name (case-insensitive). With fuzzy=false, cookie name must exactly equal any one of the provided keywords (case-insensitive). Omit to return all cookies for the current site."),
                    "fuzzy": AgentToolParam(type: .boolean, description: "Whether keyword matching is fuzzy (contains-all) or exact-any (for get_cookies, default: true)."),
                    "cookies": AgentToolParam(type: .string, description: "For set_cookies: a JSON array of cookie objects to write. Pass it as a JSON array (a JSON-encoded string of the array is also accepted). Each object: {\"name\": str (required), \"value\": str (required), \"domain\": str (optional, defaults to current page host), \"path\": str (optional, defaults to \"/\"), \"secure\": bool (optional), \"http_only\": bool (optional — sets an HttpOnly cookie that JS cannot read/set), \"expires\": int (optional, Unix timestamp in seconds; omit for a session cookie)}. Field-name variants from common cookie exports are accepted: httpOnly (=http_only), expirationDate (=expires), sameSite, and case/camel variants — so you can paste cookies verbatim from browser extensions (EditThisCookie / Cookie-Editor) or Playwright/Puppeteer storage."),
                    "timeout": AgentToolParam(type: .integer, description: "Timeout in seconds for wait_for_dom_stable (default: 10). The action polls every 0.5s and resolves when DOM mutation rate stabilizes."),
                    "viewport_width": AgentToolParam(type: .integer, description: "Viewport width in CSS pixels for set_viewport (e.g. 1920). Required together with viewport_height unless reset=true."),
                    "viewport_height": AgentToolParam(type: .integer, description: "Viewport height in CSS pixels for set_viewport (e.g. 1080). Required together with viewport_width unless reset=true."),
                    "reset": AgentToolParam(type: .boolean, description: "For set_viewport: when true, clear the session-level viewport override and fall back to the global browser setting."),
                    "full_page": AgentToolParam(type: .boolean, description: "For screenshot: capture the entire scrollable page by temporarily resizing the WebView to document.documentElement.scrollHeight. Default false captures viewport only. Capped at 32768px tall; when capped, result text includes 'Truncated: true' and the original height."),
                ],
                required: ["tool_title", "action"],
                propertyOrdering: ["tool_title", "action", "tab_id", "url", "selector", "text", "coordinate_x", "coordinate_y", "direction", "amount", "scroll_count", "item_selector", "script", "user_agent", "max_depth", "keywords", "fuzzy", "cookies", "timeout", "viewport_width", "viewport_height", "reset", "full_page"]
            ),
            AgentToolDefinition(
                name: "browser_request_takeover",
                description: "Hand the browser to the user for a step only a human can complete — logging in, solving a CAPTCHA, payment/2FA, or a native file picker. This tool BLOCKS (waits, without timeout) while the user works in the browser. When the user taps 完成 it returns success with the current page URL/title and control: agent so you can continue; if the user closes/cancels it returns a structured user_cancelled result with control: idle. Use this instead of guessing credentials or giving up; do not use it for ordinary browsing actions.",
                parameters: [
                    "reason": AgentToolParam(type: .string, description: "One short sentence telling the user what to do (e.g. 「登录淘宝」「完成验证码」「完成付款」). Shown at the top of the browser."),
                ],
                required: ["reason"],
                propertyOrdering: ["reason"]
            ),
        ]

        // Multi-agent orchestration. These tools are local to the current
        // conversation and reuse Ze's existing agent loop/provider stack.
        if ZeSubAgentPreferences.isEnabled {
            tools.append(contentsOf: [
            AgentToolDefinition(
                name: "spawn_agent",
                description: "Start an independent child agent asynchronously. It inherits the current model and permissions, uses the shared workspace, and returns immediately with an agent ID. Use for bounded independent tasks; at most 6 run concurrently per conversation, with up to 24 more queued and depth 3. Queued children start automatically as slots free. Results arrive as a new parent message unless wait_agent already received them. No polling is required. Default time budget 10 minutes, maximum 60, followed by a bounded final-answer grace period.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise summary shown in the tool timeline."),
                    "message": AgentToolParam(type: .string, description: "The concrete, bounded task for the child agent."),
                    "fork_context": AgentToolParam(type: .boolean, description: "Copy a bounded slice of the current conversation context."),
                    "nickname": AgentToolParam(type: .string, description: "Short display name for the child agent."),
                    "progress_report": AgentToolParam(type: .string, description: "none (default), frequent (every 15 seconds only when changed), or moderate (every 60 seconds). Progress waits until the parent's current tool chain finishes and pending reports are coalesced."),
                    "max_minutes": AgentToolParam(type: .integer, description: "Execution budget in minutes, 1-60; default 10. The child gets one final-answer grace period after expiry."),
                ],
                required: ["tool_title", "message"],
                propertyOrdering: ["tool_title", "message", "fork_context", "nickname", "max_minutes", "progress_report"]
            ),
            AgentToolDefinition(
                name: "send_input",
                description: "Send a follow-up task to an existing direct child agent. Set interrupt=true to stop its current work before the follow-up.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise summary shown in the tool timeline."),
                    "id": AgentToolParam(type: .string, description: "The child agent ID returned by spawn_agent."),
                    "message": AgentToolParam(type: .string, description: "Follow-up input."),
                    "interrupt": AgentToolParam(type: .boolean, description: "Stop current work before sending the follow-up."),
                ],
                required: ["tool_title", "id", "message"],
                propertyOrdering: ["tool_title", "id", "message", "interrupt"]
            ),
            AgentToolDefinition(
                name: "wait_agent",
                description: "Wait until one or more child agents finish or a timeout expires. IDs are a comma-separated string.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise summary shown in the tool timeline."),
                    "ids": AgentToolParam(type: .string, description: "Comma-separated child agent IDs."),
                    "timeout_ms": AgentToolParam(type: .integer, description: "Wait time in milliseconds, 0 to 300000; default 30000."),
                ],
                required: ["tool_title", "ids"],
                propertyOrdering: ["tool_title", "ids", "timeout_ms"]
            ),
            AgentToolDefinition(
                name: "close_agent",
                description: "Cancel and close a child agent while retaining its result in the local child-agent history.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise summary shown in the tool timeline."),
                    "id": AgentToolParam(type: .string, description: "The child agent ID."),
                ],
                required: ["tool_title", "id"],
                propertyOrdering: ["tool_title", "id"]
            ),
            AgentToolDefinition(
                name: "resume_agent",
                description: "Rerun a stopped, failed, interrupted, or closed child agent using its original task prompt.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise summary shown in the tool timeline."),
                    "id": AgentToolParam(type: .string, description: "The child agent ID."),
                ],
                required: ["tool_title", "id"],
                propertyOrdering: ["tool_title", "id"]
            ),
            ])
        }
        if includeMemoryTools {
            tools.append(AgentToolDefinition(
                name: "memory_write",
                description: "Write a memory entry to today's daily log (YYYY-MM-DD.md). Memories persist across all sessions. Each entry is prepended with a timestamp. Save: user preferences, recurring patterns, key facts, project conventions, reusable knowledge. Avoid saving passwords, API keys, tokens, or secrets unless the user explicitly confirms after being warned. Keep entries concise and general-purpose. GLOBAL.md is read-only (user-maintained via Settings).",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Save user preference for Python', 'Note today's project context'). Use the same language as the user."),
                    "content": AgentToolParam(type: .string, description: "The memory content to write. Use concise Markdown with a short heading (## Topic) and context about what was done/learned."),
                ],
                required: ["tool_title", "content"],
                propertyOrdering: ["tool_title", "content"]
            ))
            tools.append(AgentToolDefinition(
                name: "memory_get",
                description: "Retrieve memories from persistent storage. Supports keyword-based fuzzy search across memory files. Returns matching lines with surrounding context. Use this to recall previous knowledge, user preferences, or past notes.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'Recall user preferences', 'Search past notes'). Use the same language as the user."),
                    "scope": AgentToolParam(type: .string, description: "Memory scope to search: 'daily' for daily logs only, 'all' for daily logs + GLOBAL.md.", enumValues: ["daily", "all"]),
                    "keywords": AgentToolParam(type: .string, description: "Space-separated keywords for fuzzy matching (e.g. 'python preference' or 'API key setup'). All keywords must appear in a line or its surrounding context for a match. Leave empty to return full memory files."),
                ],
                required: ["tool_title"],
                propertyOrdering: ["tool_title", "scope", "keywords"]
            ))
        }

        // A text-only chat model can still use read_image when a configured
        // Vision Input group can turn the pixels into a framed text description.
        let nativeVision = activeModelHasNativeVision
        let visionGroupConfigured = VisionGroupResolver.isConfigured
        if nativeVision || visionGroupConfigured {
            let description = nativeVision
                ? "Read an image file from the Linux filesystem and return it for visual analysis. Supports PNG, JPEG, GIF, WEBP, and other common image formats. The image is returned directly for your analysis along with metadata."
                : "Read an image file from the Linux filesystem. A configured Vision Input group will inspect it and return a detailed text description and transcription. Use prompt to ask for specific details."
            let promptDescription = nativeVision
                ? "Optional note about what to inspect."
                : "Optional specific question for the vision model, for example: transcribe the table or identify the error shown in the screenshot."
            tools.append(AgentToolDefinition(
                name: "read_image",
                description: description,
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'View generated bar chart', 'Inspect downloaded screenshot'). Use the same language as the user."),
                    "path": AgentToolParam(type: .string, description: "Linux path (e.g. /var/ze/attachments/chart.png) or ze:// URL (e.g. ze://attachments/chart.png)"),
                    "prompt": AgentToolParam(type: .string, description: promptDescription),
                ],
                required: ["tool_title", "path"],
                propertyOrdering: ["tool_title", "path", "prompt"]
            ))
        }

        // Sub-agent configuration reads and writes the exact same UserDefaults
        // keys as SubAgentSettingsView; there is no second settings store.
        tools.append(contentsOf: SubAgentAIToolGateway.definitions())

        // Remote SSH/SFTP is deliberately a distinct, opt-in tool family.
        // The gateway publishes only per-server AI-authorized metadata and
        // never exposes credentials or Keychain material to the model.
        tools.append(contentsOf: sessionAgentToolDefinitions())
        tools.append(contentsOf: scheduledTaskAgentToolDefinitions())
        tools.append(contentsOf: remoteDiskToolDefinitions())
        tools.append(contentsOf: RemoteDiskAIToolGateway.definitions())
        tools.append(contentsOf: RemoteServerAIToolGateway.definitions())
        tools.append(contentsOf: GitHubAIToolGateway.definitions())
        tools.append(contentsOf: mediaFavoriteToolDefinitions())
        tools.append(contentsOf: TailscaleAIToolGateway.definitions)

        return tools
    }

    // MARK: - Local Session Tools

    func sessionAgentToolDefinitions() -> [AgentToolDefinition] {
        [
            AgentToolDefinition(
                name: "session_list",
                description: "列出 Ze 本机保存的会话，返回会话 ID、标题、更新时间、归档状态和是否允许删除。需要操作其他会话时先调用此工具确认目标，不要猜测 session_id。",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "显示给用户的简短操作标题"),
                    "keyword": AgentToolParam(type: .string, description: "可选的标题或会话 ID 过滤关键词"),
                    "limit": AgentToolParam(type: .integer, description: "可选的最大返回数量，默认 50，最大 100"),
                ],
                required: ["tool_title"],
                propertyOrdering: ["tool_title", "keyword", "limit"]
            ),
            AgentToolDefinition(
                name: "session_delete",
                description: "永久删除一个本机会话及其消息、媒体、会话文件和浏览器持久化数据。此操作不可撤销，执行前一定会弹出确认并等待用户明确允许；只能删除 session_list 返回的本地会话，不能删除远程只读会话或当前正在进行工具调用的会话。",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "显示给用户的简短操作标题"),
                    "session_id": AgentToolParam(type: .string, description: "session_list 返回的本地会话 UUID"),
                ],
                required: ["tool_title", "session_id"],
                propertyOrdering: ["tool_title", "session_id"]
            ),
            AgentToolDefinition(
                name: "session_create",
                description: "新建一个本机会话记录（标题可选、模型可选）。只创建空会话，不切换当前会话，也不向新会话发送任何消息。非破坏性操作，不需要确认。",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "显示给用户的简短操作标题"),
                    "title": AgentToolParam(type: .string, description: "可选的会话标题；留空则创建未命名会话"),
                    "model_id": AgentToolParam(type: .string, description: "可选的模型 id 或模型 entry id；缺省使用当前对话的默认模型"),
                ],
                required: ["tool_title"],
                propertyOrdering: ["tool_title", "title", "model_id"]
            ),
        ]
    }

    struct SessionAgentToolResult {
        let output: String
        let success: Bool
    }

    func executeSessionAgentTool(name: String, arguments: [String: Any]) async -> SessionAgentToolResult {
        switch name {
        case "session_list":
            let keyword = (arguments["keyword"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let requestedLimit: Int = {
                if let value = arguments["limit"] as? Int { return value }
                if let value = arguments["limit"] as? NSNumber { return value.intValue }
                return 50
            }()
            let limit = min(max(requestedLimit, 1), 100)
            let sessions = await ChatStore.shared.listSessions()
                .filter { session in
                    guard !keyword.isEmpty else { return true }
                    return session.id.lowercased().contains(keyword)
                        || (session.title?.lowercased().contains(keyword) ?? false)
                }
                .prefix(limit)

            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let rows: [[String: Any]] = sessions.map { session in
                [
                    "session_id": session.id,
                    "title": session.title ?? "未命名会话",
                    "updated_at": formatter.string(from: session.updatedAt),
                    "created_at": formatter.string(from: session.createdAt),
                    "archived": session.isArchived,
                    "remote_read_only": session.isRemote,
                    "deletable": !session.isRemote && session.id != self.sessionId,
                    "preview": String((session.lastMessage ?? "").prefix(200)),
                ]
            }
            guard let data = try? JSONSerialization.data(
                withJSONObject: [
                    "sessions": rows,
                    "count": rows.count,
                    "total_matching_limit": sessions.count == limit ? "可能还有更多，请增加 limit 或使用 keyword" : "已返回全部匹配会话",
                ],
                options: [.sortedKeys]
            ), let output = String(data: data, encoding: .utf8) else {
                return .init(output: "会话列表序列化失败。", success: false)
            }
            return .init(output: output, success: true)

        case "session_delete":
            let id = (arguments["session_id"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else {
                return .init(output: "删除失败：session_id 不能为空。请先调用 session_list。", success: false)
            }
            guard let session = (await ChatStore.shared.listSessions()).first(where: { $0.id == id }) else {
                return .init(output: "删除失败：找不到本地会话 \(id)。请先调用 session_list 获取最新会话 ID。", success: false)
            }
            guard !session.isRemote else {
                return .init(output: "删除失败：这是其他设备同步来的远程只读会话，不能从当前设备删除。", success: false)
            }
            guard id != self.sessionId else {
                return .init(output: "删除失败：当前正在进行的会话不能由其中的模型删除，请从其他会话或设置中的会话列表操作。", success: false)
            }

            let title = session.title ?? "未命名会话"
            guard await RemoteServerAIConfirmationGate.shared.request(
                .sessionDelete(title: session.title, targetID: id),
                isDestructive: true
            ) else {
                return .init(output: "用户拒绝了删除会话操作。除非用户再次明确要求，不要重试。", success: false)
            }

            await ChatStore.shared.deleteSession(id)
            ViewModelCache.shared.remove(sessionId: id)
            BrowserUseOffloadBridge.releasePool(forSession: id)
            Self.deletePersistentSessionFiles(id)
            return .init(output: "已永久删除会话“\(title)”（\(id)），其消息、媒体、会话文件和浏览器数据已清理。", success: true)

        case "session_create":
            let rawTitle = (arguments["title"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? nil : String(rawTitle.prefix(200))
            var modelId = defaultSessionModelId()
            var selectedEntry: ModelEntry?
            let rawModel = (arguments["model_id"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawModel.isEmpty {
                let store = ProviderConfigStore.shared
                if let entry = store.entry(for: rawModel) {
                    selectedEntry = entry
                } else if let entry = store.modelEntries.first(where: { $0.model.id == rawModel && !$0.isHidden }) {
                    selectedEntry = entry
                } else {
                    return .init(output: "新建失败：找不到可用模型“\(rawModel)”。请省略 model_id 以使用当前默认模型。", success: false)
                }
                if let entry = selectedEntry { modelId = entry.model.id }
            }

            let session = await ChatStore.shared.createSession(modelId: modelId, title: title)
            if let entry = selectedEntry {
                ProviderConfigStore.shared.setBinding(
                    SessionModelBinding(
                        sessionId: session.id,
                        primarySource: .directEntry(modelEntryId: entry.id),
                        subModelSource: nil
                    ),
                    for: session.id
                )
            }
            // Refresh both layouts without touching the active selection or
            // sending anything into the new session.
            NotificationCenter.default.post(name: .sessionDidCreate, object: session.id)
            NotificationCenter.default.post(name: .sessionDidUpdate, object: session.id)

            let payload: [String: Any] = [
                "session_id": session.id,
                "title": session.title ?? "未命名会话",
                "model_id": modelId,
                "note": "已创建空会话；当前会话未被切换，也没有向新会话发送任何消息。",
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                  let output = String(data: data, encoding: .utf8) else {
                return .init(output: "会话已创建（\(session.id)），但结果序列化失败。", success: true)
            }
            return .init(output: output, success: true)

        default:
            return .init(output: "未知会话操作。", success: false)
        }
    }

    /// Model recorded on a session created without an explicit model_id.
    /// Prefer the user's default primary group (the same routing used when a
    /// new chat is opened), then fall back to the current conversation model.
    private func defaultSessionModelId() -> String {
        let store = ProviderConfigStore.shared
        if let groupId = store.defaultPrimaryGroupId,
           let group = store.group(for: groupId),
           let entryId = ModelGroupRouter.resolve(group: group, sessionId: UUID().uuidString, store: store),
           let entry = store.entry(for: entryId) {
            return entry.model.id
        }
        return resolveCurrentEntry()?.model.id ?? selectedModel.id
    }

    private static func deletePersistentSessionFiles(_ sessionId: String) {
        let fm = FileManager.default
        guard let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let sessionDirectory = library
            .appendingPathComponent("ZeChat/ze", isDirectory: true)
            .appendingPathComponent(sessionId, isDirectory: true)
        try? fm.removeItem(at: sessionDirectory)
        BrowserTabPool.deletePersistedData(for: sessionId)
    }

}
