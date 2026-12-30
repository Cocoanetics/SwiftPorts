import Foundation

/// `GET /repos/{o}/{r}/actions/variables` envelope.
public struct ActionsVariableList: Codable, Sendable {
    public let totalCount: Int
    public let variables: [ActionsVariable]
}
