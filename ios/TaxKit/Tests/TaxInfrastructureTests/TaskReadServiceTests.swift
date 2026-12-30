import Foundation
import XCTest
import TaxDomain
@testable import TaxInfrastructure

final class TaskReadServiceTests: XCTestCase {
    private let baseURL = URL(string: "https://example.test")!

    func testReportsExactHostAndTerminalWithBearerAuthorization() async throws {
        let transport = HTTPTransportMock([.response(status: 200, data: Data(#"{"ok":true,"marked":1}"#.utf8))])
        let service = TaskReadService(baseURL: baseURL, apiKey: "secret", transport: transport)

        try await service.reportRead(hostID: "mac-main", terminalID: "orca-terminal")

        let request = await transport.request()
        XCTAssertEqual(request.url?.path, "/tasks/read")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
        XCTAssertEqual(body["host_id"], "mac-main")
        XCTAssertEqual(body["orca_terminal_handle"], "orca-terminal")
    }

    func testRejectsHTTPAndInvalidResponses() async {
        let httpTransport = HTTPTransportMock([.response(status: 500, data: Data())])
        let httpService = TaskReadService(baseURL: baseURL, apiKey: "secret", transport: httpTransport)
        do {
            try await httpService.reportRead(hostID: "host", terminalID: "terminal")
            XCTFail("Expected HTTP error")
        } catch let error as RemoteServiceError {
            XCTAssertEqual(error, .httpStatus(500, nil))
        } catch { XCTFail("Unexpected error: \(error)") }

        let invalidTransport = HTTPTransportMock([.response(status: 200, data: Data(#"{"ok":false}"#.utf8))])
        let invalidService = TaskReadService(baseURL: baseURL, apiKey: "secret", transport: invalidTransport)
        do {
            try await invalidService.reportRead(hostID: "host", terminalID: "terminal")
            XCTFail("Expected invalid response")
        } catch let error as RemoteServiceError {
            XCTAssertEqual(error, .invalidData)
        } catch { XCTFail("Unexpected error: \(error)") }
    }
}
