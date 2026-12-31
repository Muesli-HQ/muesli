import Foundation

/// Token ids to text, as the model's tokenizer decodes them: special tokens dropped, "▁" to a space, byte-fallback
/// pieces (<0xNN>) joined into UTF-8, the leading space stripped, then trimmed (as the processor does).
final class Detokenizer {
    private let pieces: [[UInt8]]
    private let isByte: [Bool]
    private let special: Set<Int>

    private struct Vocab: Decodable {
        let pieces: [String]
        let special: [Int]
    }

    init(folder: URL) throws {
        let vocab = try JSONDecoder().decode(Vocab.self, from: Data(contentsOf: folder.appendingPathComponent("vocab.json")))
        special = Set(vocab.special)
        var bytes: [[UInt8]] = []
        var flags: [Bool] = []
        for piece in vocab.pieces {
            if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"), let b = UInt8(piece.dropFirst(3).prefix(2), radix: 16) {
                bytes.append([b])
                flags.append(true)
            } else {
                bytes.append(Array(piece.replacingOccurrences(of: "\u{2581}", with: " ").utf8))
                flags.append(false)
            }
        }
        pieces = bytes
        isByte = flags
    }

    /// Beam search retries uncertain words and the end token. A single byte of a multibyte
    /// character may belong to a word, even though it cannot be decoded on its own.
    func wordMask(vocab: Int, eos: Int) -> [UInt8] {
        var mask = [UInt8](repeating: 1, count: vocab)
        for i in pieces.indices.prefix(vocab) where i != eos {
            if special.contains(i) { mask[i] = 0; continue }
            if isByte[i], pieces[i][0] >= 128 { continue }
            let piece = String(decoding: pieces[i], as: UTF8.self)
            mask[i] = piece.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) ? 1 : 0
        }
        return mask
    }

    /// piece -> id, with bytes as "<0xNN>": the vocabulary `tokens(of:)` encodes with.
    private lazy var ids = Dictionary(pieces.indices.filter { !special.contains($0) }.map { i in
        (isByte[i] ? String(format: "<0x%02X>", pieces[i][0]) : String(decoding: pieces[i], as: UTF8.self), i)
    }, uniquingKeysWith: { first, _ in first })

    /// The model's tokens for `text`, each decoded on its own, as transformers' `tokenize` gives them, except that the
    /// bytes of a character outside the vocabulary stay together (transformers leaves such characters untimed).
    /// The tokenizer's merges are every split of every piece into two others, ranked by the piece's id, so the
    /// vocabulary is all it takes to encode. Quadratic in the length of the text, which is one chunk's.
    func tokens(of text: String) -> [String] {
        let encoded = AlignmentTokenizer.bpe(" " + WordTimes.splitWords(text).joined(separator: " "), vocab: ids, unk: nil) { a, b in
            guard !isByte[a], !isByte[b], let id = ids[String(decoding: pieces[a] + pieces[b], as: UTF8.self)] else { return nil }
            return (id, id)
        }
        var out: [String] = [], bytes: [UInt8] = []
        for id in encoded + [-1] {
            if id >= 0 && isByte[id] { bytes += pieces[id]; continue }
            out += String(decoding: bytes, as: UTF8.self).map(String.init)
            bytes = []
            if id >= 0 { out.append(String(decoding: pieces[id], as: UTF8.self).trimmingCharacters(in: .whitespaces)) }
        }
        return out.filter { !$0.isEmpty }
    }

    func decode(_ ids: [Int]) -> String {
        var out: [UInt8] = []
        for id in ids where id >= 0 && id < pieces.count && !special.contains(id) {
            out += pieces[id]
        }
        var text = String(decoding: out, as: UTF8.self)
        if text.hasPrefix(" ") { text.removeFirst() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The words of `decode(ids)`, split as `WordTimes.splitWords` splits them, each with the geometric mean of the
    /// probabilities (`probs`, one for each id) of the tokens that spell it. None when there are no probabilities.
    func confidences(_ ids: [Int], probs: [Float]) -> [Engine.WordConfidence] {
        guard !probs.isEmpty else { return [] }
        var out: [Engine.WordConfidence] = [], word = "", tokens: [Int] = []
        func endWord() {
            guard !word.isEmpty else { return }
            let mean = Self.mean(probs, of: tokens)
            out += WordTimes.splitWords(word).map { .init(text: $0, confidence: mean) }
            word = ""
            tokens = []
        }
        for (character, spelledBy) in characters(ids) {
            if character.isWhitespace {
                endWord()
            } else {
                word.append(character)
                tokens += spelledBy
            }
        }
        endWord()
        return out
    }

    /// The same for `words`, the text of `ids` as `tokens(of:)` splits it: that can differ from how the decoder wrote it.
    func confidences(_ ids: [Int], probs: [Float], of words: [String]) -> [Engine.WordConfidence] {
        guard !probs.isEmpty else { return [] }
        let owners = characters(ids).flatMap { character, spelledBy in
            WordTimes.splitWords(String(character)).joined().unicodeScalars.map { _ in spelledBy }
        }
        let lengths = words.map { $0.unicodeScalars.filter { !$0.properties.isWhitespace }.count }
        guard lengths.reduce(0, +) == owners.count else { return [] }
        var at = 0
        return zip(words, lengths).map { word, length in
            defer { at += length }
            return .init(text: word, confidence: Self.mean(probs, of: owners[at..<at + length].flatMap { $0 }))
        }
    }

    /// The geometric mean of the probabilities of `tokens` (in order), each counted once.
    private static func mean(_ probs: [Float], of tokens: [Int]) -> Double {
        let once = tokens.indices.filter { $0 == 0 || tokens[$0] != tokens[$0 - 1] }.map { tokens[$0] }
        return exp(once.reduce(0) { $0 + log(Double(probs[$1])) } / Double(once.count))
    }

    /// The characters `ids` spell, spaces included, each with the places in `ids` of the tokens that spell it.
    private func characters(_ ids: [Int]) -> [(Character, [Int])] {
        var bytes: [UInt8] = [], owners: [Int] = []  // the token each byte came from
        for (i, id) in ids.enumerated() where id >= 0 && id < pieces.count && !special.contains(id) {
            bytes += pieces[id]
            owners += repeatElement(i, count: pieces[id].count)
        }
        // Byte tokens can spell broken UTF-8, which reads as U+FFFD in `decode`: longer or shorter than the bytes it stands for.
        var text = "", owner: [Int] = []
        var parser = Unicode.UTF8.ForwardParser(), rest = bytes.makeIterator(), at = 0
        parsing: while true {
            let scalar: Unicode.Scalar, length: Int
            switch parser.parseScalar(from: &rest) {
            case .valid(let encoded): (scalar, length) = (Unicode.UTF8.decode(encoded), encoded.count)
            case .error(let count): (scalar, length) = ("\u{FFFD}", count)
            case .emptyInput: break parsing
            }
            text.unicodeScalars.append(scalar)
            owner += (0..<UTF8.width(scalar)).map { owners[at + min($0, length - 1)] }
            at += length
        }
        var byte = 0
        return text.map { character in
            defer { byte += character.utf8.count }
            return (character, Array(owner[byte..<byte + character.utf8.count]))
        }
    }
}
