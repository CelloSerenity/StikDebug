import AppIntents
import Foundation

enum LocationNudgeDirection: String, AppEnum, CaseIterable {
    case north, west, east, south

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Direction"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .north: "North", .west: "West", .east: "East", .south: "South"
    ]

    var symbol: String {
        switch self {
        case .north: return "arrow.up"
        case .west: return "arrow.left"
        case .east: return "arrow.right"
        case .south: return "arrow.down"
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .north: return "Move north"
        case .west: return "Move west"
        case .east: return "Move east"
        case .south: return "Move south"
        }
    }

    var bearing: Double {
        switch self {
        case .north: return 0
        case .west: return 3 * .pi / 2
        case .east: return .pi / 2
        case .south: return .pi
        }
    }
}

struct NudgeLocationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Move Simulated Location"
    static let openAppWhenRun = false
    static let isDiscoverable = false

    @Parameter(title: "Activity") var activityID: String
    @Parameter(title: "Direction") var direction: LocationNudgeDirection

    init() {}

    init(_ direction: LocationNudgeDirection, activityID: String) {
        self.direction = direction
        self.activityID = activityID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !KEEP_ALIVE_WIDGET
        try await LocationSimulationSession.shared.nudge(direction, activityID: activityID)
        #endif
        return .result()
    }
}

enum KeepAliveControl: String, AppEnum {
    case pause, resume, clear, detach

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Live Activity Action"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .pause: "Pause Simulation",
        .resume: "Resume Simulation",
        .clear: "Stop Simulation",
        .detach: "Stop and Detach"
    ]
}

struct KeepAliveControlIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Control StikDebug Live Activity"
    static let openAppWhenRun = false
    static let isDiscoverable = false

    @Parameter(title: "Activity") var activityID: String
    @Parameter(title: "Action") var control: KeepAliveControl

    init() {}

    init(_ control: KeepAliveControl, activityID: String) {
        self.control = control
        self.activityID = activityID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !KEEP_ALIVE_WIDGET
        switch control {
        case .pause, .resume:
            LocationSimulationSession.shared.setPaused(control == .pause, activityID: activityID)
        case .clear:
            try await LocationSimulationSession.shared.clear(activityID: activityID)
        case .detach:
            DebugKeepAliveLease.stopScript(activityID: activityID)
        }
        #endif
        return .result()
    }
}
