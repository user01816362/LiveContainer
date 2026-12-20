//
//  LCAgentToolRegistry+Definitions.swift
//  LiveContainerSwiftUI
//
//  Core LiveContainer-native tool definition schemas.
//

import Foundation

extension LCAgentToolRegistry {
    static var coreToolDefinitions: [LCAgentToolDefinition] {
        [
        // 1. Workspace / Project (8 tools)
        LCAgentToolDefinition(
            name: "list_projects",
            description: "List all SwiftUI Studio projects stored in LiveContainer.",
            inputSchema: schema(properties: [:], required: [])
        ),
        LCAgentToolDefinition(
            name: "create_project",
            description: "Create a new Studio project using iOS or multi-language templates: SwiftUI app ('swiftui', 'tabbed'), UIKit app ('uikit'), LiveContainer Module dylib ('module_dylib' Swift, 'module_dylib_objc' ObjC, 'module_dylib_c' C), dynamic Framework ('framework'), App + Module helper ('multi_target'), Python ('python_app', 'python_fastapi'), or Web/Node ('node_ts', 'react_vite', 'nextjs', 'webapp_static').",
            inputSchema: schema(
                properties: [
                    "name": prop("string", "Display name for the new project."),
                    "bundle_identifier": prop("string", "Optional bundle identifier (e.g., com.example.myapp)."),
                    "template": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("swiftui"),
                            .string("tabbed"),
                            .string("uikit"),
                            .string("module_dylib"),
                            .string("module_dylib_objc"),
                            .string("module_dylib_c"),
                            .string("framework"),
                            .string("multi_target"),
                            .string("python_app"),
                            .string("python_fastapi"),
                            .string("node_ts"),
                            .string("react_vite"),
                            .string("nextjs"),
                            .string("webapp_static")
                        ]),
                        "description": .string("Starter template (default 'swiftui').")
                    ]),
                    "sdk_version": prop("string", "Optional target iOS SDK version (defaults to default installed SDK or '27.2')."),
                    "minimum_ios_version": prop("string", "Optional minimum iOS deployment target (default '17.0').")
                ],
                required: ["name"]
            )
        ),
        LCAgentToolDefinition(
            name: "list_files",
            description: "List relative file paths inside a Studio project.",
            inputSchema: schema(
                properties: [
                    "project_id": prop("string", "Optional project ID (defaults to active project)."),
                    "prefix": prop("string", "Optional relative directory prefix filter (e.g., 'Sources/').")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "read_file",
            description: "Read a UTF-8 text file from a Studio project with 1-based line numbers.",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Relative file path inside the project (e.g., 'Sources/ContentView.swift')."),
                    "project_id": prop("string", "Optional project ID (defaults to active project)."),
                    "start_line": prop("integer", "Optional 1-based starting line number (default 1)."),
                    "end_line": prop("integer", "Optional 1-based inclusive ending line number."),
                    "max_lines": prop("integer", "Maximum number of lines to return (default 300, max 600).")
                ],
                required: ["path"]
            )
        ),
        LCAgentToolDefinition(
            name: "write_file",
            description: "Create or overwrite a UTF-8 file inside a Studio project and return a unified diff.",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Relative file path inside the project."),
                    "content": prop("string", "Full UTF-8 file contents to write."),
                    "project_id": prop("string", "Optional project ID (defaults to active project).")
                ],
                required: ["path", "content"]
            )
        ),
        LCAgentToolDefinition(
            name: "edit_file",
            description: "Perform an exact all-or-nothing search-and-replace edit in a project file and return a unified diff. Fails if old_text is missing or ambiguous unless replace_all is true.",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Relative file path inside the project."),
                    "old_text": prop("string", "Exact existing text to replace."),
                    "new_text": prop("string", "Replacement text."),
                    "replace_all": prop("boolean", "Replace all occurrences when true (default false requires a unique match)."),
                    "project_id": prop("string", "Optional project ID (defaults to active project).")
                ],
                required: ["path", "old_text", "new_text"]
            )
        ),
        LCAgentToolDefinition(
            name: "delete_file",
            description: "Delete a regular file inside a Studio project (cannot delete project.json).",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Relative file path to delete."),
                    "project_id": prop("string", "Optional project ID (defaults to active project).")
                ],
                required: ["path"]
            )
        ),
        LCAgentToolDefinition(
            name: "grep_files",
            description: "Search across text files in a Studio project using literal substring or regular expression matching (capped at 50 matches).",
            inputSchema: schema(
                properties: [
                    "pattern": prop("string", "Substring or regex pattern to search for."),
                    "project_id": prop("string", "Optional project ID (defaults to active project)."),
                    "path_prefix": prop("string", "Optional relative path prefix filter."),
                    "is_regex": prop("boolean", "Interpret pattern as regular expression when true (default false)."),
                    "case_sensitive": prop("boolean", "Match case-sensitively when true (default false)."),
                    "max_results": prop("integer", "Maximum matches to return (default 50, max 50).")
                ],
                required: ["pattern"]
            )
        ),

        // 2. LiveContainer Apps, Forensic Inspection & Multitask (4 tools)
        LCAgentToolDefinition(
            name: "list_installed_apps",
            description: "List apps installed in LiveContainer with display name, bundle ID, version, running status, containers, and cached update/source/module metadata.",
            inputSchema: schema(
                properties: [
                    "query": prop("string", "Optional case-insensitive filter on name or bundle ID."),
                    "include_hidden": prop("boolean", "Include unlocked hidden apps when true (default false).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "app_list_files",
            description: "List files and directories inside an installed app's .app bundle or data container, or LiveContainer's Documents, App Group, or host bundle roots. Read-only and strictly sandboxed.",
            inputSchema: schema(
                properties: [
                    "bundle_id": prop("string", "Bundle identifier or folder name of the installed app (required only for 'bundle'/'data' if name is omitted)."),
                    "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                    "scope": .object([
                        "type": .string("string"),
                        "enum": .array([.string("bundle"), .string("data"), .string("documents"), .string("app_group"), .string("host_bundle")]),
                        "description": .string("Inspection root: 'bundle' (default, .app bundle), 'data' (app data container), 'documents' (LiveContainer Documents), 'app_group' (shared App Group LiveContainer folder), or 'host_bundle' (LiveContainer.app). bundle_id/name are not required for 'documents', 'app_group', or 'host_bundle'.")
                    ]),
                    "container_folder_name": prop("string", "Optional data container folder name or display name when scope='data' (defaults to the active container)."),
                    "path": prop("string", "Optional relative subdirectory inside the selected root (default '')."),
                    "max_results": prop("integer", "Maximum entries to return (default 120, max 300).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "app_read_file",
            description: "Safely read a file from an installed app's .app bundle or data container, or LiveContainer's Documents, App Group, or host bundle. Supports paginated hex dumps (hex_offset/hex_length), decodes binary plists/.strings/.mobileprovision to XML, scrubs secrets, and blocks raw signing credential files (e.g. .p12, pass.txt) in host scopes.",
            inputSchema: schema(
                properties: [
                    "bundle_id": prop("string", "Bundle identifier or folder name of the installed app (required only for 'bundle'/'data' if name is omitted)."),
                    "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                    "scope": .object([
                        "type": .string("string"),
                        "enum": .array([.string("bundle"), .string("data"), .string("documents"), .string("app_group"), .string("host_bundle")]),
                        "description": .string("Inspection root: 'bundle' (default, .app bundle), 'data' (app data container), 'documents' (LiveContainer Documents), 'app_group' (shared App Group LiveContainer folder), or 'host_bundle' (LiveContainer.app). bundle_id/name are not required for 'documents', 'app_group', or 'host_bundle'.")
                    ]),
                    "container_folder_name": prop("string", "Optional data container folder name or display name when scope='data' (defaults to the active container)."),
                    "path": prop("string", "Relative file path inside the selected root (e.g., 'Info.plist', 'Library/Preferences/com.example.plist')."),
                    "start_line": prop("integer", "1-based starting line number (default 1)."),
                    "line_count": prop("integer", "Maximum lines to return (default 150, max 300)."),
                    "hex_offset": prop("integer", "Optional byte offset (>= 0) to read a raw hex + ASCII dump instead of text/plist decoding."),
                    "hex_length": prop("integer", "Optional byte count for hex dump (default 512, max 4096; enables hex mode when set without hex_offset).")
                ],
                required: ["path"]
            )
        ),
        LCAgentLiveContainerTools.openAppDebugStudioDefinition,

        // 3. Live LCDebugAgent Runtime Inspection & QA Driving (7 tools)
        LCAgentToolDefinition(
            name: "debug_status",
            description: "Read live telemetry from the connected Debug Studio guest app (PID, port, CPU%, RAM MB, FPS, threads, JIT status, error counts).",
            inputSchema: schema(properties: [:], required: [])
        ),
        LCAgentToolDefinition(
            name: "debug_read_logs",
            description: "Read recent console logs from the connected Debug Studio session (limit capped at 100).",
            inputSchema: schema(
                properties: [
                    "stream": prop("string", "Filter stream: 'all', 'stdio', 'nslog', 'oslog', 'webview', or 'errors'."),
                    "query": prop("string", "Optional case-insensitive substring filter."),
                    "limit": prop("integer", "Maximum recent log entries to return (default 50, max 100).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "debug_read_network",
            description: "Read recent captured HTTP/WebSocket transactions from the connected Debug Studio session.",
            inputSchema: schema(
                properties: [
                    "host": prop("string", "Optional host substring filter."),
                    "method": prop("string", "Optional HTTP method filter (e.g., GET, POST)."),
                    "status": prop("string", "Optional status filter: 'all', '2xx', '3xx', '4xx', '5xx', 'errors', 'inflight', or exact numeric code."),
                    "query": prop("string", "Optional URL/mime/GraphQL substring filter."),
                    "limit": prop("integer", "Maximum transactions to return (default 30, max 100).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "debug_capture_screenshot",
            description: "Capture a live screenshot and 0-based accessibility element list from the guest app in Debug Studio.",
            inputSchema: schema(
                properties: [
                    "include_tree": prop("boolean", "Include 0-based accessibility elements (default true)."),
                    "include_image": prop("boolean", "Include the rendered screenshot image (default true; false returns tree only)."),
                    "format": .object([
                        "type": .string("string"),
                        "enum": .array([.string("jpeg"), .string("png")]),
                        "description": .string("Image format: 'jpeg' (default) or 'png'.")
                    ]),
                    "max_width": prop("integer", "Maximum image width in pixels: 0 for native 1px/pt (default), or 240-1080.")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "debug_drive_ui",
            description: "Execute automated UI actions inside the guest app connected to Debug Studio ('tap', 'tap_xy', 'scroll', 'type', 'enter', 'back', 'wait').",
            inputSchema: schema(
                properties: [
                    "steps": .object([
                        "type": .string("array"),
                        "description": .string("Ordered UI steps to perform (max 25)."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "action": .object([
                                    "type": .string("string"),
                                    "enum": .array([
                                        .string("tap"),
                                        .string("tap_xy"),
                                        .string("scroll"),
                                        .string("type"),
                                        .string("enter"),
                                        .string("back"),
                                        .string("wait")
                                    ]),
                                    "description": .string("Action to execute.")
                                ]),
                                "index": prop("integer", "0-based element index from debug_capture_screenshot."),
                                "label": prop("string", "Accessibility label or identifier target."),
                                "text": prop("string", "Text to type for 'type' action."),
                                "clear": prop("boolean", "Clear existing text before typing for 'type' action."),
                                "x": prop("number", "Horizontal coordinate for 'tap_xy' (window points, or 0-1000 for Gemini)."),
                                "y": prop("number", "Vertical coordinate for 'tap_xy' (window points, or 0-1000 for Gemini)."),
                                "direction": prop("string", "Scroll direction: 'up', 'down', 'left', or 'right'."),
                                "ms": prop("integer", "Wait duration in milliseconds for 'wait' action (0-10000).")
                            ]),
                            "required": .array([.string("action")])
                        ])
                    ]),
                    "confirm_risky": prop("boolean", "Set true after user confirmation to execute taps or enter flagged by the risk gate (default false)."),
                    "settle": prop("boolean", "Wait for the accessibility tree to stabilize before returning (default true)."),
                    "strict_trust": prop("boolean", "Stop a multi-step batch once an action may change screen layout (default true).")
                ],
                required: ["steps"]
            )
        ),
        LCAgentToolDefinition(
            name: "debug_view_hierarchy",
            description: "Capture and summarize the live UIWindow/UIView hierarchy from the guest app in Debug Studio.",
            inputSchema: schema(
                properties: [
                    "max_depth": prop("integer", "Maximum tree depth to format (default 8, max 20)."),
                    "include_hidden": prop("boolean", "Include hidden views when true (default false).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "debug_read_tests",
            description: "Fetch recorded in-app test events from the guest Debug Agent (/api/tests).",
            inputSchema: schema(properties: [:], required: [])
        ),

        // 4. Organized Binary Dump Manager (8 tools)
        LCAgentToolDefinition(
            name: "dump_create_from_app",
            description: "Statically create a permanent Organized Binary Dump on disk for an installed LiveContainer app or a local .ipa/.tipa/.app/Mach-O (ObjC headers with // IMP, Swift types, LC_FUNCTION_STARTS, symbols, entitlements, dylibs, categorized strings, and SQLite FTS5 search index). Runs completely offline with zero runtime execution.",
            inputSchema: schema(
                properties: [
                    "bundle_id": prop("string", "Bundle identifier or folder name of the installed app."),
                    "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                    "source_path": prop("string", "Optional allowed local path to an .ipa, .tipa, .app, or Mach-O binary inside Documents/, Modules/, StudioProjects/, AppGroup/, or tmp/."),
                    "profile": .object([
                        "type": .string("string"),
                        "enum": .array([.string("quick_triage"), .string("standard"), .string("full_bundle")]),
                        "description": .string("Dump profile: 'quick_triage' (fastest overview/entitlements/dylibs), 'standard' (default, main binary headers/Swift/symbols/strings), or 'full_bundle' (main + embedded frameworks/plugins/dylibs). Overrides include_embedded_frameworks.")
                    ]),
                    "include_embedded_frameworks": prop("boolean", "Legacy shorthand: when true and profile is omitted, uses 'full_bundle'; default false uses 'standard'."),
                    "preserve_notes_from": prop("string", "Optional existing dump ID, display name, or bundle ID whose notes/ files should be copied into the new dump.")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "dumps_list",
            description: "List persistent Binary Inspector dumps available in LiveContainer.",
            inputSchema: schema(
                properties: [
                    "query": prop("string", "Optional filter on display name, bundle ID, or dump ID.")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "dump_summary",
            description: "Read manifest metadata and SUMMARY.md for a saved binary dump.",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier from dumps_list.")
                ],
                required: ["dump_id"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_search",
            description: "Run paginated SQLite FTS5 search across a binary dump (ObjC classes, Swift types, symbols, strings, entitlements, dylibs).",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier."),
                    "query": prop("string", "Search query string."),
                    "scope": prop("string", "Scope: 'all', 'objc', 'swift', 'symbols', 'strings', 'entitlements', or 'dylibs'."),
                    "target_slug": prop("string", "Optional target binary slug from dump_summary."),
                    "limit": prop("integer", "Page size (default 30, max 100)."),
                    "offset": prop("integer", "Pagination offset (default 0).")
                ],
                required: ["dump_id", "query"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_read_file",
            description: "Read a line range from any text artifact inside a binary dump (ObjC/Swift headers, metadata JSON, strings, notes).",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier."),
                    "relative_path": prop("string", "Relative file path inside the dump (e.g., from dump_search hits)."),
                    "start_line": prop("integer", "1-based starting line number (default 1)."),
                    "max_lines": prop("integer", "Maximum lines to read (default 200, max 400).")
                ],
                required: ["dump_id", "relative_path"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_diff",
            description: "Compute a structural diff between two binary dumps (added/removed ObjC classes, Swift types, entitlements, and dylibs).",
            inputSchema: schema(
                properties: [
                    "old_dump_id": prop("string", "Baseline/older dump identifier."),
                    "new_dump_id": prop("string", "Updated/newer dump identifier.")
                ],
                required: ["old_dump_id", "new_dump_id"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_write_note",
            description: "Write or append reverse-engineering research findings into a dump's notes directory (defaults to notes/findings.md) and merge structured address bookmarks into notes/re_bookmarks.json.",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier."),
                    "content": prop("string", "Markdown note content to save."),
                    "file_name": prop("string", "Optional note file name (default 'findings.md')."),
                    "append": prop("boolean", "Append to existing note when true (default true), or overwrite when false."),
                    "bookmarks": .object([
                        "type": .string("array"),
                        "description": .string("Optional structured RE address bookmarks to persist in notes/re_bookmarks.json."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "label": prop("string", "Short bookmark label."),
                                "vmaddr": prop("string", "Hex virtual address (e.g. 0x10004a200)."),
                                "file_offset": prop("string", "Hex file offset."),
                                "symbol": prop("string", "Symbol or ObjC/Swift selector name."),
                                "macho_uuid": prop("string", "Mach-O LC_UUID."),
                                "note": prop("string", "Brief verification note.")
                            ])
                        ])
                    ])
                ],
                required: ["dump_id", "content"]
            )
        ),
        LCAgentToolDefinition(
            name: "dump_delete",
            description: "Permanently delete a saved binary dump from LiveContainer's Binary Inspector Dump Manager. Destructive action — requires confirm=true.",
            inputSchema: schema(
                properties: [
                    "dump_id": prop("string", "Dump identifier to delete (from dumps_list or dump_create_from_app)."),
                    "confirm": prop("boolean", "Must be true to permanently delete the binary dump.")
                ],
                required: ["dump_id", "confirm"]
            )
        ),

        // 5. Docs, Memory & Human-in-the-loop (4 tools)
        LCAgentToolDefinition(
            name: "apple_docs_lookup",
            description: "Fetch live Apple Developer DocC JSON documentation for a framework or symbol path (e.g., 'swiftui/view' or 'foundation/urlsession') and return a concise Markdown summary (max 8 KB).",
            inputSchema: schema(
                properties: [
                    "path": prop("string", "Apple documentation path (e.g., 'swiftui/navigationstack', 'backgroundtasks/bgcontinuedprocessingtaskrequest').")
                ],
                required: ["path"]
            )
        ),
        LCAgentToolDefinition(
            name: "update_project_notes",
            description: "Read, overwrite, or append to the active Studio project's persistent agent/notes.md memory file.",
            inputSchema: schema(
                properties: [
                    "action": prop("string", "One of 'read' (default), 'write', or 'append'."),
                    "content": prop("string", "Markdown text for 'write' or 'append'."),
                    "project_id": prop("string", "Optional project ID (defaults to active project).")
                ],
                required: []
            )
        ),
        LCAgentToolDefinition(
            name: "ask_user",
            description: "Pause the agent turn and present 1 to 4 structured clarification question cards to the user.",
            inputSchema: schema(
                properties: [
                    "questions": .object([
                        "type": .string("array"),
                        "description": .string("Between 1 and 4 questions to ask the user."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "id": prop("string", "Optional stable question identifier."),
                                "prompt": prop("string", "Clear question text for the user."),
                                "options": .object([
                                    "type": .string("array"),
                                    "items": .object(["type": .string("string")]),
                                    "description": .string("Optional quick-select choice labels.")
                                ]),
                                "allow_free_text": prop("boolean", "Allow custom typed answer in addition to options (default true).")
                            ]),
                            "required": .array([.string("prompt")])
                        ])
                    ])
                ],
                required: ["questions"]
            )
        )
        ]
    }
}
