import ApplicationServices
import Cocoa
import CoreGraphics
import Foundation

// MARK: - Models

struct BridgeError: Codable {
    let ok: Bool
    let error: String
    init(error: String) {
        self.ok = false
        self.error = error
    }
}

struct WindowInfo: Codable {
    let windowID: UInt32
    let title: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let layer: Int
    let isOnScreen: Bool
}

struct StatusResult: Codable {
    let ok: Bool
    let running: Bool
    let pid: Int32?
    let bundleIdentifier: String
    let localizedName: String?
    let bundleURL: String?
    let isActive: Bool
    let accessibilityTrusted: Bool
    let windows: [WindowInfo]
}

struct MenuItemNode: Codable {
    let title: String
    let enabled: Bool
    let shortcut: String?
    let path: String
    let children: [MenuItemNode]?
}

struct AXNodeInfo: Codable {
    let path: String
    let role: String
    let subrole: String?
    let title: String?
    let description: String?
    let identifier: String?
    let value: String?
    let enabled: Bool?
    let actions: [String]
    let frame: [Double]?
    let children: [AXNodeInfo]?
}

struct ReadStateResult: Codable {
    let ok: Bool
    let pid: Int32
    let isActive: Bool
    let activeWindowTitle: String?
    let timecodes: [String]
    let focusedElement: AXNodeInfo?
    let inspectorControls: [AXNodeInfo]
}

struct ActionResult: Codable {
    let ok: Bool
    let message: String
    let detail: String?
}

// MARK: - Output Helpers

func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
        print(str)
    } else {
        print("{\"ok\":false,\"error\":\"Failed to encode JSON\"}")
    }
}

func fail(_ message: String) -> Never {
    printJSON(BridgeError(error: message))
    exit(1)
}

// MARK: - App Discovery

let targetBundleID = "com.apple.FinalCutApp"

func findFCPApp() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).first
}

func fcpWindows(pid: Int32) -> [WindowInfo] {
    guard let rawList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    var result: [WindowInfo] = []
    for item in rawList {
        guard let ownerPID = item[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid else { continue }
        let layer = item[kCGWindowLayer as String] as? Int ?? 0
        guard layer == 0 else { continue }
        let wid = item[kCGWindowNumber as String] as? UInt32 ?? 0
        let title = item[kCGWindowName as String] as? String ?? ""
        let onScreen = item[kCGWindowIsOnscreen as String] as? Bool ?? false
        let boundsDict = item[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let x = boundsDict["X"] as? Double ?? 0
        let y = boundsDict["Y"] as? Double ?? 0
        let w = boundsDict["Width"] as? Double ?? 0
        let h = boundsDict["Height"] as? Double ?? 0
        if w > 10 && h > 10 {
            result.append(WindowInfo(windowID: wid, title: title, x: x, y: y, width: w, height: h, layer: layer, isOnScreen: onScreen))
        }
    }
    return result
}

func requireFCP() -> NSRunningApplication {
    guard let app = findFCPApp() else {
        fail("Final Cut Pro (bundle ID: \(targetBundleID)) is not running.")
    }
    return app
}

func requireAXTrusted() {
    if !AXIsProcessTrusted() {
        fail("Accessibility permission is required. Enable Terminal / Antigravity / Python in System Settings > Privacy & Security > Accessibility.")
    }
}

func activateFCP(_ app: NSRunningApplication) {
    if !app.isActive {
        app.activate(options: [.activateAllWindows])
        Thread.sleep(forTimeInterval: 0.2)
    }
}

// MARK: - AX Helpers

func axAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &val)
    return err == .success ? val : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String? {
    guard let val = axAttr(el, name) else { return nil }
    if let s = val as? String { return s }
    if let n = val as? NSNumber { return n.stringValue }
    return nil
}

func axBool(_ el: AXUIElement, _ name: String) -> Bool? {
    guard let val = axAttr(el, name) else { return nil }
    if let b = val as? Bool { return b }
    if let n = val as? NSNumber { return n.boolValue }
    return nil
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    guard let arr = axAttr(el, kAXChildrenAttribute as String) as? [AXUIElement] else {
        return []
    }
    return arr
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    let err = AXUIElementCopyActionNames(el, &names)
    if err == .success, let list = names as? [String] {
        return list
    }
    return []
}

func axFrame(_ el: AXUIElement) -> [Double]? {
    var pos = CGPoint.zero
    var size = CGSize.zero
    guard let posVal = axAttr(el, kAXPositionAttribute as String),
          let sizeVal = axAttr(el, kAXSizeAttribute as String),
          AXValueGetValue(posVal as! AXValue, .cgPoint, &pos),
          AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
        return nil
    }
    return [Double(pos.x), Double(pos.y), Double(size.width), Double(size.height)]
}

