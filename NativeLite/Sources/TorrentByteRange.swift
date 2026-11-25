import Foundation

/// AVPlayer offsets are relative to the selected file, never to the torrent.
/// Clamp AVPlayer's end to the file boundary and reject malformed arithmetic.
struct TorrentByteRange: Equatable {
    let lower: Int64
    let upper: Int64

    init?(requestedOffset: Int64, currentOffset: Int64, requestedLength: Int,
          toEnd: Bool, fileSize: Int64) {
        guard fileSize > 0, requestedOffset >= 0, requestedOffset <= fileSize,
              currentOffset >= 0, requestedLength >= 0 else { return nil }
        let start = max(requestedOffset, currentOffset)
        if toEnd {
            guard start <= fileSize else { return nil }
            (lower, upper) = (start, fileSize)
        } else {
            let (end, overflow) = requestedOffset.addingReportingOverflow(Int64(requestedLength))
            guard !overflow, start <= min(end, fileSize) else { return nil }
            (lower, upper) = (start, min(end, fileSize))
        }
    }

    var count: Int64 { upper - lower }
}
