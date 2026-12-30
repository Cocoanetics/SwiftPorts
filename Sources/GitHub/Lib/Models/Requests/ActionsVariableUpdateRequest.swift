import Foundation

/// Body for `PATCH /repos/{o}/{r}/actions/variables/{name}`.
public struct ActionsVariableUpdateRequest: Codable, Sendable {
    public var value: String

    public init(value: String) {
        self.value = value
    }
}