func buildAXNode(_ el: AXUIElement, path: String, depth: Int, maxDepth: Int, roleFilter: String?, textFilter: String?) -> AXNodeInfo? {
    let role = axString(el, kAXRoleAttribute as String) ?? "Unknown"
    let subrole = axString(el, kAXSubroleAttribute as String)
    let title = axString(el, kAXTitleAttribute as String)
    let desc = axString(el, kAXDescriptionAttribute as String)
    let ident = axString(el, kAXIdentifierAttribute as String)
    let value = axString(el, kAXValueAttribute as String)
    let enabled = axBool(el, kAXEnabledAttribute as String)
    let actions = axActions(el)
    let frame = axFrame(el)

    var childNodes: [AXNodeInfo] = []
    if depth < maxDepth {
        let kids = axChildren(el)
        for (idx, kid) in kids.enumerated() {
            let childPath = path.isEmpty ? "\(idx)" : "\(path).\(idx)"
            if let built = buildAXNode(kid, path: childPath, depth: depth + 1, maxDepth: maxDepth, roleFilter: roleFilter, textFilter: textFilter) {
                childNodes.append(built)
            }
        }
    }

    let matchesRole = roleFilter == nil || role.localizedCaseInsensitiveContains(roleFilter!)
    let combinedText = [role, subrole ?? "", title ?? "", desc ?? "", ident ?? "", value ?? ""].joined(separator: " ")
    let matchesText = textFilter == nil || combinedText.localizedCaseInsensitiveContains(textFilter!)

    if (roleFilter != nil || textFilter != nil) && !(matchesRole && matchesText) && childNodes.isEmpty {
        return nil
    }

    return AXNodeInfo(
        path: path,
        role: role,
        subrole: subrole,
        title: title,
        description: desc,
        identifier: ident,
        value: value,
        enabled: enabled,
        actions: actions,
        frame: frame,
        children: childNodes.isEmpty ? nil : childNodes
    )
}

func resolveAXPath(_ root: AXUIElement, path: String) -> AXUIElement? {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return root }
    let parts = trimmed.split(separator: ".").compactMap { Int($0) }
    var current = root
    for idx in parts {
        let kids = axChildren(current)
        guard idx >= 0 && idx < kids.count else { return nil }
        current = kids[idx]
    }
    return current
}

// MARK: - Menu Helpers

func buildMenuNodes(_ element: AXUIElement, prefix: String, depth: Int, maxDepth: Int) -> [MenuItemNode] {
    guard depth <= maxDepth else { return [] }
    let kids = axChildren(element)
    var out: [MenuItemNode] = []
    for kid in kids {
        let role = axString(kid, kAXRoleAttribute as String) ?? ""
        if role == (kAXMenuRole as String) {
            out.append(contentsOf: buildMenuNodes(kid, prefix: prefix, depth: depth, maxDepth: maxDepth))
            continue
        }
        let title = axString(kid, kAXTitleAttribute as String) ?? ""
        if title.isEmpty { continue }
        let enabled = axBool(kid, kAXEnabledAttribute as String) ?? true
        let cmdChar = axString(kid, kAXMenuItemCmdCharAttribute as String)
        let cmdMods = axAttr(kid, kAXMenuItemCmdModifiersAttribute as String) as? Int
        let shortcut = formatMenuShortcut(char: cmdChar, mods: cmdMods)
        let path = prefix.isEmpty ? title : "\(prefix)>\(title)"

        var children: [MenuItemNode] = []
        if depth < maxDepth {
            for sub in axChildren(kid) {
                let subRole = axString(sub, kAXRoleAttribute as String) ?? ""
                if subRole == (kAXMenuRole as String) {
                    children.append(contentsOf: buildMenuNodes(sub, prefix: path, depth: depth + 1, maxDepth: maxDepth))
                }
            }
        }
        out.append(MenuItemNode(
            title: title,
            enabled: enabled,
            shortcut: shortcut,
            path: path,
            children: children.isEmpty ? nil : children
        ))
    }
    return out
}

