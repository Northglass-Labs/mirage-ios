/// Why something can't be shown. The viewer calls it `Viewer.Failure`.
enum ViewingFailure: Error {
    case unavailable
    /// The vault already counts it as opened, but it can't be shown.
    case spent
}
