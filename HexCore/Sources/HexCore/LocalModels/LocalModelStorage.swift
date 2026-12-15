import CryptoKit
import Foundation

/// Why a model folder failed verification against its catalog entry.
public enum LocalModelVerificationError: Error, Equatable, LocalizedError {
	case missingFile(path: String)
	case sizeMismatch(path: String, expected: Int64, actual: Int64)
	case checksumMismatch(path: String)

	public var errorDescription: String? {
		switch self {
		case let .missingFile(path):
			return "Model file missing: \(path)"
		case let .sizeMismatch(path, expected, actual):
			return "Model file \(path) has \(actual) bytes, expected \(expected)"
		case let .checksumMismatch(path):
			return "Model file \(path) failed its checksum"
		}
	}
}

/// Where local LLMs live on disk, and the checks that a folder holds exactly a catalog model.
///
/// Layout, under the app's `Application Support/com.alasano.Hex` folder (`base`):
/// - `llm/<repo>/<file>`: a verified model, e.g. `llm/mlx-community/gemma-4-e4b-it-4bit/config.json`.
/// - `llm-tmp/<uuid>/<file>`: a download in progress. It is moved to `llm/<repo>/` only after
///   every file has passed its SHA-256 check, so `llm/` never holds a partial or unverified model.
public enum LocalModelStorage {
	public static func modelsRoot(in base: URL) -> URL {
		base.appendingPathComponent("llm", isDirectory: true)
	}

	public static func temporaryRoot(in base: URL) -> URL {
		base.appendingPathComponent("llm-tmp", isDirectory: true)
	}

	/// `llm/<repo>/`. The repo's `owner/name` becomes two folder levels.
	public static func modelFolder(for model: LocalModel, in base: URL) -> URL {
		modelsRoot(in: base).appendingPathComponent(model.repo, isDirectory: true)
	}

	/// A new, not yet created, `llm-tmp/<uuid>/` folder for one download.
	public static func newTemporaryFolder(in base: URL) -> URL {
		temporaryRoot(in: base).appendingPathComponent(UUID().uuidString, isDirectory: true)
	}

	/// Folders in `llm-tmp/` that no running download owns, which a crash or force quit left
	/// behind. Compared by folder name, so a trailing slash on either URL doesn't matter.
	public static func staleTemporaryFolders(_ existing: [URL], active: [URL]) -> [URL] {
		let owned = Set(active.map(\.lastPathComponent))
		return existing.filter { !owned.contains($0.lastPathComponent) }
	}

	/// Every catalog file is present with its catalog size. No hashing: this runs whenever the
	/// UI asks, and the files were hashed once before the folder was moved into place.
	public static func isDownloaded(_ model: LocalModel, in folder: URL, fileManager: FileManager = .default) -> Bool {
		model.files.allSatisfy { file in
			size(of: folder.appendingPathComponent(file.path), fileManager: fileManager) == file.size
		}
	}

	/// Checks every catalog file in `folder`: present, the catalog size, the catalog SHA-256.
	/// Sizes are checked for all files before any hashing, so a short file fails fast.
	public static func verify(_ model: LocalModel, in folder: URL, fileManager: FileManager = .default) throws {
		for file in model.files {
			let url = folder.appendingPathComponent(file.path)
			guard let actual = size(of: url, fileManager: fileManager) else {
				throw LocalModelVerificationError.missingFile(path: file.path)
			}
			guard actual == file.size else {
				throw LocalModelVerificationError.sizeMismatch(path: file.path, expected: file.size, actual: actual)
			}
		}
		for file in model.files {
			try Task.checkCancellation()
			let digest = try sha256(of: folder.appendingPathComponent(file.path))
			guard digest == file.sha256 else {
				throw LocalModelVerificationError.checksumMismatch(path: file.path)
			}
		}
	}

	/// Lowercase hex SHA-256 of a file, read in 16 MB blocks so large weights don't load into memory.
	public static func sha256(of url: URL) throws -> String {
		let handle = try FileHandle(forReadingFrom: url)
		defer { try? handle.close() }
		var hasher = SHA256()
		while true {
			let block = try autoreleasepool { try handle.read(upToCount: 16 * 1024 * 1024) }
			guard let block, !block.isEmpty else { break }
			hasher.update(data: block)
		}
		return hasher.finalize().map { String(format: "%02x", $0) }.joined()
	}

	private static func size(of url: URL, fileManager: FileManager) -> Int64? {
		guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
		      attributes[.type] as? FileAttributeType == .typeRegular
		else { return nil }
		return (attributes[.size] as? NSNumber)?.int64Value
	}
}
