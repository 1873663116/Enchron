import Foundation
import Network
import XCTest

nonisolated final class InteractiveDeviceUITests: XCTestCase {
    private static let maximumIdleInterval: TimeInterval = 30 * 60

    @MainActor
    func testInteractiveDeviceSession() async throws {
        continueAfterFailure = true
        addUIInterruptionMonitor(withDescription: "Visible system permission request") { alert in
            for label in ["Allow", "允许"] {
                let button = alert.buttons[label]
                if button.exists { button.tap(); return true }
            }
            return false
        }
        let app = XCUIApplication()
        app.launchEnvironment["ENCHRON_TEST_CHANNEL"] = "1"
        app.launchEnvironment["ENCHRON_SPATIAL_ACCEPTANCE"] = "1"
        app.launchEnvironment["ENCHRON_CONTROLS_AUTO_HIDE_SECONDS"] = "300"
        for (name, value) in ProcessInfo.processInfo.environment where name.hasPrefix("ENCHRON_") {
            app.launchEnvironment[name] = value
        }
        app.launch()
        let channel = try InteractiveDeviceUIChannel(app: app)
        await channel.startTCPServer()
        defer { channel.stopTCPServer() }
        try channel.publishReadyState()

        while true {
            if let pendingTCP = channel.dequeueTCPCommand() {
                if try channel.executeAndReplyTCP(pendingTCP) {
                    try? await Task.sleep(for: .milliseconds(20))
                    return
                }
                continue
            }
            if let command = try channel.consumeCommandIfPresent() {
                if try channel.executeAndPublish(command) { return }
                continue
            }
            let commandArrived = await channel.waitForCommand(within: Self.maximumIdleInterval)
            if let pendingTCP = channel.dequeueTCPCommand() {
                if try channel.executeAndReplyTCP(pendingTCP) {
                    try? await Task.sleep(for: .milliseconds(20))
                    return
                }
                continue
            }
            guard let command = try channel.consumeCommandIfPresent() else {
                if commandArrived { continue }
                return
            }
            if try channel.executeAndPublish(command) { return }
        }
    }
}

@MainActor
private final class InteractiveDeviceUIChannel {
    private static let commandPollInterval: TimeInterval = 0.02
    private static let commandNotification = "com.enchron.interactive-device-ui.command"
    private static let responseNotificationPrefix = "com.enchron.interactive-device-ui.response."
    private static let snapshotValueLimit = 512
    private static let mainWindowFrameRegex = try? NSRegularExpression(
        pattern: #"Window \(Main\), 0x[0-9a-f]+, \{\{(-?[\d.]+), (-?[\d.]+)\}, \{(-?[\d.]+), (-?[\d.]+)\}\}"#
    )

    struct PendingTCPCommand {
        let data: Data
        let continuation: CheckedContinuation<Data, Never>
    }

    private let app: XCUIApplication
    private let fileManager = FileManager.default
    private let sessionID = UUID().uuidString
    private let rootURL: URL
    private let responsesURL: URL
    private let commandURL: URL
    private let readyURL: URL
    private let signal: InteractiveDeviceUICommandSignal
    private var mainWindowFrameCache: CGRect??
    private var burstAttachmentRelativePaths: [String] = []
    private var tcpServer: InteractiveDeviceUITCPServer?
    private var tcpPort: Int?
    private var pendingTCPCommands: [PendingTCPCommand] = []

    init(app: XCUIApplication) throws {
        self.app = app
        let documentsURL = try XCTUnwrap(fileManager.urls(for: .documentDirectory, in: .userDomainMask).first)
        rootURL = documentsURL.appending(path: "EnchronInteractiveUI", directoryHint: .isDirectory)
        responsesURL = rootURL.appending(path: "responses", directoryHint: .isDirectory)
        commandURL = rootURL.appending(path: "command.json")
        readyURL = rootURL.appending(path: "ready.json")
        signal = InteractiveDeviceUICommandSignal(notificationName: Self.commandNotification)
        try fileManager.createDirectory(at: responsesURL, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: commandURL.path) { try fileManager.removeItem(at: commandURL) }
    }

    func startTCPServer() async {
        guard tcpServer == nil else { return }
        let server = InteractiveDeviceUITCPServer { [weak self] data in
            guard let self else { return Data("{\"success\":false,\"message\":\"runner stopped\"}".utf8) }
            return await self.enqueueTCPCommand(data)
        }
        tcpServer = server
        tcpPort = await server.start()
    }

    func stopTCPServer() {
        let pending = pendingTCPCommands
        pendingTCPCommands.removeAll()
        for item in pending {
            item.continuation.resume(returning: Data("{\"success\":false,\"message\":\"runner stopped\"}".utf8))
        }
        tcpServer?.stop()
        tcpServer = nil
        tcpPort = nil
    }

