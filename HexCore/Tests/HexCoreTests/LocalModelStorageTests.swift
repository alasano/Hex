import CryptoKit
import XCTest
@testable import HexCore

final class LocalModelStorageTests: XCTestCase {
	private var base: URL!

	override func setUpWithError() throws {
		base = FileManager.default.temporaryDirectory
			.appendingPathComponent("LocalModelStorageTests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws {
		try? FileManager.default.removeItem(at: base)
	}

	/// A two-file model whose catalog entry matches `contents`.
	private func fixtureModel(_ contents: [String: Data]) -> LocalModel {
		let files = contents.keys.sorted().map { path in
			LocalModelFile(
				path: path,
				size: Int64(contents[path]!.count),
				sha256: SHA256.hash(data: contents[path]!).map { String(format: "%02x", $0) }.joined()
			)
		}
		return LocalModel(
			id: "fixture", displayName: "Fixture", repo: "owner/fixture-model",
			revision: String(repeating: "a", count: 40), files: files,
			totalBytes: files.reduce(0) { $0 + $1.size }, accuracyStars: 1, speedStars: 1, extraEOSTokens: []
		)
	}

	private let contents: [String: Data] = [
		"config.json": Data("{\"a\":1}".utf8),
		"model.safetensors": Data((0 ..< 4096).map { UInt8($0 % 251) }),
	]

	private func write(_ contents: [String: Data], to folder: URL) throws {
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		for (path, data) in contents {
			try data.write(to: folder.appendingPathComponent(path))
		}
	}

	// Catches: a change to the on-disk layout, which would make every existing download look missing.
	func testLayoutUnderBase() throws {
		let gemma = try XCTUnwrap(LocalModelCatalog.model(id: "gemma4-e4b"))
		XCTAssertEqual(
			LocalModelStorage.modelFolder(for: gemma, in: base).path,
			base.appendingPathComponent("llm/mlx-community/gemma-4-e4b-it-4bit").path
		)
		XCTAssertEqual(LocalModelStorage.temporaryRoot(in: base).lastPathComponent, "llm-tmp")
		let temp = LocalModelStorage.newTemporaryFolder(in: base)
		XCTAssertEqual(temp.deletingLastPathComponent().path, LocalModelStorage.temporaryRoot(in: base).path)
		XCTAssertNotNil(UUID(uuidString: temp.lastPathComponent))
	}

	// Catches: isDownloaded reporting true for a partial download, or false for a complete one.
	func testIsDownloadedNeedsEveryFileAtItsSize() throws {
		let model = fixtureModel(contents)
		let folder = LocalModelStorage.modelFolder(for: model, in: base)
		XCTAssertFalse(LocalModelStorage.isDownloaded(model, in: folder), "no folder")

		try write(contents, to: folder)
		XCTAssertTrue(LocalModelStorage.isDownloaded(model, in: folder))

		try Data("short".utf8).write(to: folder.appendingPathComponent("model.safetensors"))
		XCTAssertFalse(LocalModelStorage.isDownloaded(model, in: folder), "wrong size")

		try FileManager.default.removeItem(at: folder.appendingPathComponent("model.safetensors"))
		XCTAssertFalse(LocalModelStorage.isDownloaded(model, in: folder), "missing file")
	}

	// Catches: a folder where a file should be counting as present. The catalog size is set to the
	// directory's own reported size, so only the regular-file check can reject it.
	func testIsDownloadedRejectsADirectoryInPlaceOfAFile() throws {
		let folder = LocalModelStorage.modelFolder(for: fixtureModel(["weights": Data()]), in: base)
		let weights = folder.appendingPathComponent("weights")
		try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: true)
		let directorySize = try XCTUnwrap(
			(FileManager.default.attributesOfItem(atPath: weights.path)[.size] as? NSNumber)?.int64Value)
		let model = LocalModel(
			id: "fixture", displayName: "Fixture", repo: "owner/fixture-model",
			revision: String(repeating: "a", count: 40),
			files: [LocalModelFile(path: "weights", size: directorySize, sha256: String(repeating: "0", count: 64))],
			totalBytes: directorySize, accuracyStars: 1, speedStars: 1, extraEOSTokens: []
		)
		XCTAssertFalse(LocalModelStorage.isDownloaded(model, in: folder))
	}

	// Catches: verification passing a file whose size is right but whose bytes differ.
	func testVerifyRejectsOneChangedByte() throws {
		let model = fixtureModel(contents)
		let folder = base.appendingPathComponent("candidate")
		try write(contents, to: folder)
		XCTAssertNoThrow(try LocalModelStorage.verify(model, in: folder))

		var corrupted = contents["model.safetensors"]!
		corrupted[2000] ^= 0x01
		try corrupted.write(to: folder.appendingPathComponent("model.safetensors"))
		XCTAssertTrue(LocalModelStorage.isDownloaded(model, in: folder), "same size, so the cheap check passes")
		XCTAssertThrowsError(try LocalModelStorage.verify(model, in: folder)) { error in
			XCTAssertEqual(error as? LocalModelVerificationError, .checksumMismatch(path: "model.safetensors"))
		}
	}

	// Catches: verification passing a missing or truncated file.
	func testVerifyReportsMissingAndShortFiles() throws {
		let model = fixtureModel(contents)
		let folder = base.appendingPathComponent("candidate")
		try write(["config.json": contents["config.json"]!], to: folder)
		XCTAssertThrowsError(try LocalModelStorage.verify(model, in: folder)) { error in
			XCTAssertEqual(error as? LocalModelVerificationError, .missingFile(path: "model.safetensors"))
		}

		try Data(count: 10).write(to: folder.appendingPathComponent("model.safetensors"))
		XCTAssertThrowsError(try LocalModelStorage.verify(model, in: folder)) { error in
			XCTAssertEqual(error as? LocalModelVerificationError, .sizeMismatch(path: "model.safetensors", expected: 4096, actual: 10))
		}
	}

	// Catches: a hashing bug (wrong encoding, block handling) that would reject every real download.
	func testSHA256MatchesKnownVectorAcrossBlocks() throws {
		let small = base.appendingPathComponent("abc")
		try Data("abc".utf8).write(to: small)
		XCTAssertEqual(
			try LocalModelStorage.sha256(of: small),
			"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
		)

		// Larger than one 16 MB read block.
		let large = base.appendingPathComponent("large")
		let data = Data((0 ..< (17 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
		try data.write(to: large)
		let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
		XCTAssertEqual(try LocalModelStorage.sha256(of: large), expected)
	}
}
