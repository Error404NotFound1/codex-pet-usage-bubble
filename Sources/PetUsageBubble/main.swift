import AppKit
import Foundation
import SQLite3

// A tiny, click-through macOS overlay that follows the ChatGPT desktop pet
// and displays the remaining Codex five-hour and weekly usage allowances.

private struct LimitWindow {
    let remaining: Int
    let durationMinutes: Int?
    let resetsAt: Date?
}

private struct UsageSnapshot {
    let fiveHour: LimitWindow?
    let weekly: LimitWindow?
    let fetchedAt: Date
    let plan: String?
}

private enum UsageState {
    case loading(String)
    case ready(UsageSnapshot)
    case error(String, Date?)
}

private final class UsageClient {
    var onState: ((UsageState) -> Void)?

    private var isActive = false
    private var process: Process?
    private var input: FileHandle?
    private var timer: Timer?
    private var restartWorkItem: DispatchWorkItem?
    private var nextID = 2
    private var lastSuccess: Date?
    private var lastResponseAt: Date?
    private var serverStartedAt = Date.distantPast
    private var serverExecutableModifiedAt: Date?
    private var lineBuffer = Data()

    func start() {
        guard !isActive else { return }
        isActive = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            self.onState?(.loading("Connecting…"))
        }
        launchServer()
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        timer?.invalidate()
        timer = nil
        restartWorkItem?.cancel()
        restartWorkItem = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        input = nil
    }

    func refreshNow() {
        guard process?.isRunning == true else {
            launchServer()
            return
        }
        requestUsage()
    }

    private func codexPath() -> String? {
        var candidates: [String] = []

        if let bundleURL = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.openai.codex")
            .first?.bundleURL {
            let resources = bundleURL.appendingPathComponent("Contents/Resources")
            candidates.append(contentsOf: [
                resources.appendingPathComponent("codex-cli/bin/codex").path,
                resources.appendingPathComponent("codex-cli/CodexCLI.app/Contents/MacOS/codex").path,
                resources.appendingPathComponent("codex").path
            ])
        }

        candidates.append(contentsOf: [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex"
        ])
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func launchServer() {
        guard isActive, process?.isRunning != true else { return }
        restartWorkItem?.cancel()
        timer?.invalidate()
        timer = nil
        lineBuffer.removeAll(keepingCapacity: true)

        guard let executable = codexPath() else {
            emitError("ChatGPT desktop app not found", last: lastSuccess)
            scheduleRestart()
            return
        }

        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server", "--stdio"]
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = stdin
        process.terminationHandler = { [weak self] stopped in
            DispatchQueue.main.async {
                guard let self, self.process === stopped else { return }
                self.serverStopped()
            }
        }

        stdout.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, let process, self.process === process else { return }
                self.consume(data)
            }
        }
        // Drain diagnostics so a full pipe can never stall the local service.
        stderr.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }

        do {
            try process.run()
            self.process = process
            self.input = stdin.fileHandleForWriting
            serverStartedAt = Date()
            lastResponseAt = nil
            serverExecutableModifiedAt = executableModificationDate(atPath: executable)
            send([
                "id": 1,
                "method": "initialize",
                "params": [
                    "clientInfo": [
                        "name": "pet-usage-bubble",
                        "title": "Pet Usage Bubble",
                        "version": "1.0.0"
                    ],
                    "capabilities": ["experimentalApi": true]
                ]
            ])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak process] in
                guard let self, let process, self.process === process else { return }
                self.requestUsage()
                self.installTimer()
            }
        } catch {
            emitError("Unable to start the usage service", last: lastSuccess)
            scheduleRestart()
        }
    }

    private func installTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.pollUsage()
        }
        timer?.tolerance = 0.15
    }

    private func pollUsage() {
        guard let process, process.isRunning else {
            launchServer()
            return
        }

        let now = Date()
        let responseBaseline = lastResponseAt ?? serverStartedAt
        if now.timeIntervalSince(responseBaseline) > 20 {
            restartServer("Usage service timed out; reconnecting")
            return
        }

        if let executable = codexPath(),
           executableModificationDate(atPath: executable) != serverExecutableModifiedAt {
            restartServer("ChatGPT updated; reconnecting")
            return
        }

        requestUsage()
    }

    private func executableModificationDate(atPath path: String) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return attributes?[.modificationDate] as? Date
    }

    private func restartServer(_ message: String) {
        timer?.invalidate()
        timer = nil
        emitError(message, last: lastSuccess)
        if let process, process.isRunning {
            process.terminate()
        } else {
            serverStopped()
        }
    }

    private func requestUsage() {
        guard process?.isRunning == true else { return }
        let id = nextID
        nextID += 1
        send(["id": id, "method": "account/rateLimits/read"])
    }

    private func send(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        do { try input?.write(contentsOf: data) }
        catch {
            emitError("Usage connection interrupted", last: lastSuccess)
            scheduleRestart()
        }
    }

    private func consume(_ data: Data) {
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer.prefix(upTo: newline)
            lineBuffer.removeSubrange(...newline)
            guard !line.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            parse(object)
        }
    }

    private func parse(_ object: [String: Any]) {
        if let result = object["result"] as? [String: Any],
           let rateLimits = result["rateLimits"] as? [String: Any] {
            publish(rateLimits)
            return
        }
        if object["method"] as? String == "account/rateLimits/updated",
           let params = object["params"] as? [String: Any],
           let rateLimits = params["rateLimits"] as? [String: Any] {
            publish(rateLimits)
        }
    }

    private func publish(_ payload: [String: Any]) {
        func window(_ key: String) -> LimitWindow? {
            guard let value = payload[key] as? [String: Any],
                  let used = value["usedPercent"] as? Int else { return nil }
            let duration = value["windowDurationMins"] as? Int
            let resetSeconds = value["resetsAt"] as? TimeInterval
            return LimitWindow(
                remaining: max(0, min(100, 100 - used)),
                durationMinutes: duration,
                resetsAt: resetSeconds.map(Date.init(timeIntervalSince1970:))
            )
        }

        let primary = window("primary")
        let secondary = window("secondary")
        let all = [primary, secondary].compactMap { $0 }
        let fiveHour = all.first { $0.durationMinutes == 300 } ?? primary
        let weekly = all.first { $0.durationMinutes == 10_080 } ?? secondary
        guard fiveHour != nil || weekly != nil else {
            emitError("No usage windows returned", last: lastSuccess)
            return
        }

        let snapshot = UsageSnapshot(
            fiveHour: fiveHour,
            weekly: weekly,
            fetchedAt: Date(),
            plan: payload["planType"] as? String
        )
        lastResponseAt = snapshot.fetchedAt
        lastSuccess = snapshot.fetchedAt
        onState?(.ready(snapshot))
    }

    private func emitError(_ message: String, last: Date?) {
        DispatchQueue.main.async { [weak self] in self?.onState?(.error(message, last)) }
    }

    private func serverStopped() {
        process = nil
        input = nil
        timer?.invalidate()
        timer = nil
        emitError("Usage service reconnecting", last: lastSuccess)
        scheduleRestart()
    }

    private func scheduleRestart() {
        restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.launchServer() }
        restartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: item)
    }
}

