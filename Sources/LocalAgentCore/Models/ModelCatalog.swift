import Foundation

/// One downloadable model.
public struct CatalogModel: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var displayName: String
    public var family: String
    public var parameters: String
    public var quantization: String
    /// Approximate download and in-memory size of the weights.
    public var weightsGB: Double
    /// Rough KV-cache size for 32k tokens of context (estimate; depends on the architecture).
    public var kvGBPer32kTokens: Double
    public var defaultContext: Int
    public var license: String
    public var thinking: Bool
    /// True when the repository, its size and its architecture were checked on Hugging Face when
    /// the catalog was written. It doesn't mean the model was evaluated in Personal AI.
    public var verified: Bool
    /// Technical notes (shown with technical details on).
    public var notes: String
    /// The Hugging Face `model_type` from `config.json`. The engine must support it; a model
    /// whose architecture it doesn't know yet is listed but can't be downloaded.
    public var architecture: String?
    /// Who made the model ("Google", "Qwen (Alibaba)", …).
    public var maker: String?
    /// One plain sentence per language code ("en", "sv") on what the model is good for.
    public var summary: [String: String]?

    /// The summary in the first of `languages` that has one, then English.
    public func summary(preferring languages: [String]) -> String? {
        guard let summary else { return nil }
        for language in languages + ["en"] {
            let code = String(language.prefix(2)).lowercased()
            if let text = summary[code] { return text }
        }
        return nil
    }

    /// False when `supports` says the engine doesn't know this model's architecture.
    public func isRunnable(supports: (String) -> Bool) -> Bool {
        architecture.map(supports) ?? true
    }

    public func kvGB(context: Int) -> Double {
        kvGBPer32kTokens * Double(context) / 32_768
    }

    /// Memory needed at `context` tokens: weights + KV cache + overhead.
    public func memoryGB(context: Int, overheadGB: Double) -> Double {
        weightsGB + kvGB(context: context) + overheadGB
    }
}

public struct CatalogTier: Sendable, Hashable, Codable {
    public var memoryGB: Int
    public var `default`: String
    public var alternatives: [String]
}

public struct ModelRecommendation: Sendable, Hashable {
    public var tierGB: Int
    public var model: CatalogModel
    /// Context length that fits the memory budget (≤ the model's default).
    public var context: Int
    public var alternatives: [CatalogModel]
    public var budgetGB: Double
    public var explanation: String
}

/// The bundled model catalog (Resources/model-catalog.json) and the selection rule:
/// weights + KV cache + overhead must fit in `budgetFraction` of unified memory.
public struct ModelCatalog: Sendable, Hashable, Codable {
    public var version: Int
    public var updated: String
    public var budgetFraction: Double
    public var overheadGB: Double
    public var tiers: [CatalogTier]
    public var models: [CatalogModel]

