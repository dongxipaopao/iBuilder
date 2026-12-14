import Foundation
import Compression

/// The tvOS home-screen icon, as a real layered catalog.
///
/// tvOS reads `CFBundleIcons.CFBundlePrimaryIcon` as the name of an image
/// stack inside `Assets.car` ("App Icon - Small"); a loose PNG beside it is
/// ignored and the home screen shows the white placeholder tile (installers
/// still show the square icon, which is how this went unnoticed). There is
/// no actool on the phone, so CI compiles a placeholder brandassets catalog
/// (`scripts/make-tv-icon-template.swift`) into the app as
/// `TVIconTemplate.bin`, and at export time this rewrites the pixel payload
/// of every layer / Top Shelf / flattened rendition with the game's cover
/// and rebuilds the BOMStore container around the resized blocks.
///
/// Payloads are written as Deepmap2 "lossless" (method 3): a dmp2 header
/// plus LZFSE segments of raw BGRA, which is the same family actool emits
/// (method 2, predictor + LZFSE) with the predictor step skipped. The
/// flattened rendition keeps its CELM compression id 4, whose payload is
/// a KCBC chunk container: three horizontal chunks, EACH repeating the
/// `KCBC` magic (`KCBC, u64 0, u32 rows, u32 length` + an LZFSE stream of
/// that many raw BGRA rows), and the CELM declared-length word holds the
/// chunk count, not a byte length. Top Shelf renditions are KCBC too
/// (cid 11, a Deepmap2 container per chunk, declared length = chunk
/// count). Writing the magic once for all chunks (0.3.24) or a bare
/// stream (before) left the flattened rendition undecodable, so the
/// unfocused tile and every installer-side extraction rendered black
/// while the layers (focused tile) showed the cover. Radiosity
/// renditions are left as the template's muted placeholder: they only
/// tint the focus glow.
enum TVIconCar {
    /// `render(width, height)` returns tightly packed BGRA pixels
    /// (premultiplied, alpha last), `width * height * 4` bytes.
    static func make(template: Data, render: (Int, Int) -> Data?) -> Data? {
        let bytes = [UInt8](template)
        guard bytes.count > 32, String(bytes: bytes[0..<8], encoding: .ascii) == "BOMStore" else { return nil }
        func be32(_ at: Int) -> Int {
            Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        }
        let indexOffset = be32(16), indexLength = be32(20)
        let varsOffset = be32(24), varsLength = be32(28)
        guard indexOffset + indexLength <= bytes.count, varsOffset + varsLength <= bytes.count,
              indexLength >= 4 else { return nil }
        let entryCount = be32(indexOffset)
        guard indexLength >= 4 + entryCount * 8 else { return nil }

        struct Block { var offset: Int; var length: Int; var data: [UInt8]; var usable: Bool }
        var blocks: [Block] = []
        for i in 0..<entryCount {
            let at = indexOffset + 4 + i * 8
            let offset = be32(at), length = be32(at + 4)
            if offset == 0 && length == 0 || offset == 0xffff_ffff {
                blocks.append(Block(offset: offset, length: length, data: [], usable: false))
            } else {
                guard offset + length <= bytes.count else { return nil }
                blocks.append(Block(offset: offset, length: length, data: Array(bytes[offset..<(offset + length)]), usable: true))
            }
        }
        let vars = Array(bytes[varsOffset..<(varsOffset + varsLength)])
        let firstOffset = blocks.filter { $0.usable }.map(\.offset).min() ?? 512
        guard firstOffset >= 32, firstOffset <= bytes.count else { return nil }
        var header = Array(bytes[0..<firstOffset])

        var patched = 0
        for i in blocks.indices where blocks[i].usable {
            guard let replacement = patchRendition(blocks[i].data, render: render) else { continue }
            blocks[i].data = replacement
            blocks[i].length = replacement.count
            patched += 1
        }
        // The small icon stack alone is two layers at two scales; anything
        // less means the template is not the catalog this expects.
        guard patched >= 4 else { return nil }

        // Rebuild: blocks in their original offset order, 16-byte aligned,
        // then the variables table, then the block index. Block IDs (the
        // index positions the trees and variables refer to) do not change.
        var out = header
        var newIndex: [(Int, Int)] = blocks.map { ($0.offset, $0.length) }
        let order = blocks.indices.filter { blocks[$0].usable }.sorted { blocks[$0].offset < blocks[$1].offset }
        for i in order {
            while out.count % 16 != 0 { out.append(0) }
            newIndex[i] = (out.count, blocks[i].data.count)
            out.append(contentsOf: blocks[i].data)
        }
        while out.count % 16 != 0 { out.append(0) }
        let newVarsOffset = out.count
        out.append(contentsOf: vars)
        while out.count % 16 != 0 { out.append(0) }
        let newIndexOffset = out.count
        func appendBE32(_ value: Int, to data: inout [UInt8]) {
            data.append(UInt8((value >> 24) & 0xff)); data.append(UInt8((value >> 16) & 0xff))
            data.append(UInt8((value >> 8) & 0xff)); data.append(UInt8(value & 0xff))
        }
        appendBE32(entryCount, to: &out)
        for (offset, length) in newIndex {
            appendBE32(offset, to: &out); appendBE32(length, to: &out)
        }
        let newIndexLength = out.count - newIndexOffset
        func setBE32(_ value: Int, at: Int) {
            header[at] = UInt8((value >> 24) & 0xff); header[at + 1] = UInt8((value >> 16) & 0xff)
            header[at + 2] = UInt8((value >> 8) & 0xff); header[at + 3] = UInt8(value & 0xff)
        }
        setBE32(newIndexOffset, at: 16); setBE32(newIndexLength, at: 20)
        setBE32(newVarsOffset, at: 24); setBE32(varsLength, at: 28)
        out.replaceSubrange(0..<header.count, with: header)
        return Data(out)
    }

