// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PhotosShare",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "PhotosShare",
            path: "Sources/PhotosShare"
        ),
        // Makes the small video copies the share streams away from home (see media.py).
        .executableTarget(
            name: "photos-share-video",
            path: "Sources/VideoCopy"
        ),
    ]
)
