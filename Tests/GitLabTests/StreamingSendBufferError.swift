import NIOCore

/// Fail the fixture explicitly if the OS cannot reserve its bounded write prefix.
struct StreamingSendBufferError: Error {
    let requested: ChannelOptions.Types.SocketOption.Value
    let actual: ChannelOptions.Types.SocketOption.Value
}