    private func enqueueTCPCommand(_ data: Data) async -> Data {
        await withCheckedContinuation { continuation in
            pendingTCPCommands.append(PendingTCPCommand(data: data, continuation: continuation))
            signal.receive()
        }
    }

    func dequeueTCPCommand() -> PendingTCPCommand? {
        guard pendingTCPCommands.isEmpty == false else { return nil }
        return pendingTCPCommands.removeFirst()
    }

    func publishReadyState() throws {
        try writeJSON(
            InteractiveDeviceUIReadyState(
                sessionID: sessionID, commandPollMillis: Int(Self.commandPollInterval * 1000),
                commandNotification: Self.commandNotification, responseNotificationPrefix: Self.responseNotificationPrefix,
                appState: appStateDescription, tcpPort: tcpPort
            ),
            to: readyURL
        )
    }

    func waitForCommand(within maximumIdleInterval: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(maximumIdleInterval)
        while Date() < deadline {
            if pendingTCPCommands.isEmpty == false || fileManager.fileExists(atPath: commandURL.path) { return true }
            let slice = min(Self.commandPollInterval, deadline.timeIntervalSinceNow)
            if slice > 0, await signal.wait(within: slice) { return true }
        }
        return pendingTCPCommands.isEmpty == false || fileManager.fileExists(atPath: commandURL.path)
    }

    func consumeCommandIfPresent() throws -> InteractiveDeviceUICommand? {
        guard fileManager.fileExists(atPath: commandURL.path) else { return nil }
        let command = try JSONDecoder().decode(InteractiveDeviceUICommand.self, from: try Data(contentsOf: commandURL))
        try fileManager.removeItem(at: commandURL)
        guard command.sessionID == sessionID else {
            try publish(responseFor: command, success: false, message: "The command belongs to a previous interactive UI session.", matchedElement: nil)
            return nil
        }
        return command
    }