func formatMenuShortcut(char: String?, mods: Int?) -> String? {
    guard let char = char, !char.isEmpty else { return nil }
    let m = mods ?? 0
    var parts: [String] = []
    // kMenuNoCommandModifier = 8, Shift = 1, Option = 2, Control = 4
    if (m & 4) != 0 { parts.append("Ctrl") }
    if (m & 2) != 0 { parts.append("Opt") }
    if (m & 1) != 0 { parts.append("Shift") }
    if (m & 8) == 0 { parts.append("Cmd") }
    parts.append(char)
    return parts.joined(separator: "+")
}

func findMenuItem(_ menuElement: AXUIElement, segments: [String], index: Int) -> AXUIElement? {
    guard index < segments.count else { return nil }
    let target = segments[index].trimmingCharacters(in: .whitespacesAndNewlines)
    for kid in axChildren(menuElement) {
        let role = axString(kid, kAXRoleAttribute as String) ?? ""
        if role == (kAXMenuRole as String) {
            if let found = findMenuItem(kid, segments: segments, index: index) {
                return found
            }
            continue
        }
        let title = axString(kid, kAXTitleAttribute as String) ?? ""
        if title.caseInsensitiveCompare(target) == .orderedSame {
            if index == segments.count - 1 {
                return kid
            }
            for sub in axChildren(kid) {
                if let found = findMenuItem(sub, segments: segments, index: index + 1) {
                    return found
                }
            }
        }
    }
    return nil
}

// MARK: - State Scanner

func scanState(_ el: AXUIElement, path: String, depth: Int, timecodes: inout Set<String>, inspectorControls: inout [AXNodeInfo]) {
    guard depth <= 12 else { return }
    let role = axString(el, kAXRoleAttribute as String) ?? ""
    let subrole = axString(el, kAXSubroleAttribute as String)
    let title = axString(el, kAXTitleAttribute as String)
    let desc = axString(el, kAXDescriptionAttribute as String)
    let ident = axString(el, kAXIdentifierAttribute as String)
    let value = axString(el, kAXValueAttribute as String)
    let enabled = axBool(el, kAXEnabledAttribute as String)
    let actions = axActions(el)

    let tcRegex = #/^\d{2}:\d{2}:\d{2}[:;]\d{2}$/#
    for candidate in [value, title, desc] {
        if let s = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
           s.wholeMatch(of: tcRegex) != nil {
            timecodes.insert(s)
        }
    }

    let interactiveRoles: Set<String> = [
        kAXSliderRole as String,
        kAXTextFieldRole as String,
        kAXCheckBoxRole as String,
        kAXPopUpButtonRole as String,
        kAXValueIndicatorRole as String,
        kAXIncrementorRole as String,
    ]
    if interactiveRoles.contains(role), inspectorControls.count < 80 {
        inspectorControls.append(AXNodeInfo(
            path: path,
            role: role,
            subrole: subrole,
            title: title,
            description: desc,
            identifier: ident,
            value: value,
            enabled: enabled,
            actions: actions,
            frame: axFrame(el),
            children: nil
        ))
    }

    for (idx, kid) in axChildren(el).enumerated() {
        let childPath = path.isEmpty ? "\(idx)" : "\(path).\(idx)"
        scanState(kid, path: childPath, depth: depth + 1, timecodes: &timecodes, inspectorControls: &inspectorControls)
    }
}

// MARK: - CGEvent Keyboard & Mouse

let keyCodeMap: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
    "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16,
    "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24,
    "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32,
    "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36, "l": 37, "j": 38,
    "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
    ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51,
    "escape": 53, "esc": 53, "f5": 96, "f6": 97, "f7": 98, "f3": 99,
    "f8": 100, "f9": 101, "f11": 103, "f13": 105, "f10": 109, "f12": 111,
    "home": 115, "pageup": 116, "forwarddelete": 117, "f4": 118, "end": 119,
    "f2": 120, "pagedown": 121, "f1": 122,
    "left": 123, "right": 124, "down": 125, "up": 126,
]

