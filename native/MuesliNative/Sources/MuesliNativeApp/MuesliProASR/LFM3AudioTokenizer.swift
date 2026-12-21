// Adapted from FluidInference/FluidAudio v0.18.4 for the Muesli Dev C offline experiment. Apache-2.0.
#if arch(arm64)
import CryptoKit
import Foundation

/// Byte-level BPE tokenizer for the LFM3 `tokenizer.json` (HF tokenizers: Split(regex, Isolated) + ByteLevel
/// pre-tokenizer, BPE with `ignore_merges`, ByteLevel decoder, added tokens matched first). Token-exact against
/// Python `tokenizers` on the ASR / LiveASR / TTS prompts and transcripts.
final class MuesliProASRTokenizer {
    private let vocab: [String: Int32]
    private let idToToken: [String]
    /// Packed BPE merges: `(UInt64(idA) << 32) | UInt64(idB)` -> `(UInt64(rank) << 32) | UInt64(mergedId)`.
    private let mergeTable: [UInt64: UInt64]
    private let added: [(content: String, id: Int32)]  // longest first
    private let addedIds: Set<Int32>
    private let specialIds: Set<Int32>
    private let regex: NSRegularExpression
    private let byteToChar: [Character]
    private let byteToSingleId: [Int32]
    private let charToByte: [Character: UInt8]
    private let ignoreMerges: Bool
    private var cache: [String: [Int32]] = [:]

    private static func pairKey(_ a: Int32, _ b: Int32) -> UInt64 {
        (UInt64(UInt32(bitPattern: a)) << 32) | UInt64(UInt32(bitPattern: b))
    }

    private static let binaryCacheMagic: UInt32 = 0x4D544F4B // "MTOK"
    private static let binaryCacheVersion: UInt32 = 1
    private static let maxCachedBinaryFiles = 8

