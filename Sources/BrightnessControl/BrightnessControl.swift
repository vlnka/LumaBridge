import AppIntents
import AppKit
import SwiftUI
import WidgetKit

@main struct BrightnessControl: ControlWidget {
    private struct Level: ControlValueProvider {
        var previewValue: Int? { 50 }
        func currentValue() async throws -> Int? { ControlLevel()?.read() }
    }

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: ControlLevel.kind, provider: Level()) { level in
            ControlWidgetButton("Brightness", action: ShowBrightness()) { _ in
                Label(level.map { "\($0)%" } ?? "Adjust displays", systemImage: "sun.max.fill")
            }
        }
        .displayName("Display Brightness")
        .description("Show a single brightness slider for your external displays.")
    }
}

struct ShowBrightness: AppIntent {
    static let title: LocalizedStringResource = "Show Brightness"
    static let description = IntentDescription("Adjust all connected external displays together.")
    static var allowedExecutionTargets: IntentExecutionTargets { .widgetKitExtension }

    @MainActor func perform() async throws -> some IntentResult {
        if NSRunningApplication.runningApplications(withBundleIdentifier: AgentID.base).isEmpty {
            let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        } else {
            DistributedNotificationCenter.default().postNotificationName(
                AgentID.show, object: nil, userInfo: nil, deliverImmediately: true)
        }
        return .result()
    }
}
