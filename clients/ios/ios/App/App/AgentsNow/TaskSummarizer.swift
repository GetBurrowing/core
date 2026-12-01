import Foundation

#if canImport(FoundationModels)
    import FoundationModels
#endif

/// One task an Agents now row names: the summary's input. The title and
/// brief stay on the device and are never logged.
struct TaskSummaryInput: Equatable {
    let taskID: String
    let title: String
    let brief: String?
}

/// The on-device language model, behind a seam so tests can stand in for it.
protocol TaskSummaryModel {
    /// False without Apple Intelligence, before the model is ready, or on a
    /// device that cannot run it.
    var isAvailable: Bool { get }
    func summarize(title: String, brief: String?) async throws -> String
}

/// No model: Agents now shows the server's short label (progressive
/// enhancement; nothing depends on the summary).
struct NoTaskSummaryModel: TaskSummaryModel {
    var isAvailable: Bool { false }
    func summarize(title: String, brief: String?) async throws -> String { "" }
}

/// Agents now's 2 to 4 word labels (device rev 5): the sponsor's "widgets" for a
/// long iOS widgets title. Runs in the APP (never the widget extension) on
/// launch, on a background refresh, and whenever the app reads the feed;
/// writes `TaskSummaryCache`, which the widget reads. Logs counts only.
struct TaskSummarizer {
    struct Outcome: Equatable {
        var cached = 0
        var written = 0
        var failed = 0
        var unavailable = false
    }

    let model: TaskSummaryModel
    let cache: TaskSummaryCache

    func run(_ inputs: [TaskSummaryInput]) async -> Outcome {
        var outcome = Outcome()
        let missing = inputs.filter { cache.summary(taskID: $0.taskID, title: $0.title) == nil }
        outcome.cached = inputs.count - missing.count
        guard !missing.isEmpty else { return outcome }
        guard model.isAvailable else {
            outcome.unavailable = true
            return outcome
        }
        for input in missing {
            let brief = input.brief.map { String($0.prefix(Self.briefLimit)) }
            guard let raw = try? await model.summarize(title: input.title, brief: brief),
                let label = Self.clean(raw)
            else {
                outcome.failed += 1
                continue
            }
            cache.store(label, taskID: input.taskID, title: input.title)
            outcome.written += 1
        }
        return outcome
    }

    static let briefLimit = 300

    /// Lowercase, letters, digits, spaces and hyphens only, at most 4 words
    /// and 28 characters; nil when nothing usable is left.
    static func clean(_ raw: String) -> String? {
        let firstLine = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let kept = firstLine.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" ? Character(scalar) : " "
        }
        let words = String(kept).split(separator: " ").prefix(4)
        var label = words.joined(separator: " ")
        while label.count > 28, let space = label.lastIndex(of: " ") { label = String(label[..<space]) }
        guard !label.isEmpty, label.count <= 28 else { return nil }
        return label
    }

    /// The model the app uses: Foundation Models where the OS has it.
    static func systemModel() -> TaskSummaryModel {
        #if canImport(FoundationModels)
            if #available(iOS 26, *) { return FoundationTaskSummaryModel() }
        #endif
        return NoTaskSummaryModel()
    }
}

#if canImport(FoundationModels)
    @available(iOS 26, *)
    @Generable
    struct TaskSummaryLabel {
        @Guide(description: "A 2 to 4 word lowercase noun phrase naming what the task is about")
        var label: String
    }

    /// Apple's on-device model (Foundation Models, iOS 26).
    @available(iOS 26, *)
    struct FoundationTaskSummaryModel: TaskSummaryModel {
        var isAvailable: Bool {
            if case .available = SystemLanguageModel.default.availability { return true }
            return false
        }

        static let instructions = """
            You name a software task in 2 to 4 lowercase words: a short noun phrase saying \
            what it is about. Never name a person or an agent, never add punctuation.
            Examples:
            Title: iOS widgets: Waiting on you, Voice mic, Blocked, Recent, Shipped today -> widgets
            Title: Fix calendar landscape layout on iPad -> calendar landscape fix
            Title: Deploy gate refuses wrong-repo payloads -> deploy gate payloads
            Title: Email privacy: hide addresses from agents -> email privacy
            Title: Android widget briefing counts -> android briefing widget
            """

        func summarize(title: String, brief: String?) async throws -> String {
            let session = LanguageModelSession(instructions: Self.instructions)
            var prompt = "Title: \(title)"
            if let brief, !brief.isEmpty { prompt += "\nDetails: \(brief)" }
            let response = try await session.respond(to: prompt, generating: TaskSummaryLabel.self)
            return response.content.label
        }
    }
#endif
