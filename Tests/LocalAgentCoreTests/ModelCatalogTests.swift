import XCTest

@testable import LocalAgentCore

final class ModelCatalogTests: XCTestCase {
    let gib: UInt64 = 1_073_741_824

    func testBundledCatalogLoadsAndIsConsistent() throws {
        let catalog = try ModelCatalog.bundled()
        XCTAssertFalse(catalog.models.isEmpty)
        XCTAssertEqual(catalog.budgetFraction, 0.6, accuracy: 0.0001)
        let ids = Set(catalog.models.map(\.id))
        XCTAssertEqual(ids.count, catalog.models.count, "duplicate model ids")
        for tier in catalog.tiers {
            XCTAssertTrue(ids.contains(tier.default), "tier \(tier.memoryGB) default \(tier.default) missing from models")
            for alternative in tier.alternatives {
                XCTAssertTrue(ids.contains(alternative), "\(alternative) missing from models")
            }
        }
    }

    func testEachTierDefaultFitsItsOwnBudget() throws {
        let catalog = try ModelCatalog.bundled()
        for tier in catalog.tiers {
            let recommendation = try XCTUnwrap(catalog.recommend(memoryBytes: UInt64(tier.memoryGB) * gib))
            XCTAssertEqual(recommendation.model.id, tier.default, "tier \(tier.memoryGB) GB")
            let needed = recommendation.model.memoryGB(context: recommendation.context, overheadGB: catalog.overheadGB)
            XCTAssertLessThanOrEqual(needed, recommendation.budgetGB + 0.001)
            XCTAssertGreaterThanOrEqual(recommendation.context, 4096)
        }
    }

    func testIntermediateMemorySizesUseLowerTier() throws {
        let catalog = try ModelCatalog.bundled()
        XCTAssertEqual(catalog.recommend(memoryBytes: 24 * gib)?.tierGB, 16)
        XCTAssertEqual(catalog.recommend(memoryBytes: 36 * gib)?.tierGB, 32)
        XCTAssertEqual(catalog.recommend(memoryBytes: 48 * gib)?.tierGB, 32)
        XCTAssertEqual(catalog.recommend(memoryBytes: 96 * gib)?.tierGB, 64)
        XCTAssertEqual(catalog.recommend(memoryBytes: 192 * gib)?.tierGB, 128)
    }

    func testSmallMacFallsBackToSmallestModel() throws {
        let catalog = try ModelCatalog.bundled()
        let recommendation = try XCTUnwrap(catalog.recommend(memoryBytes: 8 * gib))
        XCTAssertEqual(recommendation.tierGB, 0)
        XCTAssertLessThanOrEqual(
            recommendation.model.memoryGB(context: recommendation.context, overheadGB: catalog.overheadGB),
            recommendation.budgetGB)
        XCTAssertNil(catalog.recommend(memoryBytes: 2 * gib))
    }

    func testUnavailableDefaultFallsBackToAlternative() throws {
        let catalog = try ModelCatalog.bundled()
        let tier = try XCTUnwrap(catalog.tiers.first { $0.memoryGB == 32 })
        let recommendation = try XCTUnwrap(catalog.recommend(memoryBytes: 32 * gib, unavailable: [tier.default]))
        XCTAssertNotEqual(recommendation.model.id, tier.default)
        XCTAssertTrue(tier.alternatives.contains(recommendation.model.id))
    }

    func testFittingContextShrinksWithBudget() throws {
        let catalog = try ModelCatalog.bundled()
        let model = try XCTUnwrap(catalog.models.first { $0.weightsGB > 10 })
        let roomy = catalog.fittingContext(for: model, budgetGB: model.weightsGB + catalog.overheadGB + 100)
        XCTAssertEqual(roomy, model.defaultContext)
        XCTAssertNil(catalog.fittingContext(for: model, budgetGB: model.weightsGB))
        if let tight = catalog.fittingContext(for: model, budgetGB: model.weightsGB + catalog.overheadGB + model.kvGB(context: 8192)) {
            XCTAssertLessThanOrEqual(tight, 8192)
            XCTAssertEqual(tight % 4096, 0)
        }
    }

    func testEveryModelDescribesItselfForTheLibrary() throws {
        let catalog = try ModelCatalog.bundled()
        for model in catalog.models {
            XCTAssertNotNil(model.architecture, "\(model.id) has no architecture")
            XCTAssertNotNil(model.maker, "\(model.id) has no maker")
            XCTAssertFalse(model.summary?["en"]?.isEmpty ?? true, "\(model.id) has no English summary")
            XCTAssertFalse(model.summary?["sv"]?.isEmpty ?? true, "\(model.id) has no Swedish summary")
            XCTAssertTrue(model.verified, "\(model.id) was not checked on Hugging Face")
            XCTAssertGreaterThan(model.weightsGB, 1)
        }
    }

    func testSummaryFollowsTheAppLanguage() throws {
        let catalog = try ModelCatalog.bundled()
        let model = try XCTUnwrap(catalog.models.first)
        XCTAssertEqual(model.summary(preferring: ["sv"]), model.summary?["sv"])
        XCTAssertEqual(model.summary(preferring: ["sv-SE", "en"]), model.summary?["sv"])
        XCTAssertEqual(model.summary(preferring: ["nb", "da"]), model.summary?["en"], "falls back to English")
        var bare = model
        bare.summary = nil
        XCTAssertNil(bare.summary(preferring: ["sv"]))
    }