private final class UsageView: NSView {
    var state: UsageState = .loading("Connecting…") {
        didSet {
            if case .ready(let old) = oldValue, case .ready(let new) = state,
               old.fiveHour?.remaining == new.fiveHour?.remaining,
               old.weekly?.remaining == new.weekly?.remaining { return }
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let body = NSRect(x: 1, y: 9, width: bounds.width - 2, height: bounds.height - 10)
        let bubble = NSBezierPath(roundedRect: body, xRadius: 14, yRadius: 14)
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: bounds.midX - 6, y: 10))
        tail.line(to: NSPoint(x: bounds.midX, y: 1))
        tail.line(to: NSPoint(x: bounds.midX + 6, y: 10))
        tail.close()

        context.saveGState()
        context.setShadow(offset: NSSize(width: 0, height: -3), blur: 9, color: NSColor.black.withAlphaComponent(0.42).cgColor)
        NSColor(calibratedRed: 0.055, green: 0.065, blue: 0.13, alpha: 0.97).setFill()
        bubble.fill()
        tail.fill()
        context.restoreGState()

        context.saveGState()
        bubble.addClip()
        let colors = [
            NSColor(calibratedRed: 0.045, green: 0.075, blue: 0.15, alpha: 0.98).cgColor,
            NSColor(calibratedRed: 0.095, green: 0.055, blue: 0.16, alpha: 0.98).cgColor
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
        }
        context.restoreGState()

