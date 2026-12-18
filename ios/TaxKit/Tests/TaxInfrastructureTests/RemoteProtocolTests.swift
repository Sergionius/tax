import Foundation
import Testing
import TaxDomain
@testable import TaxInfrastructure

/// Wire-format contract tests for the transport protocol types.
struct RemoteProtocolTests {
    @Test func clientTerminalFrameRoundTripsBinaryInput() throws {
        let frame = RemoteTerminalFrame(
            opcode: .input,
            streamID: 7,
            generation: 3,
            sequence: 42,
            payload: Data("echo fast".utf8)
        )
        let decoded = try RemoteTerminalFrame(data: frame.encoded())
        #expect(decoded.opcode == .input)
        #expect(decoded.streamID == 7)
        #expect(decoded.generation == 3)
        #expect(decoded.sequence == 42)
        #expect(decoded.payload == Data("echo fast".utf8))
    }

    @Test func terminalFrameRejectsWrongVersionAndDecodesHeader() throws {
        var frame = Data([1, 2, 0, 0])
        frame.append(contentsOf: [0, 0, 0, 7])
        frame.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 3])
        frame.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 42])
        frame.append(Data("ansi".utf8))

        let decoded = try RemoteTerminalFrame(data: frame)
        #expect(decoded.opcode == .output)
        #expect(decoded.streamID == 7)
        #expect(decoded.generation == 3)
        #expect(decoded.sequence == 42)
        #expect(decoded.payload == Data("ansi".utf8))

        frame[0] = 2
        #expect(throws: RemoteClientError.self) { try RemoteTerminalFrame(data: frame) }
    }

    @Test func controlEnvelopeKeepsServerWireKeys() throws {
        let json = #"{"version":1,"type":"host.hello","request_id":"r1","operation_id":"op1","payload":{"ok":true,"n":3,"s":"x"}}"#
        let decoded = try JSONDecoder().decode(RemoteControlEnvelope.self, from: Data(json.utf8))
        #expect(decoded.version == 1)
        #expect(decoded.type == "host.hello")
        #expect(decoded.requestID == "r1")
        #expect(decoded.operationID == "op1")
        #expect(decoded.payload.value["ok"]?.bool == true)
        #expect(decoded.payload.value["n"]?.int == 3)
        #expect(decoded.payload.value["s"]?.string == "x")

        let encoded = try JSONEncoder().encode(decoded)
        let wire = String(decoding: encoded, as: UTF8.self)
        #expect(wire.contains(#""request_id""#))
        #expect(wire.contains(#""operation_id""#))

        let roundTrip = try JSONDecoder().decode(RemoteControlEnvelope.self, from: encoded)
        #expect(roundTrip.requestID == "r1")
        #expect(roundTrip.operationID == "op1")
    }

    @Test func infrastructureDTOsDecodeWireKeysAndMapToDomainValues() throws {
        let workspaceData = Data(#"{"id":"ws","project_id":"repo","project_name":"tax","path":"/repo","branch":"main","display_name":"Tax","terminal_count":2,"agent_state":"active"}"#.utf8)
        let workspace = try JSONDecoder().decode(WorkspaceDTO.self, from: workspaceData).domain
        #expect(workspace.projectID == "repo")
        #expect(workspace.terminalCount == 2)

        let terminalData = Data(#"{"id":"term","workspace_id":"ws","title":"shell","connected":true,"writable":false,"columns":80,"rows":24}"#.utf8)
        let terminal = try JSONDecoder().decode(TerminalDTO.self, from: terminalData).domain
        #expect(terminal.workspaceID == "ws")
        #expect(terminal.columns == 80)

        let commandData = Data(#"{"id":"cmd","label":"Status","scope":"global","repo_id":null,"action":"terminal-command","command":"git status","append_enter":true,"agent":null,"prompt":null}"#.utf8)
        let command = try JSONDecoder().decode(QuickCommandDTO.self, from: commandData).domain
        #expect(command.id == "cmd")
        #expect(command.appendsEnter)

        let entryData = Data(#"{"name":"README.md","path":"docs/README.md","is_directory":false,"size":12}"#.utf8)
        let entry = try JSONDecoder().decode(FileEntryDTO.self, from: entryData).domain
        #expect(entry.path == "docs/README.md")
        #expect(!entry.isDirectory)
    }

    @Test func jsonValueDecodesPreservingValueTypes() throws {
        let json = #"{"t":true,"i":7,"s":"7","n":null,"o":{"k":false},"a":[1,"x"]}"#
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(value.object?["t"]?.bool == true)
        #expect(value.object?["i"]?.int == 7)
        #expect(value.object?["s"]?.string == "7")
        guard case .null = try #require(value.object?["n"]) else {
            Issue.record("null not decoded as .null")
            return
        }
        guard case .object = try #require(value.object?["o"]),
              case .array = try #require(value.object?["a"]) else {
            Issue.record("nested object/array not decoded")
            return
        }
        #expect(value.object?["o"]?.object?["k"]?.bool == false)
        #expect(value.object?["a"]?.array?.count == 2)
        #expect(value.object?["a"]?.array?.first?.int == 1)
        #expect(value.object?["a"]?.array?.last?.string == "x")
    }
}