    public static func bundled() throws -> ModelCatalog {
        guard let url = Bundle.module.url(forResource: "model-catalog", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try load(from: Data(contentsOf: url))
    }

    public static func load(from data: Data) throws -> ModelCatalog {
        try JSONDecoder().decode(ModelCatalog.self, from: data)
    }

    public func model(id: String) -> CatalogModel? {
        models.first { $0.id == id }
    }

    public func budgetGB(memoryBytes: UInt64) -> Double {
        Double(memoryBytes) / 1_073_741_824 * budgetFraction
    }

    /// Largest context (a multiple of 4096, at least 4096) at which `model` fits the budget, or nil.
    public func fittingContext(for model: CatalogModel, budgetGB: Double) -> Int? {
        let available = budgetGB - model.weightsGB - overheadGB
        guard available > 0 else { return nil }
        let perToken = model.kvGBPer32kTokens / 32_768
        let maxTokens = perToken > 0 ? Int(available / perToken) : model.defaultContext
        let context = min(model.defaultContext, (maxTokens / 4096) * 4096)
        return context >= 4096 ? context : nil
    }

    /// Picks the best model for a Mac with `memoryBytes` of unified memory.
    ///
    /// The highest tier at or below the machine's memory is tried first; if its default does not
    /// fit the budget, its alternatives and then lower tiers are tried. `unavailable` lists repos
    /// that turned out not to exist (checked at run time). Models whose architecture `supports`
    /// rejects are never recommended.
    public func recommend(
        memoryBytes: UInt64, unavailable: Set<String> = [], supports: (String) -> Bool = { _ in true }
    ) -> ModelRecommendation? {
        let memoryGB = Double(memoryBytes) / 1_073_741_824
        let budget = budgetGB(memoryBytes: memoryBytes)
        let unavailable = unavailable.union(models.filter { !$0.isRunnable(supports: supports) }.map(\.id))
        // Small tolerance: a "16 GB" Mac reports slightly less than 16 GiB on some systems.
        let eligible = tiers.sorted { $0.memoryGB > $1.memoryGB }.filter { Double($0.memoryGB) <= memoryGB + 0.5 }
        for tier in eligible {
            for candidateID in [tier.default] + tier.alternatives where !unavailable.contains(candidateID) {
                guard let model = model(id: candidateID), let context = fittingContext(for: model, budgetGB: budget) else {
                    continue
                }
                let alternatives = ([tier.default] + tier.alternatives)
                    .filter { $0 != model.id && !unavailable.contains($0) }
                    .compactMap { self.model(id: $0) }
                    .filter { fittingContext(for: $0, budgetGB: budget) != nil }
                let needed = String(format: "%.1f", model.memoryGB(context: context, overheadGB: overheadGB))
                let explanation =
                    "\(model.displayName) needs about \(needed) GB with a \(context / 1024)k context, within the "
                    + String(format: "%.1f GB budget (%.0f%% of %.0f GB).", budget, budgetFraction * 100, memoryGB)
                return ModelRecommendation(
                    tierGB: tier.memoryGB, model: model, context: context, alternatives: alternatives, budgetGB: budget,
                    explanation: explanation)
            }
        }
        // Below the smallest tier: the smallest model that fits at all.
        let fallback = models.filter { !unavailable.contains($0.id) }.sorted { $0.weightsGB < $1.weightsGB }
        for model in fallback {
            if let context = fittingContext(for: model, budgetGB: budget) {
                return ModelRecommendation(
                    tierGB: 0, model: model, context: context, alternatives: [], budgetGB: budget,
                    explanation: "This Mac has little memory; \(model.displayName) is the only model that fits.")
            }
        }
        return nil
    }
}

/// Facts about this Mac used for the recommendation.
public struct HardwareInfo: Sendable, Hashable {
    public var memoryBytes: UInt64
    public var chip: String
    public var isAppleSilicon: Bool
    public var freeDiskBytes: Int64?

    public static func current(diskPath: URL? = nil) -> HardwareInfo {
        let memory = ProcessInfo.processInfo.physicalMemory
        var chip = "Unknown"
        var appleSilicon = false
        #if canImport(Darwin)
            chip = sysctlString("machdep.cpu.brand_string") ?? "Unknown"
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            if sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 { appleSilicon = value == 1 }
        #endif
        return HardwareInfo(
            memoryBytes: memory, chip: chip, isAppleSilicon: appleSilicon,
            freeDiskBytes: freeDiskSpace(at: diskPath ?? FileManager.default.homeDirectoryForCurrentUser))
    }

    public var memoryGB: Double { Double(memoryBytes) / 1_073_741_824 }

    #if canImport(Darwin)
        static func sysctlString(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
            return String(cString: buffer)
        }
    #endif

    public static func freeDiskSpace(at url: URL) -> Int64? {
        #if os(macOS)
            if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
                let capacity = values.volumeAvailableCapacityForImportantUsage
            {
                return capacity
            }
        #endif
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }
}
