import Foundation

/// One HTTP request of a model download: a whole small file, or a byte range of a large one.
public struct LocalModelDownloadChunk: Equatable, Sendable {
	public let path: String
	public let offset: Int64
	public let length: Int64
	/// The chunk is the whole file: fetch it with a plain GET, no `Range` header.
	public let isWholeFile: Bool
}

/// Splits a model's files into requests that can run in parallel.
///
/// Hugging Face serves large files through its Xet bridge CDN, which sends bytes it doesn't have
/// cached at about 3 MB/s per request (measured in phase 2). Parallel range requests add up, so
/// large files are fetched as several ranges at once.
public enum LocalModelDownloadPlan {
	/// 64 MiB: at the cold per-request rate one range takes about 20 s, short enough that the last
	/// few ranges of a file don't leave the other connections idle for long.
	public static let defaultChunkSize: Int64 = 64 * 1024 * 1024

	/// Files up to `chunkSize` become one whole-file chunk. Larger files become consecutive ranges
	/// of `chunkSize` bytes, the last one shorter. Order: catalog file order, then offset.
	public static func chunks(for files: [LocalModelFile], chunkSize: Int64 = defaultChunkSize) -> [LocalModelDownloadChunk] {
		precondition(chunkSize > 0)
		var chunks: [LocalModelDownloadChunk] = []
		for file in files {
			if file.size <= chunkSize {
				chunks.append(LocalModelDownloadChunk(path: file.path, offset: 0, length: file.size, isWholeFile: true))
				continue
			}
			var offset: Int64 = 0
			while offset < file.size {
				let length = min(chunkSize, file.size - offset)
				chunks.append(LocalModelDownloadChunk(path: file.path, offset: offset, length: length, isWholeFile: false))
				offset += length
			}
		}
		return chunks
	}

	/// `https://huggingface.co/<repo>/resolve/<revision>/<path>`: the file at the pinned commit.
	public static func url(for path: String, of model: LocalModel) -> URL {
		var url = URL(string: "https://huggingface.co")!
		for component in model.repo.split(separator: "/") {
			url.appendPathComponent(String(component))
		}
		url.appendPathComponent("resolve")
		url.appendPathComponent(model.revision)
		for component in path.split(separator: "/") {
			url.appendPathComponent(String(component))
		}
		return url
	}

	/// The `Range` header value for a partial chunk: `bytes=<first>-<last>`, inclusive.
	public static func rangeHeader(for chunk: LocalModelDownloadChunk) -> String {
		"bytes=\(chunk.offset)-\(chunk.offset + chunk.length - 1)"
	}
}
