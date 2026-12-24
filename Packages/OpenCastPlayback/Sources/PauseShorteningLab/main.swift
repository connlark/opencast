import Foundation
import OpenCastPauseShortening

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

let usage = """
Usage: PauseShorteningLab --pcm [--cuts FILE.csv] < input.f32 > output.f32
PCM is 44.1 kHz interleaved stereo Float32, little-endian.
Use --cuts for a CSV of source-frame edits, written to a new file.
"""

func run(input: FileHandle, output: FileHandle, cuts: FileHandle?) throws {
    let shortener = PauseShortener()
    var framesIn = 0, framesOut = 0, edits = 0
    if let cuts {
        let header = "source_frame,removed_frames,fade_frames,pause_start,pause_end\n"
        try cuts.write(contentsOf: Data(header.utf8))
    }
    func write(_ block: PauseShortener.Block) throws {
        try block.samples.withUnsafeBytes { try output.write(contentsOf: $0) }
        if let cuts, !block.edits.isEmpty {
            var rows = ""
            for e in block.edits {
                rows += "\(e.sourceFrame),\(e.removedFrames),\(e.fadeFrames),\(e.pause.lowerBound),\(e.pause.upperBound)\n"
            }
            try cuts.write(contentsOf: Data(rows.utf8))
        }
        framesIn += block.source.count
        framesOut += block.samples.count / 2
        edits += block.edits.count
    }
    // fread, not FileHandle: a pipe can split a Float across writes.
    var buffer = [Float](repeating: 0, count: 8_820)
    guard let stream = fdopen(dup(input.fileDescriptor), "rb") else { throw Failure("Cannot open PCM") }
    defer { fclose(stream) }
    while true {
        let bytes = buffer.withUnsafeMutableBytes { fread($0.baseAddress, 1, $0.count, stream) }
        guard ferror(stream) == 0 else { throw Failure("Error reading PCM input") }
        guard bytes % 8 == 0 else { throw Failure("Truncated PCM frame") }
        if bytes == 0 { break }
        try buffer.withUnsafeBufferPointer { samples in
            let chunk = UnsafeBufferPointer(rebasing: samples.prefix(bytes / 4))
            try shortener.process(chunk, emit: write)
        }
    }
    try shortener.finish(emit: write)
    guard framesIn > 0 else { throw Failure("Empty audio input") }
    let seconds = Double(framesIn - framesOut) / Double(PauseShortener.sampleRate)
    let report = "input=\(framesIn) output=\(framesOut) edits=\(edits) saved=\(seconds)s\n"
    try FileHandle.standardError.write(contentsOf: Data(report.utf8))
}

func main() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    let trace = args.count == 3 && args[1] == "--cuts" ? args[2] : nil
    guard args.first == "--pcm", args.count == 1 || trace != nil else { throw Failure(usage) }
    var cuts: FileHandle?
    if let trace {
        let fd = open(trace, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw Failure("Cannot create new edit trace at \(trace)") }
        cuts = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    try run(input: .standardInput, output: .standardOutput, cuts: cuts)
    try cuts?.close()
}

signal(SIGPIPE, SIG_IGN)
do { try main() } catch {
    FileHandle.standardError.write(Data("PauseShorteningLab: \(error)\n".utf8))
    exit(1)
}
