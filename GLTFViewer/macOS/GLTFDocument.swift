import SwiftUI
import UniformTypeIdentifiers
import GLTFKit2

struct GLTFDocument: FileDocument {
    static let readableContentTypes = ["public.gltf", "public.glb", "org.khronos.gltf", "org.khronos.glb"]
        .compactMap { UTType($0) }

    let id = UUID()

    init(configuration: ReadConfiguration) throws {
        // Load from the document URL in the viewer so relative resources resolve.
        guard configuration.file.isRegularFile else { throw CocoaError(.fileReadUnknown) }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        throw CocoaError(.fileWriteNoPermission)
    }

    static func load(url: URL, directory: URL?) async throws -> GLTFAsset {
        var options = [GLTFAssetLoadingOption: Any]()
        options[.assetDirectoryURLKey] = directory
        return try await withCheckedThrowingContinuation { continuation in
            GLTFAsset.load(with: url, options: options) { _, status, asset, error, _ in
                if status == .complete, let asset {
                    continuation.resume(returning: asset)
                } else if status == .error || status == .complete {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile))
                }
            }
        }
    }
}
