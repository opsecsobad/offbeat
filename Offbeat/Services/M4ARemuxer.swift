import Foundation

/// YouTube serves audio as fragmented ("DASH") MP4: an empty sample table in `moov`
/// plus many `moof`/`mdat` fragments. Apple's player can misread the length of these
/// files (showing about twice the real length, then playing silence), so every download
/// is rewritten here into a regular M4A with one complete sample table. Nothing is
/// re-encoded: the AAC frames are copied as they are.
enum M4ARemuxer {
    enum RemuxError: LocalizedError {
        case notMP4
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .notMP4: return "Not an MP4 audio file."
            case .unsupported(let why): return "Unsupported MP4 layout (\(why))."
            }
        }
    }

    struct Tags {
        var title: String?
        var artist: String?
    }

    /// True when the file is fragmented and should be rewritten.
    static func isFragmented(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        // moof boxes follow moov/sidx near the start; 256 KB is plenty to find the first one.
        guard let head = try? handle.read(upToCount: 262_144) else { return false }
        let bytes = [UInt8](head)
        var off = 0
        while off + 8 <= bytes.count {
            var size = Int(bytes.u32(off))
            let type = bytes.fourCC(off + 4)
            if type == "moof" { return true }
            if size == 1, off + 16 <= bytes.count { size = Int(bytes.u64(off + 8)) }
            if size < 8 { return false }
            off += size
        }
        return false
    }

    /// Rewrites `input` into a regular M4A at `output`. Returns false if the file was already regular.
    @discardableResult
    static func remux(_ input: URL, to output: URL, tags: Tags = Tags()) throws -> Bool {
        let bytes = [UInt8](try Data(contentsOf: input))
        guard let result = try remux(bytes, tags: tags) else { return false }
        try Data(result).write(to: output, options: .atomic)
        return true
    }

    // MARK: Parsing

    struct Box {
        let type: String
        let start: Int
        let header: Int
        let size: Int
        var body: Int { start + header }
        var end: Int { start + size }
    }

    static func boxes(_ b: [UInt8], _ from: Int, _ to: Int) -> [Box] {
        var out: [Box] = []
        var off = from
        while off + 8 <= to {
            var size = Int(b.u32(off))
            let type = b.fourCC(off + 4)
            var header = 8
            if size == 1 {
                guard off + 16 <= to else { break }
                size = Int(b.u64(off + 8))
                header = 16
            } else if size == 0 {
                size = to - off
            }
            guard size >= header, off + size <= to else { break }
            out.append(Box(type: type, start: off, header: header, size: size))
            off += size
        }
        return out
    }

    static func child(_ b: [UInt8], _ parent: Box, _ type: String) -> Box? {
        boxes(b, parent.body, parent.end).first { $0.type == type }
    }

    static func remux(_ b: [UInt8], tags: Tags) throws -> [UInt8]? {
        let top = boxes(b, 0, b.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else { throw RemuxError.notMP4 }
        guard top.contains(where: { $0.type == "moof" }) else { return nil }

        // Movie-level defaults for fragments.
        var trexDuration: UInt32 = 0
        var trexSize: UInt32 = 0
        if let mvex = child(b, moov, "mvex"), let trex = child(b, mvex, "trex"), trex.size >= 32 {
            trexDuration = b.u32(trex.body + 12)
            trexSize = b.u32(trex.body + 16)
        }

        // The audio track.
        let traks = boxes(b, moov.body, moov.end).filter { $0.type == "trak" }
        func handler(_ trak: Box) -> String? {
            guard let mdia = child(b, trak, "mdia"), let hdlr = child(b, mdia, "hdlr") else { return nil }
            return b.fourCC(hdlr.body + 8)
        }
        guard let trak = traks.first(where: { handler($0) == "soun" }) ?? traks.first,
              let tkhd = child(b, trak, "tkhd"),
              let mdia = child(b, trak, "mdia"),
              let mdhd = child(b, mdia, "mdhd"),
              let minf = child(b, mdia, "minf"),
              let stbl = child(b, minf, "stbl"),
              let stsd = child(b, stbl, "stsd") else {
            throw RemuxError.unsupported("no audio track")
        }
        let trackID = b[tkhd.body] == 1 ? b.u32(tkhd.body + 20) : b.u32(tkhd.body + 12)
        let mdhdV1 = b[mdhd.body] == 1
        let timescale = mdhdV1 ? b.u32(mdhd.body + 20) : b.u32(mdhd.body + 12)
        let language = mdhdV1 ? b.u16(mdhd.body + 32) : b.u16(mdhd.body + 20)
        guard timescale > 0 else { throw RemuxError.unsupported("timescale 0") }

        // Walk every fragment and collect samples in order.
        var sizes: [UInt32] = []
        var durations: [UInt32] = []
        var payload: [UInt8] = []
        payload.reserveCapacity(b.count)

        for (i, moof) in top.enumerated() where moof.type == "moof" {
            // The mdat after this moof, for runs without an explicit data offset.
            let nextMdat = top[(i + 1)...].first { $0.type == "mdat" || $0.type == "moof" }
            for traf in boxes(b, moof.body, moof.end) where traf.type == "traf" {
                let kids = boxes(b, traf.body, traf.end)
                guard let tfhd = kids.first(where: { $0.type == "tfhd" }) else { continue }
                let flags = b.u32(tfhd.body) & 0xFFFFFF
                var p = tfhd.body + 4
                guard b.u32(p) == trackID else { continue }
                p += 4
                var base = moof.start
                if flags & 0x1 != 0 { base = Int(b.u64(p)); p += 8 }
                if flags & 0x2 != 0 { p += 4 }
                var defDuration = trexDuration
                var defSize = trexSize
                if flags & 0x8 != 0 { defDuration = b.u32(p); p += 4 }
                if flags & 0x10 != 0 { defSize = b.u32(p); p += 4 }

                var cursor: Int? = nil
                for trun in kids where trun.type == "trun" {
                    let tf = b.u32(trun.body) & 0xFFFFFF
                    var q = trun.body + 4
                    let count = Int(b.u32(q))
                    q += 4
                    var dataStart: Int
                    if tf & 0x1 != 0 {
                        dataStart = base + Int(Int32(bitPattern: b.u32(q)))
                        q += 4
                    } else if let c = cursor {
                        dataStart = c
                    } else if let mdat = nextMdat, mdat.type == "mdat" {
                        dataStart = mdat.body
                    } else {
                        throw RemuxError.unsupported("no data offset")
                    }
                    if tf & 0x4 != 0 { q += 4 }
                    let perSample = [0x100, 0x200, 0x400, 0x800].filter { tf & UInt32($0) != 0 }.count * 4
                    guard count >= 0, q + count * perSample <= trun.end else { throw RemuxError.unsupported("short trun") }

                    for _ in 0..<count {
                        var duration = defDuration
                        var size = defSize
                        if tf & 0x100 != 0 { duration = b.u32(q); q += 4 }
                        if tf & 0x200 != 0 { size = b.u32(q); q += 4 }
                        if tf & 0x400 != 0 { q += 4 }
                        if tf & 0x800 != 0 { q += 4 }
                        let s = Int(size)
                        guard dataStart >= 0, dataStart + s <= b.count else { throw RemuxError.unsupported("truncated") }
                        payload.append(contentsOf: b[dataStart..<(dataStart + s)])
                        sizes.append(size)
                        durations.append(duration)
                        dataStart += s
                    }
                    cursor = dataStart
                }
            }
        }
        guard !sizes.isEmpty else { throw RemuxError.unsupported("no samples") }

        let total = durations.reduce(UInt64(0)) { $0 + UInt64($1) }
        let stsdBytes = Array(b[stsd.start..<stsd.end])

        let ftyp = box("ftyp", cat(fourCC("M4A "), be32(0x200), fourCC("M4A "), fourCC("isom"), fourCC("iso2"), fourCC("mp41")))
        let long = total > UInt64(UInt32.max)
        let matrix = cat(be32(0x10000), be32(0), be32(0), be32(0), be32(0x10000), be32(0), be32(0), be32(0), be32(0x4000_0000))

        // Sample-table pieces that don't depend on where the audio ends up.
        var sttsRuns: [(count: UInt32, delta: UInt32)] = []
        for d in durations {
            if let last = sttsRuns.last, last.delta == d {
                sttsRuns[sttsRuns.count - 1].count += 1
            } else {
                sttsRuns.append((1, d))
            }
        }
        var sttsBody = be32(UInt32(sttsRuns.count))
        for run in sttsRuns {
            sttsBody += be32(run.count)
            sttsBody += be32(run.delta)
        }
        var stszBody = cat(be32(0), be32(UInt32(sizes.count)))
        for size in sizes { stszBody += be32(size) }

        let perChunk = 64
        let chunkCount = (sizes.count + perChunk - 1) / perChunk
        let remainder = sizes.count % perChunk
        var stscBody: [UInt8]
        if remainder == 0 {
            stscBody = cat(be32(1), be32(1), be32(UInt32(perChunk)), be32(1))
        } else if chunkCount == 1 {
            stscBody = cat(be32(1), be32(1), be32(UInt32(remainder)), be32(1))
        } else {
            stscBody = cat(be32(2), be32(1), be32(UInt32(perChunk)), be32(1), be32(UInt32(chunkCount)), be32(UInt32(remainder)), be32(1))
        }

        let durationField: [UInt8] = long ? be64(total) : be32(UInt32(total))
        let timeFields: [UInt8] = long ? cat(be64(0), be64(0)) : cat(be32(0), be32(0))
        let version: UInt8 = long ? 1 : 0

        let mdhdBox = fullBox("mdhd", version, 0, cat(timeFields, be32(timescale), durationField, be16(language), be16(0)))
        let hdlrBox = fullBox("hdlr", 0, 0, cat(be32(0), fourCC("soun"), be32(0), be32(0), be32(0), Array("SoundHandler".utf8), [0]))
        let smhdBox = fullBox("smhd", 0, 0, cat(be16(0), be16(0)))
        let dinfBox = box("dinf", fullBox("dref", 0, 0, cat(be32(1), fullBox("url ", 0, 1, []))))
        let tkhdBox = fullBox("tkhd", version, 7, cat(
            timeFields, be32(1), be32(0), durationField,
            be32(0), be32(0), be16(0), be16(1), be16(0x0100), be16(0),
            matrix, be32(0), be32(0)
        ))
        let mvhdBox = fullBox("mvhd", version, 0, cat(
            timeFields, be32(timescale), durationField,
            be32(0x10000), be16(0x0100), [UInt8](repeating: 0, count: 10),
            matrix, [UInt8](repeating: 0, count: 24), be32(2)
        ))
        let udtaBox = metadata(tags)

        func makeMoov(mdatPayloadStart: Int) -> [UInt8] {
            var offsets: [UInt64] = []
            offsets.reserveCapacity(chunkCount)
            var off = UInt64(mdatPayloadStart)
            for (i, s) in sizes.enumerated() {
                if i % perChunk == 0 { offsets.append(off) }
                off += UInt64(s)
            }
            let co64 = (offsets.last ?? 0) > UInt64(UInt32.max)
            var stcoBody = be32(UInt32(offsets.count))
            for o in offsets { stcoBody += co64 ? be64(o) : be32(UInt32(o)) }

            let stblBox = box("stbl", cat(
                stsdBytes,
                fullBox("stts", 0, 0, sttsBody),
                fullBox("stsc", 0, 0, stscBody),
                fullBox("stsz", 0, 0, stszBody),
                fullBox(co64 ? "co64" : "stco", 0, 0, stcoBody)
            ))
            let minfBox = box("minf", cat(smhdBox, dinfBox, stblBox))
            let mdiaBox = box("mdia", cat(mdhdBox, hdlrBox, minfBox))
            let trakBox = box("trak", cat(tkhdBox, mdiaBox))
            return box("moov", cat(mvhdBox, trakBox, udtaBox))
        }

        let bigMdat = payload.count + 8 > Int(UInt32.max)
        let mdatHeaderSize = bigMdat ? 16 : 8
        let draft = makeMoov(mdatPayloadStart: 0)
        let moovBytes = makeMoov(mdatPayloadStart: ftyp.count + draft.count + mdatHeaderSize)
        let mdatHead = bigMdat
            ? cat(be32(1), fourCC("mdat"), be64(UInt64(payload.count + 16)))
            : cat(be32(UInt32(payload.count + 8)), fourCC("mdat"))

        var out: [UInt8] = []
        out.reserveCapacity(ftyp.count + moovBytes.count + mdatHead.count + payload.count)
        out += ftyp
        out += moovBytes
        out += mdatHead
        out += payload
        return out
    }

    /// iTunes-style title/artist tags, so other apps show the right names.
    private static func metadata(_ tags: Tags) -> [UInt8] {
        var items: [UInt8] = []
        func item(_ key: [UInt8], _ value: String?) {
            guard let value, !value.isEmpty else { return }
            let data = box("data", cat(be32(1), be32(0), Array(value.utf8)))
            items += cat(be32(UInt32(8 + data.count)), key, data)
        }
        item([0xA9, 0x6E, 0x61, 0x6D], tags.title)   // ©nam
        item([0xA9, 0x41, 0x52, 0x54], tags.artist)  // ©ART
        guard !items.isEmpty else { return [] }
        let hdlr = fullBox("hdlr", 0, 0, cat(be32(0), fourCC("mdir"), fourCC("appl"), be32(0), be32(0), [0]))
        return box("udta", fullBox("meta", 0, 0, cat(hdlr, box("ilst", items))))
    }

    // MARK: Writing helpers

    private static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    private static func be64(_ v: UInt64) -> [UInt8] { cat(be32(UInt32(v >> 32)), be32(UInt32(v & 0xFFFF_FFFF))) }
    private static func fourCC(_ s: String) -> [UInt8] { Array(s.utf8.prefix(4)) }
    private static func cat(_ parts: [UInt8]...) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(parts.reduce(0) { $0 + $1.count })
        for p in parts { out += p }
        return out
    }
    private static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { cat(be32(UInt32(8 + payload.count)), fourCC(type), payload) }
    private static func fullBox(_ type: String, _ version: UInt8, _ flags: UInt32, _ payload: [UInt8]) -> [UInt8] {
        box(type, cat([version, UInt8((flags >> 16) & 0xFF), UInt8((flags >> 8) & 0xFF), UInt8(flags & 0xFF)], payload))
    }
}

private extension Array where Element == UInt8 {
    func u16(_ i: Int) -> UInt16 {
        guard i + 2 <= count else { return 0 }
        return UInt16(self[i]) << 8 | UInt16(self[i + 1])
    }
    func u32(_ i: Int) -> UInt32 {
        guard i + 4 <= count else { return 0 }
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
    func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) << 32 | UInt64(u32(i + 4)) }
    func fourCC(_ i: Int) -> String {
        guard i + 4 <= count else { return "" }
        return String(decoding: self[i..<(i + 4)], as: UTF8.self)
    }
}
