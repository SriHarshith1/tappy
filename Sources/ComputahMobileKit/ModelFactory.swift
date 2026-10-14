import Foundation
import ComputahMobileCore

/// Builds the decision model Hands uses from `ModelSettings`.
public enum ModelFactory {
    public enum Failure: Error, LocalizedError {
        case missing(String)
        public var errorDescription: String? {
            switch self { case .missing(let what): "Set \(what) in Computah's settings first." }
        }
    }

    public static func make(_ settings: ModelSettings) throws -> any ChoiceModel {
        let primary: any ChoiceModel
        switch settings.primary {
        case .jev:
            guard let key = settings.jevKey, !key.isEmpty else { throw Failure.missing("a TypeSafe API key") }
            primary = SystemOneClient.jev(apiKey: key)
        case .kev:
            guard let url = settings.kevURL else { throw Failure.missing("the Kev server address") }
            primary = SystemOneClient.kev(baseURL: url)
        case .local:
            return LocalChoiceModel()
        }
        guard settings.localFallback, LocalChoiceModel.isAvailable else { return primary }
        return FallbackChoiceModel(primary: primary, fallback: LocalChoiceModel())
    }
}
