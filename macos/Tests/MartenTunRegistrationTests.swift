import ServiceManagement

private enum ExpectedOutcome {
    case enabled
    case approvalRequired
    case unavailable
}

private enum RegistrationFailure: Error, Equatable {
    case denied
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private final class FakeTunRegistrationService: MartenTunRegistering {
    var status: SMAppService.Status
    var statusAfterRegister: SMAppService.Status
    var registerError: RegistrationFailure?
    private(set) var registerCalls = 0

    init(
        status: SMAppService.Status,
        statusAfterRegister: SMAppService.Status? = nil,
        registerError: RegistrationFailure? = nil
    ) {
        self.status = status
        self.statusAfterRegister = statusAfterRegister ?? status
        self.registerError = registerError
    }

    func register() throws {
        registerCalls += 1
        status = statusAfterRegister
        if let registerError {
            throw registerError
        }
    }
}

@main
private struct MartenTunRegistrationTests {
    static func main() throws {
        try alreadyEnabledDoesNotRegister()
        try pendingApprovalDoesNotRegister()
        try notRegisteredCanBecomeEnabledWithOneAttempt()
        try notFoundCanBecomeApprovalRequiredWithOneAttempt()
        try notFoundRemainingNotFoundIsUnavailableAfterOneAttempt()
        try registrationErrorWithApprovalStateReturnsApprovalRequired()
        try registrationErrorWithoutApprovalStatePropagates()
        print("MartenTunRegistration tests passed")
    }

    private static func alreadyEnabledDoesNotRegister() throws {
        let service = FakeTunRegistrationService(status: .enabled, statusAfterRegister: .notRegistered)
        try expectOutcome(try MartenTunRegistration.prepare(service), .enabled, "enabled service")
        try expect(service.registerCalls == 0, "enabled service must not register again")
    }

    private static func pendingApprovalDoesNotRegister() throws {
        let service = FakeTunRegistrationService(status: .requiresApproval, statusAfterRegister: .enabled)
        try expectOutcome(try MartenTunRegistration.prepare(service), .approvalRequired, "existing approval request")
        try expect(service.registerCalls == 0, "an approval-pending service must not be registered again")
    }

    private static func notRegisteredCanBecomeEnabledWithOneAttempt() throws {
        let service = FakeTunRegistrationService(status: .notRegistered, statusAfterRegister: .enabled)
        try expectOutcome(try MartenTunRegistration.prepare(service), .enabled, "newly enabled service")
        try expect(service.registerCalls == 1, "notRegistered must make exactly one registration attempt")
    }

    private static func notFoundCanBecomeApprovalRequiredWithOneAttempt() throws {
        let service = FakeTunRegistrationService(status: .notFound, statusAfterRegister: .requiresApproval)
        try expectOutcome(try MartenTunRegistration.prepare(service), .approvalRequired, "approval required after registration")
        try expect(service.registerCalls == 1, "notFound must make exactly one registration attempt")
    }

    private static func notFoundRemainingNotFoundIsUnavailableAfterOneAttempt() throws {
        let service = FakeTunRegistrationService(status: .notFound, statusAfterRegister: .notFound)
        try expectOutcome(try MartenTunRegistration.prepare(service), .unavailable, "notFound after registration")
        try expect(service.registerCalls == 1, "notFound must not trigger repeated registration attempts")
    }

    private static func registrationErrorWithApprovalStateReturnsApprovalRequired() throws {
        let service = FakeTunRegistrationService(
            status: .notRegistered,
            statusAfterRegister: .requiresApproval,
            registerError: .denied
        )
        try expectOutcome(try MartenTunRegistration.prepare(service), .approvalRequired, "registration error with approval state")
        try expect(service.registerCalls == 1, "approval state after registration error must still use one attempt")
    }

    private static func registrationErrorWithoutApprovalStatePropagates() throws {
        let service = FakeTunRegistrationService(
            status: .notRegistered,
            statusAfterRegister: .notRegistered,
            registerError: .denied
        )
        var caughtError: Error?
        do {
            _ = try MartenTunRegistration.prepare(service)
        } catch {
            caughtError = error
        }
        try expect((caughtError as? RegistrationFailure) == .denied, "registration error should propagate unless approval is required")
        try expect(service.registerCalls == 1, "a thrown registration attempt must not be retried")
    }

    private static func expectOutcome(
        _ outcome: MartenTunRegistrationOutcome,
        _ expected: ExpectedOutcome,
        _ label: String
    ) throws {
        let matches: Bool
        switch (outcome, expected) {
        case (.enabled, .enabled), (.approvalRequired, .approvalRequired), (.unavailable, .unavailable):
            matches = true
        default:
            matches = false
        }
        try expect(matches, "\(label): unexpected registration outcome")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else {
            throw TestFailure(description: message)
        }
    }
}
