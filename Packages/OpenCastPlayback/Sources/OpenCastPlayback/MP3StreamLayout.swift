import AudioToolbox
import Foundation

// Ask Apple's parser which packet begins the audio and which PCM frames are
// valid. A Xing/Info metadata packet can look like an ordinary MPEG frame.
nonisolated struct MP3StreamLayout {
    var skip = 0
    var priming = 0
    var valid: Int?
    var remainder = 0
    var allowsConstantRateSeek = true

    init(_ prefix: Data) throws {
        let markers = ["Xing", "Info", "VBRI"]
        guard let marker = markers.first(where: { name in
            [13, 15, 21, 23, 36, 38].contains { prefix.dropFirst($0).prefix(4).elementsEqual(name.utf8) }
        }) else { return }
        allowsConstantRateSeek = marker == "Info"
        var parser: AudioFileStreamID?
        guard AudioFileStreamOpen(nil, { _, _, _, _ in }, { _, _, _, _, _ in }, kAudioFileMP3Type, &parser) == noErr,
              let parser else { throw PauseShorteningError.noAudio }
        defer { AudioFileStreamClose(parser) }
        let result = prefix.withUnsafeBytes { raw in
            AudioFileStreamParseBytes(parser, UInt32(raw.count), raw.baseAddress!, [])
        }
        var offset: Int64 = 0
        var size = UInt32(MemoryLayout.size(ofValue: offset))
        guard result == noErr,
              AudioFileStreamGetProperty(parser, kAudioFileStreamProperty_DataOffset, &size, &offset) == noErr,
              offset >= 0, offset < prefix.count else { throw PauseShorteningError.noAudio }
        skip = Int(offset)
        var table = AudioFilePacketTableInfo()
        size = UInt32(MemoryLayout.size(ofValue: table))
        guard AudioFileStreamGetProperty(parser, kAudioFileStreamProperty_PacketTableInfo, &size, &table) == noErr,
              table.mPrimingFrames >= 0, table.mRemainderFrames >= 0,
              (1 ... Int64(Int.max / 4)).contains(table.mNumberValidFrames)
        else { throw PauseShorteningError.noAudio }
        priming = Int(table.mPrimingFrames)
        valid = Int(table.mNumberValidFrames)
        remainder = Int(table.mRemainderFrames)
    }
}
