// SidecarVideo: the camera's JPEG pictures in on stdin, HEVC out on stdout. Ends when stdin does. Its one argument: the longest side.
// In:  [u32 length][u32 kbit/s][u32 ms][JPEG]
// Out: [u32 length][u32 ms][NAL units, each after its u32 length; a key frame starts with VPS, SPS and PPS]
import Foundation
import ImageIO
import VideoToolbox

let input = FileHandle.standardInput, output = FileHandle.standardOutput
let longest = Int(CommandLine.arguments[1])!
func bytes(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) } }
func int(_ data: Data, _ at: Int) -> Int { data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
func read(_ n: Int) -> Data? {
    var data = Data()
    while data.count < n {
        guard let more = try? input.read(upToCount: n - data.count), !more.isEmpty else { return nil }
        data += more
    }
    return data
}

var session: VTCompressionSession?, size = CGSize.zero, rate = 0

func send(_ frame: CMSampleBuffer) {
    var body = Data()
    let attachments = CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: false) as? [[CFString: Any]]
    if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true, let format = frame.formatDescription {
        for i in 0..<3 {
            var set: UnsafePointer<UInt8>?, count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &set,
                parameterSetSizeOut: &count, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            if let set { body += bytes(count) + Data(bytes: set, count: count) }
        }
    }
    body += (try? frame.dataBuffer?.dataBytes()) ?? Data()
    try? output.write(contentsOf: bytes(body.count) + bytes(Int(frame.presentationTimeStamp.value)) + body)
}

while let head = read(12), let jpeg = read(int(head, 0)) {
    autoreleasepool {
        // Smaller than the Mac's Retina picture: a phone shows no more, and the relay carries little.
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0,
            [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: longest] as CFDictionary) else { return }
        let now = CGSize(width: image.width & ~1, height: image.height & ~1)
        if now != size { // also when the tab changes size: a new stream, which starts with a key frame
            if let old = session { VTCompressionSessionInvalidate(old) }
            (session, size, rate) = (nil, now, 0)
            VTCompressionSessionCreate(allocator: nil, width: Int32(now.width), height: Int32(now.height), codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            guard let session else { exit(1) }
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 8 as CFNumber)
        }
        guard let session else { return }
        if int(head, 4) != rate {
            rate = int(head, 4)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: rate * 1000 as CFNumber)
        }
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        guard let pixels = made else { return }
        CVPixelBufferLockBaseAddress(pixels, [])
        CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                  bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?
            .draw(image, in: CGRect(origin: .zero, size: size))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: CMTime(value: CMTimeValue(int(head, 8)), timescale: 1000),
                                        duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, frame in if let frame { send(frame) } }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }
}
