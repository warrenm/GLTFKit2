import SwiftUI
import GLTFKit2

@main
struct GLTFViewerApp: App {
    init() {
        // Uncomment this to register the sample Draco decompressor.
        // You must also link against Draco in your target.
        // if let decompressor = NSClassFromString("DracoDecompressor") {
        //     GLTFAsset.dracoDecompressorClassName = NSStringFromClass(decompressor)
        // }
    }

    var body: some Scene {
        DocumentGroup(viewing: GLTFDocument.self) { file in
            ViewerView(url: file.fileURL)
                .id(file.document.id)
        }
        .defaultSize(width: 900, height: 650)
    }
}