        NSColor.white.withAlphaComponent(0.16).setStroke()
        bubble.lineWidth = 1
        bubble.stroke()

        switch state {
        case .loading(let text):
            drawCenteredStatus(text, color: NSColor.white.withAlphaComponent(0.8))
        case .error:
            drawCenteredStatus("Retrying…", color: .systemOrange)
        case .ready(let snapshot):
            drawMetric(snapshot.fiveHour, title: "5h", y: 38)
            let weeklyTitle = Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "周" : "7d"
            drawMetric(snapshot.weekly, title: weeklyTitle, y: 15)

            NSColor.white.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: NSRect(x: 11, y: 36, width: bounds.width - 22, height: 1), xRadius: 0.5, yRadius: 0.5).fill()

            NSColor.systemGreen.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.maxX - 11, y: bounds.maxY - 14, width: 4, height: 4)).fill()
        }
    }

    private func drawMetric(_ window: LimitWindow?, title: String, y: CGFloat) {
        let remaining = window?.remaining
        drawText(title, in: NSRect(x: 9, y: y + 2, width: 25, height: 16), font: .systemFont(ofSize: 10, weight: .semibold), color: NSColor.white.withAlphaComponent(0.56), alignment: .right)
        drawText(remaining.map { "\($0)%" } ?? "—", in: NSRect(x: 37, y: y - 1, width: 48, height: 21), font: .roundedSystemFont(ofSize: 15, weight: .bold), color: accent(for: remaining), alignment: .left)
    }

    private func accent(for remaining: Int?) -> NSColor {
        guard let remaining else { return .secondaryLabelColor }
        if remaining <= 15 { return .systemRed }
        if remaining <= 35 { return .systemOrange }
        return NSColor(calibratedRed: 0.48, green: 0.82, blue: 1.0, alpha: 1)
    }

    private func drawCenteredStatus(_ text: String, color: NSColor) {
        drawText(text, in: NSRect(x: 8, y: 29, width: bounds.width - 16, height: 18), font: .systemFont(ofSize: 10, weight: .medium), color: color, alignment: .center)
    }

    private func drawText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor, alignment: NSTextAlignment = .left) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(in: rect, withAttributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ])
    }
}

private extension NSFont {
    static func roundedSystemFont(ofSize size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: descriptor, size: size) ?? base
    }
}

private final class PetStateDatabase {
    struct Snapshot {
        let isOpen: Bool
        let bounds: [String: Any]?
    }

    private let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/.codex-global-state.sqlite").path
    private var connection: OpaquePointer?
    private var query: OpaquePointer?

    deinit {
        sqlite3_finalize(query)
        sqlite3_close(connection)
    }

