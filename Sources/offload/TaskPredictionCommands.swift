import Foundation
import OffloadCore

extension Commands {
    static func taskPrediction(_ args: Args) async throws {
        let usage = "usage: offload task-prediction eval [--synthetic | --personal] [--local-model] [--limit N]"
        guard args.positional == ["eval"], args.switches.isSubset(of: ["synthetic", "personal", "local-model"]),
              !(args.has("synthetic") && args.has("personal")), Set(args.flags.keys).isSubset(of: ["limit"]),
              let limit = Int(args.flags["limit"] ?? "20"), (1...200).contains(limit) else { fail(usage) }

        let paths = AppPaths()
        let personal = args.has("personal")
        let model: (any LanguageModel)?
        if personal || args.has("local-model") {
            let profile = try paths.loadConfig().intent ?? .apple
            guard profile.runsOnThisMac else { fail("the configured intent model must run on this Mac") }
            if profile.provider == .apple {
                let availability = AppleOnDeviceModel.availability
                guard availability.available else { fail("Apple's local model is unavailable: \(availability.reason)") }
            }
            model = try Runtime.makeModel(profile)
        } else {
            model = nil
        }

        let results: [TaskPredictionEvaluation.Result]
        if personal, let model {
            guard FileManager.default.fileExists(atPath: paths.database.path) else { fail("no local Offload database has been created") }
            results = try await TaskPredictionEvaluation.personal(database: paths.database, model: model, limit: limit)
            out("Dataset: unedited, self-authored screen-help submissions from the local database")
        } else {
            results = try await TaskPredictionEvaluation.synthetic(model: model, limit: limit)
            out("Dataset: bundled bilingual smoke fixture")
        }
        out(model.map { "Model: \($0.name) (local)" } ?? "Model: none (local retrieval and presets only)")
        guard (results.first?.cases ?? 0) > 0 else {
            out("No eligible screen-help submissions yet.")
            return
        }
        out("Coverage and ranking score the final suggestions. Top-1 and Top-3 require action, target and required parameters to match.")
        out("Unknown judgments are not credited. Timings replay saved text and exclude screen capture and the judge.")
        for result in results {
            out()
            out(result.strategy.rawValue)
            out("  Covered \(result.covered)/\(result.cases) | Top-1 \(result.top1)/\(result.cases) | Top-3 \(result.top3)/\(result.cases)")
            if model != nil { out("  Cases with a model suggestion \(result.modelCovered)/\(result.cases)") }
            out("  Top-1 action correct \(result.actionCorrect) | wrong target \(result.wrongTarget) | wrong parameters \(result.wrongParameters)")
            out("  Cases with unresolved judgments \(result.ungraded) | first suggestion p95 \(result.firstSuggestionP95.map { String(format: "%.1f ms", $0) } ?? "—")")
        }
    }
}