    func testModelsTheEngineCannotRunAreNeverRecommended() throws {
        let catalog = try ModelCatalog.bundled()
        let qwen4 = try XCTUnwrap(catalog.models.first { $0.architecture == "qwen4_moe" })
        let withoutQwen4: (String) -> Bool = { $0 != "qwen4_moe" }
        XCTAssertFalse(qwen4.isRunnable(supports: withoutQwen4))
        XCTAssertTrue(qwen4.isRunnable(supports: { _ in true }))

        // Even when every other candidate on a 128 GB Mac is ruled out, Qwen4 isn't picked.
        let others = Set(catalog.models.map(\.id)).subtracting([qwen4.id])
        let none = catalog.recommend(memoryBytes: 128 * gib, unavailable: others, supports: withoutQwen4)
        XCTAssertNil(none)
        let picked = catalog.recommend(memoryBytes: 128 * gib, unavailable: others)
        XCTAssertEqual(picked?.model.id, qwen4.id, "supported once the engine knows qwen4_moe")

        // An unsupported default falls back to an alternative of the same tier.
        let tier = try XCTUnwrap(catalog.tiers.first { $0.memoryGB == 64 })
        let defaultArchitecture = try XCTUnwrap(catalog.model(id: tier.default)?.architecture)
        let fallback = try XCTUnwrap(
            catalog.recommend(memoryBytes: 64 * gib, supports: { $0 != defaultArchitecture && $0 != "qwen4_moe" }))
        XCTAssertTrue(tier.alternatives.contains(fallback.model.id))
        XCTAssertNotEqual(fallback.model.architecture, defaultArchitecture)
        XCTAssertFalse(fallback.alternatives.contains { $0.architecture == defaultArchitecture || $0.id == qwen4.id })
    }

    func testA24GBMacGetsGemmaAndSeveralAlternatives() throws {
        let catalog = try ModelCatalog.bundled()
        let recommendation = try XCTUnwrap(catalog.recommend(memoryBytes: 24 * gib))
        XCTAssertEqual(recommendation.model.id, "mlx-community/gemma-4-12B-it-4bit")
        let alternatives = Set(recommendation.alternatives.map(\.id))
        XCTAssertTrue(alternatives.contains("mlx-community/Qwen3.5-9B-4bit"))
        XCTAssertTrue(alternatives.contains("lmstudio-community/NVIDIA-Nemotron-3.5-Bolt-E4B-MLX-4bit"))
        XCTAssertTrue(alternatives.contains("mlx-community/gpt-oss-20b-MXFP4-Q8"), "fits in 24 GB, not in 16 GB")
        XCTAssertFalse(
            try XCTUnwrap(catalog.recommend(memoryBytes: 16 * gib)).alternatives.contains { $0.id.contains("gpt-oss") })
        // Qwen4 needs far more memory than a 24 GB Mac has.
        let qwen4 = try XCTUnwrap(catalog.models.first { $0.architecture == "qwen4_moe" })
        XCTAssertNil(catalog.fittingContext(for: qwen4, budgetGB: catalog.budgetGB(memoryBytes: 24 * gib)))
    }

    func testArchitectureIsReadFromConfig() throws {
        let config = #"{"model_type": "qwen4_moe", "text_config": {"model_type": "qwen4_moe_text"}}"#
        XCTAssertEqual(ModelDirectoryInfo.architecture(fromConfig: Data(config.utf8)), "qwen4_moe")
        XCTAssertNil(ModelDirectoryInfo.architecture(fromConfig: Data(#"{"architectures": ["X"]}"#.utf8)))
        XCTAssertNil(ModelDirectoryInfo.architecture(fromConfig: Data(#"{"model_type": ""}"#.utf8)))
        XCTAssertNil(ModelDirectoryInfo.architecture(fromConfig: Data("not json".utf8)))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertNil(ModelDirectoryInfo.architecture(in: directory))
        try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))
        XCTAssertEqual(ModelDirectoryInfo.architecture(in: directory), "qwen4_moe")
    }

    func testUnsupportedArchitectureErrorSaysWhatToDo() {
        let message = DownloadError.unsupportedArchitecture(repo: "org/model", modelType: "qwen4_moe").errorDescription ?? ""
        XCTAssertTrue(message.contains("qwen4_moe"))
        XCTAssertTrue(message.contains("Nothing was downloaded"))
    }

    func testDownloaderFileFilterAndTreeParsing() throws {
        XCTAssertTrue(ModelDownloader.isNeeded("model-00001-of-00004.safetensors"))
        XCTAssertTrue(ModelDownloader.isNeeded("config.json"))
        XCTAssertTrue(ModelDownloader.isNeeded("tokenizer.json"))
        XCTAssertTrue(ModelDownloader.isNeeded("chat_template.jinja"))
        XCTAssertFalse(ModelDownloader.isNeeded("README.md"))
        XCTAssertFalse(ModelDownloader.isNeeded(".gitattributes"))
        XCTAssertFalse(ModelDownloader.isNeeded("pytorch_model.bin"))
        XCTAssertFalse(ModelDownloader.isNeeded("original/consolidated.safetensors"))
        XCTAssertFalse(ModelDownloader.isNeeded("model.gguf"))

        let tree = """
            [{"type":"file","path":"config.json","size":1234,"oid":"abc"},
             {"type":"directory","path":"original","size":0},
             {"type":"file","path":"model.safetensors","size":99,"oid":"def","lfs":{"oid":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","size":5000000000}}]
            """
        let files = try ModelDownloader.parseTree(Data(tree.utf8))
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(files[1].size, 5_000_000_000)
        XCTAssertEqual(files[1].sha256, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertNil(files[0].sha256)

        let link = "<https://huggingface.co/api/models/x/y/tree/main?cursor=abc>; rel=\"next\""
        XCTAssertEqual(ModelDownloader.nextLink(link)?.absoluteString, "https://huggingface.co/api/models/x/y/tree/main?cursor=abc")
        XCTAssertNil(ModelDownloader.nextLink(nil))
    }
}