    func read() -> Snapshot? {
        if query == nil { open() }
        guard let query else { return nil }
        defer { sqlite3_reset(query) }

        var isOpen: Bool?
        var bounds: [String: Any]?
        var result = sqlite3_step(query)
        while result == SQLITE_ROW {
            if let key = sqlite3_column_text(query, 0), let value = sqlite3_column_text(query, 1) {
                let text = String(cString: value)
                switch String(cString: key) {
                case "electron-avatar-overlay-open":
                    isOpen = text == "true"
                case "electron-avatar-overlay-bounds":
                    bounds = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
                default:
                    break
                }
            }
            result = sqlite3_step(query)
        }
        guard result == SQLITE_DONE, let isOpen else { return nil }
        return Snapshot(isOpen: isOpen, bounds: bounds)
    }

    private func open() {
        guard FileManager.default.fileExists(atPath: path) else { return }
        var database: OpaquePointer?
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(database)
            return
        }
        let sql = """
            SELECT key, value FROM settings
            WHERE scope = 'global'
              AND key IN ('electron-avatar-overlay-open', 'electron-avatar-overlay-bounds')
            """
        if sqlite3_prepare_v2(database, sql, -1, &query, nil) == SQLITE_OK {
            connection = database
        } else {
            sqlite3_close(database)
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    private struct OverlayAnchor {
        let windowID: CGWindowID
        let windowFrame: CGRect
        let savedPetFrame: NSRect
    }

    private struct SpaceTransition {
        let startedAt: TimeInterval
        var sample: (frame: NSRect, time: TimeInterval)?

        var settleAfter: TimeInterval { startedAt + 0.3 }

        mutating func canResume(frame: NSRect?, now: TimeInterval) -> Bool {
            if now >= startedAt + 1.5 { return true }
            guard let frame else {
                sample = nil
                return false
            }
            if let sample, sample.frame == frame {
                return now - sample.time >= 0.08
            }
            sample = (frame, now)
            return false
        }
    }

    private let client = UsageClient()
    private let petStateDatabase = PetStateDatabase()
    private let headCenterFraction: CGFloat = {
        let value = (Bundle.main.object(forInfoDictionaryKey: "PetBubbleHeadCenterFraction") as? NSNumber)?.doubleValue
        guard let value, (0...1).contains(value) else { return 0.5 }
        return CGFloat(value)
    }()
    private var panel: NSPanel!
    private var usageView: UsageView!
    private var anchorTimer: Timer?
    private var spaceObserver: NSObjectProtocol?
    private var spaceTransition: SpaceTransition?
    private var lastAnchorCheck = -Double.infinity
    private var followUntil = -Double.infinity
    private var lastPetFrame: NSRect?
    private var lastPointer: NSPoint?
    private var lastMascotSizeCheck = -Double.infinity
    private var mascotSize = NSSize(width: 112, height: 122)
    private var databaseSnapshot: PetStateDatabase.Snapshot?
    private var overlayAnchor: OverlayAnchor?
    private var lastGlobalStateModificationDate: Date?
    private var cachedUsesCenteredCoordinates: Bool?
    private var cachedPersistedPetFrame: NSRect?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildPanel()
        client.onState = { [weak self] state in
            self?.usageView.state = state
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.activeSpaceDidChange()
        }
        anchorTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.trackPet()
        }
        anchorTimer?.tolerance = 0.01
        if let anchorTimer { RunLoop.main.add(anchorTimer, forMode: .common) }
        trackPet()
    }

    func applicationWillTerminate(_ notification: Notification) {
        anchorTimer?.invalidate()
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        client.stop()
    }

    private func buildPanel() {
        let size = NSSize(width: 92, height: 66)
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none

        usageView = UsageView(frame: NSRect(origin: .zero, size: size))
        panel.contentView = usageView
        panel.orderOut(nil)
    }

    private func activeSpaceDidChange() {
        // Remove the window from its old Space so it can be ordered into the new one.
        panel.orderOut(nil)
        overlayAnchor = nil
        lastPointer = nil
        followUntil = -Double.infinity
        spaceTransition = SpaceTransition(startedAt: ProcessInfo.processInfo.systemUptime)
    }

    private func trackPet() {
        let now = ProcessInfo.processInfo.systemUptime
        if spaceTransition == nil, let lastPetFrame {
            let pointer = NSEvent.mouseLocation
            let hitArea = lastPetFrame.insetBy(dx: -8, dy: -8)
            if NSEvent.pressedMouseButtons & 1 != 0,
               now < followUntil || hitArea.contains(pointer) || lastPointer.map(hitArea.contains) == true {
                // Keep following briefly after release while the pet finishes moving.
                followUntil = now + 1
            }
            lastPointer = pointer
        } else {
            lastPointer = nil
        }

        // In the idle path, avoid asking WindowServer for a window list every timer tick.
        if let spaceTransition {
            guard now >= spaceTransition.settleAfter else { return }
        } else if now >= followUntil, now - lastAnchorCheck < 1 {
            return
        }
        lastAnchorCheck = now
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
        let petFrame = petFrame(windows: windows ?? [], usesDragDisplacement: now < followUntil)
        let isResuming = spaceTransition != nil
        if var transition = spaceTransition {
            guard transition.canResume(frame: petFrame, now: now) else {
                spaceTransition = transition
                return
            }
            spaceTransition = nil
        }
        lastPetFrame = petFrame
        guard let petFrame else {
            if panel.isVisible { panel.orderOut(nil) }
            client.stop()
            return
        }
        let target = NSPoint(
            x: petFrame.minX + petFrame.width * headCenterFraction - panel.frame.width / 2,
            y: petFrame.maxY + 4
        )
        if abs(panel.frame.origin.x - target.x) > 1 || abs(panel.frame.origin.y - target.y) > 1 {
            panel.setFrameOrigin(target)
        }
        // isVisible can stay true even when WindowServer has left the panel off-screen.
        let isPanelOnScreen = windows?.contains {
            ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == panel.windowNumber
        }
        if isResuming || !panel.isVisible || !panel.isOnActiveSpace || isPanelOnScreen == false {
            if panel.isVisible { panel.orderOut(nil) }
            panel.orderFrontRegardless()
            client.start()
        }
    }

    private func petFrame(windows: [[String: Any]], usesDragDisplacement: Bool) -> NSRect? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
        guard !apps.isEmpty else {
            overlayAnchor = nil
            databaseSnapshot = nil
            lastGlobalStateModificationDate = nil
            cachedUsesCenteredCoordinates = nil
            cachedPersistedPetFrame = nil
            return nil
        }

        guard let primary = NSScreen.screens.first else { return nil }
        var overlay: (id: CGWindowID, frame: CGRect)?
        if let snapshot = petStateDatabase.read() { databaseSnapshot = snapshot }

        for window in windows {
            guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  apps.contains(where: { $0.processIdentifier == pid }),
                  (window[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
                  ((window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0.01,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let cgFrame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }

            let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0

            if layer == 3, cgFrame.width > 300, cgFrame.height > 300,
               let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                if overlay == nil { overlay = (id, cgFrame) }
                continue
            }

            // Older builds exposed the pet as its own compact layer-2 window.
            guard layer == 2,
                  cgFrame.width >= 120, cgFrame.width <= 240,
                  cgFrame.height >= 120, cgFrame.height <= 260 else { continue }

            overlayAnchor = nil
            return NSRect(
                x: cgFrame.minX,
                y: primary.frame.maxY - cgFrame.maxY,
                width: cgFrame.width,
                height: cgFrame.height
            )
        }

        let savedPetFrame: NSRect?
        if let databaseSnapshot {
            savedPetFrame = databaseSnapshot.isOpen && overlay != nil
                ? frameFromBounds(databaseSnapshot.bounds, primaryScreen: primary,
                                  mascotSize: configuredMascotSize(), coordinatesAreCenter: false)
                : nil
        } else {
            savedPetFrame = persistedPetFrame(primaryScreen: primary, coordinatesAreCenter: overlay != nil)
        }

        guard let savedPetFrame, let overlay else {
            overlayAnchor = nil
            return savedPetFrame
        }
        // During a native drag the window leads the persisted position. A Space
        // animation can also move the window, so ignore deltas outside a drag.
        if usesDragDisplacement, let anchor = overlayAnchor,
           anchor.windowID == overlay.id,
           anchor.windowFrame.size == overlay.frame.size,
           anchor.savedPetFrame == savedPetFrame {
            return savedPetFrame.offsetBy(
                dx: overlay.frame.minX - anchor.windowFrame.minX,
                dy: anchor.windowFrame.minY - overlay.frame.minY
            )
        }
        overlayAnchor = OverlayAnchor(
            windowID: overlay.id, windowFrame: overlay.frame, savedPetFrame: savedPetFrame
        )
        return savedPetFrame
    }

    private func persistedPetFrame(
        primaryScreen: NSScreen,
        coordinatesAreCenter: Bool
    ) -> NSRect? {
        let stateURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/.codex-global-state.json")

        let attributes = try? FileManager.default.attributesOfItem(atPath: stateURL.path)
        let modificationDate = attributes?[.modificationDate] as? Date
        if modificationDate == lastGlobalStateModificationDate,
           cachedUsesCenteredCoordinates == coordinatesAreCenter {
            return cachedPersistedPetFrame
        }

        guard let data = try? Data(contentsOf: stateURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return cachedPersistedPetFrame
        }

        lastGlobalStateModificationDate = modificationDate
        cachedUsesCenteredCoordinates = coordinatesAreCenter

        cachedPersistedPetFrame = root["electron-avatar-overlay-open"] as? Bool == true
            ? frameFromBounds(root["electron-avatar-overlay-bounds"] as? [String: Any],
                              primaryScreen: primaryScreen,
                              mascotSize: coordinatesAreCenter ? configuredMascotSize() : NSSize(width: 112, height: 121),
                              coordinatesAreCenter: coordinatesAreCenter)
            : nil
        return cachedPersistedPetFrame
    }

    private func frameFromBounds(
        _ bounds: [String: Any]?,
        primaryScreen: NSScreen,
        mascotSize: NSSize,
        coordinatesAreCenter: Bool
    ) -> NSRect? {
        guard let bounds else { return nil }
        let position = bounds["mascot"] as? [String: Any] ?? bounds
        guard let x = (position["x"] as? NSNumber)?.doubleValue,
              let y = (position["y"] as? NSNumber)?.doubleValue else {
            return nil
        }

        let screenX = coordinatesAreCenter ? x - mascotSize.width / 2 : x
        let screenY = coordinatesAreCenter ? y - mascotSize.height / 2 : y
        return NSRect(
            x: screenX,
            y: primaryScreen.frame.maxY - screenY - mascotSize.height,
            width: mascotSize.width,
            height: mascotSize.height
        )
    }

    private func configuredMascotSize() -> NSSize {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMascotSizeCheck >= 1 else { return mascotSize }
        lastMascotSizeCheck = now
        let configURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/config.toml")
        let configuredWidth = (try? String(contentsOf: configURL, encoding: .utf8))?
            .split(whereSeparator: \Character.isNewline)
            .first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("avatar-overlay-mascot-width-px") }
            .flatMap { line -> CGFloat? in
                guard let separator = line.firstIndex(of: "=") else { return nil }
                let rawValue = line[line.index(after: separator)...]
                    .trimmingCharacters(in: .whitespaces)
                guard let value = Double(rawValue) else { return nil }
                return CGFloat(min(224, max(80, value)))
            }

        let width = configuredWidth ?? 112
        let height = ceil(width * 208 / 192)
        mascotSize = NSSize(width: width, height: height)
        return mascotSize
    }

}

private let app = NSApplication.shared
private let delegate = AppDelegate()
app.delegate = delegate
app.run()
