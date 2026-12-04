import Foundation
import ImageIO
import UniformTypeIdentifiers

let fixtureRoot = URL(fileURLWithPath: "build/fixtures", isDirectory: true)
let large = CommandLine.arguments.contains("--large")
let directory = fixtureRoot.appendingPathComponent(large ? "photo-album-large" : "photo-album", isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
let standard = [
    ("dog.png", "hangzhou-dog", 30.2741, 120.1551, "2011:06:03 12:00:00"),
    ("cats.png", "hangzhou-cat", 30.2741, 120.1551, "2011:06:03 13:00:00"),
    ("dog.png", "shanghai-dog", 31.2304, 121.4737, "2011:06:03 12:00:00"),
    ("dog.png", "hangzhou-dog-next-day", 30.2741, 120.1551, "2011:06:04 12:00:00")
]
// A distinct capture day keeps the existing four permission and GPS fixtures intact.
// Repeat known pictures to measure indexing scale, not retrieval accuracy.
let fixtures = large ? (0..<144).map { index in
    (["dog.png", "cats.png", "car.jpg"][index % 3], "speed-\(index)", 30.2741, 120.1551,
     "2011:07:14 \(String(format: "%02d:%02d:00", 9 + index / 60, index % 60))")
} : standard

for (filename, output, lat, lon, date) in fixtures {
    let input = fixtureRoot.appendingPathComponent(filename)
    let target = directory.appendingPathComponent(output).appendingPathExtension("jpg")
    guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let destination = CGImageDestinationCreateWithURL(target as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    var metadata: [CFString: Any] = [
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: date],
        kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: lat,
            kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: lon,
            kCGImagePropertyGPSLongitudeRef: "E"
        ]
    ]
    if large { metadata[kCGImageDestinationLossyCompressionQuality] = 0.8 }
    CGImageDestinationAddImage(destination, image, metadata as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}
