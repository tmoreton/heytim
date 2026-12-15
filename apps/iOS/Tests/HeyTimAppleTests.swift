import XCTest
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
  import UIKit
#elseif os(macOS)
  import AppKit
  import ApplicationServices
#endif

@testable import HeyTimApple

private final class InMemoryAuthTokenStore: AuthTokenStore {
  private var value: TokenSet?

  func save(_ value: TokenSet) throws { self.value = value }
  func load() -> TokenSet? { value }
  func delete() { value = nil }
}

#if os(macOS)
  private struct MacProcessFixture {
    let executableURL = URL(fileURLWithPath: "/Applications/Fixture.app/Contents/MacOS/Fixture")
    let identifier = "ai.heytim.process-fixture"

    func process(
      pid: pid_t = 48568, uid: uid_t = 501, realUID: uid_t = 501,
      executableURL: URL? = nil, start: UInt64 = 100
    ) -> MacApplicationProcess.ProcessMetadata {
      MacApplicationProcess.ProcessMetadata(
        pid: pid, uid: uid, realUID: realUID, executableURL: executableURL ?? self.executableURL,
        startSeconds: start, startMicroseconds: 25)
    }

    func resolve(
      reportedPID: pid_t = -1, processes: [MacApplicationProcess.ProcessMetadata],
      identity: MacApplicationProcess.Identity? = nil,
      metadata: ((pid_t) -> MacApplicationProcess.ProcessMetadata?)? = nil
    ) -> pid_t? {
      MacApplicationProcess.resolve(
        identity ?? .init(reportedPID: reportedPID, bundleIdentifier: identifier,
          executableURL: executableURL),
        bundleIdentifier: identifier, bundleExecutableURL: executableURL, currentUID: 501,
        listPIDs: { processes.map(\.pid) },
        metadata: metadata ?? { pid in processes.first { $0.pid == pid } })
    }
  }

  @MainActor private struct DesktopAXFixture {
    // Creating opaque references does not query these processes. All reads below are injected.
    let application = AXUIElementCreateApplication(91001)
    let window = AXUIElementCreateApplication(91002)
    let text = AXUIElementCreateApplication(91003)
    let group = AXUIElementCreateApplication(91004)
    var attributes: [String: (AXError, CFTypeRef?)] = [:]
    var actionError = AXError.success

    init() {
      attributes = [
        "application.AXFocusedWindow": (.success, window),
        "window.AXRole": (.success, kAXWindowRole as CFString),
        "window.AXTitle": (.success, "Test document" as CFString),
        "window.AXChildren": (.success, [] as [AXUIElement] as CFArray),
      ]
    }

    var reader: DesktopAXReader {
      DesktopAXReader(
        copyAttribute: { element, name in
          let scope = CFEqual(element, application) ? "application"
            : CFEqual(element, window) ? "window" : CFEqual(element, group) ? "group" : "text"
          return attributes["\(scope).\(name)"] ?? (.attributeUnsupported, nil)
        },
        copyActions: { _ in (actionError, [] as [String] as CFArray) },
        isSettable: { element, name in
          (.success, CFEqual(element, text) && name == kAXValueAttribute as String)
        })
    }

    func capture(reader: DesktopAXReader? = nil) throws
      -> (snapshot: DesktopSnapshot, elements: [String: AXUIElement])
    {
      try DesktopControlCoordinator.readAccessibility(
        application: DesktopApplication(id: 91001, name: "Fixture", bundleIdentifier: nil),
        root: application, reader: reader ?? self.reader)
    }
  }
#endif

@MainActor final class HeyTimAppleTests: XCTestCase {
  override func tearDown() {
    MockURLProtocol.handler = nil
    ConcurrentMockURLProtocol.handler = nil
    super.tearDown()
  }

  func testPlaidProviderLogoIsBundled() {
    #if os(iOS)
      XCTAssertNotNil(UIImage(named: "Provider-plaid"))
    #elseif os(macOS)
      XCTAssertNotNil(NSImage(named: "Provider-plaid"))
    #endif
  }

  #if os(macOS)
    func testMacProcessResolverFindsUniqueLiveProcessWhenAppKitPIDIsUnavailable() {
      let fixture = MacProcessFixture()
      let other = fixture.process(pid: 100, executableURL: URL(fileURLWithPath: "/usr/bin/other"))
      for reported in [pid_t(-1), pid_t(0)] {
        XCTAssertEqual(fixture.resolve(reportedPID: reported,
          processes: [other, fixture.process()]), 48568)
      }
    }

    func testMacProcessResolverRejectsMissingOrAmbiguousProcesses() {
      let fixture = MacProcessFixture()
      XCTAssertNil(fixture.resolve(processes: []))
      XCTAssertNil(fixture.resolve(processes: [fixture.process(), fixture.process(pid: 48569)]))
    }

    func testMacProcessResolverRequiresCurrentRealAndEffectiveUser() {
      let fixture = MacProcessFixture()
      for process in [fixture.process(uid: 502), fixture.process(realUID: 502)] {
        XCTAssertNil(fixture.resolve(processes: [process]))
        XCTAssertNil(fixture.resolve(reportedPID: process.pid, processes: [process]))
      }
    }

    func testMacProcessResolverRejectsSameNameAtAnotherExecutablePath() {
      let fixture = MacProcessFixture()
      let other = fixture.process(executableURL:
        URL(fileURLWithPath: "/Applications/Other.app/Contents/MacOS/Fixture"))
      XCTAssertNil(fixture.resolve(processes: [other]))
    }

    func testMacProcessResolverValidatesPositivePIDWithoutFallback() {
      let fixture = MacProcessFixture()
      XCTAssertEqual(fixture.resolve(reportedPID: 48568, processes: [fixture.process()]), 48568)
      XCTAssertNil(fixture.resolve(reportedPID: 100, processes: [fixture.process()]))
      let mismatch = fixture.process(pid: 100, executableURL: URL(fileURLWithPath: "/usr/bin/other"))
      XCTAssertNil(fixture.resolve(reportedPID: 100, processes: [mismatch, fixture.process()]))
    }

    func testMacProcessResolverRejectsExitReuseAndIdentityChangesBeforeReturn() {
      let fixture = MacProcessFixture()
      let changes: [MacApplicationProcess.ProcessMetadata?] = [
        nil, fixture.process(start: 101), fixture.process(uid: 502),
        fixture.process(executableURL: URL(fileURLWithPath: "/usr/bin/other")),
      ]
      for reportedPID in [pid_t(-1), pid_t(48568)] {
        for changed in changes {
          var reads = 0
          XCTAssertNil(fixture.resolve(reportedPID: reportedPID, processes: [fixture.process()],
            metadata: { _ in
              reads += 1
              return reads == 1 ? fixture.process() : changed
            }))
          XCTAssertEqual(reads, 2)
        }
      }
    }

    func testMacProcessResolverRequiresBundleIdentifierAndExecutableAgreement() {
      let fixture = MacProcessFixture()
      for identity in [
        MacApplicationProcess.Identity(reportedPID: -1, bundleIdentifier: "other.bundle",
          executableURL: fixture.executableURL),
        .init(reportedPID: -1, bundleIdentifier: fixture.identifier,
          executableURL: URL(fileURLWithPath: "/usr/bin/other")),
        .init(reportedPID: -1, bundleIdentifier: fixture.identifier,
          executableURL: URL(string: "https://example.com/Fixture")!),
      ] {
        XCTAssertNil(fixture.resolve(processes: [fixture.process()], identity: identity))
      }
    }

    func testMacProcessResolverRejectsUnreadableOrExcessiveEnumeration() {
      let fixture = MacProcessFixture()
      XCTAssertNil(fixture.resolve(processes: [fixture.process(), fixture.process(pid: 100)],
        metadata: { pid in pid == 48568 ? fixture.process() : nil }))
      var reads = 0
      XCTAssertNil(MacApplicationProcess.resolve(
        .init(reportedPID: -1, bundleIdentifier: fixture.identifier, executableURL: fixture.executableURL),
        bundleIdentifier: fixture.identifier, bundleExecutableURL: fixture.executableURL, currentUID: 501,
        listPIDs: { Array(repeating: 48568, count: MacApplicationProcess.maximumProcessCount + 1) },
        metadata: { _ in reads += 1; return fixture.process() }))
      XCTAssertEqual(reads, 0)
    }

    func testMacProcessResolverMatchesCanonicalExecutableURLs() {
      let fixture = MacProcessFixture()
      let alias = URL(fileURLWithPath: "/Applications/Fixture.app/Contents/MacOS/../MacOS/Fixture")
      XCTAssertEqual(fixture.resolve(processes: [fixture.process(executableURL: alias)]), 48568)
    }

    func testDesktopFailedCaptureClearsItsPreviousSnapshot() throws {
      let coordinator = DesktopControlCoordinator(startMonitoring: false)
      coordinator.snapshot = try DesktopAXFixture().capture().snapshot
      XCTAssertNotNil(coordinator.snapshot)
      // No eligible app is registered; this must fail without querying any live app.
      coordinator.capture()
      XCTAssertNil(coordinator.snapshot)
      XCTAssertNotNil(coordinator.message)
    }

    func testDesktopCaptureReportsInaccessibleApplicationInsteadOfEmptySuccess() {
      let fixture = DesktopAXFixture()
      var reader = fixture.reader
      reader.copyAttribute = { _, _ in (.apiDisabled, nil) }
      XCTAssertThrowsError(try DesktopControlCoordinator.readAccessibility(
        application: DesktopApplication(id: 91001, name: "Fixture", bundleIdentifier: nil),
        root: fixture.application, reader: reader)) { error in
        XCTAssertTrue(error.localizedDescription.contains("AXFocusedWindow"))
        XCTAssertTrue(error.localizedDescription.contains(String(AXError.apiDisabled.rawValue)))
      }
    }

    func testDesktopCaptureRequiresAWindowAndSupportsMainWindowFallback() throws {
      var fixture = DesktopAXFixture()
      fixture.attributes["application.AXFocusedWindow"] = (.success, fixture.application)
      fixture.attributes["application.AXRole"] = (.success, kAXApplicationRole as CFString)
      XCTAssertThrowsError(try fixture.capture())
      fixture.attributes["application.AXMainWindow"] = (.success, fixture.window)
      XCTAssertEqual(try fixture.capture().snapshot.windowTitle, "Test document")
    }

    func testDesktopCaptureSupportsWindowsFallbackAndLegitimateEmptyUntitledWindow() throws {
      var fixture = DesktopAXFixture()
      fixture.attributes["application.AXFocusedWindow"] = (.noValue, nil)
      fixture.attributes["application.AXWindows"] = (.success, [fixture.window] as CFArray)
      fixture.attributes["window.AXTitle"] = (.noValue, nil)
      let captured = try fixture.capture()
      XCTAssertEqual(captured.snapshot.windowTitle, "Untitled window")
      XCTAssertTrue(captured.snapshot.controls.isEmpty)
      XCTAssertTrue(captured.elements.isEmpty)
    }

    func testDesktopCaptureReadsEditableTextAreaWithoutOCR() throws {
      var fixture = DesktopAXFixture()
      fixture.attributes["window.AXChildren"] = (.success, [fixture.text] as CFArray)
      fixture.attributes["text.AXRole"] = (.success, kAXTextAreaRole as CFString)
      fixture.attributes["text.AXDescription"] = (.success, "First Text View" as CFString)
      fixture.attributes["text.AXValue"] = (.success, "READY seed" as CFString)
      let captured = try fixture.capture()
      let control = try XCTUnwrap(captured.snapshot.controls.first)
      XCTAssertEqual(control.label, "First Text View")
      XCTAssertTrue(control.editable)
      XCTAssertEqual(control.value, "READY seed")
      XCTAssertEqual(control.source, "accessibility")
      XCTAssertTrue(CFEqual(captured.elements[control.id], fixture.text))
    }

    func testDesktopCaptureDoesNotReadCosmeticLabelsOnStructuralParents() throws {
      var fixture = DesktopAXFixture()
      fixture.attributes["window.AXChildren"] = (.success, [fixture.group] as CFArray)
      fixture.attributes["group.AXRole"] = (.success, kAXGroupRole as CFString)
      fixture.attributes["group.AXDescription"] = (.failure, nil)
      fixture.attributes["group.AXChildren"] = (.success, [fixture.text] as CFArray)
      fixture.attributes["text.AXRole"] = (.success, kAXTextAreaRole as CFString)
      fixture.attributes["text.AXDescription"] = (.success, "First Text View" as CFString)
      fixture.attributes["text.AXValue"] = (.success, "READY seed" as CFString)
      let captured = try fixture.capture()
      XCTAssertEqual(captured.snapshot.controls.count, 1)
      XCTAssertEqual(captured.snapshot.controls.first?.label, "First Text View")
      XCTAssertEqual(captured.snapshot.controls.first?.value, "READY seed")
    }

    func testDesktopCaptureKeepsReadableEditableTextWhenCosmeticLabelsFail() throws {
      var fixture = DesktopAXFixture()
      fixture.attributes["window.AXChildren"] = (.success, [fixture.text] as CFArray)
      fixture.attributes["text.AXRole"] = (.success, kAXTextAreaRole as CFString)
      for name in ["AXTitle", "AXDescription", "AXHelp"] {
        fixture.attributes["text.\(name)"] = (.failure, nil)
      }
      fixture.attributes["text.AXValue"] = (.success, "READY seed" as CFString)
      var reader = fixture.reader
      reader.copyActions = { element in
        (.success, (CFEqual(element, fixture.text) ? [kAXPressAction as String] : []) as CFArray)
      }
      let captured = try fixture.capture(reader: reader)
      let control = try XCTUnwrap(captured.snapshot.controls.first)
      XCTAssertEqual(control.label, "Text Area")
      XCTAssertEqual(control.value, "READY seed")
      XCTAssertTrue(control.editable)
      XCTAssertTrue(control.supportedActions.isEmpty)
      XCTAssertTrue(CFEqual(captured.elements[control.id], fixture.text))
    }

    func testDesktopCaptureWithholdsUnlabeledOrPartlyUnreadableButtonsAndStillTraversesChildren() throws {
      for titleError in [AXError.failure, .attributeUnsupported] {
        var fixture = DesktopAXFixture()
        fixture.attributes["window.AXChildren"] = (.success, [fixture.group] as CFArray)
        fixture.attributes["group.AXRole"] = (.success, kAXButtonRole as CFString)
        fixture.attributes["group.AXTitle"] = (titleError, nil)
        if titleError == .failure {
          fixture.attributes["group.AXDescription"] = (.success, "Continue" as CFString)
        }
        fixture.attributes["group.AXChildren"] = (.success, [fixture.text] as CFArray)
        fixture.attributes["text.AXRole"] = (.success, kAXTextAreaRole as CFString)
        fixture.attributes["text.AXValue"] = (.success, "READY seed" as CFString)
        var reader = fixture.reader
        reader.copyActions = { element in
          (.success, (CFEqual(element, fixture.group) ? [kAXPressAction as String] : []) as CFArray)
        }
        let captured = try fixture.capture(reader: reader)
        XCTAssertEqual(captured.snapshot.controls.count, 1)
        XCTAssertEqual(captured.snapshot.controls.first?.role, kAXTextAreaRole as String)
        XCTAssertEqual(captured.snapshot.controls.first?.value, "READY seed")
        XCTAssertFalse(captured.elements.values.contains { CFEqual($0, fixture.group) })
      }
    }

