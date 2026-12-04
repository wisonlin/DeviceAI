import AVFoundation
import UIKit
import CoreImage

private final class CaptionBitmapCache: @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?
    private var cached: CIImage?

    func image(_ caption: Subtitle, canvas: CGSize) -> CIImage? {
        lock.lock(); defer { lock.unlock() }
        let nextKey = "\(caption.id)-\(canvas.width)"
        if key == nextKey { return cached }
        let width = floor(canvas.width * 0.86)
        let font = UIFont.systemFont(ofSize: max(22, min(54, canvas.width * 0.042)), weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center; paragraph.lineSpacing = 5
        let text = NSAttributedString(string: caption.text, attributes: [
            .font: font, .foregroundColor: UIColor.white, .paragraphStyle: paragraph
        ])
        let measured = text.boundingRect(with: CGSize(width: width - 32, height: canvas.height * 0.6),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let height = ceil(measured.height) + 24
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = false
        let bitmap = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in
            UIColor.black.withAlphaComponent(0.7).setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: width, height: height), cornerRadius: 12).fill()
            text.draw(with: CGRect(x: 16, y: 12, width: width - 32, height: height - 24),
                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        guard let cgImage = bitmap.cgImage else { return nil }
        cached = CIImage(cgImage: cgImage); key = nextKey
        return cached
    }
}

enum CaptionVideoExporter {
    static func export(video: URL, captions: [Subtitle], name: String,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let asset = AVURLAsset(url: video)
        guard !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
            throw DeviceAIError.message("这个项目只有音频，可以分享字幕文件或文字稿。")
        }
        let duration = try await asset.load(.duration)
        let cues = SubtitleCodec.clipped(captions, duration: duration.seconds)
        let cache = CaptionBitmapCache()
        let context = InferenceExecution.backgroundSafe ? CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false]) : nil
        // Core Image overlays avoid Core Animation's display-server dependency
        // and allocate only the current caption, even for a long recording.
        let composition = AVVideoComposition(asset: asset, applyingCIFiltersWithHandler: { request in
            let source = request.sourceImage
            let time = request.compositionTime.seconds
            guard let caption = cues.first(where: { time >= $0.start && time < $0.end }),
                  let bitmap = cache.image(caption, canvas: source.extent.size) else {
                request.finish(with: source, context: context); return
            }
            let position = CGAffineTransform(translationX: source.extent.midX - bitmap.extent.width / 2,
                                             y: source.extent.minY + source.extent.height * 0.07)
            let result = bitmap.transformed(by: position).composited(over: source).cropped(to: source.extent)
            request.finish(with: result, context: context)
        })
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw DeviceAIError.message("这段视频暂时无法导出")
        }
        exporter.videoComposition = composition
        exporter.shouldOptimizeForNetworkUse = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-") + " · 字幕版.mp4")
        do {
            try await MediaExport.run(exporter, to: output, as: .mp4, progress: progress)
            try Task.checkCancellation()
            return output
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}