    func executeAndPublish(_ command: InteractiveDeviceUICommand) throws -> Bool {
        let built = try buildResponse(for: command)
        try writeJSON(built.response, to: responsesURL.appending(path: "\(command.id).json"))
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName((Self.responseNotificationPrefix + command.id) as CFString),
            nil, nil, true
        )
        return built.shouldStop
    }

    func executeAndReplyTCP(_ pending: PendingTCPCommand) throws -> Bool {
        let command: InteractiveDeviceUICommand
        do {
            command = try JSONDecoder().decode(InteractiveDeviceUICommand.self, from: pending.data)
        } catch {
            let fallback = InteractiveDeviceUIResponse(
                id: "", sessionID: sessionID, success: false, message: error.localizedDescription,
                appState: appStateDescription, hierarchy: "", matchedElement: nil, elementAfterAction: nil,
                screenshotRelativePath: nil, alsoInspected: [], assertAbsentObservations: [],
                routeElements: [], attachmentRelativePaths: []
            )
            let encoded = (try? JSONEncoder().encode(fallback)) ?? Data("{\"success\":false}".utf8)
            pending.continuation.resume(returning: encoded)
            return false
        }
        guard command.sessionID == sessionID else {
            let mismatch = InteractiveDeviceUIResponse(
                id: command.id, sessionID: sessionID, success: false,
                message: "The command belongs to a previous interactive UI session.",
                appState: appStateDescription, hierarchy: "", matchedElement: nil, elementAfterAction: nil,
                screenshotRelativePath: nil, alsoInspected: [], assertAbsentObservations: [],
                routeElements: [], attachmentRelativePaths: []
            )
            let encoded = (try? JSONEncoder().encode(mismatch)) ?? Data("{\"success\":false}".utf8)
            pending.continuation.resume(returning: encoded)
            return false
        }
        do {
            let built = try buildResponse(for: command)
            let encoded = try JSONEncoder().encode(built.response)
            pending.continuation.resume(returning: encoded)
            return built.shouldStop
        } catch {
            let failure = InteractiveDeviceUIResponse(
                id: command.id, sessionID: sessionID, success: false, message: error.localizedDescription,
                appState: appStateDescription, hierarchy: "", matchedElement: nil, elementAfterAction: nil,
                screenshotRelativePath: nil, alsoInspected: [], assertAbsentObservations: [],
                routeElements: [], attachmentRelativePaths: []
            )
            let encoded = (try? JSONEncoder().encode(failure)) ?? Data("{\"success\":false}".utf8)
            pending.continuation.resume(returning: encoded)
            return false
        }
    }

    private func buildResponse(for command: InteractiveDeviceUICommand) throws -> (response: InteractiveDeviceUIResponse, shouldStop: Bool) {
        if command.action == .tapFirstMatch {
            let result = executeTapFirstMatch(command)
            let response = try makeResponse(
                responseFor: command, success: result.success, message: result.message, matchedElement: result.matchedElement
            )
            return (response, false)
        }
        if command.action == .tapSequence {
            let result = executeTapSequence(command)
            let response = try makeResponse(
                responseFor: command, success: result.success, message: result.message, matchedElement: nil,
                alsoInspected: result.alsoInspected, assertAbsentObservations: result.assertAbsentObservations, routeElements: result.routeElements
            )
            return (response, false)
        }
        let wantsElementObservation = command.includeHierarchy == true
            || (command.action == .snapshot && (command.identifier != nil || command.label != nil))
        let observationBefore = command.action == .snapshot || !wantsElementObservation ? nil : matchedElementObservation(for: command)
        let result = execute(command)
        let observationAfter = wantsElementObservation ? matchedElementObservation(for: command) : nil
        let tapStep = command.identifier ?? command.label ?? ""
        let response = try makeResponse(
            responseFor: command, success: result.success, message: result.message,
            matchedElement: command.action == .snapshot ? observationAfter : observationBefore,
            elementAfterAction: observationAfter,
            assertAbsentObservations: command.action == .tap && result.success ? inspectIdentifiers(command.assertAbsent, afterStep: tapStep) : []
        )
        return (response, command.action == .stop)
    }

    private func executeTapCandidates(_ command: InteractiveDeviceUICommand, stopOnFirst: Bool) -> (success: Bool, message: String) {
        let name = stopOnFirst ? "tapAnyOf" : "tapEach"
        guard let candidates = command.identifiers, !candidates.isEmpty else { return (false, "\(name) requires candidate identifiers.") }
        var tapped: [String] = []
        for identifier in candidates {
            let element = app.descendants(matching: .any).matching(identifier: identifier).element(boundBy: command.index ?? 0)
            guard element.waitForExistence(timeout: stopOnFirst ? 3 : 2), hittability(of: element) else { continue }
            element.tap()
            if stopOnFirst { return (true, "Tapped \(identifier).") }
            tapped.append(identifier)
        }
        guard !tapped.isEmpty else {
            return (false, stopOnFirst ? "None of the candidate identifiers \(candidates.joined(separator: ", ")) was present." : "None of the candidate identifiers could be tapped.")
        }
        return (true, "Tapped \(tapped.joined(separator: ", ")).")
    }

    private func executeTapFirstMatch(_ command: InteractiveDeviceUICommand) -> (success: Bool, message: String, matchedElement: InteractiveDeviceUIElementObservation?) {
        guard let route = command.identifiers, !route.isEmpty else { return (false, "tapFirstMatch requires route identifiers.", nil) }
        guard let prefix = command.identifierPrefix, !prefix.isEmpty else { return (false, "tapFirstMatch requires an identifier prefix.", nil) }
        for (position, identifier) in route.enumerated() {
            let element = app.descendants(matching: .any).matching(identifier: identifier).element(boundBy: 0)
            guard element.waitForExistence(timeout: 3) else { return (false, "tapFirstMatch stopped at [\(position)] \(identifier): no matching element appeared.", nil) }
            guard hittability(of: element) else { return (false, "tapFirstMatch stopped at [\(position)] \(identifier): the element is not hittable.", nil) }
            element.tap()
        }
        let predicate = (command.label?.isEmpty == false)
            ? NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", prefix, command.label ?? "")
            : NSPredicate(format: "identifier BEGINSWITH %@", prefix)
        let matches = app.descendants(matching: .any).matching(predicate)
        let count = matches.count
        guard count > 0 else { return (false, "tapFirstMatch found no matching public element.", nil) }
        guard count == 1 else { return (false, "tapFirstMatch found \(count) matching public elements.", nil) }
        let element = matches.element(boundBy: 0)
        guard hittability(of: element) else { return (false, "The matching public element is not currently hittable.", nil) }
        let observation = matchedElementObservation(for: element)
        element.tap()
        return (true, "Matching public element tapped.", observation)
    }

    private func requireHittableTarget(for command: InteractiveDeviceUICommand, textInput: Bool = false) -> Result<XCUIElement, TargetError> {
        guard let element = textInput ? textInputElement(for: command) : element(for: command) else {
            return .failure(.message("No current element matches the requested identifier and index."))
        }
        guard hittability(of: element) else {
            return .failure(.message("The requested element exists but is not currently hittable."))
        }
        return .success(element)
    }

    private enum TargetError: Error { case message(String) }

    private func execute(_ command: InteractiveDeviceUICommand) -> (success: Bool, message: String) {
        mainWindowFrameCache = nil
        switch command.action {
        case .snapshot:
            return (true, "Current UI state captured.")
        case .activate:
            app.activate()
            return (true, "Application activated.")
        case .screenshotBurst:
            if let identifier = command.identifier, !identifier.isEmpty {
                switch requireHittableTarget(for: command) {
                case .success(let element): element.tap()
                case .failure(.message(let message)): return (false, message)
                }
            }
            let count = max(1, command.count ?? 20), interval = max(0, command.intervalMilliseconds ?? 0)
            let startedAt = Date()
            var relativePaths: [String] = []
            for index in 0..<count {
                let name = "\(command.id)-burst-\(String(format: "%03d", index))-\(Int(Date().timeIntervalSince1970 * 1_000)).png"
                try? capturedScreenPNG(identifier: command.screenshotIdentifier).write(to: responsesURL.appending(path: name), options: .atomic)
                relativePaths.append("responses/\(name)")
                if interval > 0 { Thread.sleep(forTimeInterval: Double(interval) / 1_000) }
            }
            burstAttachmentRelativePaths = relativePaths
            return (true, "Captured \(relativePaths.count) frames over \(Int(Date().timeIntervalSince(startedAt) * 1_000)) ms.")
        case .tap:
            guard let element = element(for: command) else { return (false, "No current element matches the requested identifier and index.") }
            if let scrolled = scrollIntoView(element) {
                guard hittability(of: scrolled) else { return (false, "The requested element exists but is not currently hittable.") }
                scrolled.tap()
                return (true, "Element tapped after scrolling it into view.")
            }
            if activationPointIsReachable(element) { element.tap(); return (true, "Element tapped.") }
            let frame = element.frame
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
            return (true, "Element tapped by coordinate.")
        case .tapSequence: return (false, "tapSequence must execute through its sequence transaction.")
        case .tapFirstMatch: return (false, "tapFirstMatch must execute through its matching transaction.")
        case .tapAnyOf: return executeTapCandidates(command, stopOnFirst: true)
        case .tapEach: return executeTapCandidates(command, stopOnFirst: false)
        case .doubleTap:
            switch requireHittableTarget(for: command) {
            case .success(let element): element.doubleTap(); return (true, "Element double-tapped.")
            case .failure(.message(let message)): return (false, message)
            }
        case .press:
            switch requireHittableTarget(for: command) {
            case .success(let element):
                guard let duration = command.duration, duration >= 0 else { return (false, "Press requires a nonnegative duration.") }
                element.press(forDuration: duration)
                return (true, "Element pressed.")
            case .failure(.message(let message)): return (false, message)
            }
        case .adjust:
            switch requireHittableTarget(for: command) {
            case .success(let element):
                guard let position = command.normalizedX, (0...1).contains(position) else { return (false, "Adjust requires normalizedX between 0 and 1.") }
                element.adjust(toNormalizedSliderPosition: position)
                return (true, "Element adjusted through Accessibility.")
            case .failure(.message(let message)): return (false, message)
            }
        case .typeText, .replaceText:
            guard let text = command.text else { return (false, "typeText requires text.") }
            switch requireHittableTarget(for: command, textInput: true) {
            case .success(let element):
                element.tap()
                if command.action == .replaceText { element.typeKey(XCUIKeyboardKey(rawValue: "a"), modifierFlags: .command) }
                element.typeText(text)
                return (true, command.action == .replaceText ? "Text replaced." : "Text entered.")
            case .failure(.message(let message)): return (false, message)
            }
        case .swipeUp, .swipeDown, .swipeLeft, .swipeRight:
            guard command.identifier != nil else {
                return (false, "A swipe requires --identifier or --label: swiping the application element kills the session on visionOS.")
            }
            guard let surface = element(for: command) else { return (false, "No current element matches the requested identifier and index.") }
            guard hittability(of: surface) else { return (false, "The requested swipe surface is not currently hittable.") }
            switch command.action {
            case .swipeUp: surface.swipeUp()
            case .swipeDown: surface.swipeDown()
            case .swipeLeft: surface.swipeLeft()
            case .swipeRight: surface.swipeRight()
            default: break
            }
            return (true, "Swipe performed.")
        case .coordinateTap:
            guard let x = command.normalizedX, let y = command.normalizedY, (0...1).contains(x), (0...1).contains(y) else {
                return (false, "coordinateTap requires normalizedX and normalizedY between 0 and 1.")
            }
            let surface: XCUIElement
            if command.identifier == nil {
                surface = app
            } else if let element = element(for: command) {
                surface = element
            } else {
                return (false, "No current coordinate surface matches the requested identifier and index.")
            }
            surface.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
            return (true, "Normalized coordinate tapped in the requested UI surface.")
        case .relaunch:
            app.terminate(); app.launch()
            return (true, "Target app relaunched through the resident XCTest session.")
        case .terminate:
            app.terminate()
            return (true, "Target app terminated; the interactive runner remains active.")
        case .stop:
            return (true, "Interactive UI session stopped cleanly.")
        }
    }

    private func executeTapSequence(_ command: InteractiveDeviceUICommand) -> (
        success: Bool, message: String, alsoInspected: [InteractiveDeviceUIInspectedElement],
        assertAbsentObservations: [InteractiveDeviceUIInspectedElement], routeElements: [InteractiveDeviceUIElementObservation]
    ) {
        guard let identifiers = command.identifiers, !identifiers.isEmpty else {
            return (false, "tapSequence requires identifiers.", [], [], [])
        }
        var alsoInspected: [InteractiveDeviceUIInspectedElement] = []
        var observations: [InteractiveDeviceUIInspectedElement] = []
        var routeElements: [InteractiveDeviceUIElementObservation] = []

        func tapStep(_ element: XCUIElement, description: String, afterStep: String, alwaysObserve: Bool = false) -> String? {
            guard element.waitForExistence(timeout: 3) else { return "tapSequence stopped at \(description): no matching element appeared." }
            guard hittability(of: element) else { return "tapSequence stopped at \(description): the element is not hittable." }
            if alwaysObserve || command.includeHierarchy == true, let obs = matchedElementObservation(for: element) { routeElements.append(obs) }
            element.tap()
            alsoInspected.append(contentsOf: inspectIdentifiers(command.alsoInspect, afterStep: afterStep))
            observations.append(contentsOf: inspectIdentifiers(command.assertAbsent, afterStep: afterStep))
            return nil
        }

        if let label = command.label, !label.isEmpty {
            let el = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).element(boundBy: 0)
            if let error = tapStep(el, description: "label \(label)", afterStep: "label:\(label)") {
                return (false, error, alsoInspected, observations, routeElements)
            }
        }
        for (position, identifier) in identifiers.enumerated() {
            let el = app.descendants(matching: .any).matching(identifier: identifier).element(boundBy: 0)
            if let error = tapStep(el, description: "[\(position)] \(identifier)", afterStep: identifier) {
                return (false, error, alsoInspected, observations, routeElements)
            }
        }
        if let trailingLabel = command.trailingLabel, !trailingLabel.isEmpty {
            let el = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", trailingLabel)).element(boundBy: 0)
            if let error = tapStep(el, description: "trailing label \(trailingLabel)", afterStep: "label:\(trailingLabel)", alwaysObserve: true) {
                return (false, error, alsoInspected, observations, routeElements)
            }
            return (true, "Tapped \(identifiers.count) elements in sequence, then label \(trailingLabel).", alsoInspected, observations, routeElements)
        }
        return (true, "Tapped \(identifiers.count) elements in sequence.", alsoInspected, observations, routeElements)
    }

    private func inspectIdentifiers(_ identifiers: [String]?, afterStep: String) -> [InteractiveDeviceUIInspectedElement] {
        (identifiers ?? []).map { identifier in
            let element = app.descendants(matching: .any).matching(identifier: identifier).element(boundBy: 0)
            let exists = element.exists
            return InteractiveDeviceUIInspectedElement(
                afterStep: afterStep, identifier: identifier, exists: exists,
                isEnabled: exists && element.isEnabled, isHittable: exists && hittability(of: element),
                label: exists ? element.label : ""
            )
        }
    }

    private func element(withIdentifier identifier: String) -> XCUIElement? {
        let element = app.descendants(matching: .any).matching(identifier: identifier).element(boundBy: 0)
        return element.exists ? element : nil
    }

    private func element(for command: InteractiveDeviceUICommand) -> XCUIElement? {
        let descendants = app.descendants(matching: .any)
        let index = command.index ?? 0
        if let identifier = command.identifier, !identifier.isEmpty {
            var matches = descendants.matching(identifier: identifier)
            if let wait = command.waitMilliseconds, wait > 0 {
                _ = matches.element(boundBy: index).waitForExistence(timeout: Double(wait) / 1_000)
            }
            if matches.count == 0, let prefix = command.identifierPrefix, !prefix.isEmpty {
                matches = descendants.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
            }
            let element = matches.element(boundBy: index)
            return element.exists ? element : nil
        }
        if let label = command.label, !label.isEmpty {
            for format in ["label == %@", "placeholderValue == %@"] {
                let candidate = descendants.matching(NSPredicate(format: format, label)).element(boundBy: index)
                if candidate.exists { return candidate }
            }
            if let prefix = command.labelPrefix, !prefix.isEmpty {
                let candidate = descendants.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).element(boundBy: index)
                if candidate.exists { return candidate }
            }
        }
        return nil
    }

    private func textInputElement(for command: InteractiveDeviceUICommand) -> XCUIElement? {
        let index = command.index ?? 0
        var queries: [XCUIElementQuery] = []
        if let identifier = command.identifier, !identifier.isEmpty {
            queries += [app.textFields.matching(identifier: identifier), app.secureTextFields.matching(identifier: identifier)]
        }
        if let label = command.label, !label.isEmpty {
            for format in ["label == %@", "placeholderValue == %@"] {
                let predicate = NSPredicate(format: format, label)
                queries += [app.textFields.matching(predicate), app.secureTextFields.matching(predicate)]
            }
        }
        for query in queries {
            let element = query.element(boundBy: index)
            if element.exists { return element }
        }
        if queries.isEmpty {
            for query in [app.textFields, app.secureTextFields] {
                let element = query.element(boundBy: index)
                if element.exists { return element }
            }
        }
        return nil
    }

    private func capturedScreenPNG(identifier: String? = nil) -> Data {
        if let identifier, !identifier.isEmpty, let element = element(withIdentifier: identifier) {
            return element.screenshot().pngRepresentation
        }
#if targetEnvironment(simulator)
        return app.screenshot().pngRepresentation
#else
        let screen = XCUIScreen.main.screenshot()
        return (screen.image.size.width > 1 && screen.image.size.height > 1) ? screen.pngRepresentation : app.screenshot().pngRepresentation
#endif
    }

    private func makeResponse(
        responseFor command: InteractiveDeviceUICommand, success: Bool, message: String,
        matchedElement: InteractiveDeviceUIElementObservation?, elementAfterAction: InteractiveDeviceUIElementObservation? = nil,
        alsoInspected: [InteractiveDeviceUIInspectedElement] = [], assertAbsentObservations: [InteractiveDeviceUIInspectedElement] = [],
        routeElements: [InteractiveDeviceUIElementObservation] = []
    ) throws -> InteractiveDeviceUIResponse {
        let attachmentRelativePaths = burstAttachmentRelativePaths
        burstAttachmentRelativePaths = []
        let screenshotName: String?
        if command.includeScreenshot == false {
            screenshotName = nil
        } else {
            let name = "\(command.id).png"
            try capturedScreenPNG(identifier: command.screenshotIdentifier).write(to: responsesURL.appending(path: name), options: .atomic)
            screenshotName = "responses/\(name)"
        }
        return InteractiveDeviceUIResponse(
            id: command.id, sessionID: sessionID, success: success, message: message, appState: appStateDescription,
            hierarchy: command.includeHierarchy == false ? "" : app.debugDescription,
            matchedElement: matchedElement, elementAfterAction: elementAfterAction,
            screenshotRelativePath: screenshotName, alsoInspected: alsoInspected,
            assertAbsentObservations: assertAbsentObservations, routeElements: routeElements,
            attachmentRelativePaths: attachmentRelativePaths
        )
    }

    private func publish(
        responseFor command: InteractiveDeviceUICommand, success: Bool, message: String,
        matchedElement: InteractiveDeviceUIElementObservation?, elementAfterAction: InteractiveDeviceUIElementObservation? = nil,
        alsoInspected: [InteractiveDeviceUIInspectedElement] = [], assertAbsentObservations: [InteractiveDeviceUIInspectedElement] = [],
        routeElements: [InteractiveDeviceUIElementObservation] = []
    ) throws {
        let response = try makeResponse(
            responseFor: command, success: success, message: message,
            matchedElement: matchedElement, elementAfterAction: elementAfterAction,
            alsoInspected: alsoInspected, assertAbsentObservations: assertAbsentObservations,
            routeElements: routeElements
        )
        try writeJSON(response, to: responsesURL.appending(path: "\(command.id).json"))
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName((Self.responseNotificationPrefix + command.id) as CFString),
            nil, nil, true
        )
    }

    private var appStateDescription: String {
        switch app.state {
        case .unknown: "unknown"
        case .notRunning: "notRunning"
        case .runningBackgroundSuspended: "runningBackgroundSuspended"
        case .runningBackground: "runningBackground"
        case .runningForeground: "runningForeground"
        @unknown default: "futureState"
        }
    }

    private func matchedElementObservation(for command: InteractiveDeviceUICommand) -> InteractiveDeviceUIElementObservation? {
        element(for: command).flatMap(matchedElementObservation(for:))
    }

    private func fullValue(of element: XCUIElement, snapshot: XCUIElementSnapshot) -> String? {
        guard let value = snapshot.value.map({ String(describing: $0) }) else { return nil }
        guard value.count >= Self.snapshotValueLimit, element.exists else { return value }
        return element.value.map { String(describing: $0) }
    }

    private func activationPointIsReachable(_ element: XCUIElement) -> Bool {
        let frame = element.frame
        guard frame.width > 0, frame.height > 0 else { return false }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        if let mainWindow = mainWindowFrame() { return mainWindow.contains(point) }
        return app.windows.allElementsBoundByIndex.contains { $0.frame.contains(point) }
    }

    private func scrollIntoView(_ element: XCUIElement) -> XCUIElement? {
        if activationPointIsReachable(element) { return nil }
        let deadline = Date().addingTimeInterval(2)
        for _ in 0..<2 where Date() < deadline {
            app.scrollViews.firstMatch.swipeUp()
            if activationPointIsReachable(element) { return element }
        }
        return element
    }

    private func hittability(of element: XCUIElement) -> Bool {
        if element.isHittable { return true }
        guard let frame = (try? element.snapshot())?.frame else { return false }
        return hittability(of: element, frame: frame)
    }

    private func mainWindowFrame() -> CGRect? {
        if let cached = mainWindowFrameCache { return cached }
        let firstWindow = app.windows.firstMatch
        if firstWindow.exists {
            let windowFrame = firstWindow.frame
            if windowFrame.width > 0, windowFrame.height > 0 {
                mainWindowFrameCache = .some(windowFrame)
                return windowFrame
            }
        }
        var frame: CGRect?
        if let regex = Self.mainWindowFrameRegex {
            let desc = app.debugDescription
            if let match = regex.firstMatch(in: desc, range: NSRange(desc.startIndex..., in: desc)) {
                let values = (1...4).compactMap { Range(match.range(at: $0), in: desc).flatMap { Double(desc[$0]) }.map { CGFloat($0) } }
                if values.count == 4 { frame = CGRect(x: values[0], y: values[1], width: values[2], height: values[3]) }
            }
        }
        mainWindowFrameCache = .some(frame)
        return frame
    }

    private func hittability(of element: XCUIElement, frame: CGRect) -> Bool {
        guard frame.width > 0, frame.height > 0 else { return false }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        if let mainWindow = mainWindowFrame() {
            guard mainWindow.contains(point) else { return false }
        } else {
            guard app.windows.allElementsBoundByIndex.contains(where: { $0.frame.contains(point) }) else { return false }
        }
        var queryFailed = false
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        options.issueMatcher = { issue in
            guard issue.compactDescription.contains("Failed to determine hittability") else { return false }
            queryFailed = true
            return true
        }
        let hittable = XCTExpectFailure("hittability query for an element outside the reachable region", options: options) { element.isHittable }
        return hittable && !queryFailed
    }

    private func matchedElementObservation(for element: XCUIElement) -> InteractiveDeviceUIElementObservation? {
        guard let snapshot = try? element.snapshot() else { return nil }
        let frame = snapshot.frame
        return InteractiveDeviceUIElementObservation(
            identifier: snapshot.identifier, label: snapshot.label, value: fullValue(of: element, snapshot: snapshot),
            elementType: String(describing: snapshot.elementType), isEnabled: snapshot.isEnabled,
            isHittable: hittability(of: element, frame: frame), isSelected: snapshot.isSelected,
            frame: .init(x: Double(frame.origin.x), y: Double(frame.origin.y), width: Double(frame.size.width), height: Double(frame.size.height))
        )
    }

    private func writeJSON<Value: Encodable>(_ value: Value, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}

