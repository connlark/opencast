import AudioToolbox
import Foundation

nonisolated final class GrowingMP3Decoder {
    private enum Failure: Error {
        case unsupported
        case audioToolbox(OSStatus)
    }

    private static let capacity = 4096
    private static let hungry: OSStatus = 0x77616974
    private let output = UnsafeMutablePointer<Float>.allocate(capacity: capacity * 2)
    private var emit: ((UnsafeBufferPointer<Float>) -> Void)?
    private var stream: AudioFileStreamID?
    private var converter: AudioConverterRef?
    private var callbackError: Failure?
    private var draining = false
    private var sourceChannels = 0
    private var packets = UInt32(0)
    private var bytes: UnsafeRawPointer?
    private var byteCount = UInt32(0)
    private var descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?

    init() throws {
        let result = AudioFileStreamOpen(Unmanaged.passUnretained(self).toOpaque(), { _, _, _, _ in },
                                         { context, size, count, data, desc in
                let owner = Unmanaged<GrowingMP3Decoder>.fromOpaque(context).takeUnretainedValue()
                owner.decode(size, count, data, desc)
            }, kAudioFileMP3Type, &stream)
        guard result == noErr else {
            throw Failure.audioToolbox(result)
        }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        if let stream { AudioFileStreamClose(stream) }
        output.deallocate()
    }

    func decode(_ data: Data, receive: (UnsafeBufferPointer<Float>) -> Void) throws {
        guard let stream, !draining else { throw Failure.unsupported }
        try withoutActuallyEscaping(receive) { callback in
            emit = callback
            defer { emit = nil }
            if data.isEmpty {
                guard converter != nil else { throw Failure.unsupported }
                draining = true
                fill()
            } else {
                let status = data.withUnsafeBytes { bytes in
                    AudioFileStreamParseBytes(stream, UInt32(bytes.count), bytes.baseAddress!, [])
                }
                guard status == noErr else { throw Failure.audioToolbox(status) }
            }
            if let callbackError { throw callbackError }
        }
    }

    private func configure() -> Bool {
        guard let stream else { return false }
        var input = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: input))
        let status = AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_DataFormat, &size, &input)
        guard status == noErr, input.mFormatID == kAudioFormatMPEGLayer3,
              (1 ... 2).contains(input.mChannelsPerFrame), input.mSampleRate > 0 else {
            callbackError = .unsupported
            return false
        }
        sourceChannels = Int(input.mChannelsPerFrame)
        var pcm = AudioStreamBasicDescription(mSampleRate: Double(PauseShorteningFormat.framesPerSecond),
                                              mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
                                              mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                              mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        let created = AudioConverterNew(&input, &pcm, &converter)
        if created != noErr { callbackError = .audioToolbox(created) }
        return converter != nil
    }

    private func decode(_ size: UInt32, _ count: UInt32, _ data: UnsafeRawPointer,
                        _ desc: UnsafeMutablePointer<AudioStreamPacketDescription>?) {
        guard callbackError == nil, count > 0, converter != nil || configure() else { return }
        packets = count
        bytes = data
        byteCount = size
        descriptions = desc
        fill()
        bytes = nil
        descriptions = nil
    }

    private func supply(_ count: UnsafeMutablePointer<UInt32>, _ list: UnsafeMutablePointer<AudioBufferList>,
                        _ desc: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
        count.pointee = packets
        guard packets > 0 else {
            return draining ? noErr : Self.hungry
        }
        packets = 0
        list.pointee = AudioBufferList(mNumberBuffers: 1,
                                       mBuffers: AudioBuffer(mNumberChannels: UInt32(sourceChannels),
                                                             mDataByteSize: byteCount,
                                                             mData: UnsafeMutableRawPointer(mutating: bytes)))
        desc?.pointee = descriptions
        return noErr
    }

    private func fill() {
        guard let converter else { return }
        // The parser owns the packet memory. Pull through the next input request before
        // leaving its callback, including when the final PCM buffer was exactly full.
        while true {
            var frames = UInt32(Self.capacity)
            var list = AudioBufferList(mNumberBuffers: 1,
                                       mBuffers: AudioBuffer(
                                           mNumberChannels: 2,
                                           mDataByteSize: frames * 8,
                                           mData: output
                                       ))
            let status = AudioConverterFillComplexBuffer(converter, { _, count, buffers, desc, context in
                let owner = Unmanaged<GrowingMP3Decoder>.fromOpaque(context!).takeUnretainedValue()
                return owner.supply(count, buffers, desc)
            }, Unmanaged.passUnretained(self).toOpaque(), &frames, &list, nil)
            guard status == noErr || status == Self.hungry else {
                callbackError = .audioToolbox(status)
                return
            }
            if frames > 0 {
                emit?(UnsafeBufferPointer(start: output, count: 2 * Int(frames)))
            }
            if status == Self.hungry || frames == 0 { break }
        }
    }
}