    func testDesktopCaptureOptionalLabelsPreserveLivenessPermissionAndTypeFailures() {
      for code in [AXError.cannotComplete, .apiDisabled, .invalidUIElement, .illegalArgument, .notImplemented] {
        var fixture = DesktopAXFixture()
        fixture.attributes["window.AXChildren"] = (.success, [fixture.text] as CFArray)
        fixture.attributes["text.AXRole"] = (.success, kAXTextAreaRole as CFString)
        fixture.attributes["text.AXDescription"] = (code, nil)
        XCTAssertThrowsError(try fixture.capture()) { error in
          XCTAssertTrue(error.localizedDescription.contains("AXDescription"))
          XCTAssertTrue(error.localizedDescription.contains(String(code.rawValue)))
        }
      }
      var fixture = DesktopAXFixture()
      fixture.attributes["window.AXChildren"] = (.success, [fixture.text] as CFArray)
      fixture.attributes["text.AXRole"] = (.success, kAXTextAreaRole as CFString)
      fixture.attributes["text.AXDescription"] = (.success, [] as CFArray)
      XCTAssertThrowsError(try fixture.capture()) { error in
        XCTAssertTrue(error.localizedDescription.contains("unexpected value for AXDescription"))
      }
    }

    func testDesktopCapturePreservesKnownAbsentScrollLabelsButWithholdsUnreadableScroll() throws {
      for code in [AXError.noValue, .attributeUnsupported, .failure] {
        var fixture = DesktopAXFixture()
        fixture.attributes["window.AXChildren"] = (.success, [fixture.group] as CFArray)
        fixture.attributes["group.AXRole"] = (.success, "AXScrollArea" as CFString)
        fixture.attributes["group.AXDescription"] = (code, nil)
        let controls = try fixture.capture().snapshot.controls
        if code == .failure {
          XCTAssertTrue(controls.isEmpty)
        } else {
          XCTAssertEqual(controls.count, 1)
          XCTAssertEqual(controls.first?.label, "Scroll Area")
          XCTAssertEqual(controls.first?.supportedActions, ["scroll"])
        }
      }
    }

    func testDesktopCaptureStillRejectsGenericFailureForRequiredAndSafetyAttributes() {
      for name in ["AXTitle", "AXRole", "AXChildren", "AXVisible"] {
        var fixture = DesktopAXFixture()
        fixture.attributes["window.\(name)"] = (.failure, nil)
        XCTAssertThrowsError(try fixture.capture()) { error in
          XCTAssertTrue(error.localizedDescription.contains(name))
          XCTAssertTrue(error.localizedDescription.contains(String(AXError.failure.rawValue)))
        }
      }
      for name in ["AXEnabled", "AXValue"] {
        var fixture = DesktopAXFixture()
        fixture.attributes["window.AXChildren"] = (.success, [fixture.text] as CFArray)
        fixture.attributes["text.AXRole"] = (.success, kAXTextAreaRole as CFString)
        fixture.attributes["text.\(name)"] = (.failure, nil)
        XCTAssertThrowsError(try fixture.capture()) { error in
          XCTAssertTrue(error.localizedDescription.contains(name))
        }
      }
      var fixture = DesktopAXFixture()
      fixture.actionError = .failure
      XCTAssertThrowsError(try fixture.capture()) { error in
        XCTAssertTrue(error.localizedDescription.contains("AXActions"))
      }
      fixture.actionError = .success
      fixture.attributes["window.AXChildren"] = (.success, [fixture.text] as CFArray)
      fixture.attributes["text.AXRole"] = (.success, kAXTextAreaRole as CFString)
      var reader = fixture.reader
      reader.isSettable = { _, _ in (.failure, false) }
      XCTAssertThrowsError(try fixture.capture(reader: reader)) { error in
        XCTAssertTrue(error.localizedDescription.contains("AXValue settable"))
      }
    }

    func testDesktopCaptureReportsUnreadableTitleAndChildren() {
      for attribute in ["AXTitle", "AXChildren"] {
        var fixture = DesktopAXFixture()
        fixture.attributes["window.\(attribute)"] = (.cannotComplete, nil)
        XCTAssertThrowsError(try fixture.capture()) { error in
          XCTAssertTrue(error.localizedDescription.contains(attribute))
          XCTAssertTrue(error.localizedDescription.contains(String(AXError.cannotComplete.rawValue)))
        }
      }
    }

    func testDesktopCaptureReportsUnreadableActionsAndMalformedWindowValue() {
      var fixture = DesktopAXFixture()
      fixture.actionError = .cannotComplete
      XCTAssertThrowsError(try fixture.capture()) { error in
        XCTAssertTrue(error.localizedDescription.contains("AXActions"))
      }
      fixture.actionError = .success
      fixture.attributes["application.AXFocusedWindow"] = (.success, "not an AX element" as CFString)
      XCTAssertThrowsError(try fixture.capture()) { error in
        XCTAssertTrue(error.localizedDescription.contains("AXFocusedWindow"))
      }
    }

