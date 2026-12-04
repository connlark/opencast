import Foundation

/// Strides are in audio seconds, not wall seconds; transcription runs through several
/// audio seconds per wall second.
struct OpenCastLongFormEventThrottle {
    static let progressStride: TimeInterval = 5
    static let checkpointStride: TimeInterval = 60

    private var lastProgressDuration: TimeInterval?
    private var lastCheckpointDuration: TimeInterval?

    mutating func shouldEmitProgress(at completedDuration: TimeInterval) -> Bool {
        guard let lastProgressDuration else {
            self.lastProgressDuration = completedDuration
            return true
        }
        guard completedDuration - lastProgressDuration >= Self.progressStride else {
            return false
        }
        self.lastProgressDuration = completedDuration
        return true
    }

    mutating func shouldEmitCheckpoint(at completedDuration: TimeInterval) -> Bool {
        guard let lastCheckpointDuration else {
            self.lastCheckpointDuration = completedDuration
            return true
        }
        guard completedDuration - lastCheckpointDuration >= Self.checkpointStride else {
            return false
        }
        self.lastCheckpointDuration = completedDuration
        return true
    }
}