func parseModifiers(_ list: [String]) -> CGEventFlags {
    var flags: CGEventFlags = []
    for raw in list {
        switch raw.lowercased().trimmingCharacters(in: .whitespaces) {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "opt", "option", "alt": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        default: break
        }
    }
    return flags
}

func sendKeyCode(_ code: CGKeyCode, flags: CGEventFlags) {
    let source = CGEventSource(stateID: .hidSystemState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
        fail("Failed to create CGEvent for keyCode \(code)")
    }
    down.flags = flags
    up.flags = flags
    down.post(tap: .cghidEventTap)
    usleep(20_000)
    up.post(tap: .cghidEventTap)
}

func sendUnicodeText(_ text: String) {
    let source = CGEventSource(stateID: .hidSystemState)
    for scalar in text.utf16 {
        var char = scalar
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            continue
        }
        down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
        up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
        down.post(tap: .cghidEventTap)
        usleep(8_000)
        up.post(tap: .cghidEventTap)
    }
}

func sendMouse(action: String, x: Double, y: Double, toX: Double?, toY: Double?) {
    let source = CGEventSource(stateID: .hidSystemState)
    let p = CGPoint(x: x, y: y)
    switch action {
    case "click":
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
        down?.post(tap: .cghidEventTap)
        usleep(25_000)
        up?.post(tap: .cghidEventTap)
    case "double_click":
        for clickState in [1, 2] {
            let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
            let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
            down?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            up?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            down?.post(tap: .cghidEventTap)
            usleep(20_000)
            up?.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    case "right_click":
        let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: p, mouseButton: .right)
        let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right)
        down?.post(tap: .cghidEventTap)
        usleep(25_000)
        up?.post(tap: .cghidEventTap)
    case "drag":
        guard let tx = toX, let ty = toY else { fail("drag requires --to-x and --to-y") }
        let dest = CGPoint(x: tx, y: ty)
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
        down?.post(tap: .cghidEventTap)
        usleep(30_000)
        let steps = 10
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let cur = CGPoint(x: x + (tx - x) * t, y: y + (ty - y) * t)
            let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: cur, mouseButton: .left)
            drag?.post(tap: .cghidEventTap)
            usleep(12_000)
        }
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: dest, mouseButton: .left)
        up?.post(tap: .cghidEventTap)
    default:
        fail("Unsupported mouse action: \(action)")
    }
}

// MARK: - CLI Arg Parser

func argValue(_ flag: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    fail("Usage: fcp-bridge <status|launch|activate|list-menus|click-menu|inspect-ui|read-state|set-ax-value|press-ax|key|text|mouse|capture> [options]")
}

switch cmd {
case "status":
    let app = findFCPApp()
    let wins = app.map { fcpWindows(pid: $0.processIdentifier) } ?? []
    printJSON(StatusResult(
        ok: true,
        running: app != nil,
        pid: app?.processIdentifier,
        bundleIdentifier: targetBundleID,
        localizedName: app?.localizedName,
        bundleURL: app?.bundleURL?.path,
        isActive: app?.isActive ?? false,
        accessibilityTrusted: AXIsProcessTrusted(),
        windows: wins
    ))

case "launch":
    if let existing = findFCPApp() {
        activateFCP(existing)
        printJSON(ActionResult(ok: true, message: "Final Cut Pro is already running", detail: "pid=\(existing.processIdentifier)"))
        exit(0)
    }
    guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: targetBundleID) else {
        fail("Could not locate Final Cut Pro (\(targetBundleID)) on this Mac.")
    }
    let sem = DispatchSemaphore(value: 0)
    var launchErr: Error?
    var launchedPID: Int32?
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = true
    NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { app, err in
        launchErr = err
        launchedPID = app?.processIdentifier
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 15)
    if let err = launchErr {
        fail("Failed to launch Final Cut Pro: \(err.localizedDescription)")
    }
    printJSON(ActionResult(ok: true, message: "Launched Final Cut Pro", detail: "url=\(appURL.path), pid=\(launchedPID ?? -1)"))

case "activate":
    let app = requireFCP()
    activateFCP(app)
    printJSON(ActionResult(ok: true, message: "Activated Final Cut Pro", detail: "pid=\(app.processIdentifier)"))

