import Foundation

public enum PlaybackLifecycle: String, Codable, Sendable {
    case idle, opening, ready, playing, paused, ended, failed
}

public enum NodeOutcome: String, Codable, Sendable {
    case succeeded, failed, terminatedByCleanup
}

public enum PlaybackNode: Int, Codable, CaseIterable, Sendable {
    case sourceAcquisition = 1
    case mediaSessionBinding
    case providerOpen
    case videoTrackModel
    case mediaEventStream
    case videoSampleStream
    case rendererInputCoordination
    case realityKitRendererBinding
    case rendererConsumerBinding
}

public enum FactAvailability: String, Codable, Sendable {
    case known, none, unknown, notExposed, unsupported, notAvailable
}

public enum FactUnavailability: String, Codable, Sendable {
    case none, unknown, notExposed, unsupported, notAvailable

    fileprivate var availability: FactAvailability {
        FactAvailability(rawValue: rawValue) ?? .unknown
    }

    fileprivate init(_ availability: FactAvailability) {
        guard let value = Self(rawValue: availability.rawValue) else {
            preconditionFailure("Known facts require init(known:).")
        }
        self = value
    }
}

public enum RendererInputKind: String, Codable, Sendable {
    case compressed, pixelBuffer
}

public struct ObservedFact<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    private enum Storage: Equatable, Sendable {
        case known(Value)
        case unavailable(FactUnavailability)
    }

    private let storage: Storage

    public var availability: FactAvailability {
        switch storage {
        case .known: .known
        case .unavailable(let unavailability): unavailability.availability
        }
    }

    public var value: Value? {
        guard case .known(let value) = storage else { return nil }
        return value
    }

    public init(known value: Value) { storage = .known(value) }
    public init(_ unavailability: FactUnavailability) { storage = .unavailable(unavailability) }

    private enum CodingKeys: String, CodingKey { case availability, value }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let availability = try values.decode(FactAvailability.self, forKey: .availability)
        let value = try values.decodeIfPresent(Value.self, forKey: .value)
        if availability == .known {
            guard let value else {
                throw DecodingError.dataCorruptedError(forKey: .value, in: values, debugDescription: "A known observed fact requires a value.")
            }
            storage = .known(value)
        } else {
            storage = .unavailable(FactUnavailability(availability))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(availability, forKey: .availability)
        if let value { try values.encode(value, forKey: .value) }
    }
}

public typealias ObservedStringFact = ObservedFact<String>
public typealias ObservedBooleanFact = ObservedFact<Bool>

public struct VideoFormatSignalingSummary: Codable, Equatable, Sendable {
    public var provenance: String
    public var colorPrimaries: ObservedStringFact
    public var transferFunction: ObservedStringFact
    public var yCbCrMatrix: ObservedStringFact
    public var range: ObservedStringFact
    public var projectionKind: ObservedStringFact
    public var viewPackingKind: ObservedStringFact
    public var hasLeftStereoEyeView: ObservedBooleanFact
    public var hasRightStereoEyeView: ObservedBooleanFact
    public var masteringDisplayMetadata: ObservedBooleanFact
    public var contentLightLevelMetadata: ObservedBooleanFact
    public var hvcC: ObservedBooleanFact
    public var lhvC: ObservedBooleanFact
    public var dvcC: ObservedBooleanFact
    public var dvvC: ObservedBooleanFact
    public var ambientViewingEnvironment: ObservedBooleanFact

    public init(
        provenance: String,
        colorPrimaries: ObservedStringFact = .init(.notExposed),
        transferFunction: ObservedStringFact = .init(.notExposed),
        yCbCrMatrix: ObservedStringFact = .init(.notExposed),
        range: ObservedStringFact = .init(.notExposed),
        projectionKind: ObservedStringFact = .init(.notExposed),
        viewPackingKind: ObservedStringFact = .init(.notExposed),
        hasLeftStereoEyeView: ObservedBooleanFact = .init(.notExposed),
        hasRightStereoEyeView: ObservedBooleanFact = .init(.notExposed),
        masteringDisplayMetadata: ObservedBooleanFact = .init(.notExposed),
        contentLightLevelMetadata: ObservedBooleanFact = .init(.notExposed),
        hvcC: ObservedBooleanFact = .init(.notExposed),
        lhvC: ObservedBooleanFact = .init(.notExposed),
        dvcC: ObservedBooleanFact = .init(.notExposed),
        dvvC: ObservedBooleanFact = .init(.notExposed),
        ambientViewingEnvironment: ObservedBooleanFact = .init(.notExposed)
    ) {
        self.provenance = provenance
        self.colorPrimaries = colorPrimaries
        self.transferFunction = transferFunction
        self.yCbCrMatrix = yCbCrMatrix
        self.range = range
        self.projectionKind = projectionKind
        self.viewPackingKind = viewPackingKind
        self.hasLeftStereoEyeView = hasLeftStereoEyeView
        self.hasRightStereoEyeView = hasRightStereoEyeView
        self.masteringDisplayMetadata = masteringDisplayMetadata
        self.contentLightLevelMetadata = contentLightLevelMetadata
        self.hvcC = hvcC
        self.lhvC = lhvC
        self.dvcC = dvcC
        self.dvvC = dvvC
        self.ambientViewingEnvironment = ambientViewingEnvironment
    }

    private enum CodingKeys: String, CodingKey {
        case provenance, colorPrimaries, transferFunction, yCbCrMatrix, range
        case projectionKind, viewPackingKind, hasLeftStereoEyeView, hasRightStereoEyeView
        case masteringDisplayMetadata
        case contentLightLevelMetadata, hvcC, lhvC, dvcC, dvvC, ambientViewingEnvironment
    }

    public init(from decoder: Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        provenance = try v.decode(String.self, forKey: .provenance)
        colorPrimaries = try v.decode(ObservedStringFact.self, forKey: .colorPrimaries)
        transferFunction = try v.decode(ObservedStringFact.self, forKey: .transferFunction)
        yCbCrMatrix = try v.decode(ObservedStringFact.self, forKey: .yCbCrMatrix)
        range = try v.decode(ObservedStringFact.self, forKey: .range)
        projectionKind = try v.decodeIfPresent(ObservedStringFact.self, forKey: .projectionKind) ?? .init(.notExposed)
        viewPackingKind = try v.decodeIfPresent(ObservedStringFact.self, forKey: .viewPackingKind) ?? .init(.notExposed)
        hasLeftStereoEyeView = try v.decodeIfPresent(ObservedBooleanFact.self, forKey: .hasLeftStereoEyeView) ?? .init(.notExposed)
        hasRightStereoEyeView = try v.decodeIfPresent(ObservedBooleanFact.self, forKey: .hasRightStereoEyeView) ?? .init(.notExposed)
        masteringDisplayMetadata = try v.decode(ObservedBooleanFact.self, forKey: .masteringDisplayMetadata)
        contentLightLevelMetadata = try v.decode(ObservedBooleanFact.self, forKey: .contentLightLevelMetadata)
        hvcC = try v.decode(ObservedBooleanFact.self, forKey: .hvcC)
        lhvC = try v.decodeIfPresent(ObservedBooleanFact.self, forKey: .lhvC) ?? .init(.notExposed)
        dvcC = try v.decode(ObservedBooleanFact.self, forKey: .dvcC)
        dvvC = try v.decode(ObservedBooleanFact.self, forKey: .dvvC)
        ambientViewingEnvironment = try v.decode(ObservedBooleanFact.self, forKey: .ambientViewingEnvironment)
    }
}
