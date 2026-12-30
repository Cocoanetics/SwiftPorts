import Foundation

/// Body for `POST /repos/{o}/{r}/actions/variables`.
public struct ActionsVariableCreateRequest: Codable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}
