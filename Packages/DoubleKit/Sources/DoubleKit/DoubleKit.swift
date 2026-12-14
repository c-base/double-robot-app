// The app imports only DoubleKit; robot types come along with it.
@_exported import DoubleRobot

public enum DoubleKitInfo {
    public static let serverName = "DoubleRobot"
    public static let version = "0.1.0"
    /// Version of the JSON control protocol (`v` in `join` / `welcome`).
    public static let protocolVersion = 1
}
