import Foundation

/// `GET /repos/{o}/{r}/actions/variables/{name}` and the elements of
/// `GET /repos/{o}/{r}/actions/variables`.
public struct ActionsVariable: Codable, Sendable {
    public let name: String
    public let value: String
    public let createdAt: Date
    /// Changes with every write, even one that puts the same value back.
    public let updatedAt: Date
}