private struct InteractiveDeviceUIReadyState: Codable {
    let sessionID: String
    let commandPollMillis: Int?
    let commandNotification: String
    let responseNotificationPrefix: String
    let appState: String
    let tcpPort: Int?
}

private struct InteractiveDeviceUICommand: Codable {
    enum Action: String, Codable {
        case snapshot, tap, tapSequence, tapFirstMatch, tapAnyOf, tapEach, doubleTap, press, adjust
        case typeText, replaceText, swipeUp, swipeDown, swipeLeft, swipeRight, coordinateTap
        case activate, relaunch, terminate, stop, screenshotBurst
    }

    let id: String
    let sessionID: String
    let action: Action
    let identifier: String?
    let identifiers: [String]?
    let identifierPrefix: String?
    let assertAbsent: [String]?
    let alsoInspect: [String]?
    let label: String?
    let labelPrefix: String?
    let trailingLabel: String?
    let index: Int?
    let text: String?
    let duration: TimeInterval?
    let normalizedX: Double?
    let normalizedY: Double?
    let includeScreenshot: Bool?
    let includeHierarchy: Bool?
    let waitMilliseconds: Int?
    let screenshotIdentifier: String?
    let count: Int?
    let intervalMilliseconds: Int?
}

private struct InteractiveDeviceUIResponse: Codable {
    let id: String
    let sessionID: String
    let success: Bool
    let message: String
    let appState: String
    let hierarchy: String
    let matchedElement: InteractiveDeviceUIElementObservation?
    let elementAfterAction: InteractiveDeviceUIElementObservation?
    let screenshotRelativePath: String?
    let alsoInspected: [InteractiveDeviceUIInspectedElement]
    let assertAbsentObservations: [InteractiveDeviceUIInspectedElement]
    let routeElements: [InteractiveDeviceUIElementObservation]
    let attachmentRelativePaths: [String]
}