case "list-menus":
    requireAXTrusted()
    let app = requireFCP()
    let topMenu = argValue("--top", in: args)
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let menuBarObj = axAttr(axApp, kAXMenuBarAttribute as String) else {
        fail("Could not access FCP menu bar.")
    }
    let menuBar = menuBarObj as! AXUIElement
    var items = buildMenuNodes(menuBar, prefix: "", depth: 0, maxDepth: 3)
    if let filter = topMenu, !filter.isEmpty {
        items = items.filter { $0.title.localizedCaseInsensitiveCompare(filter) == .orderedSame }
    }
    printJSON(items)

case "click-menu":
    requireAXTrusted()
    guard let pathStr = argValue("--path", in: args), !pathStr.isEmpty else {
        fail("click-menu requires --path (e.g., \"Edit>Blade All\")")
    }
    let app = requireFCP()
    activateFCP(app)
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let menuBarObj = axAttr(axApp, kAXMenuBarAttribute as String) else {
        fail("Could not access FCP menu bar.")
    }
    let menuBar = menuBarObj as! AXUIElement
    let segments = pathStr.split(separator: ">").map(String.init)
    guard let targetItem = findMenuItem(menuBar, segments: segments, index: 0) else {
        fail("Menu item not found: \(pathStr)")
    }
    let enabled = axBool(targetItem, kAXEnabledAttribute as String) ?? true
    if !enabled {
        fail("Menu item is disabled: \(pathStr)")
    }
    let err = AXUIElementPerformAction(targetItem, kAXPressAction as CFString)
    if err != .success {
        fail("Failed to click menu item \(pathStr) (AXError: \(err.rawValue))")
    }
    printJSON(ActionResult(ok: true, message: "Clicked menu item", detail: pathStr))

case "inspect-ui":
    requireAXTrusted()
    let app = requireFCP()
    let maxDepth = Int(argValue("--depth", in: args) ?? "4") ?? 4
    let roleFilter = argValue("--role", in: args)
    let textFilter = argValue("--filter", in: args)
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let winObj = axAttr(axApp, kAXFocusedWindowAttribute as String) ?? axAttr(axApp, kAXMainWindowAttribute as String) else {
        fail("No focused or main window found in FCP.")
    }
    let win = winObj as! AXUIElement
    guard let tree = buildAXNode(win, path: "", depth: 0, maxDepth: maxDepth, roleFilter: roleFilter, textFilter: textFilter) else {
        fail("No UI elements matched filter.")
    }
    printJSON(tree)

case "read-state":
    requireAXTrusted()
    let app = requireFCP()
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    let winObj = axAttr(axApp, kAXFocusedWindowAttribute as String) ?? axAttr(axApp, kAXMainWindowAttribute as String)
    var winTitle: String?
    var timecodes = Set<String>()
    var controls: [AXNodeInfo] = []
    if let w = winObj {
        let win = w as! AXUIElement
        winTitle = axString(win, kAXTitleAttribute as String)
        scanState(win, path: "", depth: 0, timecodes: &timecodes, inspectorControls: &controls)
    }
    var focusedNode: AXNodeInfo?
    if let focObj = axAttr(axApp, kAXFocusedUIElementAttribute as String) {
        focusedNode = buildAXNode(focObj as! AXUIElement, path: "focused", depth: 0, maxDepth: 0, roleFilter: nil, textFilter: nil)
    }
    printJSON(ReadStateResult(
        ok: true,
        pid: app.processIdentifier,
        isActive: app.isActive,
        activeWindowTitle: winTitle,
        timecodes: Array(timecodes).sorted(),
        focusedElement: focusedNode,
        inspectorControls: controls
    ))

