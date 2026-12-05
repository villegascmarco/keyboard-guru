// Extracts PNG frames from a video at a fixed rate, using AVFoundation (no ffmpeg needed).
// Usage: swift extract-frames.swift <video> <outdir> [fps] [maxWidth]
import AVFoundation
import AppKit

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write("usage: extract-frames.swift <video> <outdir> [fps] [maxWidth]\n".data(using: .utf8)!)
    exit(2)
}
let videoURL = URL(fileURLWithPath: args[1])
let outDir = URL(fileURLWithPath: args[2])
let fps = args.count > 3 ? Double(args[3]) ?? 10 : 10
let maxWidth = args.count > 4 ? Double(args[4]) ?? 1280 : 1280

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let asset = AVURLAsset(url: videoURL)
let duration = CMTimeGetSeconds(asset.duration)
guard duration > 0 else {
    FileHandle.standardError.write("could not read video duration\n".data(using: .utf8)!)
    exit(1)
}

let generator = AVAssetImageGenerator(asset: asset)
generator.requestedTimeToleranceBefore = .zero
generator.requestedTimeToleranceAfter = .zero
generator.maximumSize = CGSize(width: maxWidth, height: maxWidth * 4)

var index = 0
var t = 0.0
while t < duration {
    let time = CMTime(seconds: t, preferredTimescale: 600)
    if let cg = try? generator.copyCGImage(at: time, actualTime: nil) {
        let rep = NSBitmapImageRep(cgImage: cg)
        if let png = rep.representation(using: .png, properties: [:]) {
            let name = String(format: "frame_%04d_t%06.3f.png", index, t)
            try png.write(to: outDir.appendingPathComponent(name))
            index += 1
        }
    }
    t += 1.0 / fps
}
print("\(index) frames (\(String(format: "%.2f", duration))s @ \(fps) fps) -> \(outDir.path)")
