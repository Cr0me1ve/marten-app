import ServiceManagement

protocol MartenTunRegistering {
    var status: SMAppService.Status { get }
    func register() throws
}

extension SMAppService: MartenTunRegistering {}

enum MartenTunRegistrationOutcome {
    case enabled
    case approvalRequired
    case unavailable
}

enum MartenTunRegistration {
    // Status can be notFound before a first registration, or when a previously
    // installed app moved. Try once and report the actual resulting state.
    // Never send users to Settings unless the service really awaits approval.
    static func prepare(_ service: MartenTunRegistering) throws -> MartenTunRegistrationOutcome {
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .approvalRequired
        case .notRegistered, .notFound:
            do { try service.register() }
            catch {
                if service.status == .requiresApproval { return .approvalRequired }
                throw error
            }
        @unknown default: return .unavailable
        }
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .approvalRequired
        default: return .unavailable
        }
    }
}
