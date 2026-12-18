import Foundation
import TaxDomain

actor ServiceStub: DeviceRegistering {
    private(set) var registrations: [(String, PushMode)] = []
    func registerDevice(token: String, pushMode: PushMode) async throws { registrations.append((token, pushMode)) }
    func health() async throws -> Bool { true }
}
