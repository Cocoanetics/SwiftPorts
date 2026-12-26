/// Fail the fixture explicitly if the OS cannot reserve its bounded write prefix.
struct StreamingSendBufferError: Error {
    let requested: CInt
    let actual: CInt
}