    static func cacheURL(
        for url: URL,
        fileSize: UInt64,
        mtimeMs: Int64,
        cacheDirectory: URL? = nil
    ) -> URL? {
        let dir: URL
        if let cacheDirectory {
            dir = cacheDirectory
        } else if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            dir = caches.appendingPathComponent("Muesli/TokenizerCache", isDirectory: true)
        } else {
            return nil
        }
        var hasher = SHA256()
        hasher.update(data: Data(url.standardizedFileURL.path.utf8))
        var sz = fileSize.littleEndian
        var mt = mtimeMs.littleEndian
        withUnsafeBytes(of: &sz) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: &mt) { hasher.update(bufferPointer: $0) }
        let digest = hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("lfm3-tok-\(digest).bin")
    }

    private struct LoadedTables {
        var vocab: [String: Int32]
        var idToToken: [String]
        var mergeTable: [UInt64: UInt64]
        var added: [(String, Int32)]
        var special: Set<Int32>
        var pattern: String
        var ignoreMerges: Bool
    }

    private static func loadBinaryCache(at cacheURL: URL, expectedSize: UInt64, expectedMtimeMs: Int64) -> LoadedTables? {
        guard let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe), data.count >= 25 else {
            return nil
        }
        return data.withUnsafeBytes { raw -> LoadedTables? in
            guard let base = raw.baseAddress else { return nil }
            let end = raw.count
            var off = 0
            func readU32() -> UInt32? {
                guard off + 4 <= end else { return nil }
                var v: UInt32 = 0
                memcpy(&v, base.advanced(by: off), 4)
                off += 4
                return UInt32(littleEndian: v)
            }
            func readU64() -> UInt64? {
                guard off + 8 <= end else { return nil }
                var v: UInt64 = 0
                memcpy(&v, base.advanced(by: off), 8)
                off += 8
                return UInt64(littleEndian: v)
            }
            func readString() -> String? {
                guard let len = readU32() else { return nil }
                let n = Int(len)
                guard n >= 0, off + n <= end else { return nil }
                let s = String(decoding: UnsafeRawBufferPointer(start: base.advanced(by: off), count: n), as: UTF8.self)
                off += n
                return s
            }
            guard readU32() == binaryCacheMagic,
                  readU32() == binaryCacheVersion,
                  readU64() == expectedSize,
                  let mtRaw = readU64(), Int64(bitPattern: mtRaw) == expectedMtimeMs,
                  off + 1 <= end
            else { return nil }
            let ignoreMerges = raw[off] != 0
            off += 1
            guard let pattern = readString(),
                  let vocabCountU32 = readU32()
            else { return nil }
            let vocabCount = Int(vocabCountU32)
            guard vocabCount <= 512_000 else { return nil }
            var idToToken = [String](repeating: "", count: vocabCount)
            var vocab = [String: Int32](minimumCapacity: vocabCount)
            for id in 0..<vocabCount {
                guard let tok = readString() else { return nil }
                idToToken[id] = tok
                if !tok.isEmpty { vocab[tok] = Int32(id) }
            }
            guard let addedCountU32 = readU32() else { return nil }
            let addedCount = Int(addedCountU32)
            guard addedCount <= 65_536 else { return nil }
            var added: [(String, Int32)] = []
            added.reserveCapacity(addedCount)
            var special = Set<Int32>()
            for _ in 0..<addedCount {
                guard let idRaw = readU32(), off + 1 <= end else { return nil }
                let id = Int32(bitPattern: idRaw)
                let isSpecial = raw[off] != 0
                off += 1
                guard let content = readString() else { return nil }
                added.append((content, id))
                vocab[content] = id
                if id >= 0 && Int(id) < idToToken.count { idToToken[Int(id)] = content }
                if isSpecial { special.insert(id) }
            }
            guard let mergeCountU32 = readU32() else { return nil }
            let mergeCount = Int(mergeCountU32)
            guard mergeCount <= 1_000_000, off + mergeCount * 16 == end else { return nil }
            var mergeTable = [UInt64: UInt64](minimumCapacity: mergeCount)
            for _ in 0..<mergeCount {
                guard let k = readU64(), let v = readU64() else { return nil }
                mergeTable[k] = v
            }
            return LoadedTables(
                vocab: vocab,
                idToToken: idToToken,
                mergeTable: mergeTable,
                added: added,
                special: special,
                pattern: pattern,
                ignoreMerges: ignoreMerges
            )
        }
    }

    private static func saveBinaryCache(_ tables: LoadedTables, to cacheURL: URL, sourceSize: UInt64, sourceMtimeMs: Int64) {
        let dir = cacheURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out = Data()
        out.reserveCapacity(tables.idToToken.count * 12 + tables.mergeTable.count * 16 + 4096)
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func appendU64(_ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func appendString(_ s: String) {
            let utf8 = s.utf8
            appendU32(UInt32(utf8.count))
            out.append(contentsOf: utf8)
        }
        appendU32(binaryCacheMagic)
        appendU32(binaryCacheVersion)
        appendU64(sourceSize)
        appendU64(UInt64(bitPattern: sourceMtimeMs))
        out.append(tables.ignoreMerges ? 1 : 0)
        appendString(tables.pattern)
        appendU32(UInt32(tables.idToToken.count))
        for tok in tables.idToToken { appendString(tok) }
        appendU32(UInt32(tables.added.count))
        for (content, id) in tables.added {
            appendU32(UInt32(bitPattern: id))
            out.append(tables.special.contains(id) ? 1 : 0)
            appendString(content)
        }
        appendU32(UInt32(tables.mergeTable.count))
        for (k, v) in tables.mergeTable {
            appendU64(k)
            appendU64(v)
        }
        let tmp = cacheURL.appendingPathExtension("tmp-\(UUID().uuidString)")
        let fm = FileManager.default
        do {
            try out.write(to: tmp)
            if fm.fileExists(atPath: cacheURL.path) {
                _ = try fm.replaceItemAt(cacheURL, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: cacheURL)
            }
            pruneCacheDirectory(dir, keeping: cacheURL)
        } catch {
            try? fm.removeItem(at: tmp)
        }
    }

    private static func pruneCacheDirectory(_ dir: URL, keeping current: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let binFiles = items.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("lfm3-tok-") && name.hasSuffix(".bin")
        }
        guard binFiles.count > maxCachedBinaryFiles else { return }
        let sorted = binFiles.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        let currentPath = current.standardizedFileURL.path
        for stale in sorted.dropFirst(maxCachedBinaryFiles) {
            if stale.standardizedFileURL.path != currentPath {
                try? fm.removeItem(at: stale)
            }
        }
    }

    init(url: URL, cacheDirectory: URL? = nil) throws {
        var vocab: [String: Int32] = [:]
        var idToToken: [String] = []
        var mergeTable: [UInt64: UInt64] = [:]
        var added: [(String, Int32)] = []
        var special = Set<Int32>()
        var pattern =
            "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*"
            + "|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"
        var ignoreMerges = false

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let sourceSize = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let sourceMtimeMs = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0)
        let binURL = sourceSize > 0
            ? Self.cacheURL(for: url, fileSize: sourceSize, mtimeMs: sourceMtimeMs, cacheDirectory: cacheDirectory)
            : nil

        let compiledRegex: NSRegularExpression
        if let binURL,
           let cached = Self.loadBinaryCache(at: binURL, expectedSize: sourceSize, expectedMtimeMs: sourceMtimeMs),
           let cachedRegex = try? NSRegularExpression(pattern: cached.pattern) {
            vocab = cached.vocab
            idToToken = cached.idToToken
            mergeTable = cached.mergeTable
            added = cached.added
            special = cached.special
            pattern = cached.pattern
            ignoreMerges = cached.ignoreMerges
            compiledRegex = cachedRegex
        } else {
            try autoreleasepool {
                guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
                    let model = root["model"] as? [String: Any],
                    let rawVocab = model["vocab"] as? [String: Int]
                else {
                    throw MuesliProASRError.invalidModel("\(url.lastPathComponent) is not a BPE tokenizer.json")
                }
                var maxId = rawVocab.values.max() ?? 0
                let rawAdded = (root["added_tokens"] as? [[String: Any]]) ?? []
                for token in rawAdded {
                    if let id = token["id"] as? Int, id > maxId { maxId = id }
                }
                vocab = [String: Int32](minimumCapacity: rawVocab.count + rawAdded.count)
                idToToken = [String](repeating: "", count: maxId + 1)
                for (token, id) in rawVocab where id >= 0 {
                    vocab[token] = Int32(id)
                    idToToken[id] = token
                }
                for token in rawAdded {
                    guard let content = token["content"] as? String, let id = token["id"] as? Int, id >= 0 else { continue }
                    added.append((content, Int32(id)))
                    vocab[content] = Int32(id)
                    idToToken[id] = content
                    if (token["special"] as? Bool) ?? false { special.insert(Int32(id)) }
                }
                if let merges = model["merges"] as? [[String]] {
                    mergeTable.reserveCapacity(merges.count)
                    for (rank, pair) in merges.enumerated() where pair.count == 2 {
                        if let a = vocab[pair[0]], let b = vocab[pair[1]], let m = vocab[pair[0] + pair[1]] {
                            mergeTable[Self.pairKey(a, b)] = (UInt64(UInt32(rank)) << 32) | UInt64(UInt32(bitPattern: m))
                        }
                    }
                } else if let merges = model["merges"] as? [String] {
                    mergeTable.reserveCapacity(merges.count)
                    for (rank, pair) in merges.enumerated() {
                        if let sep = pair.firstIndex(of: " ") {
                            let left = String(pair[..<sep])
                            let right = String(pair[pair.index(after: sep)...])
                            if let a = vocab[left], let b = vocab[right], let m = vocab[left + right] {
                                mergeTable[Self.pairKey(a, b)] = (UInt64(UInt32(rank)) << 32) | UInt64(UInt32(bitPattern: m))
                            }
                        }
                    }
                }
                if let pre = root["pre_tokenizer"] as? [String: Any], let steps = pre["pretokenizers"] as? [[String: Any]] {
                    for step in steps where (step["type"] as? String) == "Split" {
                        if let split = step["pattern"] as? [String: Any], let custom = split["Regex"] as? String {
                            pattern = custom
                        }
                    }
                }
                ignoreMerges = (model["ignore_merges"] as? Bool) ?? false
            }
            compiledRegex = try NSRegularExpression(pattern: pattern)
            if let binURL {
                Self.saveBinaryCache(
                    LoadedTables(
                        vocab: vocab,
                        idToToken: idToToken,
                        mergeTable: mergeTable,
                        added: added,
                        special: special,
                        pattern: pattern,
                        ignoreMerges: ignoreMerges
                    ),
                    to: binURL,
                    sourceSize: sourceSize,
                    sourceMtimeMs: sourceMtimeMs
                )
            }
        }

        // GPT-2 bytes_to_unicode
        var bytes: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var chars = bytes
        var extra = 0
        for b in 0..<256 where !bytes.contains(b) {
            bytes.append(b)
            chars.append(256 + extra)
            extra += 1
        }
        var byteToChar = [Character](repeating: " ", count: 256)
        var byteToSingleId = [Int32](repeating: 0, count: 256)
        var charToByte: [Character: UInt8] = [:]
        for (b, c) in zip(bytes, chars) {
            guard let scalar = Unicode.Scalar(UInt32(c)) else { continue }
            let ch = Character(scalar)
            byteToChar[b] = ch
            byteToSingleId[b] = vocab[String(ch)] ?? 0
            charToByte[ch] = UInt8(b)
        }
        self.vocab = vocab
        self.idToToken = idToToken
        self.mergeTable = mergeTable
        self.added = added.sorted { $0.0.count > $1.0.count }
        self.addedIds = Set(added.map { $0.1 })
        self.specialIds = special
        self.regex = compiledRegex
        self.byteToChar = byteToChar
        self.byteToSingleId = byteToSingleId
        self.charToByte = charToByte
        self.ignoreMerges = ignoreMerges
    }

    var vocabularySize: Int { idToToken.count }

    func encode(_ text: String) -> [Int32] {
        var out: [Int32] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            // earliest added-token occurrence (longest at that position)
            var best: (range: Range<Substring.Index>, id: Int32)?
            for (content, id) in added {
                if let range = rest.range(of: content), best.map({ range.lowerBound < $0.range.lowerBound }) ?? true {
                    best = (range, id)
                }
            }
            guard let match = best else {
                encodeOrdinary(String(rest), into: &out)
                break
            }
            if match.range.lowerBound > rest.startIndex {
                encodeOrdinary(String(rest[rest.startIndex..<match.range.lowerBound]), into: &out)
            }
            out.append(match.id)
            rest = rest[match.range.upperBound...]
        }
        return out
    }

    func decode(_ ids: [Int32], skipSpecial: Bool = true) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(ids.count * 4)
        for id in ids {
            if skipSpecial && specialIds.contains(id) { continue }
            let idx = Int(id)
            guard idx >= 0 && idx < idToToken.count else { continue }
            let token = idToToken[idx]
            guard !token.isEmpty else { continue }
            if addedIds.contains(id) {
                bytes.append(contentsOf: token.utf8)
                continue
            }
            for ch in token { if let b = charToByte[ch] { bytes.append(b) } }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func encodeOrdinary(_ text: String, into out: inout [Int32]) {
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let piece = ns.substring(with: match.range)
            if let cached = cache[piece] {
                out.append(contentsOf: cached)
                continue
            }
            let ids: [Int32]
            if ignoreMerges {
                let mapped = String(piece.utf8.map { byteToChar[Int($0)] })
                if let id = vocab[mapped] {
                    ids = [id]
                } else {
                    ids = bpe(piece.utf8.map { byteToSingleId[Int($0)] })
                }
            } else {
                ids = bpe(piece.utf8.map { byteToSingleId[Int($0)] })
            }
            if cache.count < 50_000 { cache[piece] = ids }
            out.append(contentsOf: ids)
        }
    }

    private func bpe(_ initial: [Int32]) -> [Int32] {
        var parts = initial
        var merged: [Int32] = []
        merged.reserveCapacity(parts.count)
        while parts.count > 1 {
            var bestRank: UInt32 = .max
            var bestA: Int32 = 0
            var bestB: Int32 = 0
            var bestMerged: Int32 = 0
            for i in 0..<(parts.count - 1) {
                let a = parts[i]
                let b = parts[i + 1]
                if let packed = mergeTable[Self.pairKey(a, b)] {
                    let rank = UInt32(packed >> 32)
                    if rank < bestRank {
                        bestRank = rank
                        bestA = a
                        bestB = b
                        bestMerged = Int32(bitPattern: UInt32(truncatingIfNeeded: packed))
                    }
                }
            }
            if bestRank == .max { break }
            merged.removeAll(keepingCapacity: true)
            var i = 0
            while i < parts.count {
                if i < parts.count - 1 && parts[i] == bestA && parts[i + 1] == bestB {
                    merged.append(bestMerged)
                    i += 2
                } else {
                    merged.append(parts[i])
                    i += 1
                }
            }
            swap(&parts, &merged)
        }
        return parts
    }
}
#endif