case "set-ax-value":
    requireAXTrusted()
    guard let pathStr = argValue("--path", in: args),
          let valueStr = argValue("--value", in: args) else {
        fail("set-ax-value requires --path and --value")
    }
    let app = requireFCP()
    activateFCP(app)
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let winObj = axAttr(axApp, kAXFocusedWindowAttribute as String) ?? axAttr(axApp, kAXMainWindowAttribute as String) else {
        fail("No focused or main window found in FCP.")
    }
    guard let target = resolveAXPath(winObj as! AXUIElement, path: pathStr) else {
        fail("AX element not found at path: \(pathStr)")
    }
    let role = axString(target, kAXRoleAttribute as String) ?? ""
    var cfValue: CFTypeRef = valueStr as CFString
    if role == (kAXSliderRole as String) || role == (kAXValueIndicatorRole as String) || role == (kAXIncrementorRole as String),
       let num = Double(valueStr) {
        cfValue = NSNumber(value: num)
    } else if role == (kAXCheckBoxRole as String) {
        let b = ["1", "true", "yes"].contains(valueStr.lowercased())
        cfValue = NSNumber(value: b ? 1 : 0)
    }
    let err = AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, cfValue)
    if err != .success {
        fail("Failed to set AXValue on \(pathStr) (role=\(role), AXError=\(err.rawValue))")
    }
    _ = AXUIElementPerformAction(target, kAXConfirmAction as CFString)
    printJSON(ActionResult(ok: true, message: "Updated AXValue", detail: "path=\(pathStr), value=\(valueStr)"))

case "press-ax":
    requireAXTrusted()
    guard let pathStr = argValue("--path", in: args) else {
        fail("press-ax requires --path")
    }
    let app = requireFCP()
    activateFCP(app)
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    guard let winObj = axAttr(axApp, kAXFocusedWindowAttribute as String) ?? axAttr(axApp, kAXMainWindowAttribute as String) else {
        fail("No focused or main window found in FCP.")
    }
    guard let target = resolveAXPath(winObj as! AXUIElement, path: pathStr) else {
        fail("AX element not found at path: \(pathStr)")
    }
    let err = AXUIElementPerformAction(target, kAXPressAction as CFString)
    if err != .success {
        fail("Failed to press AX element \(pathStr) (AXError=\(err.rawValue))")
    }
    printJSON(ActionResult(ok: true, message: "Pressed AX element", detail: pathStr))

case "key":
    requireAXTrusted()
    guard let keyStr = argValue("--key", in: args) else {
        fail("key requires --key")
    }
    let modsRaw = argValue("--modifiers", in: args) ?? ""
    let modsList = modsRaw.isEmpty ? [] : modsRaw.split(separator: ",").map(String.init)
    let repeatCount = max(1, Int(argValue("--repeat", in: args) ?? "1") ?? 1)
    let app = requireFCP()
    activateFCP(app)
    guard let code = keyCodeMap[keyStr.lowercased()] else {
        fail("Unknown key name: \(keyStr)")
    }
    let flags = parseModifiers(modsList)
    for _ in 0..<repeatCount {
        sendKeyCode(code, flags: flags)
        if repeatCount > 1 { usleep(25_000) }
    }
    printJSON(ActionResult(ok: true, message: "Sent key", detail: "key=\(keyStr), modifiers=\(modsRaw), repeat=\(repeatCount)"))

case "text":
    requireAXTrusted()
    guard let textStr = argValue("--value", in: args) else {
        fail("text requires --value")
    }
    let app = requireFCP()
    activateFCP(app)
    sendUnicodeText(textStr)
    printJSON(ActionResult(ok: true, message: "Typed text", detail: textStr))

case "mouse":
    requireAXTrusted()
    guard let action = argValue("--action", in: args),
          let xStr = argValue("--x", in: args), let x = Double(xStr),
          let yStr = argValue("--y", in: args), let y = Double(yStr) else {
        fail("mouse requires --action, --x, --y")
    }
    let toX = argValue("--to-x", in: args).flatMap(Double.init)
    let toY = argValue("--to-y", in: args).flatMap(Double.init)
    let app = requireFCP()
    activateFCP(app)
    sendMouse(action: action, x: x, y: y, toX: toX, toY: toY)
    printJSON(ActionResult(ok: true, message: "Performed mouse action", detail: "\(action) at (\(x), \(y))"))

case "capture":
    guard let outPath = argValue("--output", in: args), !outPath.isEmpty else {
        fail("capture requires --output <png_path>")
    }
    let app = requireFCP()
    let wins = fcpWindows(pid: app.processIdentifier)
    guard let mainWin = wins.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) else {
        fail("No visible FCP window found to capture.")
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-l", String(mainWin.windowID), "-x", "-o", outPath]
    try proc.run()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        fail("screencapture exited with status \(proc.terminationStatus)")
    }
    printJSON(ActionResult(ok: true, message: "Captured FCP window", detail: outPath))

default:
    fail("Unknown command: \(cmd)")
}