    func testDesktopUpdateConfigurationRequiresHTTPSAndAResolvedPublicKey() {
      XCTAssertTrue(
        DesktopUpdateConfiguration(info: [
          "SUFeedURL": "https://example.com/appcast.xml",
          "SUPublicEDKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        ]).isConfigured)
      XCTAssertFalse(
        DesktopUpdateConfiguration(info: [
          "SUFeedURL": "http://example.com/appcast.xml",
          "SUPublicEDKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        ]).isConfigured)
      XCTAssertFalse(
        DesktopUpdateConfiguration(info: [
          "SUFeedURL": "https://example.com/appcast.xml",
          "SUPublicEDKey": "$(HEYTIM_SPARKLE_PUBLIC_KEY)",
        ]).isConfigured)
    }

    func testDesktopLocalPolicyBlocksHighImpactControls() {
      for label in [
        "Send", "Delete message", "Delete…", "Buy now", "Allow", "OK", "Save",
        "Reveal password", "Copy secret token",
      ] {
        XCTAssertTrue(DesktopControlCoordinator.isHighImpact(label: label), label)
      }
      for label in ["Open details", "Next tab", "Show calendar", "Pause"] {
        XCTAssertFalse(DesktopControlCoordinator.isHighImpact(label: label), label)
      }
    }

    func testDesktopSemanticActionsAndScrollRemainAllowlisted() {
      XCTAssertEqual(
        DesktopControlCoordinator.accessibilityAction(
          "increment", supportedActions: ["press", "increment"]),
        kAXIncrementAction as String)
      XCTAssertNil(DesktopControlCoordinator.accessibilityAction(
        "show_menu", supportedActions: ["press"]))
      XCTAssertNil(DesktopControlCoordinator.accessibilityAction(
        "delete", supportedActions: ["press"]))

      let pageDown = DesktopControlCoordinator.scrollDeltas(
        direction: "down", amount: "page")
      XCTAssertEqual(pageDown?.vertical, -12)
      XCTAssertEqual(pageDown?.horizontal, 0)
      XCTAssertNil(DesktopControlCoordinator.scrollDeltas(
        direction: "diagonal", amount: "line"))
      XCTAssertNil(DesktopControlCoordinator.scrollDeltas(
        direction: "down", amount: "unbounded"))
    }

    func testDesktopHumanTakeoverPausesOnlyAnActiveExternalActionWindow() {
      let now = Date()
      XCTAssertTrue(DesktopControlCoordinator.shouldPauseForHumanInput(
        isPaused: false, isSynthesizing: false,
        armedUntil: now.addingTimeInterval(10), now: now))
      XCTAssertFalse(DesktopControlCoordinator.shouldPauseForHumanInput(
        isPaused: true, isSynthesizing: false,
        armedUntil: now.addingTimeInterval(10), now: now))
      XCTAssertFalse(DesktopControlCoordinator.shouldPauseForHumanInput(
        isPaused: false, isSynthesizing: true,
        armedUntil: now.addingTimeInterval(10), now: now))
      XCTAssertFalse(DesktopControlCoordinator.shouldPauseForHumanInput(
        isPaused: false, isSynthesizing: false,
        armedUntil: now.addingTimeInterval(-1), now: now))
      XCTAssertFalse(DesktopControlCoordinator.shouldPauseForHumanInput(
        isPaused: false, isSynthesizing: false,
        armedUntil: nil, now: now))
    }

    func testDesktopAutomaticActionsRequireAnExactLowRiskMatch() {
      let calendar = DesktopApplication(id: 1, name: "Calendar", bundleIdentifier: "com.apple.iCal")
      let notes = DesktopApplication(id: 2, name: "Notes", bundleIdentifier: "com.apple.Notes")
      let next = DesktopControlSummary(id: "next", role: "AXButton", label: "Next", blockedByPolicy: false)
      let save = DesktopControlSummary(id: "save", role: "AXButton", label: "Save", blockedByPolicy: true)
      let newNote = DesktopControlSummary(id: "note", role: "AXButton", label: "New Note", blockedByPolicy: false)

      XCTAssertTrue(DesktopControlCoordinator.canAutoExecute(
        intent: "Click Next in Calendar", control: next, application: calendar, noteText: nil))
      XCTAssertFalse(DesktopControlCoordinator.canAutoExecute(
        intent: "Click next month in Calendar", control: next, application: calendar, noteText: nil))
      XCTAssertFalse(DesktopControlCoordinator.canAutoExecute(
        intent: "Click Next in Notes", control: next, application: calendar, noteText: nil))
      XCTAssertFalse(DesktopControlCoordinator.canAutoExecute(
        intent: "Click Save in Calendar", control: save, application: calendar, noteText: nil))
      XCTAssertTrue(DesktopControlCoordinator.canAutoExecute(
        intent: "Add a note saying Hello World", control: newNote,
        application: notes, noteText: "Hello World"))
      XCTAssertFalse(DesktopControlCoordinator.canAutoExecute(
        intent: "Add a note saying Hello World", control: newNote,
        application: notes, noteText: "Different text"))
    }

    func testHomeAssistantRequestsAreNotMistakenForMacUIActions() {
      XCTAssertFalse(DesktopControlCoordinator.shouldOfferDesktopAction(for:
        "Turn on the living room lights"))
      XCTAssertFalse(DesktopControlCoordinator.shouldOfferDesktopAction(for:
        "What lights are currently on?"))
      XCTAssertFalse(DesktopControlCoordinator.shouldOfferDesktopAction(for:
        "Press the bedroom light switch"))
      XCTAssertFalse(DesktopControlCoordinator.shouldOfferDesktopAction(for:
        "What if I press Next in Calendar?"))
      XCTAssertFalse(DesktopControlCoordinator.shouldOfferDesktopAction(for:
        "Do not add a note saying Hello World"))
      XCTAssertTrue(DesktopControlCoordinator.shouldOfferDesktopAction(for:
        "Click Next in Calendar on my Mac"))
      XCTAssertTrue(DesktopControlCoordinator.shouldOfferDesktopAction(for:
        "Add a note to Apple Notes that says hello"))
      XCTAssertTrue(DesktopControlCoordinator.shouldOfferDesktopAction(for:
        "Add a note saying Hello World"))
      XCTAssertEqual(
        DesktopControlCoordinator.visibleControlRequest("Click Next in Calendar on my Mac")?.app,
        "Calendar")
      XCTAssertEqual(
        DesktopControlCoordinator.noteContent(from: "Add a note to Apple Notes that says hello"),
        "hello")
      XCTAssertTrue(DesktopControlCoordinator.noteCreationCandidate(
        "Add a note saying Hello World"))
      XCTAssertTrue(DesktopControlCoordinator.noteCreationCandidate(
        "Add to Apple Notes"))
      XCTAssertFalse(DesktopControlCoordinator.noteCreationCandidate(
        "Tell me about Apple Notes"))
      XCTAssertFalse(DesktopControlCoordinator.noteCreationCandidate(
        "Turn off the bedroom light"))
      XCTAssertEqual(DesktopControlCoordinator.noteContent(from: "Add a note saying Hello World"), "Hello World")
      XCTAssertNil(DesktopControlCoordinator.noteContent(from: "Add to Apple Notes"))
      XCTAssertNil(DesktopControlCoordinator.noteContent(from: "Show my Notes app"))
    }

  #endif

  func testGeneratedContractIncludesEveryBackendRoute() throws {
    XCTAssertEqual(Set(GeneratedAPIContract.routes.keys), Set(APIRouteID.allCases))
    XCTAssertEqual(
      try GeneratedAPIContract.route(.githubSkillsScan).pathTemplate,
      "/skills/github/scan")
    XCTAssertEqual(
      try GeneratedAPIContract.route(.githubSkillPreview).pathTemplate,
      "/skills/github/preview")
  }

  func testRouteParametersAndCursorAreSafelyEncoded() throws {
    let path = try GeneratedAPIContract.route(.botMessagesList).path(
      parameters: ["botId": "bot/with spaces"],
      queryItems: [.init(name: "cursor", value: "a+b/=")]
    )
    XCTAssertEqual(path, "/bots/bot%2Fwith%20spaces/messages?cursor=a+b/%3D")
  }

  func testBillingAPIUsesSummaryCheckoutAndPortalRoutes() async throws {
    var requests: [(String, String)] = []
    MockURLProtocol.handler = { request in
      requests.append((request.httpMethod ?? "", request.url?.path ?? ""))
      switch request.url?.path {
      case "/billing":
        return Self.response(
          for: request,
          body: #"{"plan":"free","status":"free","creditsUsed":7,"creditsRemaining":23,"creditLimit":30,"resetsAt":"2026-10-01T00:00:00Z","cancelAtPeriodEnd":false,"billingAvailable":true,"checkoutAvailable":true,"managementAvailable":false,"supportedStorefrontCountryCode":"USA","price":{"currency":"usd","unitAmount":2000,"interval":"month"},"mode":"test","usage":{"periodStart":"2026-09-01T00:00:00Z","periodEnd":"2026-10-01T00:00:00Z","totalCostUsd":"0.0055","totalTokens":250,"inputTokens":190,"outputTokens":60,"cacheReadInputTokens":105,"cacheWriteInputTokens":15,"reasoningTokens":23,"costEstimated":true,"costIncomplete":false,"imageCostIncomplete":false,"imageTokens":25,"tokenIncomplete":false,"cacheCoverage":"complete"}}"#)
      case "/billing/checkout":
        let body = try Self.jsonBody(request)
        XCTAssertEqual(body["storefrontCountryCode"] as? String, "USA")
        XCTAssertNotNil(body["requestId"] as? String)
        return Self.response(
          for: request, body: #"{"url":"https://checkout.stripe.com/test"}"#)
      case "/billing/portal":
        return Self.response(
          for: request, body: #"{"url":"https://billing.stripe.com/test"}"#)
      default:
        throw APIError.invalidResponse
      }
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    let summary = try await api.billingSummary()
    let checkout = try await api.createBillingCheckout(storefrontCountryCode: "USA")
    let portal = try await api.createBillingPortal()

    XCTAssertEqual(summary.creditsRemaining, 23)
    XCTAssertEqual(summary.usage?.totalCostUsd, "0.0055")
    XCTAssertEqual(summary.usage?.totalTokens, 250)
    XCTAssertEqual(summary.usage?.cacheCoverage, "complete")
    XCTAssertEqual(summary.usage?.imageCostIncomplete, false)
    XCTAssertEqual(summary.usage?.imageTokens, 25)
    XCTAssertEqual(summary.usage?.tokenIncomplete, false)
    XCTAssertEqual(checkout.host, "checkout.stripe.com")
    XCTAssertEqual(portal.host, "billing.stripe.com")
    XCTAssertEqual(requests.map { "\($0.0) \($0.1)" }, [
      "GET /billing", "POST /billing/checkout", "POST /billing/portal",
    ])
  }

  func testPollingBackoffIsBoundedAndJittered() {
    XCTAssertEqual(AppModel.nextPollingDelay(base: 1_500, failures: 0), 1_500)
    XCTAssertEqual(AppModel.nextPollingDelay(base: 1_500, failures: 1, random: 0), 2_400)
    XCTAssertEqual(AppModel.nextPollingDelay(base: 1_500, failures: 20, random: 1), 30_000)
    XCTAssertEqual(AppModel.nextPollingDelay(base: 1_500, failures: .max, random: 0), 24_000)
    XCTAssertEqual(AppModel.nextPollingDelay(base: 1_500, failures: .max, random: 1), 30_000)
    XCTAssertEqual(
      AppModel.nextPollingDelay(base: 1_500, failures: 0, unchangedSuccesses: 1), 2_250)
    XCTAssertEqual(
      AppModel.nextPollingDelay(base: 1_500, failures: 0, unchangedSuccesses: 8), 10_000)
  }

  func testPollingRestartsAfterClearingTheConversation() async throws {
    let restartedPoll = expectation(description: "Polling restarted after clear")
    var messageLoads = 0
    MockURLProtocol.handler = { request in
      if request.httpMethod == "DELETE" {
        return Self.response(for: request, body: #"{}"#)
      }
      messageLoads += 1
      if messageLoads == 3 { restartedPoll.fulfill() }
      return Self.response(
        for: request,
        body:
          #"{"messages":[{"id":"active","role":"assistant","text":"","createdAt":"2026-09-25T12:00:00Z","status":"running"}],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")

    try await model.loadMessages()
    await model.clearCurrent(forgetMemory: false)
    try await model.loadMessages()

    await fulfillment(of: [restartedPoll], timeout: 3)
    XCTAssertGreaterThanOrEqual(messageLoads, 3)
  }

  func testConversationScrollUpdatesOnlyForTheLatestMessage() {
    let original = [
      ConversationMessageRevision(id: "one", fingerprint: 1),
      ConversationMessageRevision(id: "two", fingerprint: 2),
    ]

    XCTAssertEqual(
      ConversationTranscriptUpdate.classify(previous: [], current: original), .initial)
    XCTAssertEqual(
      ConversationTranscriptUpdate.classify(
        previous: original,
        current: original + [ConversationMessageRevision(id: "three", fingerprint: 3)]),
      .newLatest)
    XCTAssertEqual(
      ConversationTranscriptUpdate.classify(
        previous: original,
        current: [original[0], ConversationMessageRevision(id: "two", fingerprint: 20)]),
      .revisedLatest)
    XCTAssertEqual(
      ConversationTranscriptUpdate.classify(
        previous: original,
        current: [ConversationMessageRevision(id: "older", fingerprint: 0)] + original),
      .none)
  }

  func testAppearancePreferencesResolveSystemLightAndDarkModes() {
    XCTAssertNil(FroggyAppearancePreference.system.colorScheme)
    XCTAssertEqual(FroggyAppearancePreference.light.colorScheme, .light)
    XCTAssertEqual(FroggyAppearancePreference.dark.colorScheme, .dark)
  }

  func testConversationStyleUsesBotColorAndAStableSharedGroupAccent() throws {
    var bot = try XCTUnwrap(DemoData.bootstrap.bots.first)
    bot.color = "#336699"
    let group = Self.demoGroup()

    XCTAssertEqual(
      ConversationStyle.accentHex(bot: bot, group: nil, activeGroupBotID: nil),
      "#336699")
    XCTAssertEqual(
      ConversationStyle.accentHex(bot: nil, group: group, activeGroupBotID: "writer"),
      "#336699")
    XCTAssertEqual(
      ConversationStyle.accentHex(bot: nil, group: group, activeGroupBotID: "all"),
      ConversationStyle.sharedGroupAccentHex)
    XCTAssertEqual(
      ConversationStyle.accentHex(bot: nil, group: group, activeGroupBotID: nil),
      ConversationStyle.sharedGroupAccentHex)
  }

  func testTextSizePreferencesResolveToIncreasingDynamicTypeSizes() {
    XCTAssertEqual(
      FroggyTextSizePreference.system.resolvedSize(systemSize: .accessibility2),
      .accessibility2)
    XCTAssertEqual(FroggyTextSizePreference.standard.resolvedSize(systemSize: .small), .large)
    XCTAssertEqual(FroggyTextSizePreference.large.resolvedSize(systemSize: .small), .xLarge)
    XCTAssertEqual(FroggyTextSizePreference.extraLarge.resolvedSize(systemSize: .small), .xxLarge)
    XCTAssertEqual(FroggyTextSizePreference.standard.macScale, 1)
    XCTAssertGreaterThan(FroggyTextSizePreference.large.macScale, FroggyTextSizePreference.standard.macScale)
    XCTAssertGreaterThan(
      FroggyTextSizePreference.extraLarge.macScale, FroggyTextSizePreference.large.macScale)
  }

  func testWebAuthenticationCompletionMayArriveOffMainActor() async throws {
    let controller = WebAuthenticationController()
    let callbackURL = try XCTUnwrap(URL(string: "heytim://app?connection=gmail&status=connected"))

    await Task.detached {
      controller.finish(callbackURL: callbackURL, error: nil)
    }.value
    for _ in 0..<100 where controller.outcome == nil {
      await Task.yield()
    }

    XCTAssertEqual(controller.outcome, .callback(callbackURL))
    XCTAssertFalse(controller.isRunning)
  }

  #if os(macOS)
    func testMacTextSizePreferenceChangesRenderedSemanticText() throws {
      let standard = ImageRenderer(
        content: Text("Sidebar title")
          .froggyFont(.headline)
          .froggyTextSize(.standard, systemSize: .large)
          .fixedSize())
      let extraLarge = ImageRenderer(
        content: Text("Sidebar title")
          .froggyFont(.headline)
          .froggyTextSize(.extraLarge, systemSize: .large)
          .fixedSize())

      let standardSize = try XCTUnwrap(standard.nsImage?.size)
      let extraLargeSize = try XCTUnwrap(extraLarge.nsImage?.size)
      XCTAssertGreaterThan(extraLargeSize.width, standardSize.width)
      XCTAssertGreaterThan(extraLargeSize.height, standardSize.height)
    }
  #endif

  func testActivityStepsRenderInlineMarkdownInsteadOfLiteralMarkers() {
    let formatted = formattedActivityStep("Checking `README.md` before **release**.")

    XCTAssertEqual(String(formatted.characters), "Checking README.md before release.")
  }

  func testMessageActivityPhasesUseAccurateProgressLabels() {
    XCTAssertTrue(MessageActivityPhase(status: "running").isIndeterminate)
    XCTAssertTrue(MessageActivityPhase(status: "running").isActive)
    XCTAssertTrue(MessageActivityPhase(status: "queued").isActive)
    XCTAssertTrue(MessageActivityPhase(status: "waiting").isActive)
    XCTAssertFalse(MessageActivityPhase(status: "complete").isActive)
    XCTAssertEqual(
      MessageActivityPhase(status: "running").title(stepCount: 2), "Processing · 2 updates")
    XCTAssertEqual(MessageActivityPhase(status: "pending").title(stepCount: 0), "Processing…")
    XCTAssertTrue(MessageActivityPhase(status: "pending").isIndeterminate)
    XCTAssertEqual(
      MessageActivityPhase(status: "running").title(
        steps: ["Reviewing files.", "Planning the implementation."]),
      "Planning the implementation.")
    XCTAssertEqual(
      MessageActivityPhase(status: "waiting").title(stepCount: 0), "Waiting for its turn")
    XCTAssertEqual(
      MessageActivityPhase(status: "complete").title(stepCount: 1), "1 step completed")
    XCTAssertEqual(MessageActivityPhase(status: "error").title(stepCount: 0), "Couldn’t finish")
    XCTAssertFalse(MessageActivityPhase(status: "waiting").isIndeterminate)
  }

  func testMessageMarkdownParsesHeadingListAndTableAsBlocks() throws {
    let blocks = MarkdownBlockParser.parse(
      """
      ## I can't flip visibility

      Two separate things:

      1. **Visibility** is managed in settings.
         This remains part of the first item.
      2. Protect `main` before release.

      | Key | Value |
      | :--- | ---: |
      | SITE_EDITOR_AGENT_ARN | Protected |
      """)

    XCTAssertEqual(blocks.count, 4)
    XCTAssertEqual(blocks[0], .heading(level: 2, text: "I can't flip visibility"))
    XCTAssertEqual(blocks[1], .paragraph("Two separate things:"))

    guard case .list(let ordered, let items) = blocks[2] else {
      return XCTFail("Expected an ordered list")
    }
    XCTAssertTrue(ordered)
    XCTAssertEqual(items.map(\.number), [1, 2])
    XCTAssertEqual(
      items[0].text,
      "**Visibility** is managed in settings. This remains part of the first item.")

    guard case .table(let table) = blocks[3] else {
      return XCTFail("Expected a table")
    }
    XCTAssertEqual(table.headers, ["Key", "Value"])
    XCTAssertEqual(table.rows, [["SITE_EDITOR_AGENT_ARN", "Protected"]])
    XCTAssertEqual(table.alignments, [.leading, .trailing])
  }

  func testMessageMarkdownParsesQuoteCodeAndTaskList() {
    let blocks = MarkdownBlockParser.parse(
      """
      > Check this before release.

      - [x] Tests pass
      - [ ] Upload build

      ```swift
      let ready = true
      ```
      """)

    XCTAssertEqual(blocks[0], .quote("Check this before release."))
    guard case .list(let ordered, let items) = blocks[1] else {
      return XCTFail("Expected a task list")
    }
    XCTAssertFalse(ordered)
    XCTAssertEqual(items.map(\.checkbox), [true, false])
    XCTAssertEqual(blocks[2], .code(language: "swift", text: "let ready = true"))
  }

  func testMessageMarkdownParsesNativeInlineElements() throws {
    let blocks = MarkdownBlockParser.parse(
      """
      ```chart
      {"type":"bar","title":"Monthly net","format":"currency","currency":"USD","series":[{"name":"Net","values":[{"label":"Jul","value":8466},{"label":"Aug","value":-12603}]}]}
      ```

      ```metrics
      {"title":"Quarter summary","items":[{"label":"Revenue","value":"$43,175","detail":"Up 18%","tone":"positive"}]}
      ```

      ```callout
      {"title":"Cash-flow risk","body":"August finished below plan.","tone":"warning"}
      ```

      ```steps
      {"title":"Close checklist","items":[{"label":"Reconcile accounts","status":"complete"},{"label":"Review payroll","detail":"Waiting for September statement","status":"active"}]}
      ```
      """)

    XCTAssertEqual(blocks.count, 4)
    guard case .element(.chart(let chart)) = blocks[0] else {
      return XCTFail("Expected a native chart")
    }
    XCTAssertEqual(chart.type, .bar)
    XCTAssertEqual(chart.series[0].values.map(\.value), [8466, -12603])

    guard case .element(.metrics(let metrics)) = blocks[1] else {
      return XCTFail("Expected native metrics")
    }
    XCTAssertEqual(metrics.items[0].tone, .positive)

    guard case .element(.callout(let callout)) = blocks[2] else {
      return XCTFail("Expected a native callout")
    }
    XCTAssertEqual(callout.tone, .warning)

    guard case .element(.steps(let steps)) = blocks[3] else {
      return XCTFail("Expected native steps")
    }
    XCTAssertEqual(steps.items.map(\.status), [.complete, .active])
  }

  func testInvalidInlineElementFallsBackToReadableCode() {
    let blocks = MarkdownBlockParser.parse(
      """
      ```chart
      {"type":"pie","title":"Unsupported","series":[]}
      ```
      """)

    XCTAssertEqual(
      blocks,
      [.code(language: "chart", text: "{\"type\":\"pie\",\"title\":\"Unsupported\",\"series\":[]}")])
  }

  func testResetSessionClearsAccountScopedStateAndDisconnects() throws {
    let api = HeyTimAPI(baseURL: try XCTUnwrap(URL(string: "https://api.example.com"))) {
      "id-token"
    }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.messages = DemoData.messages
    model.nextToken = "next"
    model.composerText = "Private draft"
    model.pendingAttachments = [Self.attachment("private-file")]
    model.sheet = .account
    model.errorMessage = "Private error"
    model.deepLinkInvite = ("group", "private-token")
    _ = model.reserveAttachmentSlots(1, for: try XCTUnwrap(model.selection))

    model.resetSession()

    XCTAssertNil(model.bootstrap)
    XCTAssertNil(model.selection)
    XCTAssertTrue(model.messages.isEmpty)
    XCTAssertNil(model.nextToken)
    XCTAssertTrue(model.composerText.isEmpty)
    XCTAssertTrue(model.pendingAttachments.isEmpty)
    XCTAssertNil(model.sheet)
    XCTAssertNil(model.errorMessage)
    XCTAssertNil(model.deepLinkInvite)
    XCTAssertFalse(model.isLoading)
    XCTAssertFalse(model.isSending)
    XCTAssertFalse(model.isUploading)
    XCTAssertThrowsError(try model.requireAPI())
  }

  func testBotEditorOnlyOffersExistingInteractiveApprovalsForRevocation() throws {
    XCTAssertEqual(BotDraft().toolIds, ["browser"])
    let tools = try JSONDecoder().decode(
      [Capability].self,
      from: Data(
        #"""
        [
          {"id":"browser","name":"Browser","description":"","risk":"interactive"},
          {"id":"home","name":"Home","description":"","risk":"interactive"},
          {"id":"web","name":"Web","description":"","risk":"read"}
        ]
        """#.utf8))
    var draft = BotDraft()
    draft.toolIds = tools.map(\.id)
    draft.alwaysAllowedToolIds = ["browser", "web"]

    XCTAssertEqual(
      revocableAlwaysAllowedTools(tools: tools, skills: [], draft: draft).map(\.id),
      ["browser"])
  }

  func testBotToolCountIncludesSkillRequirementsWithoutDoubleCounting() throws {
    let skill = try JSONDecoder().decode(
      Skill.self,
      from: Data(#"{"id":"research","name":"Research","description":"Find things","version":1,"requiredToolIds":["web","browser"],"source":"official","visibility":"public","editable":false}"#.utf8))
    var draft = BotDraft()
    draft.toolIds = ["web", "calendar"]
    draft.skillIds = ["research"]
    XCTAssertEqual(
      effectiveCatalogToolIDs(draft: draft, skills: [skill]),
      Set(["web", "browser", "calendar"]))
  }

  func testBotDraftAutosaveCoalescesRapidChangesAndCanSaveAgain() async {
    let queue = BotDraftAutosaveQueue()
    var savedNames: [String] = []

    for name in ["One", "Two", "Three"] {
      var draft = BotDraft()
      draft.name = name
      queue.submit(draft, botID: "bot-1") { savedDraft, _ in
        savedNames.append(savedDraft.name)
        return true
      }
    }
    await queue.waitForIdle()

    var finalDraft = BotDraft()
    finalDraft.name = "Four"
    queue.submit(finalDraft, botID: "bot-1") { savedDraft, _ in
      savedNames.append(savedDraft.name)
      return true
    }
    await queue.waitForIdle()

    XCTAssertEqual(savedNames, ["Three", "Four"])
    XCTAssertFalse(queue.isSaving)
    XCTAssertEqual(queue.lastSaveSucceeded, true)
  }

  func testMemoryUsageMakesActiveScopeAndCleanupExplicit() {
    let fact = MemoryRecord(
      id: "fact", kind: "fact", content: "Prefers tea", createdAt: "2026-09-13T12:00:00Z",
      scope: "personal", source: "learned", botId: nil, botName: nil)
    let activeSummary = MemoryRecord(
      id: "summary", kind: "summary", content: "Trip planning", createdAt: "2026-09-13T12:00:00Z",
      scope: "personal", source: "learned", botId: "travel", botName: "Travel Bot")
    var unusedSummary = activeSummary
    unusedSummary.botId = nil
    unusedSummary.botName = nil

    XCTAssertEqual(memoryUsageState(for: fact, groupID: nil), .allBots)
    XCTAssertEqual(memoryUsageState(for: activeSummary, groupID: nil), .bot("Travel Bot"))
    XCTAssertEqual(memoryUsageState(for: unusedSummary, groupID: nil), .unused)
    XCTAssertEqual(memoryUsageState(for: fact, groupID: "group"), .group)
  }

  func testMemoryPreviewUsesHeadingAndOneSentenceInsteadOfFullRecord() {
    let content = """
      Graph Request and ASCII Visualization

      The user requested a graph of the pulled data. The assistant rendered two inline ASCII bar graphs.

      - **Graph 1:** Monthly income, expenses, and net.
      """
    let preview = MemoryPreview.make(from: content)

    XCTAssertEqual(preview.title, "Graph Request and ASCII Visualization")
    XCTAssertEqual(preview.summary, "The user requested a graph of the pulled data.")
  }

  func testMemoryPreviewCleansMarkupAndTruncatesLongText() {
    let content = """
      <topic name="September 2026 Income">
      **Total income:** $43,175.00 from three deposits.
      </topic>
      """
    let preview = MemoryPreview.make(from: content)
    XCTAssertEqual(preview.title, "Total income: $43,175.00 from three deposits.")
    XCTAssertNil(preview.summary)

    let longPreview = MemoryPreview.make(from: String(repeating: "Long memory detail ", count: 20))
    XCTAssertLessThanOrEqual(longPreview.title.count, 181)
    XCTAssertTrue(longPreview.title.hasSuffix("…"))
    XCTAssertNil(longPreview.summary)
  }

  func testBotMemoryUsesScopedRoutesInsteadOfAccountMemory() async throws {
    let record = #"{"id":"mem-bot","kind":"summary","content":"Bot-only note","createdAt":"2026-09-16T12:00:00Z","scope":"bot","source":"manual","botId":"chief","botName":"Chief"}"#
    var requests: [(String, String)] = []
    MockURLProtocol.handler = { request in
      let path = request.url?.path ?? ""
      let method = request.httpMethod ?? ""
      requests.append((method, path))
      if method == "GET" {
        return Self.response(
          for: request, body: "{\"records\":[\(record)],\"rawConversationRetentionDays\":30}")
      }
      if method == "DELETE" {
        return Self.response(for: request, body: #"{"deleted":true}"#)
      }
      return Self.response(for: request, body: record)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    let snapshot = try await api.memories(botId: "chief")
    XCTAssertEqual(snapshot.records.map(\.id), ["mem-bot"])
    _ = try await api.createMemory(content: "Bot-only note", botId: "chief")
    _ = try await api.updateMemory(id: "mem-bot", content: "Updated", botId: "chief")
    try await api.deleteMemory(id: "mem-bot", botId: "chief")

    XCTAssertEqual(requests.map { "\($0.0) \($0.1)" }, [
      "GET /bots/chief/memory",
      "POST /bots/chief/memory",
      "PUT /bots/chief/memory/mem-bot",
      "DELETE /bots/chief/memory/mem-bot",
    ])
  }

  func testSharedAndGroupMemoryEditsUseRecordIDInTheirRoutes() async throws {
    let record = #"{"id":"mem-1","kind":"fact","content":"Updated","createdAt":"2026-09-16T12:00:00Z","scope":"personal","source":"manual"}"#
    var paths: [String] = []
    MockURLProtocol.handler = { request in
      paths.append(request.url?.path ?? "")
      if request.httpMethod == "DELETE" {
        return Self.response(for: request, body: #"{"deleted":true}"#)
      }
      return Self.response(for: request, body: record)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    _ = try await api.updateMemory(id: "mem-1", content: "Updated")
    try await api.deleteMemory(id: "mem-1")
    _ = try await api.updateMemory(id: "mem-1", content: "Updated", groupId: "team")
    try await api.deleteMemory(id: "mem-1", groupId: "team")

    XCTAssertEqual(paths, [
      "/memory/mem-1", "/memory/mem-1",
      "/groups/team/memory/mem-1", "/groups/team/memory/mem-1",
    ])
  }

  func testNewCustomBotStartsWithAServiceSupportedColor() {
    XCTAssertEqual(BotDraft().color, "#58BEAA")
  }

  func testBotTemplateResolvesToolsInheritedFromSkillsWithoutDuplicates() throws {
    let template = try XCTUnwrap(DemoData.botTemplates.first)

    XCTAssertEqual(
      template.effectiveToolIDs(skills: DemoData.skills),
      ["browser", "web_search", "code_interpreter"])
  }

  func testConnectionCallbackAcceptsOnlyCompletedNativeOAuthResults() throws {
    XCTAssertEqual(
      ConnectionAuthorizationCallback(
        url: try XCTUnwrap(
          URL(string: "heytim://app?connection=gmail&status=connected"))),
      ConnectionAuthorizationCallback(
        url: try XCTUnwrap(
          URL(string: "heytim://app?status=connected&connection=gmail"))))
    XCTAssertEqual(
      ConnectionAuthorizationCallback(
        url: try XCTUnwrap(URL(string: "heytim://app?connection=gmail&status=error")))?
        .status,
      .error)
    XCTAssertNil(
      ConnectionAuthorizationCallback(
        url: try XCTUnwrap(URL(string: "heytim://invite?connection=gmail&status=connected"))))
    XCTAssertNil(
      ConnectionAuthorizationCallback(
        url: try XCTUnwrap(URL(string: "heytim://app?connection=gmail"))))
  }

  func testDirectMessageIDsMapBackToBackendTurnIDs() {
    XCTAssertEqual(AppModel.directTurnID("turn-123-assistant"), "turn-123")
    XCTAssertEqual(AppModel.directTurnID("group-message"), "group-message")
  }

  func testConversationListSortsBotsAndGroupsByMostRecentActivity() {
    var olderBot = DemoData.bootstrap.bots[0]
    olderBot.id = "older-bot"
    olderBot.name = "Older Bot"
    olderBot.lastMessageAt = "2026-09-13T12:00:00.000Z"

    var newestBot = olderBot
    newestBot.id = "newest-bot"
    newestBot.name = "Newest Bot"
    newestBot.lastMessageAt = "2026-09-13T14:00:00.000Z"

    var middleGroup = Self.demoGroup()
    middleGroup.id = "middle-group"
    middleGroup.name = "Middle Group"
    middleGroup.lastMessageAt = "2026-09-13T13:00:00.000Z"

    let items = ConversationListItem.recentFirst(
      bots: [olderBot, newestBot], groups: [middleGroup])

    XCTAssertEqual(
      items.map(\.selection),
      [
        ConversationSelection(kind: .bot, id: "newest-bot"),
        ConversationSelection(kind: .group, id: "middle-group"),
        ConversationSelection(kind: .bot, id: "older-bot"),
      ])
  }

  func testActiveBotStaysWorkingAndFirstWhenAnotherBotIsSelected() {
    let model = AppModel(demoMode: true)
    var bootstrap = DemoData.twoBotsBootstrap
    bootstrap.bots[0].lastMessageAt = "2026-09-12T12:00:00.000Z"
    bootstrap.bots[1].lastMessageAt = "2026-09-13T12:00:00.000Z"
    model.bootstrap = bootstrap
    var running = DemoData.messages[1]
    running.status = "running"
    model.messages = [running]

    let chief = ConversationSelection(kind: .bot, id: "chief")
    let researcher = ConversationSelection(kind: .bot, id: "researcher")
    XCTAssertTrue(model.sidebarActiveSelections.contains(chief))
    model.select(researcher)

    XCTAssertTrue(model.sidebarActiveSelections.contains(chief))
    XCTAssertEqual(model.bootstrap?.bots.first?.processing, true)
    let items = ConversationListItem.recentFirst(
      bots: model.bootstrap?.bots ?? [], groups: [],
      activeSelections: model.sidebarActiveSelections)
    XCTAssertEqual(items.map(\.selection), [chief, researcher])
  }

  func testGroupReplyTargetDefaultsAndExplicitPeopleOnlySelection() {
    let model = AppModel(demoMode: true)
    var bootstrap = DemoData.bootstrap
    bootstrap.groups = [
      BotGroup(
        id: "group", name: "Team", memory: "", memoryUpdatedAt: nil,
        memoryUpdatedByName: nil, ownerId: "owner", currentUserId: "owner", isOwner: true,
        allowedActions: nil, members: [],
        bots: [
          GroupBot(
            id: "chief", ownerId: "owner", name: "Chief", tagline: "", color: "#59B86B",
            systemRole: "chief"),
          GroupBot(
            id: "writer", ownerId: "owner", name: "Writer", tagline: "", color: "#336699",
            systemRole: nil),
        ], decisions: [], createdAt: "now", updatedAt: "now", lastMessage: "",
        lastMessageAt: "now", processing: nil, processingBotName: nil)
    ]
    model.bootstrap = bootstrap
    model.selection = .init(kind: .group, id: "group")

    XCTAssertEqual(model.activeGroupReplyBotId, "all")
    model.groupReplyBotId = "writer"
    XCTAssertEqual(model.activeGroupReplyBotId, "writer")
    model.groupReplyBotId = nil
    XCTAssertNil(model.activeGroupReplyBotId)

    bootstrap.groups = [Self.demoGroup(bots: Array(bootstrap.groups[0].bots.prefix(1)))]
    model.bootstrap = bootstrap
    model.groupReplyBotId = "missing-bot"
    XCTAssertEqual(model.activeGroupReplyBotId, "chief")
  }

  func testComposerDraftsAndAttachmentsStayWithTheirConversation() {
    let model = AppModel(demoMode: true)
    var bootstrap = DemoData.bootstrap
    bootstrap.constraints = .serviceDefaults
    bootstrap.groups = [Self.demoGroup()]
    model.bootstrap = bootstrap
    let bot = ConversationSelection(kind: .bot, id: "chief")
    let group = ConversationSelection(kind: .group, id: "group")

    model.composerText = "Chief draft"
    model.pendingAttachments = [Self.attachment("chief-file")]
    model.addWorkspaceFile(Self.attachment("saved-file"))
    XCTAssertEqual(model.remainingAttachmentSlots, 3)

    model.select(group)
    XCTAssertEqual(model.composerText, "")
    XCTAssertTrue(model.pendingAttachments.isEmpty)
    XCTAssertTrue(model.pendingWorkspaceFiles.isEmpty)
    model.composerText = "Team draft"

    model.select(bot)
    XCTAssertEqual(model.composerText, "Chief draft")
    XCTAssertEqual(model.pendingAttachments.map(\.id), ["chief-file"])
    XCTAssertEqual(model.pendingWorkspaceFiles.map(\.id), ["saved-file"])
    model.select(group)
    XCTAssertEqual(model.composerText, "Team draft")
  }

  func testMessagesQueueWhileAReplyIsActiveAndCanReturnToTheComposer() async throws {
    let model = AppModel(demoMode: true)
    let selection = try XCTUnwrap(model.selection)
    model.messages = [
      ChatMessage(
        id: "running", role: "assistant", text: "", createdAt: "now", status: "running")
    ]
    model.composerText = "Add the launch risks too"
    model.pendingAttachments = [Self.attachment("risks")]

    await model.send()

    let queued = try XCTUnwrap(model.queuedMessages.first)
    XCTAssertEqual(queued.text, "Add the launch risks too")
    XCTAssertEqual(queued.attachments.map(\.id), ["risks"])
    XCTAssertTrue(model.composerText.isEmpty)
    XCTAssertTrue(model.pendingAttachments.isEmpty)
    XCTAssertEqual(model.selection, selection)
    XCTAssertEqual(model.messages.map(\.id), ["running"])

    model.composerText = "Keep this newer draft"
    model.editQueuedMessage(queued.id)

    XCTAssertTrue(model.queuedMessages.isEmpty)
    XCTAssertEqual(model.composerText, "Add the launch risks too\nKeep this newer draft")
    XCTAssertEqual(model.pendingAttachments.map(\.id), ["risks"])
  }

  func testSendWithoutAISharingPermissionKeepsDraftWithoutOpeningAConsentSheet() async throws {
    var bootstrap = DemoData.bootstrap
    bootstrap.aiSharingConsent = AISharingConsent(version: 1, granted: false)
    var requests: [String] = []
    MockURLProtocol.handler = { request in
      requests.append(request.url?.path ?? "")
      return Self.response(for: request, body: #"{}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "A private plan"
    model.pendingAttachments = [Self.attachment("brief")]

    await model.send()

    XCTAssertEqual(model.composerText, "A private plan")
    XCTAssertEqual(model.pendingAttachments.map(\.id), ["brief"])
    XCTAssertTrue(requests.isEmpty)
    XCTAssertEqual(model.composerText, "A private plan")
  }

  func testAllowingAISharingDoesNotSendTheDraftUntilTheUserSendsIt() async throws {
    var bootstrap = DemoData.bootstrap
    bootstrap.aiSharingConsent = AISharingConsent(version: 1, granted: false)
    var requests: [String] = []
    MockURLProtocol.handler = { request in
      requests.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
      if request.httpMethod == "PUT" {
        return Self.response(for: request, body: #"{"version":1,"granted":true,"reviewed":true}"#)
      }
      if request.httpMethod == "GET" {
        return Self.response(for: request, body: #"{"messages":[]}"#)
      }
      return Self.response(for: request, body: #"{}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "Send this after I agree"

    await model.allowAISharing()

    XCTAssertEqual(requests, ["PUT /account/ai-sharing"])
    XCTAssertEqual(model.composerText, "Send this after I agree")

    await model.send()

    XCTAssertEqual(
      requests,
      [
        "PUT /account/ai-sharing", "POST /bots/chief/messages",
        "GET /bots/chief/messages", "GET /bootstrap",
      ])
    XCTAssertEqual(
      model.bootstrap?.aiSharingConsent,
      AISharingConsent(version: 1, granted: true, reviewed: true))
    XCTAssertTrue(model.composerText.isEmpty)
  }

  func testAISharingGrantRequestDoesNotSendServerOwnedReviewStatus() throws {
    let data = try JSONEncoder().encode(
      AISharingConsent(version: 1, granted: true, reviewed: true))
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(body.count, 2)
    XCTAssertEqual(body["version"] as? Int, 1)
    XCTAssertEqual(body["granted"] as? Bool, true)
  }

  func testQueuedGroupMessageCanSteerTheActiveRun() async throws {
    var bootstrap = DemoData.bootstrap
    bootstrap.groups = [Self.demoGroup()]
    var requestedPaths: [String] = []
    MockURLProtocol.handler = { request in
      requestedPaths.append(request.url?.path ?? "")
      if request.httpMethod == "GET" {
        return Self.response(
          for: request,
          body:
            #"{"messages":[{"id":"replacement","role":"assistant","authorType":"bot","text":"","runId":"new-run","roundId":"new-round","createdAt":"2026-09-25T12:00:00Z","status":"pending"}]}"#)
      }
      return Self.response(for: request, body: #"{}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = bootstrap
    model.selection = .init(kind: .group, id: "group")
    model.messages = [
      ChatMessage(
        id: "active", role: "assistant", authorType: "bot", text: "",
        roundId: "round", runId: "run-1", createdAt: "now", status: "running")
    ]
    model.composerText = "Focus on the customer impact"

    await model.send()
    let queued = try XCTUnwrap(model.queuedMessages.first)
    await model.steerQueuedMessage(queued.id)

    XCTAssertTrue(model.queuedMessages.isEmpty)
    XCTAssertEqual(
      requestedPaths,
      ["/groups/group/runs/run-1/cancel", "/groups/group/messages", "/groups/group/messages"])
    XCTAssertEqual(model.messages.last?.id, "replacement")
  }

  func testRemainingAttachmentSlotsNeverDropsBelowZero() {
    let model = AppModel(demoMode: true)
    var bootstrap = DemoData.bootstrap
    bootstrap.constraints = .serviceDefaults
    model.bootstrap = bootstrap
    model.pendingAttachments = (0..<7).map { Self.attachment("file-\($0)") }

    XCTAssertEqual(model.remainingAttachmentSlots, 0)
  }

  func testAttachmentReservationCoversPreparationAndBlocksSending() async throws {
    let model = AppModel(demoMode: true)
    var bootstrap = DemoData.bootstrap
    bootstrap.constraints = .serviceDefaults
    model.bootstrap = bootstrap
    let selection = try XCTUnwrap(model.selection)
    model.pendingAttachments = [Self.attachment("existing")]
    model.composerText = "Keep this draft"

    let acceptedCount = model.reserveAttachmentSlots(10, for: selection)
    XCTAssertEqual(acceptedCount, 4)
    XCTAssertTrue(model.isUploading)
    XCTAssertEqual(model.remainingAttachmentSlots, 0)
    await model.send()
    XCTAssertEqual(model.composerText, "Keep this draft")

    model.releaseAttachmentSlots(acceptedCount)
    XCTAssertFalse(model.isUploading)
    XCTAssertEqual(model.remainingAttachmentSlots, 4)
  }

  func testPhotoPreparationProducesBoundedJPEGData() throws {
    let source = try Self.imageData(width: 2_400, height: 1_200)
    let prepared = try PhotoUploadPreparer.jpegData(
      from: source, maxDimension: 1_920, maxBytes: 3_750_000)
    let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(prepared as CFData, nil))
    let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))

    XCTAssertEqual(CGImageSourceGetType(imageSource) as String?, UTType.jpeg.identifier)
    XCTAssertLessThanOrEqual(max(image.width, image.height), 1_920)
    XCTAssertLessThanOrEqual(prepared.count, 3_750_000)
    XCTAssertThrowsError(
      try PhotoUploadPreparer.jpegData(from: source, maxDimension: 1_920, maxBytes: 1))
  }

  func testPhotoPreparationRejectsInvalidData() {
    XCTAssertThrowsError(
      try PhotoUploadPreparer.jpegData(
        from: Data("not an image".utf8), maxDimension: 1_920, maxBytes: 3_750_000))
  }

  func testMessageMergesPreserveHistoryWithoutDuplicates() {
    let current = DemoData.messages
    let latest = [current[1]]
    XCTAssertEqual(AppModel.mergeLatest(current: current, latest: latest).map(\.id), ["m1", "m2"])
    XCTAssertEqual(
      AppModel.mergeEarlier(current: current, earlier: current).map(\.id), ["m1", "m2"])
  }

  func testInitialMessageLoadRemainsLoadingUntilHistoryArrives() async throws {
    let requestStarted = expectation(description: "History request started")
    let releaseRequest = DispatchSemaphore(value: 0)
    MockURLProtocol.handler = { request in
      requestStarted.fulfill()
      releaseRequest.wait()
      return Self.response(
        for: request,
        body:
          #"{"messages":[{"id":"history","role":"assistant","text":"Existing reply","createdAt":"2026-09-12T12:00:00Z","status":"complete"}],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.selection = .init(kind: .bot, id: "chief")

    let load = Task { try await model.loadMessages() }
    await fulfillment(of: [requestStarted], timeout: 2)

    XCTAssertTrue(model.isLoadingMessages)
    XCTAssertTrue(model.messages.isEmpty)

    releaseRequest.signal()
    _ = try await load.value

    XCTAssertFalse(model.isLoadingMessages)
    XCTAssertEqual(model.messages.map(\.id), ["history"])
  }

  func testCompletedHistoryRefreshesAStaleWorkingBadge() async throws {
    var staleBootstrap = DemoData.bootstrap
    staleBootstrap.bots[0].processing = true
    let refreshedBootstrap = DemoData.bootstrap
    let refreshedData = try JSONEncoder().encode(refreshedBootstrap)
    var paths: [String] = []
    MockURLProtocol.handler = { request in
      let path = request.url?.path ?? ""
      paths.append(path)
      if path == "/bootstrap" {
        return (
          HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
            headerFields: nil)!,
          refreshedData
        )
      }
      XCTAssertEqual(path, "/bots/chief/messages")
      return Self.response(
        for: request,
        body:
          #"{"messages":[{"id":"finished","role":"assistant","text":"Done","createdAt":"2026-09-16T12:00:00Z","status":"complete"}],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = staleBootstrap
    model.selection = .init(kind: .bot, id: "chief")

    try await model.loadMessages()

    XCTAssertEqual(paths, ["/bots/chief/messages", "/bootstrap"])
    XCTAssertEqual(model.messages.last?.status, "complete")
    XCTAssertEqual(model.bootstrap?.bots.first?.processing, nil)
  }

  #if os(iOS)
    func testLaunchAndRefreshLeaveChatListUnselected() async throws {
      let bootstrapData = try JSONEncoder().encode(DemoData.bootstrap)
      MockURLProtocol.handler = { request in
        XCTAssertEqual(request.url?.path, "/bootstrap")
        return (
          HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
            headerFields: nil)!,
          bootstrapData
        )
      }
      let api = HeyTimAPI(
        baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
      ) { "id-token" }
      let model = AppModel(api: api)

      await model.load()
      XCTAssertNotNil(model.bootstrap)
      XCTAssertNil(model.selection)
      XCTAssertTrue(model.messages.isEmpty)

      let refreshed = await model.refreshBootstrap()
      XCTAssertTrue(refreshed)
      XCTAssertNil(model.selection)
    }
  #endif

  func testBootstrapRefreshLoadsMessagesForAReplacementSelection() async throws {
    var writer = try XCTUnwrap(DemoData.bootstrap.bots.first)
    writer.id = "writer"
    writer.name = "Writer"
    var refreshedBootstrap = DemoData.bootstrap
    refreshedBootstrap.bots = [writer]
    let bootstrapData = try JSONEncoder().encode(refreshedBootstrap)

    MockURLProtocol.handler = { request in
      if request.url?.path == "/bootstrap" {
        return (
          HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
            headerFields: nil)!,
          bootstrapData
        )
      }
      return Self.response(
        for: request,
        body:
          #"{"messages":[{"id":"writer-message","role":"assistant","text":"Writer reply","createdAt":"2026-09-12T12:01:00Z","status":"complete"}],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.messages = DemoData.messages

    await model.refreshBootstrap()

    XCTAssertEqual(model.selection, .init(kind: .bot, id: "writer"))
    XCTAssertEqual(model.messages.map(\.id), ["writer-message"])
  }

  func testSharingUsesTheRequestedSelectionAndDoesNotReuseAFailedLink() async throws {
    var paths: [String] = []
    MockURLProtocol.handler = { request in
      paths.append(request.url?.path ?? "")
      if paths.count == 1 {
        return Self.response(
          for: request, body: #"{"url":"https://example.com/group-link"}"#)
      }
      return Self.response(
        for: request, status: 503,
        body: #"{"code":"temporarily_unavailable","message":"Try again later"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")

    let shared = await model.share(.init(kind: .group, id: "team"))
    let failed = await model.share(.init(kind: .bot, id: "chief"))

    XCTAssertEqual(shared?.absoluteString, "https://example.com/group-link")
    XCTAssertNil(failed)
    XCTAssertEqual(paths, ["/groups/team/invites", "/shares"])
    XCTAssertEqual(model.errorMessage, "Try again later")
  }

  func testEarlierSelectionGenerationCannotOverwriteCurrentMessages() async throws {
    let firstRequestStarted = expectation(description: "First Chief request started")
    let requestLock = NSLock()
    var chiefRequestCount = 0
    MockURLProtocol.handler = { request in
      requestLock.lock()
      chiefRequestCount += 1
      let requestNumber = chiefRequestCount
      requestLock.unlock()

      if requestNumber == 1 {
        firstRequestStarted.fulfill()
        Thread.sleep(forTimeInterval: 0.2)
        return Self.response(
          for: request,
          body:
            #"{"messages":[{"id":"stale","role":"assistant","text":"Stale","createdAt":"2026-09-12T12:00:00Z","status":"complete"}],"nextToken":null}"#)
      }
      return Self.response(
        for: request,
        body:
          #"{"messages":[{"id":"fresh","role":"assistant","text":"Fresh","createdAt":"2026-09-12T12:01:00Z","status":"complete"}],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    let chief = ConversationSelection(kind: .bot, id: "chief")
    let writer = ConversationSelection(kind: .bot, id: "writer")
    model.selection = chief

    let staleLoad = Task { try await model.loadMessages() }
    await fulfillment(of: [firstRequestStarted], timeout: 2)
    model.selection = writer
    model.selection = chief
    _ = try await staleLoad.value
    XCTAssertTrue(model.messages.isEmpty)

    try await model.loadMessages()
    XCTAssertEqual(model.messages.map(\.id), ["fresh"])
  }

  func testDeletingPreviousConversationPreservesCurrentDraft() async throws {
    let deleteStarted = expectation(description: "Chief deletion started")
    let releaseDelete = DispatchSemaphore(value: 0)
    var writer = try XCTUnwrap(DemoData.bootstrap.bots.first)
    writer.id = "writer"
    writer.name = "Writer"
    var refreshedBootstrap = DemoData.bootstrap
    refreshedBootstrap.bots = [writer]
    let refreshedBootstrapData = try JSONEncoder().encode(refreshedBootstrap)

    MockURLProtocol.handler = { request in
      if request.httpMethod == "DELETE" {
        deleteStarted.fulfill()
        releaseDelete.wait()
        return Self.response(for: request, body: #"{}"#)
      }
      if request.url?.path == "/bootstrap" {
        return (
          HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
            headerFields: nil)!,
          refreshedBootstrapData
        )
      }
      return Self.response(
        for: request, body: #"{"messages":[],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    var initialBootstrap = DemoData.bootstrap
    initialBootstrap.bots.append(writer)
    model.bootstrap = initialBootstrap
    let chief = ConversationSelection(kind: .bot, id: "chief")
    let writerSelection = ConversationSelection(kind: .bot, id: "writer")
    model.selection = chief
    model.composerText = "Chief draft"

    let deletion = Task { await model.deleteCurrent() }
    await fulfillment(of: [deleteStarted], timeout: 2)
    model.select(writerSelection)
    model.composerText = "Writer draft"
    releaseDelete.signal()
    await deletion.value

    XCTAssertEqual(model.selection, writerSelection)
    XCTAssertEqual(model.composerText, "Writer draft")
  }

  func testClearingPreviousConversationPreservesCurrentMessagesAndCursor() async throws {
    let clearStarted = expectation(description: "Chief clear started")
    let releaseClear = DispatchSemaphore(value: 0)
    MockURLProtocol.handler = { request in
      clearStarted.fulfill()
      releaseClear.wait()
      return Self.response(for: request, body: #"{}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    var writer = try XCTUnwrap(DemoData.bootstrap.bots.first)
    writer.id = "writer"
    writer.name = "Writer"
    var bootstrap = DemoData.bootstrap
    bootstrap.bots.append(writer)
    model.bootstrap = bootstrap
    let chief = ConversationSelection(kind: .bot, id: "chief")
    let writerSelection = ConversationSelection(kind: .bot, id: "writer")
    model.selection = chief

    let clearing = Task { await model.clearCurrent(forgetMemory: false) }
    await fulfillment(of: [clearStarted], timeout: 2)
    model.selection = writerSelection
    var writerMessage = try XCTUnwrap(DemoData.messages.last)
    writerMessage.id = "writer-message"
    writerMessage.text = "Writer response"
    model.messages = [writerMessage]
    model.nextToken = "writer-cursor"
    releaseClear.signal()
    await clearing.value

    XCTAssertEqual(model.selection, writerSelection)
    XCTAssertEqual(model.messages.map(\.id), ["writer-message"])
    XCTAssertEqual(model.nextToken, "writer-cursor")
  }

  func testDemoLaunchHasAUsableConversation() {
    let model = AppModel(demoMode: true)
    let selected = model.selection
    let messages = model.messages
    XCTAssertEqual(selected, ConversationSelection(kind: .bot, id: "chief"))
    XCTAssertEqual(messages.count, 2)
  }

  func testInvitationLinksMatchWebAndNativeFormats() throws {
    XCTAssertEqual(
      InvitationParser.parse(
        try XCTUnwrap(URL(string: "https://heytim.ai/invite?kind=group&token=abc%2B123"))),
      PendingInvitation(kind: "group", token: "abc+123")
    )
    XCTAssertEqual(
      InvitationParser.parse(
        try XCTUnwrap(URL(string: "heytim://invite?kind=skill&token=shared"))),
      PendingInvitation(kind: "skill", token: "shared")
    )
  }

  func testAuthenticationTestsUseAnIsolatedKeychainService() {
    XCTAssertTrue(AuthSession.keychainServiceForCurrentProcess.hasPrefix("ai.heytim.app.auth.tests."))
  }

  func testProtectedSignInUsesOpaqueSessionAndPreservesRefreshClient() async throws {
    var config = configuration
    config.custom.protectedSignIn = true
    var operations: [String] = []
    MockURLProtocol.handler = { request in
      let url = try XCTUnwrap(request.url)
      XCTAssertEqual(url.host, "api.example.com")
      XCTAssertTrue(url.path.hasPrefix("/public/auth/"))
      XCTAssertNil(request.value(forHTTPHeaderField: "X-Amz-Target"))
      let body = try Self.jsonBody(request)
      XCTAssertNil(body["ClientId"])
      operations.append(url.lastPathComponent)
      switch url.lastPathComponent {
      case "InitiateAuth":
        return Self.response(for: request, body: #"{"ChallengeName":"EMAIL_OTP","Session":"handle"}"#)
      case "RespondToAuthChallenge":
        XCTAssertEqual(body["Session"] as? String, "handle")
        return Self.response(for: request, body:
          #"{"AuthenticationResult":{"AccessToken":"access","IdToken":"id","RefreshToken":"refresh","ExpiresIn":20}}"#)
      case "GetTokensFromRefreshToken":
        XCTAssertEqual(body["RefreshToken"] as? String, "refresh")
        return Self.response(for: request, body:
          #"{"AuthenticationResult":{"AccessToken":"new","IdToken":"new-id","ExpiresIn":3600}}"#)
      case "RevokeToken":
        XCTAssertEqual(body["Token"] as? String, "refresh")
        return Self.response(for: request, body: "{}")
      default: throw APIError.invalidResponse
      }
    }
    let storage = InMemoryAuthTokenStore()
    let auth = AuthSession(configuration: config, network: mockSession, tokenStore: storage)
    XCTAssertFalse(auth.passkeysEnabled)
    await auth.begin(email: "friend@example.com", invitation: nil)
    await auth.confirm(code: "01234567")
    XCTAssertEqual(auth.phase, .signedIn)
    let newToken = try await auth.idToken()
    XCTAssertEqual(newToken, "new-id")
    XCTAssertEqual(storage.load()?.protectedSignIn, true)
    await auth.signOut()
    XCTAssertEqual(operations, ["InitiateAuth", "RespondToAuthChallenge", "GetTokensFromRefreshToken", "RevokeToken"])
  }

  func testExistingSessionRefreshesOnOriginalClientAfterUpgrade() async throws {
    var config = configuration
    config.custom.protectedSignIn = true
    let storage = InMemoryAuthTokenStore()
    try storage.save(TokenSet(idToken: "old", accessToken: "original", refreshToken: "prior", expiresAt: .distantPast))
    MockURLProtocol.handler = { request in
      XCTAssertEqual(request.url?.host, "cognito-idp.us-east-1.amazonaws.com")
      let body = try Self.jsonBody(request)
      XCTAssertEqual(body["ClientId"] as? String, "client")
      XCTAssertEqual(body["AuthFlow"] as? String, "REFRESH_TOKEN_AUTH")
      XCTAssertEqual((body["AuthParameters"] as? [String: String])?["REFRESH_TOKEN"], "prior")
      return Self.response(for: request, body:
        #"{"AuthenticationResult":{"AccessToken":"new","IdToken":"renewed","ExpiresIn":3600}}"#)
    }
    let auth = AuthSession(configuration: config, network: mockSession, tokenStore: storage)
    await auth.restore()
    XCTAssertEqual(auth.phase, .signedIn)
    XCTAssertEqual(storage.load()?.idToken, "renewed")
    XCTAssertEqual(storage.load()?.refreshToken, "prior")
    XCTAssertNil(storage.load()?.protectedSignIn)
  }

  func testProtectedSignUpConfirmationDoesNotRequestAnExtraCode() async throws {
    var config = configuration
    config.custom.protectedSignIn = true
    var operations: [String] = []
    MockURLProtocol.handler = { request in
      let op = try XCTUnwrap(request.url?.lastPathComponent)
      operations.append(op)
      if op == "SignUp" {
        return Self.response(for: request, body: #"{"ChallengeName":"SIGN_UP","Session":"handle"}"#)
      }
      let body = try Self.jsonBody(request)
      XCTAssertEqual(body["Session"] as? String, "handle")
      return Self.response(for: request, body:
        #"{"AuthenticationResult":{"AccessToken":"access","IdToken":"id","RefreshToken":"refresh","ExpiresIn":900}}"#)
    }
    let auth = AuthSession(configuration: config, network: mockSession, tokenStore: InMemoryAuthTokenStore())
    await auth.begin(email: "new@example.com", invitation: .init(kind: "bot", token: "invite"))
    await auth.confirm(code: "123456")
    XCTAssertEqual(auth.phase, .signedIn)
    XCTAssertEqual(operations, ["SignUp", "ConfirmSignUp"])
  }

  func testRateLimitedPasskeyAttemptDoesNotFallBackToEmail() async throws {
    var config = configuration
    config.custom.protectedSignIn = true
    config.custom.passkeysEnabled = true
    var calls = 0
    MockURLProtocol.handler = { request in
      calls += 1
      let body = try Self.jsonBody(request)
      let parameters = try XCTUnwrap(body["AuthParameters"] as? [String: String])
      XCTAssertEqual(parameters["PREFERRED_CHALLENGE"], "WEB_AUTHN")
      return Self.response(for: request, status: 429, body: "{}")
    }
    let auth = AuthSession(configuration: config, network: mockSession, tokenStore: InMemoryAuthTokenStore())
    await auth.restore()
    await auth.begin(email: "friend@example.com", invitation: nil, passkey: true)
    XCTAssertEqual(calls, 1)
    XCTAssertEqual(auth.phase, .signedOut)
    XCTAssertTrue(auth.errorMessage?.contains("Too many") == true)
  }

  func testEmailOTPUsesCognitoChallengeResponseField() async throws {
    var requests: [[String: Any]] = []
    MockURLProtocol.handler = { request in
      requests.append(try Self.jsonBody(request))
      let operation = request.value(forHTTPHeaderField: "X-Amz-Target")
      if operation?.hasSuffix("InitiateAuth") == true {
        return Self.response(
          for: request, body: #"{"ChallengeName":"EMAIL_OTP","Session":"challenge-session"}"#)
      }
      return Self.response(
        for: request, status: 400,
        body: #"{"__type":"CodeMismatchException","message":"Expected test stop"}"#)
    }

    let auth = AuthSession(configuration: configuration, network: mockSession)
    await auth.begin(email: "friend@example.com", invitation: nil)
    await auth.confirm(code: "12345678")

    XCTAssertEqual(requests.count, 2)
    let challenge = try XCTUnwrap(requests.last?["ChallengeResponses"] as? [String: String])
    XCTAssertEqual(challenge["USERNAME"], "friend@example.com")
    XCTAssertEqual(challenge["EMAIL_OTP_CODE"], "12345678")
    XCTAssertNil(challenge["EMAIL_OTP"])
  }

  func testSignUpSessionIsForwardedForAutomaticSignIn() async throws {
    var requests: [(String, [String: Any])] = []
    MockURLProtocol.handler = { request in
      let operation =
        request.value(forHTTPHeaderField: "X-Amz-Target")?.split(separator: ".").last.map(
          String.init) ?? ""
      requests.append((operation, try Self.jsonBody(request)))
      switch operation {
      case "SignUp": return Self.response(for: request, body: #"{"Session":"signup-session"}"#)
      case "ConfirmSignUp":
        return Self.response(for: request, body: #"{"Session":"confirmed-session"}"#)
      default:
        return Self.response(
          for: request, status: 400,
          body: #"{"__type":"NotAuthorizedException","message":"Expected test stop"}"#)
      }
    }

    let auth = AuthSession(configuration: configuration, network: mockSession)
    await auth.begin(
      email: "new@example.com",
      invitation: PendingInvitation(kind: "bot", token: "invite-token")
    )
    await auth.confirm(code: "123456")

    XCTAssertEqual(requests.map(\.0), ["SignUp", "ConfirmSignUp", "InitiateAuth"])
    let confirmRequest = try XCTUnwrap(requests.first(where: { $0.0 == "ConfirmSignUp" })?.1)
    let initiateRequest = try XCTUnwrap(requests.first(where: { $0.0 == "InitiateAuth" })?.1)
    XCTAssertEqual(confirmRequest["Session"] as? String, "signup-session")
    XCTAssertEqual(initiateRequest["Session"] as? String, "confirmed-session")
    let authParameters = try XCTUnwrap(initiateRequest["AuthParameters"] as? [String: String])
    XCTAssertEqual(authParameters, ["USERNAME": "new@example.com"])
  }

  func testStaleAuthenticationSessionCannotExpireAReplacementLogin() async throws {
    var issuedSessions = 0
    MockURLProtocol.handler = { request in
      let operation = request.value(forHTTPHeaderField: "X-Amz-Target") ?? ""
      guard operation.hasSuffix("InitiateAuth") else {
        return Self.response(for: request, body: #"{}"#)
      }
      issuedSessions += 1
      let suffix = issuedSessions == 1 ? "old" : "new"
      return Self.response(
        for: request,
        body:
          """
          {"AuthenticationResult":{"AccessToken":"access-\(suffix)","ExpiresIn":3600,"IdToken":"id-\(suffix)","RefreshToken":"refresh-\(suffix)"}}
          """)
    }
    let auth = AuthSession(
      configuration: configuration, network: mockSession,
      tokenStore: InMemoryAuthTokenStore())

    await auth.begin(email: "old@example.com", invitation: nil)
    let oldSession = auth.sessionIdentifier
    let loadedOldToken = try await auth.idToken(forSession: oldSession)
    let oldToken = try XCTUnwrap(loadedOldToken)
    auth.expire(ifUsing: oldToken, session: oldSession)
    XCTAssertEqual(auth.phase, .signedOut)

    await auth.begin(email: "new@example.com", invitation: nil)
    let newSession = auth.sessionIdentifier
    let loadedNewToken = try await auth.idToken(forSession: newSession)
    let newToken = try XCTUnwrap(loadedNewToken)
    XCTAssertEqual(newToken, "id-new")

    auth.expire(ifUsing: oldToken, session: oldSession)
    XCTAssertEqual(auth.phase, .signedIn)
    let retainedToken = try await auth.idToken(forSession: newSession)
    XCTAssertEqual(retainedToken, "id-new")
    do {
      _ = try await auth.idToken(forSession: oldSession)
      XCTFail("An old API client must not borrow the replacement account's token")
    } catch let error as APIError {
      XCTAssertEqual(error, .sessionExpired)
    }

    await auth.signOut()
  }

  func testDelayedSignOutCannotClearAReplacementLogin() async throws {
    let revokeStarted = expectation(description: "Old session revocation started")
    let releaseRevoke = DispatchSemaphore(value: 0)
    defer {
      releaseRevoke.signal()
      ConcurrentMockURLProtocol.handler = nil
    }
    ConcurrentMockURLProtocol.handler = { request in
      let operation = request.value(forHTTPHeaderField: "X-Amz-Target") ?? ""
      let body = try Self.jsonBody(request)
      if operation.hasSuffix("RevokeToken") {
        revokeStarted.fulfill()
        releaseRevoke.wait()
        return Self.response(for: request, body: #"{}"#)
      }
      let parameters = body["AuthParameters"] as? [String: String]
      let suffix = parameters?["USERNAME"] == "new@example.com" ? "new" : "old"
      return Self.response(
        for: request,
        body:
          """
          {"AuthenticationResult":{"AccessToken":"access-\(suffix)","ExpiresIn":3600,"IdToken":"id-\(suffix)","RefreshToken":"refresh-\(suffix)"}}
          """)
    }
    let networkConfiguration = URLSessionConfiguration.ephemeral
    networkConfiguration.protocolClasses = [ConcurrentMockURLProtocol.self]
    let auth = AuthSession(
      configuration: configuration, network: URLSession(configuration: networkConfiguration),
      tokenStore: InMemoryAuthTokenStore())
    await auth.begin(email: "old@example.com", invitation: nil)
    let oldSession = auth.sessionIdentifier

    let delayedSignOut = Task { await auth.signOut() }
    await fulfillment(of: [revokeStarted], timeout: 2)
    XCTAssertEqual(auth.phase, .signedOut)

    await auth.begin(email: "new@example.com", invitation: nil)
    let newSession = auth.sessionIdentifier
    let loadedNewToken = try await auth.idToken(forSession: newSession)
    let newToken = try XCTUnwrap(loadedNewToken)
    XCTAssertEqual(newToken, "id-new")

    releaseRevoke.signal()
    await delayedSignOut.value

    XCTAssertEqual(auth.phase, .signedIn)
    let retainedNewToken = try await auth.idToken(forSession: newSession)
    XCTAssertEqual(retainedNewToken, "id-new")
    do {
      _ = try await auth.idToken(forSession: oldSession)
      XCTFail("The signed-out API client must remain invalid")
    } catch let error as APIError {
      XCTAssertEqual(error, .sessionExpired)
    }
    auth.expire(ifUsing: newToken, session: newSession)
  }

  func testTerminalRefreshFailureClearsTheNativeSession() async throws {
    MockURLProtocol.handler = { request in
      let body = try Self.jsonBody(request)
      if body["AuthFlow"] as? String == "REFRESH_TOKEN_AUTH" {
        return Self.response(
          for: request, status: 400,
          body: #"{"__type":"NotAuthorizedException","message":"Refresh Token has expired"}"#)
      }
      return Self.response(
        for: request,
        body:
          #"{"AuthenticationResult":{"AccessToken":"access","ExpiresIn":0,"IdToken":"id","RefreshToken":"refresh"}}"#)
    }
    let auth = AuthSession(
      configuration: configuration, network: mockSession,
      tokenStore: InMemoryAuthTokenStore())
    await auth.begin(email: "expired@example.com", invitation: nil)
    let session = auth.sessionIdentifier

    do {
      _ = try await auth.idToken(forSession: session)
      XCTFail("Expected the expired refresh token to end the session")
    } catch let error as APIError {
      XCTAssertEqual(error, .sessionExpired)
    }

    XCTAssertEqual(auth.phase, .signedOut)
    XCTAssertEqual(auth.errorMessage, APIError.sessionExpired.localizedDescription)
  }

  func testAPIRequestUsesBearerTokenAndDecodesMessages() async throws {
    var captured: URLRequest?
    MockURLProtocol.handler = { request in
      captured = request
      return Self.response(
        for: request,
        body:
          #"{"messages":[{"id":"turn-assistant","role":"assistant","text":"Ready","createdAt":"2026-09-12T12:00:00Z","status":"complete"}],"nextToken":"next"}"#
      )
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    let page = try await api.messages(bot: "bot/one", cursor: "next page")

    XCTAssertEqual(page.messages.first?.text, "Ready")
    XCTAssertEqual(page.nextToken, "next")
    XCTAssertEqual(captured?.value(forHTTPHeaderField: "Authorization"), "Bearer id-token")
    XCTAssertEqual(
      captured?.url?.absoluteString,
      "https://api.example.com/bots/bot%2Fone/messages?cursor=next%20page")
  }

  func testBrowserAddressAcceptsCommonLinksAndRejectsInvalidSchemes() throws {
    XCTAssertEqual(try BrowserAddress.normalizedURL("google.com")?.absoluteString,
                   "https://google.com")
    XCTAssertEqual(try BrowserAddress.normalizedURL("  https://example.com/path  ")?.absoluteString,
                   "https://example.com/path")
    XCTAssertNil(try BrowserAddress.normalizedURL(" "))
    XCTAssertThrowsError(try BrowserAddress.normalizedURL("file:///private/data"))
  }

  func testBrowserReturnControlSendsBooleanRememberLogin() async throws {
    var captured: URLRequest?
    MockURLProtocol.handler = { request in
      captured = request
      return Self.response(
        for: request,
        body: #"{"botId":"bot-one","status":"ready","contextLabel":"Private chat","hasSavedLogin":false}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    _ = try await api.resumeBrowser(botId: "bot-one", rememberLogin: false)

    XCTAssertEqual(captured?.url?.path, "/bots/bot-one/browser/resume")
    let fields = try Self.jsonBody(XCTUnwrap(captured))
    XCTAssertEqual(fields["rememberLogin"] as? Bool, false)
  }

  func testBrowserHandoffStatusSupportsLegacyAndExplicitSendEligibility() throws {
    for (status, explicit, expected) in [
      ("closed", nil, false), ("ready", nil, false), ("human_control", nil, true),
      ("expired", nil, true), ("expired", false, false), ("expired", true, true),
      ("resuming", false, false), ("resuming", true, true),
    ] as [(String, Bool?, Bool)] {
      let state = BrowserState(botId: "chief", status: status, contextLabel: "Private chat",
        hasSavedLogin: true, blocksSending: explicit)
      XCTAssertEqual(state.requiresHandoff, expected, status)
    }
  }

  func testRejectedBrowserHandoffPreservesDraftAndEndsWithoutSendingOrForgetting() async throws {
    var sent = 0
    var closeRequests = 0
    MockURLProtocol.handler = { request in
      switch (request.httpMethod, request.url?.path) {
      case ("POST", "/bots/chief/messages"):
        sent += 1
        return Self.response(for: request, status: 409,
          body: #"{"code":"browser_handoff_incomplete","message":"Finish the handoff"}"#)
      case ("GET", "/bots/chief/browser"):
        return Self.response(for: request,
          body: #"{"botId":"chief","status":"expired","contextLabel":"Private chat","hasSavedLogin":true,"blocksSending":true,"recoveryRequired":true}"#)
      case ("POST", "/bots/chief/browser/close"):
        closeRequests += 1
        return Self.response(for: request,
          body: #"{"botId":"chief","status":"closed","contextLabel":"Private chat","hasSavedLogin":true,"blocksSending":false}"#)
      default:
        XCTFail("Unexpected request: \(request.httpMethod ?? "") \(request.url?.path ?? "")")
        return Self.response(for: request, status: 500, body: "{}")
      }
    }
    let api = HeyTimAPI(baseURL: try XCTUnwrap(URL(string: "https://api.example.com")),
      session: mockSession) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "Keep my message"
    model.pendingAttachments = [Self.attachment("private-file")]

    await model.send()
    XCTAssertEqual(model.composerText, "Keep my message")
    XCTAssertEqual(model.pendingAttachments.map(\.id), ["private-file"])
    XCTAssertTrue(model.browserBlocksSending)
    XCTAssertNil(model.errorMessage)
    XCTAssertEqual(model.browserStates["chief"]?.status, "expired")
    await model.send()
    XCTAssertEqual(sent, 1)

    let closed = await model.endBrowserHandoff(botId: "chief")
    XCTAssertTrue(closed)
    XCTAssertFalse(model.browserBlocksSending)
    XCTAssertEqual(model.composerText, "Keep my message")
    XCTAssertEqual(model.browserStates["chief"]?.hasSavedLogin, true)
    XCTAssertEqual(closeRequests, 1)
    XCTAssertEqual(sent, 1, "Ending a handoff must not automatically send the draft")
  }

  func testLegacyHandoffErrorKeepsRecoveryAvailableWhenStatusIsUnavailable() async throws {
    MockURLProtocol.handler = { request in
      if request.httpMethod == "POST" {
        return Self.response(for: request, status: 409,
          body: #"{"code":"browser_error","message":"Finish the browser handoff with Resume or Close before sending another message"}"#)
      }
      return Self.response(for: request, status: 503,
        body: #"{"code":"browser_service_unavailable","message":"Unavailable"}"#)
    }
    let api = HeyTimAPI(baseURL: try XCTUnwrap(URL(string: "https://api.example.com")),
      session: mockSession) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "Keep the old server draft"
    await model.send()
    XCTAssertTrue(model.browserBlocksSending)
    XCTAssertEqual(model.composerText, "Keep the old server draft")
    XCTAssertNil(model.errorMessage)
  }

  func testFailedBrowserCloseKeepsTheBlockerAndDraft() async throws {
    MockURLProtocol.handler = { request in
      Self.response(for: request, status: 503,
        body: #"{"code":"browser_service_unavailable","message":"Please retry ending the handoff"}"#)
    }
    let api = HeyTimAPI(baseURL: try XCTUnwrap(URL(string: "https://api.example.com")),
      session: mockSession) { "id-token" }
    let model = AppModel(api: api)
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "My unsent draft"
    model.updateBrowserState(BrowserState(botId: "chief", status: "expired",
      contextLabel: "Private chat", hasSavedLogin: true, blocksSending: true))

    let closed = await model.endBrowserHandoff(botId: "chief")

    XCTAssertFalse(closed)
    XCTAssertTrue(model.browserBlocksSending)
    XCTAssertEqual(model.composerText, "My unsent draft")
    XCTAssertEqual(model.errorMessage, "Please retry ending the handoff")
    XCTAssertTrue(model.closingBrowserBotIDs.isEmpty)
  }

  func testBrowserStatusIsPrivateToTheBotAndResetWithTheAccount() {
    let model = AppModel()
    model.selection = .init(kind: .bot, id: "chief")
    model.updateBrowserState(BrowserState(botId: "chief", status: "human_control",
      contextLabel: "Private chat", hasSavedLogin: true,
      liveViewUrl: "https://example.test/secret", liveViewExpiresAt: "later"))
    XCTAssertTrue(model.browserBlocksSending)
    XCTAssertNil(model.browserStates["chief"]?.liveViewUrl)
    XCTAssertNil(model.browserStates["chief"]?.liveViewExpiresAt)
    model.selection = .init(kind: .group, id: "chief")
    XCTAssertFalse(model.browserBlocksSending)
    model.selection = .init(kind: .bot, id: "other")
    XCTAssertFalse(model.browserBlocksSending)
    model.resetSession()
    XCTAssertTrue(model.browserStates.isEmpty)
    XCTAssertTrue(model.blockedBrowserBotIDs.isEmpty)
  }

  func testBrowserOperationPreventsConcurrentCloseAndPreservesTheDraft() async {
    let model = AppModel(demoMode: true)
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "Keep the in-flight draft"
    XCTAssertTrue(model.beginBrowserOperation(botId: "chief"))
    XCTAssertFalse(model.beginBrowserOperation(botId: "chief"))
    XCTAssertTrue(model.browserBlocksSending)
    await model.send()
    let closed = await model.endBrowserHandoff(botId: "chief")
    XCTAssertFalse(closed)
    XCTAssertEqual(model.composerText, "Keep the in-flight draft")
    XCTAssertTrue(model.closingBrowserBotIDs.isEmpty)
    model.resetSession()
    XCTAssertTrue(model.busyBrowserBotIDs.isEmpty)
  }

  func testLateBrowserStatusCannotReblockAnEndedHandoff() async throws {
    let started = expectation(description: "Status request started")
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    ConcurrentMockURLProtocol.handler = { request in
      if request.httpMethod == "GET" {
        started.fulfill()
        release.wait()
        return Self.response(for: request,
          body: #"{"botId":"chief","status":"expired","contextLabel":"Private chat","hasSavedLogin":true,"blocksSending":true}"#)
      }
      return Self.response(for: request,
        body: #"{"botId":"chief","status":"closed","contextLabel":"Private chat","hasSavedLogin":true,"blocksSending":false}"#)
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ConcurrentMockURLProtocol.self]
    let api = HeyTimAPI(baseURL: try XCTUnwrap(URL(string: "https://api.example.com")),
      session: URLSession(configuration: configuration)) { "id-token" }
    let model = AppModel(api: api)
    model.selection = .init(kind: .bot, id: "chief")
    model.blockedBrowserBotIDs.insert("chief")
    let status = Task { await model.refreshBrowserState(botId: "chief") }
    await fulfillment(of: [started], timeout: 2)

    let closed = await model.endBrowserHandoff(botId: "chief")
    XCTAssertTrue(closed)
    release.signal()
    _ = await status.value

    XCTAssertFalse(model.browserBlocksSending)
    XCTAssertEqual(model.browserStates["chief"]?.status, "closed")
  }

  func testFailedChatLoadKeepsAnInlineRetryState() async throws {
    MockURLProtocol.handler = { request in
      Self.response(for: request, status: 503,
        body: #"{"code":"temporarily_unavailable","message":"History unavailable"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")

    do {
      _ = try await model.loadMessages()
      XCTFail("Expected a chat load failure")
    } catch {}
    XCTAssertEqual(model.messagesLoadError, "History unavailable")
    XCTAssertTrue(model.messages.isEmpty)

    MockURLProtocol.handler = { request in
      Self.response(for: request, body: #"{"messages":[],"nextToken":null}"#)
    }
    await model.retryLoadMessages()
    XCTAssertNil(model.messagesLoadError)
    XCTAssertEqual(model.loadedMessagesSelection, model.selection)
  }

  func testDirectShareDefaultsToBotOnlyAndCanIncludeChat() async throws {
    var scopes: [String] = []
    MockURLProtocol.handler = { request in
      let fields = try Self.jsonBody(request)
      scopes.append(fields["scope"] as? String ?? "")
      return Self.response(for: request, body: #"{"url":"https://example.com/invite"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    let selection = ConversationSelection(kind: .bot, id: "chief")

    _ = await model.share(selection)
    _ = await model.share(selection, includeChatHistory: true)

    XCTAssertEqual(scopes, ["bot", "chat"])
  }

  func testBootstrapSupportsTheDeployedLegacyShape() async throws {
    MockURLProtocol.handler = { request in
      Self.response(
        for: request,
        body:
          #"{"bots":[],"botTemplates":[],"needsBotOnboarding":false,"groups":[],"tools":[],"retiredToolIds":[],"skills":[]}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    let bootstrap = try await api.bootstrap()

    XCTAssertTrue(bootstrap.connectionProviders.isEmpty)
    XCTAssertEqual(bootstrap.constraints, .serviceDefaults)
  }

  func testBootstrapAcceptsThePublicConnectionProviderShape() async throws {
    MockURLProtocol.handler = { request in
      Self.response(
        for: request,
        body:
          #"{"bots":[],"botTemplates":[],"connectionProviders":[{"id":"github","name":"GitHub","description":"Work with selected repositories.","category":"Developer tools","iconText":"GH","permissionsSummary":"Selected repositories only","privacyTitle":"Repository access stays scoped","privacyDescription":"Uses an installation grant.","connectLabel":"Install app","reconnectLabel":"Update installation"}],"needsBotOnboarding":false,"groups":[],"tools":[],"retiredToolIds":[],"skills":[],"constraints":{"botNameMaxLength":48,"botTaglineMaxLength":120,"botPromptMaxLength":12000,"groupNameMaxLength":64,"groupMemoryMaxLength":4000,"messageMaxLength":8000,"scheduleNameMaxLength":64,"schedulePromptMaxLength":8000,"scheduleDayOfMonthMin":1,"scheduleDayOfMonthMax":28,"skillNameMaxLength":80,"skillDescriptionMaxLength":240,"skillInstructionsMaxLength":20000,"memoryMaxLength":16000,"maxAttachmentsPerMessage":5,"imageMaxBytes":3750000,"documentMaxBytes":4500000,"maxPhotoDimension":1920}}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    let bootstrap = try await api.bootstrap()

    let provider = try XCTUnwrap(bootstrap.connectionProviders.first)
    XCTAssertEqual(provider.id, "github")
    XCTAssertEqual(provider.connectLabel, "Install app")
    XCTAssertEqual(provider.reconnectLabel, "Update installation")
  }

  func testConnectionProviderPresentationIsEntirelyServerDefined() throws {
    let data = try XCTUnwrap(
      #"{"id":"future-provider","name":"Future Provider","description":"A new connection.","category":"Productivity","iconText":"FP","permissionsSummary":"Read-only","privacyTitle":"Private by default","privacyDescription":"Delegated only when needed.","connectLabel":"Connect workspace","reconnectLabel":"Update workspace","familyId":"future-family","familyName":"Future Family","familyDescription":"Related services.","familyIconText":"FF","familyLogoProviderId":"future-provider","familyIncludedSummary":"Public tools included","familyIncludedToolIds":["future-search"],"serviceName":"Private access"}"#
        .data(using: .utf8))

    let provider = try JSONDecoder().decode(ConnectionProvider.self, from: data)

    XCTAssertEqual(provider.id, "future-provider")
    XCTAssertEqual(provider.connectLabel, "Connect workspace")
    XCTAssertEqual(provider.reconnectLabel, "Update workspace")
    XCTAssertEqual(provider.familyId, "future-family")
    XCTAssertEqual(provider.familyName, "Future Family")
    XCTAssertEqual(provider.familyIncludedSummary, "Public tools included")
    XCTAssertEqual(provider.familyIncludedToolIds, ["future-search"])
    XCTAssertEqual(provider.serviceName, "Private access")
  }

  func testConnectionProviderFamiliesGroupServicesWithoutMergingProviders() throws {
    let data = try XCTUnwrap(
      #"[{"id":"gmail","name":"Gmail","description":"Email.","category":"Email","iconText":"G","permissionsSummary":"Read and draft","privacyTitle":"Private","privacyDescription":"Email access.","connectLabel":"Connect","reconnectLabel":"Reconnect","familyId":"google","familyName":"Google","familyDescription":"Choose services.","familyIconText":"G","familyLogoProviderId":"google_workspace","familyIncludedSummary":"Public YouTube research included","familyIncludedToolIds":["youtube_search"],"serviceName":"Gmail"},{"id":"youtube","name":"YouTube Studio","description":"Channel.","category":"Video","iconText":"YT","permissionsSummary":"Read channel","privacyTitle":"Private","privacyDescription":"Channel access.","connectLabel":"Connect","reconnectLabel":"Reconnect","familyId":"google","familyName":"Google","familyDescription":"Choose services.","familyIconText":"G","familyLogoProviderId":"google_workspace","familyIncludedSummary":"Public YouTube research included","familyIncludedToolIds":["youtube_search"],"serviceName":"YouTube Studio"},{"id":"google_workspace","name":"Google Workspace","description":"Drive, Docs, and Calendar.","category":"Productivity","iconText":"GW","permissionsSummary":"Read workspace","privacyTitle":"Private","privacyDescription":"Workspace access.","connectLabel":"Connect","reconnectLabel":"Reconnect","familyId":"google","familyName":"Google","familyDescription":"Choose services.","familyIconText":"G","familyLogoProviderId":"google_workspace","familyIncludedSummary":"Public YouTube research included","familyIncludedToolIds":["youtube_search"],"serviceName":"Workspace"}]"#
        .data(using: .utf8))
    let providers = try JSONDecoder().decode([ConnectionProvider].self, from: data)

    let families = connectionProviderFamilies(providers)

    XCTAssertEqual(families.map(\.id), ["google"])
    XCTAssertEqual(families[0].providers.map(\.id), ["gmail", "youtube", "google_workspace"])
    XCTAssertEqual(families[0].includedSummary, "Public YouTube research included")
    XCTAssertEqual(families[0].includedToolIDs, ["youtube_search"])

    let toolsData = try XCTUnwrap(
      #"[{"id":"youtube_search","name":"YouTube Search","description":"Search public videos.","provider":"agentcore-gateway"},{"id":"connection-youtube","name":"YouTube Studio","description":"Read a connected channel.","provider":"youtube","source":"user","editable":true,"connectionStatus":"connected"},{"id":"web_search","name":"Web Search","description":"Search the web.","provider":"agentcore-gateway"}]"#
        .data(using: .utf8))
    let tools = try JSONDecoder().decode([Capability].self, from: toolsData)

    let grouped = connectionProviderToolGroups(tools: tools, providers: providers)

    XCTAssertEqual(grouped.groups.map(\.id), ["google"])
    XCTAssertEqual(grouped.groups[0].tools.map(\.id), ["youtube_search", "connection-youtube"])
    XCTAssertEqual(grouped.ungrouped.map(\.id), ["web_search"])
  }

  func testConnectionProviderAcceptsThePreviouslyDeployedResponseShape() throws {
    let data = try XCTUnwrap(
      #"{"id":"gmail","name":"Gmail","description":"Email access.","category":"Productivity","iconText":"G","permissionsSummary":"Read email","privacyTitle":"Private by default","privacyDescription":"Used only when requested.","authType":"oauth","uiKind":"oauth"}"#
        .data(using: .utf8))

    let provider = try JSONDecoder().decode(ConnectionProvider.self, from: data)

    XCTAssertEqual(provider.connectLabel, "Connect account")
    XCTAssertEqual(provider.reconnectLabel, "Reconnect account")
  }

  func testAPIServerErrorPreservesStatusCodeAndMessage() async throws {
    MockURLProtocol.handler = { request in
      Self.response(
        for: request, status: 409,
        body: #"{"code":"conflict","message":"Wait for this bot to finish."}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    do {
      try await api.deleteBot("chief")
      XCTFail("Expected a typed API error")
    } catch let error as APIError {
      XCTAssertEqual(
        error,
        .requestFailed(status: 409, code: "conflict", message: "Wait for this bot to finish."))
    }
  }

  func testUnauthorizedAPIResponseExpiresTheNativeSession() async throws {
    let expired = expectation(description: "Session expired callback")
    MockURLProtocol.handler = { request in
      Self.response(
        for: request, status: 401,
        body: #"{"code":"unauthorized","message":"Token expired"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession,
      onSessionExpired: { rejectedToken in
        XCTAssertEqual(rejectedToken, "id-token")
        expired.fulfill()
      }
    ) { "id-token" }

    do {
      _ = try await api.bootstrap()
      XCTFail("Expected the native session to expire")
    } catch let error as APIError {
      XCTAssertEqual(error, .sessionExpired)
    }
    await fulfillment(of: [expired], timeout: 1)
  }

  func testUnauthorizedPublicResponseDoesNotExpireTheSignedInSession() async throws {
    let expired = expectation(description: "Session expiry callback remains unused")
    expired.isInverted = true
    MockURLProtocol.handler = { request in
      Self.response(
        for: request, status: 401,
        body: #"{"code":"invalid_invite","message":"Invitation expired"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession,
      onSessionExpired: { _ in expired.fulfill() }
    ) { "id-token" }

    do {
      _ = try await api.invitePreview(kind: "group", token: "expired")
      XCTFail("Expected a typed public API error")
    } catch let error as APIError {
      XCTAssertEqual(
        error,
        .requestFailed(status: 401, code: "invalid_invite", message: "Invitation expired"))
    }
    await fulfillment(of: [expired], timeout: 0.1)
  }

  func testSuccessfulSendIsNotRestoredWhenOnlyRefreshFails() async throws {
    var methods: [String] = []
    MockURLProtocol.handler = { request in
      methods.append(request.httpMethod ?? "")
      if request.httpMethod == "POST" {
        return Self.response(for: request, body: #"{}"#)
      }
      return Self.response(
        for: request, status: 503,
        body: #"{"code":"temporarily_unavailable","message":"Refresh failed"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "Send this once"

    await model.send()

    XCTAssertEqual(methods, ["POST", "GET"])
    XCTAssertEqual(model.composerText, "")
    XCTAssertTrue(model.pendingAttachments.isEmpty)
    XCTAssertEqual(model.errorMessage, "Refresh failed")
  }

  func testSendFromAResetSessionCannotRestoreIntoTheNextAccount() async throws {
    let sendStarted = expectation(description: "Old account send started")
    let releaseSend = DispatchSemaphore(value: 0)
    MockURLProtocol.handler = { request in
      sendStarted.fulfill()
      releaseSend.wait()
      return Self.response(
        for: request, status: 503,
        body: #"{"code":"temporarily_unavailable","message":"Old account failure"}"#)
    }
    let oldAPI = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "old-token" }
    let model = AppModel(api: oldAPI)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "Old account draft"

    let oldSend = Task { await model.send() }
    await fulfillment(of: [sendStarted], timeout: 2)
    model.resetSession()
    let newAPI = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "new-token" }
    model.connect(newAPI)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.composerText = "New account draft"
    releaseSend.signal()
    await oldSend.value

    XCTAssertEqual(model.composerText, "New account draft")
    XCTAssertNil(model.errorMessage)
    XCTAssertFalse(model.isSending)
  }

  func testDownloadedDocumentIsPreparedForQuickLook() async throws {
    var requestedURLs: [URL] = []
    MockURLProtocol.handler = { request in
      requestedURLs.append(try XCTUnwrap(request.url))
      if request.url?.host == "files.example.com" {
        return (
          HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "text/plain"])!,
          Data("A native document preview".utf8)
        )
      }
      return Self.response(
        for: request, body: #"{"url":"https://files.example.com/signed/document"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    let file = try await api.downloadFile(
      fileId: "file one", name: "Meeting Notes.txt", groupId: "team/one")
    let previewFolder = file.deletingLastPathComponent()

    XCTAssertEqual(file.lastPathComponent, "Meeting Notes.txt")
    XCTAssertEqual(try Data(contentsOf: file), Data("A native document preview".utf8))
    XCTAssertEqual(
      requestedURLs.first?.absoluteString,
      "https://api.example.com/groups/team%2Fone/files/file%20one/download")
    XCTAssertEqual(requestedURLs.last?.absoluteString, "https://files.example.com/signed/document")
    HeyTimAPI.removeDownloadedPreview(at: file)
    XCTAssertFalse(FileManager.default.fileExists(atPath: previewFolder.path))
  }

  func testDownloadedWorkspaceFileUsesScopedWorkspaceRoute() async throws {
    var requestedURLs: [URL] = []
    MockURLProtocol.handler = { request in
      requestedURLs.append(try XCTUnwrap(request.url))
      if request.url?.host == "files.example.com" {
        return (
          HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "text/csv"])!,
          Data("date,amount\n2026-09-26,42\n".utf8)
        )
      }
      return Self.response(
        for: request, body: #"{"url":"https://files.example.com/signed/workspace"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let selection = ConversationSelection(kind: .bot, id: "finance/bot")

    let file = try await api.downloadWorkspaceFile(
      fileId: "workspace file", name: "transactions.csv", selection: selection)
    let previewFolder = file.deletingLastPathComponent()

    XCTAssertEqual(file.lastPathComponent, "transactions.csv")
    XCTAssertEqual(try Data(contentsOf: file), Data("date,amount\n2026-09-26,42\n".utf8))
    XCTAssertEqual(
      requestedURLs.first?.absoluteString,
      "https://api.example.com/bots/finance%2Fbot/workspace/files/workspace%20file/download")
    XCTAssertEqual(requestedURLs.last?.absoluteString, "https://files.example.com/signed/workspace")
    HeyTimAPI.removeDownloadedPreview(at: file)
    XCTAssertFalse(FileManager.default.fileExists(atPath: previewFolder.path))
  }

  func testMemoryExportDownloadsAndValidatesTheSignedJSONFile() async throws {
    var requestedURLs: [URL] = []
    let export = #"{"format":"HeyTim memory export","version":1,"memories":[]}"#
    MockURLProtocol.handler = { request in
      requestedURLs.append(try XCTUnwrap(request.url))
      if request.url?.host == "files.example.com" {
        return Self.response(for: request, body: export)
      }
      return Self.response(
        for: request, body: #"{"url":"https://files.example.com/signed/memory"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }

    let data = try await api.downloadMemoryExport()

    XCTAssertEqual(String(decoding: data, as: UTF8.self), export)
    XCTAssertEqual(requestedURLs.map(\.absoluteString), [
      "https://api.example.com/memory/export",
      "https://files.example.com/signed/memory",
    ])
  }

  func testPushRegistrationFailureIsVisibleToSettings() async throws {
    MockURLProtocol.handler = { request in
      Self.response(
        for: request, status: 503,
        body: #"{"code":"native_push_unavailable","message":"Native reply notifications are not configured"}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)

    await model.registerPush(Data(repeating: 1, count: 32), platform: "ios")

    guard case .failed(let message) = model.pushRegistrationState else {
      return XCTFail("Expected a visible push registration failure")
    }
    XCTAssertEqual(message, "Native reply notifications are not configured")
  }

  func testPushSelectionAcceptsConversationTargetsAndRejectsMalformedPayloads() throws {
    let selection = try XCTUnwrap(
      PushSelection(userInfo: ["botId": "bot-one", "groupId": "group-one"]))

    XCTAssertEqual(selection.botId, "bot-one")
    XCTAssertEqual(selection.groupId, "group-one")
    XCTAssertNil(PushSelection(userInfo: ["botId": "", "groupId": 42]))
    XCTAssertNil(PushSelection(userInfo: ["messageId": "message-one"]))
  }

  func testNotificationOpensExactConversationAndRefreshesItsMessages() async throws {
    var writer = try XCTUnwrap(DemoData.bootstrap.bots.first)
    writer.id = "writer"
    writer.name = "Writer"
    var bootstrap = DemoData.bootstrap
    bootstrap.bots.append(writer)
    var paths: [String] = []
    MockURLProtocol.handler = { request in
      paths.append(request.url?.path ?? "")
      XCTAssertEqual(request.url?.path, "/bots/writer/messages")
      return Self.response(
        for: request,
        body:
          #"{"messages":[{"id":"notification-message","role":"assistant","text":"New reply","createdAt":"2026-09-15T12:00:00Z","status":"complete"}],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = bootstrap
    model.selection = .init(kind: .bot, id: "chief")
    model.messages = DemoData.messages
    model.sheet = .account

    await model.openConversation(.init(kind: .bot, id: "writer"))

    XCTAssertEqual(paths, ["/bots/writer/messages"])
    XCTAssertEqual(model.selection, .init(kind: .bot, id: "writer"))
    XCTAssertEqual(model.messages.map(\.id), ["notification-message"])
    XCTAssertNil(model.sheet)
    XCTAssertEqual(model.notificationFocusRevision, 1)
  }

  func testNotificationRefreshesBootstrapWhenConversationArrivesDuringLaunch() async throws {
    var writer = try XCTUnwrap(DemoData.bootstrap.bots.first)
    writer.id = "writer"
    writer.name = "Writer"
    var refreshedBootstrap = DemoData.bootstrap
    refreshedBootstrap.bots.append(writer)
    let bootstrapData = try JSONEncoder().encode(refreshedBootstrap)
    var paths: [String] = []
    MockURLProtocol.handler = { request in
      paths.append(request.url?.path ?? "")
      if request.url?.path == "/bootstrap" {
        return (
          HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
            headerFields: nil)!,
          bootstrapData
        )
      }
      return Self.response(for: request, body: #"{"messages":[],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap

    await model.openConversation(.init(kind: .bot, id: "writer"))

    XCTAssertEqual(paths, ["/bootstrap", "/bots/writer/messages"])
    XCTAssertEqual(model.selection, .init(kind: .bot, id: "writer"))
    XCTAssertEqual(model.notificationFocusRevision, 1)
  }

  func testCompletedBotConfigurationChangeRefreshesVisibleBootstrap() async throws {
    var renamedBot = try XCTUnwrap(DemoData.bootstrap.bots.first)
    renamedBot.name = "Updated Chief"
    var refreshedBootstrap = DemoData.bootstrap
    refreshedBootstrap.bots = [renamedBot]
    let bootstrapData = try JSONEncoder().encode(refreshedBootstrap)
    var paths: [String] = []
    MockURLProtocol.handler = { request in
      paths.append(request.url?.path ?? "")
      if request.url?.path == "/bootstrap" {
        return (
          HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
            headerFields: nil)!,
          bootstrapData
        )
      }
      return Self.response(
        for: request,
        body:
          #"{"messages":[{"id":"changed","role":"assistant","text":"Updated","createdAt":"2026-09-15T12:00:00Z","status":"complete","configurationChanged":true}],"nextToken":null}"#)
    }
    let api = HeyTimAPI(
      baseURL: try XCTUnwrap(URL(string: "https://api.example.com")), session: mockSession
    ) { "id-token" }
    let model = AppModel(api: api)
    model.bootstrap = DemoData.bootstrap
    model.selection = .init(kind: .bot, id: "chief")

    try await model.loadMessages()

    XCTAssertEqual(paths, ["/bots/chief/messages", "/bootstrap"])
    XCTAssertEqual(model.selectedBot?.name, "Updated Chief")
  }

  func testPushResponseCompletesAndPublishesNavigationOnMainThread() async throws {
    let delegate = PushNotificationDelegate.shared
    _ = delegate.consumePendingSelection()
    let completion = expectation(description: "Notification response completed")
    let publication = expectation(description: "Push selection published")
    let expected = try XCTUnwrap(PushSelection(userInfo: ["botId": "chief"]))
    let observer = NotificationCenter.default.addObserver(
      forName: .froggyPushSelection, object: nil, queue: nil
    ) { notification in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertEqual(notification.object as? PushSelection, expected)
      publication.fulfill()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    delegate.handleResponse(userInfo: ["botId": "chief"]) {
      XCTAssertTrue(Thread.isMainThread)
      completion.fulfill()
    }

    await fulfillment(of: [completion, publication], timeout: 1)
    // AppRoot may already have consumed the buffered selection in the test host.
    _ = delegate.consumePendingSelection()
  }

  private static func demoGroup(bots: [GroupBot]? = nil) -> BotGroup {
    BotGroup(
      id: "group", name: "Team", memory: "", memoryUpdatedAt: nil,
      memoryUpdatedByName: nil, ownerId: "owner", currentUserId: "owner", isOwner: true,
      allowedActions: nil, members: [],
      bots: bots ?? [
        GroupBot(
          id: "chief", ownerId: "owner", name: "Chief", tagline: "", color: "#59B86B",
          systemRole: "chief"),
        GroupBot(
          id: "writer", ownerId: "owner", name: "Writer", tagline: "", color: "#336699",
          systemRole: nil),
      ], decisions: [], createdAt: "now", updatedAt: "now", lastMessage: "",
      lastMessageAt: "now", processing: nil, processingBotName: nil)
  }

  private static func attachment(_ id: String) -> Attachment {
    Attachment(
      id: id, name: "\(id).txt", size: 10, kind: "document", format: "txt",
      contentType: "text/plain", createdAt: nil)
  }

  private static func imageData(width: Int, height: Int) throws -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 0.1, green: 0.7, blue: 0.35, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try XCTUnwrap(context.makeImage())
    let output = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(
        output, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return output as Data
  }

  private var configuration: AppConfiguration {
    .init(
      auth: .init(userPoolId: "us-east-1_test", awsRegion: "us-east-1", userPoolClientId: "client"),
      custom: .init(apiUrl: "https://api.example.com", shareBaseUrl: "https://example.com/invite")
    )
  }

  private var mockSession: URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockURLProtocol.self]
    return URLSession(configuration: configuration)
  }

  private static func jsonBody(_ request: URLRequest) throws -> [String: Any] {
    let data: Data
    if let body = request.httpBody {
      data = body
    } else {
      let stream = try XCTUnwrap(request.httpBodyStream)
      stream.open()
      defer { stream.close() }
      var value = Data()
      let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4_096)
      defer { buffer.deallocate() }
      while true {
        let count = stream.read(buffer, maxLength: 4_096)
        if count < 0 { throw stream.streamError ?? APIError.invalidResponse }
        if count == 0 { break }
        value.append(buffer, count: count)
      }
      data = value
    }
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private static func response(for request: URLRequest, status: Int = 200, body: String) -> (
    HTTPURLResponse, Data
  ) {
    (
      HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
      Data(body.utf8)
    )
  }
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
  nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    do {
      let (response, data) =
        try Self.handler?(request)
        ?? {
          throw APIError.invalidResponse
        }()
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }
  override func stopLoading() {}
}

private final class ConcurrentMockURLProtocol: URLProtocol, @unchecked Sendable {
  nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    DispatchQueue.global(qos: .userInitiated).async { [self] in
      do {
        let (response, data) =
          try Self.handler?(request)
          ?? {
            throw APIError.invalidResponse
          }()
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
      } catch {
        client?.urlProtocol(self, didFailWithError: error)
      }
    }
  }
  override func stopLoading() {}
}
