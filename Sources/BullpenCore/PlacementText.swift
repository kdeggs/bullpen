/// A placement in the words the command uses: `automatic`, `first`, `background`, `next`, `after:12` or `hold`.
extension Placement: LosslessStringConvertible, Codable {
    public var description: String {
        switch self {
        case .automatic: "automatic"
        case .first: "first"
        case .background: "background"
        case .byHand(.next): "next"
        case .byHand(.after(let id)): "after:\(id)"
        case .byHand(.hold): "hold"
        }
    }

    public init?(_ text: String) {
        switch text {
        case "automatic": self = .automatic
        case "first": self = .first
        case "background": self = .background
        case "next": self = .byHand(.next)
        case "hold": self = .byHand(.hold)
        default:
            guard text.hasPrefix("after:"), let number = Int(text.dropFirst(6)), number > 0 else {
                return nil
            }
            self = .byHand(.after(JobID(number)))
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let placement = Placement(text) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Not a placement: \(text)")
        }
        self = placement
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
