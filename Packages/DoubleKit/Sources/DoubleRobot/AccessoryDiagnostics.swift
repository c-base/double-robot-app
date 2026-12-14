/// What `ExternalAccessoryRobot` can see of the External Accessory layer, for an on-device debug
/// screen. Whether iPadOS still exposes the robot as an EA accessory is the main hardware risk;
/// this answers it without a debugger. Defined on every platform so UI code compiles everywhere.
public struct AccessoryDiagnostics: Sendable, Equatable {
    /// One entry of `EAAccessoryManager.connectedAccessories`.
    public struct Accessory: Sendable, Equatable, Identifiable {
        /// `EAAccessory.connectionID`.
        public var id: Int
        public var name: String
        public var manufacturer: String
        public var modelNumber: String
        public var serialNumber: String
        public var firmwareRevision: String
        public var hardwareRevision: String
        public var protocolStrings: [String]
        /// Offers `com.doublerobotics.pancho`.
        public var isDouble: Bool

        public init(
            id: Int, name: String, manufacturer: String, modelNumber: String, serialNumber: String,
            firmwareRevision: String, hardwareRevision: String, protocolStrings: [String], isDouble: Bool
        ) {
            self.id = id
            self.name = name
            self.manufacturer = manufacturer
            self.modelNumber = modelNumber
            self.serialNumber = serialNumber
            self.firmwareRevision = firmwareRevision
            self.hardwareRevision = hardwareRevision
            self.protocolStrings = protocolStrings
            self.isDouble = isDouble
        }
    }

    /// `UISupportedExternalAccessoryProtocols` in Info.plist lists the Double protocol. Without it
    /// iOS hides the accessory from the app.
    public var protocolDeclaredInInfoPlist = false
    /// Every accessory iOS shows the app, Double or not.
    public var accessories: [Accessory] = []
    /// An `EASession` with the robot is open.
    public var sessionOpen = false
    /// The robot answered on the open session.
    public var robotAnswered = false
    public var lastError: String?
    public var bytesSent = 0
    public var bytesReceived = 0
    /// Incoming packets dropped for a bad checksum or length.
    public var packetsDropped = 0
    /// Reliable commands the robot never acked.
    public var commandsUnacked = 0
    /// Recent events, oldest first, each prefixed with a time stamp.
    public var events: [String] = []

    public init() {}

    /// One line for a status overlay.
    public var summary: String {
        if !protocolDeclaredInInfoPlist { return "Info.plist lacks com.doublerobotics.pancho" }
        if robotAnswered { return "Robot connected" }
        if sessionOpen { return "Session open, waiting for robot" }
        if accessories.contains(where: \.isDouble) { return "Robot visible, no session" }
        if accessories.isEmpty { return "No accessories visible (pair the robot in Bluetooth settings)" }
        return "\(accessories.count) accessories visible, none is a Double"
    }

    static let maxEvents = 50

    mutating func record(_ event: String, at time: String) {
        events.append("\(time) \(event)")
        if events.count > Self.maxEvents { events.removeFirst(events.count - Self.maxEvents) }
    }
}
