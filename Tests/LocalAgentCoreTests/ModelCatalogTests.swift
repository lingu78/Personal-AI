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
