import Foundation
import TaxDomain

/// Sends idempotent terminal read-state updates to the push server.
public actor TaskReadService: TaskReadReporting {
    private let baseURL: URL
    private let apiKey: String
    private let transport: any HTTPTransport

    public init(baseURL: URL, apiKey: String, session: URLSession = .shared) {
        self.init(baseURL: baseURL, apiKey: apiKey, transport: URLSessionTransport(session: session))
    }

    init(baseURL: URL, apiKey: String, transport: any HTTPTransport) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.transport = transport
    }

    public func reportRead(hostID: String, terminalID: String) async throws {
        let root = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(root)/tasks/read") else {
            throw RemoteServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Payload(hostID: hostID, terminalID: terminalID))

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            throw RemoteServiceError.network(error.code)
        } catch {
            throw RemoteServiceError.network(nil)
        }
        guard let response = response as? HTTPURLResponse else {
            throw RemoteServiceError.invalidResponse
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            throw RemoteServiceError.httpStatus(response.statusCode, nil)
        }
        guard !data.isEmpty else { throw RemoteServiceError.emptyResponse }
        guard (try? JSONDecoder().decode(Response.self, from: data))?.ok == true else {
            throw RemoteServiceError.invalidData
        }
    }

    private struct Payload: Encodable {
        let hostID: String
        let terminalID: String

        enum CodingKeys: String, CodingKey {
            case hostID = "host_id"
            case terminalID = "orca_terminal_handle"
        }
    }

    private struct Response: Decodable {
        let ok: Bool
    }
}
