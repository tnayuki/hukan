import Foundation

/// Both CLIs append JSON lines. Hold one block and at most one split record
/// while scanning for usage. A reader following a writer resumes immediately
/// after the last newline, so a partially written record is retried in full.
enum TranscriptLines {
  @discardableResult
  static func read(
    _ file: FileHandle, from offset: UInt64 = 0, to end: UInt64,
    includeFinalLine: Bool = false, _ consume: (Data) -> Void
  ) throws -> UInt64 {
    try file.seek(toOffset: offset)
    var position = offset
    var pending = Data()
    let delimiter = Data([10])
    while position < end {
      let count = Int(min(end - position, 512 << 10))
      // FileHandle and JSONSerialization both return autoreleased objects.
      let bytes = try autoreleasepool { () -> Int in
        guard let block = try file.read(upToCount: count) else { return 0 }
        var start = block.startIndex
        while let newline = block.range(of: delimiter, in: start..<block.endIndex) {
          let part = block[start..<newline.lowerBound]
          if pending.isEmpty {
            if !part.isEmpty { consume(part) }
          } else {
            pending.append(part)
            consume(pending)
            pending = Data()
          }
          start = newline.upperBound
        }
        pending.append(block[start...])
        return block.count
      }
      if bytes == 0 { break }
      position += UInt64(bytes)
    }
    if includeFinalLine && !pending.isEmpty { consume(pending) }
    return position - UInt64(pending.count)
  }
}
