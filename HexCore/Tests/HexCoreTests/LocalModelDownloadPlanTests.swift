import XCTest
@testable import HexCore

final class LocalModelDownloadPlanTests: XCTestCase {
	private func file(_ path: String, _ size: Int64) -> LocalModelFile {
		LocalModelFile(path: path, size: size, sha256: String(repeating: "0", count: 64))
	}

	// Catches: small files being split, or large files fetched as one slow request.
	func testSmallFilesAreWholeAndLargeFilesAreRanges() {
		let chunks = LocalModelDownloadPlan.chunks(for: [file("config.json", 10), file("weights", 25)], chunkSize: 10)
		XCTAssertEqual(chunks.first, LocalModelDownloadChunk(path: "config.json", offset: 0, length: 10, isWholeFile: true))
		let weights = chunks.filter { $0.path == "weights" }
		XCTAssertEqual(weights.map(\.offset), [0, 10, 20])
		XCTAssertEqual(weights.map(\.length), [10, 10, 5])
		XCTAssertTrue(weights.allSatisfy { !$0.isWholeFile })
	}

	// Catches: gaps, overlaps or a missing tail, any of which would corrupt the file (and then
	// fail its checksum after a full download).
	func testRangesTileEveryCatalogFileExactly() {
		for model in LocalModelCatalog.models {
			let chunks = LocalModelDownloadPlan.chunks(for: model.files)
			for file in model.files {
				let parts = chunks.filter { $0.path == file.path }
				var next: Int64 = 0
				for part in parts {
					XCTAssertEqual(part.offset, next, "\(model.id)/\(file.path)")
					XCTAssertGreaterThan(part.length, 0)
					XCTAssertLessThanOrEqual(part.length, LocalModelDownloadPlan.defaultChunkSize)
					next += part.length
				}
				XCTAssertEqual(next, file.size, "\(model.id)/\(file.path)")
			}
			XCTAssertEqual(chunks.reduce(0) { $0 + $1.length }, model.totalBytes)
		}
	}

	// Catches: an off-by-one in the inclusive Range header, which would shift every range by a byte.
	func testRangeHeaderIsInclusive() {
		let chunk = LocalModelDownloadChunk(path: "w", offset: 64, length: 64, isWholeFile: false)
		XCTAssertEqual(LocalModelDownloadPlan.rangeHeader(for: chunk), "bytes=64-127")
	}

	// Catches: fetching from a branch instead of the pinned commit, or a malformed URL.
	func testURLUsesThePinnedRevision() throws {
		let gemma = try XCTUnwrap(LocalModelCatalog.model(id: "gemma4-e4b"))
		XCTAssertEqual(
			LocalModelDownloadPlan.url(for: "model.safetensors", of: gemma).absoluteString,
			"https://huggingface.co/mlx-community/gemma-4-e4b-it-4bit/resolve/475b9088d29754a3379866cf5aeb6b41acd313c2/model.safetensors"
		)
	}
}