    /// One CSI rendition block with its pixels replaced, or nil to keep the
    /// template's rendition (Contents.json, radiosity, anything unknown).
    private static func patchRendition(_ block: [UInt8], render: (Int, Int) -> Data?) -> [UInt8]? {
        guard block.count > 180, String(bytes: block[0..<4], encoding: .ascii) == "ISTC" else { return nil }
        func le32(_ at: Int) -> Int {
            Int(block[at]) | Int(block[at + 1]) << 8 | Int(block[at + 2]) << 16 | Int(block[at + 3]) << 24
        }
        let width = le32(12), height = le32(16)
        guard width > 0, height > 0, width <= 0xffff, height <= 0xffff,
              String(bytes: block[24..<28], encoding: .ascii) == "BGRA" else { return nil }
        let name = String(bytes: block[40..<168].prefix { $0 != 0 }, encoding: .utf8) ?? ""
        let isLayer = name.hasPrefix("Layer@")
        let isShelf = name.hasPrefix("Shelf@")
        let isFlattened = name.hasPrefix("ZZZZFlattenedImage")
        guard isLayer || isShelf || isFlattened else { return nil }
        let tlvLength = le32(168), bitmapCount = le32(172)
        guard bitmapCount >= 1 else { return nil }
        let payloadAt = 180 + bitmapCount * 4 + tlvLength
        guard payloadAt + 16 <= block.count,
              String(bytes: block[payloadAt..<(payloadAt + 4)], encoding: .ascii) == "MLEC" else { return nil }
        guard let raw = render(width, height), raw.count == width * height * 4 else { return nil }

        // KCBC chunking, exactly as actool writes it (verified against the
        // template and a shipping tvOS catalog): EVERY chunk repeats the
        // "KCBC" magic -- `KCBC, u64 0, u32 rows, u32 length, payload` --
        // and the CELM declared-length word holds the chunk count. The
        // 0.3.24 writer emitted the magic once for all chunks, so chunk 2
        // failed to parse and the flattened rendition (unfocused tile,
        // installer extraction) rendered black. Chunk row splits are read
        // back from the template rendition being replaced.
        func templateChunkRows() -> [Int]? {
            var rows: [Int] = []
            var at = payloadAt + 16
            while at + 20 <= block.count,
                  String(bytes: block[at..<(at + 4)], encoding: .ascii) == "KCBC" {
                let r = le32(at + 12), len = le32(at + 16)
                guard r > 0, len > 0, at + 20 + len <= block.count else { return nil }
                rows.append(r)
                at += 20 + len
            }
            return rows.reduce(0, +) == height ? rows : nil
        }
        func deepmap(_ pixels: Data, _ rows: Int) -> [UInt8]? {
            // Deepmap2 lossless (method 3): outer container, dmp2 header, one
            // LZFSE segment of raw BGRA; raw pixels when LZFSE fails (method 1).
            var container: [UInt8] = []
            func le32(_ value: Int) {
                container.append(UInt8(value & 0xff)); container.append(UInt8((value >> 8) & 0xff))
                container.append(UInt8((value >> 16) & 0xff)); container.append(UInt8((value >> 24) & 0xff))
            }
            if let encoded = lzfse(pixels) {
                le32(1); le32(4)
                le32(12 + 4 + encoded.count); le32(0)
                container.append(contentsOf: [UInt8]("dmp2".utf8))
                container.append(3); container.append(1); container.append(0x0a); container.append(4)
                container.append(UInt8(width & 0xff)); container.append(UInt8((width >> 8) & 0xff))
                container.append(UInt8(rows & 0xff)); container.append(UInt8((rows >> 8) & 0xff))
                le32(encoded.count)
                container.append(contentsOf: encoded)
            } else {
                le32(1); le32(4)
                le32(12 + pixels.count); le32(0)
                container.append(contentsOf: [UInt8]("dmp2".utf8))
                container.append(1); container.append(1); container.append(0x0a); container.append(4)
                container.append(UInt8(width & 0xff)); container.append(UInt8((width >> 8) & 0xff))
                container.append(UInt8(rows & 0xff)); container.append(UInt8((rows >> 8) & 0xff))
                container.append(contentsOf: pixels)
            }
            return container
        }

        let body: [UInt8]
        let compressionID: Int
        var declaredLength: Int? = nil
        if isFlattened || isShelf {
            // Flattened: cid 4, chunk payload is bare LZFSE of the raw rows.
            // Shelf: cid 11, chunk payload is a Deepmap2 container per chunk.
            // Subdivide the template's chunks so no KCBC chunk carries
            // more than ~512KB of raw BGRA. With the 256px Switch icon
            // stretched over the Shelf, a template chunk (480 rows at
            // 3840px wide) compressed to almost nothing and decoded
            // fine; a user-chosen HD cover makes that same chunk a
            // multi-megabyte Deepmap2/LZFSE segment, and the TV then
            // shows a black Top Shelf while the (small) icon renditions
            // show the cover (0.3.36). Small chunks keep every segment
            // in the size range the mosaic already proved decodable.
            let maxRows = max(1, 524_288 / (width * 4))
            var chunkRows: [Int] = []
            for rows in templateChunkRows() ?? [height] {
                var left = rows
                while left > 0 {
                    let take = min(left, maxRows)
                    chunkRows.append(take)
                    left -= take
                }
            }
            var container: [UInt8] = []
            var row = 0
            for rows in chunkRows {
                let slice = raw.subdata(in: (row * width * 4)..<((row + rows) * width * 4))
                let chunk: [UInt8]?
                if isFlattened {
                    chunk = lzfse(slice)
                } else {
                    chunk = deepmap(slice, rows)
                }
                guard let chunk else { return nil }
                container.append(contentsOf: [UInt8]("KCBC".utf8))
                func appendLE32(_ value: Int) {
                    container.append(UInt8(value & 0xff)); container.append(UInt8((value >> 8) & 0xff))
                    container.append(UInt8((value >> 16) & 0xff)); container.append(UInt8((value >> 24) & 0xff))
                }
                appendLE32(0); appendLE32(0)          // u64 zero, as actool writes
                appendLE32(rows)
                appendLE32(chunk.count)
                container.append(contentsOf: chunk)
                row += rows
            }
            body = container
            compressionID = isFlattened ? 4 : 11
            declaredLength = chunkRows.count
        } else if let container = deepmap(raw, height) {
            body = container
            compressionID = 11
        } else {
            return nil
        }

        var payload: [UInt8] = [UInt8]("MLEC".utf8)
        payload.append(contentsOf: block[(payloadAt + 4)..<(payloadAt + 8)])   // keep actool's first word (layer index)
        func appendLE32(_ value: Int) {
            payload.append(UInt8(value & 0xff)); payload.append(UInt8((value >> 8) & 0xff))
            payload.append(UInt8((value >> 16) & 0xff)); payload.append(UInt8((value >> 24) & 0xff))
        }
        appendLE32(compressionID)
        appendLE32(declaredLength ?? body.count)
        payload.append(contentsOf: body)

        var out = Array(block[0..<payloadAt])
        // bitmap length[0] is the whole CELM payload, header included
        let total = payload.count
        out[180] = UInt8(total & 0xff); out[181] = UInt8((total >> 8) & 0xff)
        out[182] = UInt8((total >> 16) & 0xff); out[183] = UInt8((total >> 24) & 0xff)
        out.append(contentsOf: payload)
        return out
    }

    private static func lzfse(_ raw: Data) -> [UInt8]? {
        // Generous headroom: photographic BGRA can expand under
        // LZFSE, and a failed encode used to fall back to the
        // raw (method 1) container, which the TV does not decode
        // for Shelf renditions (black Top Shelf, 0.3.36).
        let capacity = raw.count + raw.count / 4 + 65_536
        var dst = [UInt8](repeating: 0, count: capacity)
        let written = raw.withUnsafeBytes { src -> Int in
            guard let base = src.baseAddress else { return 0 }
            return compression_encode_buffer(&dst, capacity,
                                             base.assumingMemoryBound(to: UInt8.self), raw.count,
                                             nil, COMPRESSION_LZFSE)
        }
        guard written > 0 else { return nil }
        return Array(dst[0..<written])
    }
}
