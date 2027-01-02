// Build only with libFuzzer. No camera, audio device or media files are needed.
@_cdecl("LLVMFuzzerTestOneInput")
public func checkLTC(_ start: UnsafeRawPointer, _ count: Int) -> CInt {
    let bytes = UnsafeRawBufferPointer(start: start, count: count)
    guard let first = bytes.first else { return 0 }
    let rates = LTCFrameRate.allCases
    let rate = rates[Int(first) % rates.count]
    let index = bytes.dropFirst().prefix(3).reduce(0) { ($0 << 8) | Int($1) }
    let timecode = SMPTETimecode.fromFrameIndex(index, frameRate: rate)
    precondition(timecode.frameIndex(for: rate) == index % rate.framesPer24Hours)

    var bits = try! LTCGenerator.encodeFrameBits(timecode: timecode, frameRate: rate)
    precondition(LTCDecoder.decodeFrameBits(bits, frameRate: rate) == timecode)
    // A single bit error must break either the sync word or even parity.
    let flip = Int(bytes[count - 1]) % 80
    bits[flip].toggle()
    precondition(LTCDecoder.decodeFrameBits(bits, frameRate: rate) == nil)
    bits[flip].toggle()

    // A non-decimal units digit must fail even when sync and parity are intact.
    let units = [0, 16, 32, 48][Int(bytes[count - 1]) % 4]
    for offset in units..<(units + 4) { bits[offset] = true }
    if !bits.filter({ $0 }).count.isMultiple(of: 2) {
        bits[rate.biphaseCorrectionBitIndex].toggle()
    }
    precondition(LTCDecoder.decodeFrameBits(bits, frameRate: rate) == nil)
    return 0
}