private struct InteractiveDeviceUIInspectedElement: Codable {
    let afterStep: String
    let identifier: String
    let exists: Bool
    let isEnabled: Bool
    let isHittable: Bool
    let label: String
}

private struct InteractiveDeviceUIElementObservation: Codable {
    struct Frame: Codable { let x, y, width, height: Double }
    let identifier: String
    let label: String
    let value: String?
    let elementType: String
    let isEnabled: Bool
    let isHittable: Bool
    let isSelected: Bool
    let frame: Frame
}

@MainActor
private final class InteractiveDeviceUICommandSignal {
    private let notificationName: String
    private var continuation: CheckedContinuation<Bool, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var signalIsPending = false

    init(notificationName: String) {
        self.notificationName = notificationName
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let signal = Unmanaged<InteractiveDeviceUICommandSignal>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in signal.receive() }
            },
            notificationName as CFString, nil, .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(notificationName as CFString), nil
        )
    }

    func wait(within maximumIdleInterval: TimeInterval) async -> Bool {
        if signalIsPending { signalIsPending = false; return true }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            deadlineTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(maximumIdleInterval))
                guard !Task.isCancelled else { return }
                finish(commandArrived: false)
            }
        }
    }

    func receive() {
        if continuation != nil { finish(commandArrived: true) } else { signalIsPending = true }
    }

    private func finish(commandArrived: Bool) {
        deadlineTask?.cancel()
        deadlineTask = nil
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: commandArrived)
    }
}

private nonisolated final class InteractiveDeviceUITCPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.enchron.interactive-device-ui.tcp")
    private let handler: @Sendable (Data) async -> Data
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var startupContinuation: CheckedContinuation<Int?, Never>?

    init(handler: @escaping @Sendable (Data) async -> Data) {
        self.handler = handler
    }

    func start() async -> Int? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.startupContinuation = continuation
                self.startOnQueue()
                self.queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                    self?.resolveStartup(nil)
                }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.resolveStartup(nil)
            self.listener?.cancel()
            self.listener = nil
            for connection in self.connections.values {
                connection.cancel()
            }
            self.connections.removeAll()
        }
    }

    private func resolveStartup(_ port: Int?) {
        guard let continuation = startupContinuation else { return }
        startupContinuation = nil
        continuation.resume(returning: port)
    }

    private func startOnQueue() {
        guard listener == nil else {
            resolveStartup(listener?.port.map { Int($0.rawValue) })
            return
        }
        let parameters = NWParameters.tcp
        if let tcpOptions = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
        }
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let created = try? NWListener(using: parameters, on: .any) else {
            resolveStartup(nil)
            return
        }
        created.stateUpdateHandler = { [weak self, weak created] state in
            guard let self, let created else { return }
            self.handleListenerState(state, listener: created)
        }
        created.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener = created
        created.start(queue: queue)
    }

    private func handleListenerState(_ state: NWListener.State, listener: NWListener) {
        guard self.listener === listener else { return }
        switch state {
        case .ready:
            resolveStartup(listener.port.map { Int($0.rawValue) })
        case .failed, .cancelled:
            self.listener = nil
            resolveStartup(nil)
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.connections.removeValue(forKey: ObjectIdentifier(connection))
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveLoop(connection: connection, buffer: Data())
    }

    private func receiveLoop(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var pending = buffer
            if let data, data.isEmpty == false {
                pending.append(data)
            }
            var lines: [Data] = []
            while let newlineIndex = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[..<newlineIndex])
                pending.removeSubrange(...newlineIndex)
                if line.isEmpty == false {
                    lines.append(line)
                }
            }
            if lines.isEmpty == false {
                let remaining = pending
                let shouldClose = isComplete || error != nil
                Task { [weak self] in
                    guard let self else { return }
                    for line in lines {
                        var reply = await self.handler(line)
                        reply.append(0x0A)
                        let sent = await self.send(reply, on: connection)
                        if sent == false {
                            self.queue.async { self.close(connection) }
                            return
                        }
                    }
                    self.queue.async {
                        if shouldClose {
                            self.close(connection)
                        } else {
                            self.receiveLoop(connection: connection, buffer: remaining)
                        }
                    }
                }
                return
            }
            if isComplete || error != nil {
                self.close(connection)
                return
            }
            self.receiveLoop(connection: connection, buffer: pending)
        }
    }

    private func send(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }
}
