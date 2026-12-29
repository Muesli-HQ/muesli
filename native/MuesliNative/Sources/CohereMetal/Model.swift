import Foundation
import Metal

/// The exported model (tools/export.py): weights mapped straight from disk into one GPU buffer, plus the config.
public final class Model {
    public struct Config: Decodable {
        struct Mel: Decodable {
            let n_fft, hop, win, bins: Int
            let preemphasis, log_guard, norm_eps, max_clip_s, overlap_s: Double
            let min_energy_window: Int
        }
        struct Encoder: Decodable {
            let layers, dim, heads, ffn, conv_kernel: Int
            let eps, rope_theta: Double
        }
        struct Decoder: Decodable {
            let layers, dim, heads, kv_heads, head_dim, ffn, vocab, max_positions: Int
            let eps, rope_theta: Double
        }
        public let model: String
        let mel: Mel
        let encoder: Encoder
        let decoder: Decoder
        let eos: Int
        let max_length: Int
        /// Per-language prompt token IDs: prompts[language][mode] (e.g. prompts["zh"]["clean"]).
        /// Decodes legacy flat English-only exports ([mode: [Int]]) as ["en": flat].
        let prompts: [String: [String: [Int]]]

        enum CodingKeys: String, CodingKey {
            case model, mel, encoder, decoder, eos, max_length, prompts
        }

        public init(from decoder: Swift.Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            model = try c.decode(String.self, forKey: .model)
            mel = try c.decode(Mel.self, forKey: .mel)
            encoder = try c.decode(Encoder.self, forKey: .encoder)
            self.decoder = try c.decode(Decoder.self, forKey: .decoder)
            eos = try c.decode(Int.self, forKey: .eos)
            max_length = try c.decode(Int.self, forKey: .max_length)
            if let nested = try? c.decode([String: [String: [Int]]].self, forKey: .prompts) {
                prompts = nested
            } else {
                let flat = try c.decode([String: [Int]].self, forKey: .prompts)
                prompts = ["en": flat]
            }
        }

        /// The prompt for a language and mode. The server answers 422 to `.unsupported`.
        func prompt(_ language: String, _ mode: Engine.Mode) throws -> [Int] {
            guard let prompt = prompts[language]?[mode.rawValue] else {
                let supported = prompts.keys.sorted().joined(separator: ", ")
                throw EngineError.unsupported("unsupported language '\(language)' (this bundle was exported with: \(supported))")
            }
            return prompt
        }
    }

    struct Entry: Decodable {
        let offset: Int
        let shape: [Int]
        let dtype: String
    }

    private struct Index: Decodable {
        let config: Config
        let tensors: [String: Entry]
    }

    public let config: Config
    let buffer: MTLBuffer
    let entries: [String: Entry]
    public let folder: URL

    public static var defaultFolder: URL {
        if let env = ProcessInfo.processInfo.environment["COHERE_METAL_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/cohere-metal/nano", isDirectory: true)
        #else
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("cohere-metal/nano", isDirectory: true)
        #endif
    }

    public init(device: MTLDevice, folder: URL = Model.defaultFolder) throws {
        self.folder = folder
        let indexURL = folder.appendingPathComponent("index.json")
        let weightsURL = folder.appendingPathComponent("weights.bin")
        guard FileManager.default.fileExists(atPath: indexURL.path) else { throw EngineError.missingModel(folder.path) }
        let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL))
        config = index.config
        entries = index.tensors

        let fd = open(weightsURL.path, O_RDONLY)
        guard fd >= 0 else { throw EngineError.missingModel(weightsURL.path) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw EngineError.badModel("cannot stat weights.bin") }
        guard let length = Int(exactly: info.st_size), length > 0, length <= device.maxBufferLength else {
            throw EngineError.badModel("weights.bin is \(info.st_size) bytes; this device supports Metal buffers up to \(device.maxBufferLength) bytes")
        }
        guard length % Int(getpagesize()) == 0 else { throw EngineError.badModel("weights.bin is not page-aligned in size") }
        try Model.check(config: config, entries: entries, fileLength: length)
        guard let pointer = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), pointer != MAP_FAILED else {
            throw EngineError.badModel("mmap failed")
        }
        // The buffer owns the mapping: it is unmapped when Metal releases the buffer, not before.
        guard let buffer = device.makeBuffer(bytesNoCopy: pointer, length: length, options: .storageModeShared,
                                             deallocator: { pointer, length in munmap(pointer, length) })
        else {
            munmap(pointer, length)
            throw EngineError.badModel("could not wrap weights in a GPU buffer")
        }
        self.buffer = buffer
    }

    /// Byte offset of a tensor inside `buffer`.
    func offset(_ name: String) -> Int {
        guard let entry = entries[name] else { fatalError("missing tensor \(name)") }
        return entry.offset
    }

    /// A tensor's fp32 values, read on the CPU (mel tables and the like).
    func floats(_ name: String) -> [Float] {
        guard let entry = entries[name], entry.dtype == "f32" else { fatalError("\(name) is not fp32") }
        let count = entry.shape.reduce(1, *)
        let base = buffer.contents().advanced(by: entry.offset).assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: base, count: count))
    }
}
