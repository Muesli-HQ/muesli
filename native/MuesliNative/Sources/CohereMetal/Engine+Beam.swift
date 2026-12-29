import Foundation
import Metal

extension Engine {
    public struct BeamResult {
        public let text: String
        public let greedyText: String
        public let minMargin: Float
        public let didBeam: Bool
        public let timing: Timing
        /// The tokens decoded for `text`, counted like `Timing.tokens`: the end token included when the decode reached it.
        public let tokens: Int
        /// Whether the text of every chunk ended with the end token. False when a chunk's text stopped at `max_length`,
        /// or when no beam text ended within the beam budget.
        public let reachedEnd: Bool
    }

    final class BeamState {
        static let maxBeams = 4
        let headFloat: Mat
        let decNextMargin, decNextProb: MTLComputePipelineState
        let copyKVBeam: MTLComputePipelineState
        let logitsShared: MTLBuffer
        let marginsBuf: MTLBuffer
        let probsBuf: MTLBuffer
        let isWordBuf: MTLBuffer
        let beamK: [MTLBuffer]
        let beamV: [MTLBuffer]
        let beamLogits: [MTLBuffer]
        let beamTokens: [MTLBuffer]
        let beamState: [MTLBuffer]

        // Only surviving parents keep their slots. Each additional child needs one more, so
        // maxBeams slots suffice. The greedy pass has finished before slot zero is reused.
        static func cacheSlots(reusing greedy: MTLBuffer, bytes: Int) -> [MTLBuffer] {
            [greedy] + (1..<maxBeams).map { _ in greedy.device.makeBuffer(length: bytes, options: .storageModePrivate)! }
        }

        init(engine: Engine) throws {
            let gpu = engine.gpu
            let dc = engine.cfg.decoder
            let K = dc.dim
            let head = engine.dec.head
            // The same kernel and rows per threadgroup as the output layer's own: the single-row decode dispatches this copy
            // from the indirect slot that `head.perGroup` sizes.
            let four = engine.int4Roles.contains(.head), r = head.perGroup / 8
            let pipe = four
                ? try gpu.pipeline("gemv_q4_r\(r)", ints: [0: Epi.float.rawValue, 7: Int32(K / 32)], bools: [2: true, 4: true, 5: true, 6: false])
                : try gpu.pipeline("gemv_q8_r\(r)", ints: [0: Epi.float.rawValue], bools: [2: true, 4: true, 6: false])
            headFloat = Mat(wBuf: head.wBuf, q: head.q, s: head.s, pipeline: pipe,
                            perGroup: head.perGroup, threads: head.threads, tgBytes: head.tgBytes,
                            multiRow: head.multiRow, multiPerGroup: head.multiPerGroup, multiThreads: head.multiThreads)
            decNextMargin = try gpu.pipeline("dec_next_margin")
            decNextProb = try gpu.pipeline("dec_next_prob")
            copyKVBeam = try gpu.pipeline("copy_kv_beam")

            let isWord = engine.detok.wordMask(vocab: dc.vocab, eos: engine.cfg.eos)
            let dev = gpu.device
            isWordBuf = dev.makeBuffer(bytes: isWord, length: dc.vocab, options: .storageModeShared)!
            logitsShared = dev.makeBuffer(length: dc.vocab * 4, options: .storageModeShared)!
            marginsBuf = dev.makeBuffer(length: engine.maxLen * 4, options: .storageModeShared)!
            probsBuf = dev.makeBuffer(length: engine.maxLen * 4, options: .storageModeShared)!
            let kvBytes = dc.layers * dc.kv_heads * engine.maxLen * dc.head_dim * 2
            beamK = Self.cacheSlots(reusing: engine.cacheK, bytes: kvBytes)
            beamV = Self.cacheSlots(reusing: engine.cacheV, bytes: kvBytes)
            beamLogits = (0..<Self.maxBeams).map { _ in dev.makeBuffer(length: dc.vocab * 4, options: .storageModeShared)! }
            beamTokens = (0..<Self.maxBeams).map { _ in dev.makeBuffer(length: engine.maxLen * 4, options: .storageModeShared)! }
            beamState = (0..<Self.maxBeams).map { _ in dev.makeBuffer(length: 32, options: .storageModeShared)! }
        }
    }

    /// Builds the beam search's pipelines and buffers, which the first `transcribeBeam` call builds otherwise.
    public func prepareBeamSearch() throws {
        if beamState == nil { beamState = try BeamState(engine: self) }
    }

    /// Word-Only Uncertainty-Gated Length-Normalized Micro-Beam Search (opt-in via `--beam`, OFF by default).
    /// Confident clips (word min_margin >= marginTau, ~90% of clips) pay ~0 extra compute; uncertain clips
    /// run Beam-4 directly from the already-computed `crossKV` with Wu et al. length normalization (`alpha = 0.8`).
    /// `maxBeamTokens` caps the tokens of a beam text, end token included. Without it, the beams get 24 steps more than
    /// the greedy text, and at least 32. `isCancelled` is read before each chunk and between decoder steps; when it
    /// returns true, the search stops and throws `CancellationError`.
    public func transcribeBeam(_ audio: [Float], mode: Mode = .clean, language: String = "en",
                               beamWidth: Int = 4, marginTau: Float = 0.5, lengthAlpha: Double = 0.8,
                               maxBeamTokens: Int? = nil, isCancelled: () -> Bool = { false }) throws -> BeamResult {
        try transcribeChunksBeam(chunks(audio), mode: mode, language: language, beamWidth: beamWidth, marginTau: marginTau,
                                 lengthAlpha: lengthAlpha, maxBeamTokens: maxBeamTokens, isCancelled: isCancelled)
    }

    /// What to note about each token `encodeScoredSteps` picks: its lead over the runner-up, in `marginsBuf`, or its
    /// softmax probability, in `probsBuf`.
    enum StepScore { case margin, probability }

    /// Greedy decoder steps, as `encodeSteps`, that also see every token's score rather than just the best one's.
    func encodeScoredSteps(_ pass: Pass, bs: BeamState, score: StepScore, count: Int, S: Int, firstRows: Int) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps), maxT3Bytes = Int32(maxT3)
        var vocabBytes = Int32(dc.vocab), numIndirect = Int32(10)
        let selfAttnSize = MTLSize(width: dec.selfAttnThreads, height: 1, depth: 1)
        let selfAttnOneSize = MTLSize(width: dec.selfAttnOneThreads, height: 1, depth: 1)
        let crossAttnSize = MTLSize(width: dec.crossAttnThreads, height: 1, depth: 1)
        var bound = BoundState()
        for step in 0..<count {
            let rows = step == 0 ? firstRows : 1
            var M = Int32(rows)
            let heads = MTLSize(width: dc.heads, height: rows, depth: 1)
            for (li, l) in dec.layers.enumerated() {
                if skipDecLayers.contains(li) { continue }
                gemv(pass, "gemv qkv", l.qkv, x: xd, out: dqkv, N: qkvN, K: DD, rows: rows, norm: l.inputNorm, indirectSlot: 0, bound: &bound)
                var e: MTLComputeCommandEncoder
                if rows == 1 {
                    e = pass.begin("dec_self_attn_one")
                    if profiler != nil { bound.reset() }
                    e.setComputePipelineState(dec.selfAttnOne)
                } else {
                    e = pass.begin("dec_prep")
                    if profiler != nil { bound.reset() }
                    e.setComputePipelineState(dec.prep)
                }
                bound.bind(e, dqkv, offset: 0, index: 0)
                bound.bind(e, model.buffer, offset: l.qNorm, index: 1)
                bound.bind(e, model.buffer, offset: l.kNorm, index: 2)
                bound.bind(e, decCosSin, offset: 0, index: 3)
                bound.bind(e, cacheK, offset: l.cache, index: 4)
                bound.bind(e, cacheV, offset: l.cache, index: 5)
                bound.bind(e, state, offset: 0, index: 6)
                bound.bytes(e, &eps, length: 4, index: 7)
                if rows == 1 {
                    bound.bind(e, dah, offset: 0, index: 8)
                    e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 1 * 12, threadsPerThreadgroup: selfAttnOneSize)
                } else {
                    bound.bytes(e, &M, length: 4, index: 8)
                    e.dispatchThreadgroups(MTLSize(width: dc.heads + dc.kv_heads, height: rows, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                    e = pass.begin("dec_self_attn")
                    if profiler != nil { bound.reset() }
                    e.setComputePipelineState(dec.selfAttn)
                    bound.bind(e, dqkv, offset: 0, index: 0); bound.bind(e, cacheK, offset: l.cache, index: 1)
                    bound.bind(e, cacheV, offset: l.cache, index: 2); bound.bind(e, dah, offset: 0, index: 3)
                    bound.bind(e, state, offset: 0, index: 4); bound.bytes(e, &M, length: 4, index: 5)
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: selfAttnSize)
                }
                gemv(pass, "gemv self.o", l.selfO, x: dah, out: xd, N: DD, K: DD, rows: rows, indirectSlot: 2, bound: &bound)
                gemv(pass, "gemv cross.q", l.crossQ, x: xd, out: dq, N: DD, K: DD, rows: rows, norm: l.crossNorm, indirectSlot: 3, bound: &bound)
                e = pass.begin("dec_cross_attn")
                if profiler != nil { bound.reset() }
                e.setComputePipelineState(dec.crossAttn)
                bound.bind(e, dq, offset: 0, index: 0); bound.bind(e, model.buffer, offset: l.crossQNorm, index: 1)
                bound.bind(e, crossKV, offset: l.crossKV, index: 2); bound.bind(e, dah, offset: 0, index: 3)
                bound.bind(e, state, offset: 0, index: 4); bound.bytes(e, &sBytes, length: 4, index: 5)
                bound.bytes(e, &eps, length: 4, index: 6); bound.bytes(e, &maxT3Bytes, length: 4, index: 7)
                if rows == 1 {
                    e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 4 * 12, threadsPerThreadgroup: crossAttnSize)
                } else {
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: crossAttnSize)
                }
                gemv(pass, "gemv cross.o", l.crossO, x: dah, out: xd, N: DD, K: DD, rows: rows, indirectSlot: 5, bound: &bound)
                gemv(pass, "gemv gate-up", l.gateUp, x: xd, out: dh, N: dc.ffn, K: DD, rows: rows, norm: l.mlpNorm, indirectSlot: 6, bound: &bound)
                gemv(pass, "gemv down", l.down, x: dh, out: xd, N: DD, K: dc.ffn, rows: rows, indirectSlot: 7, bound: &bound)
            }
            gemv(pass, "gemv head float", bs.headFloat, x: xd, xOffset: (rows - 1) * DD * 4, out: bs.logitsShared,
                 N: dc.vocab, K: DD, rows: 1, norm: dec.finalNorm, indirectSlot: (rows == 1 ? 8 : -1), bound: &bound)
            let e = pass.begin(score == .margin ? "dec_next_margin" : "dec_next_prob")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(score == .margin ? bs.decNextMargin : bs.decNextProb)
            bound.bind(e, bs.logitsShared, offset: 0, index: 0); bound.bind(e, tokens, offset: 0, index: 1)
            bound.bind(e, state, offset: 0, index: 2); bound.bytes(e, &vocabBytes, length: 4, index: 3)
            bound.bind(e, model.buffer, offset: dec.embed, index: 4); bound.bind(e, xd, offset: 0, index: 5)
            bound.bind(e, indirectArgs, offset: 0, index: 6); bound.bytes(e, &numIndirect, length: 4, index: 7)
            switch score {
            case .margin: bound.bind(e, bs.marginsBuf, offset: 0, index: 8); bound.bind(e, bs.isWordBuf, offset: 0, index: 9)
            case .probability: bound.bind(e, bs.probsBuf, offset: 0, index: 8)
            }
            if rows == 1 {
                e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 9 * 12, threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            } else {
                e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
        }
    }

    private func encodeOneBeamForward(_ pass: Pass, bs: BeamState, kvSlot: Int, beamIdx: Int, S: Int, rows: Int) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps), maxT3Bytes = Int32(maxT3), M = Int32(rows)
        let stBuf = bs.beamState[beamIdx], tokBuf = bs.beamTokens[beamIdx]
        let ckBuf = bs.beamK[kvSlot], cvBuf = bs.beamV[kvSlot], outLogits = bs.beamLogits[beamIdx]

        let ee = pass.begin("beam_embed")
        ee.setComputePipelineState(dec.embedRow)
        ee.setBuffer(model.buffer, offset: dec.embed, index: 0); ee.setBuffer(tokBuf, offset: 0, index: 1)
        ee.setBuffer(xd, offset: 0, index: 2); ee.setBuffer(stBuf, offset: 0, index: 3); ee.setBytes(&M, length: 4, index: 4)
        ee.dispatchThreads(MTLSize(width: rows * DD, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        let selfAttnSize = MTLSize(width: dec.selfAttnThreads, height: 1, depth: 1)
        let selfAttnOneSize = MTLSize(width: dec.selfAttnOneThreads, height: 1, depth: 1)
        let crossAttnSize = MTLSize(width: dec.crossAttnThreads, height: 1, depth: 1)
        let heads = MTLSize(width: dc.heads, height: rows, depth: 1)
        var bound = BoundState()

        for (li, l) in dec.layers.enumerated() {
            if skipDecLayers.contains(li) { continue }
            gemv(pass, "b qkv", l.qkv, x: xd, out: dqkv, N: qkvN, K: DD, rows: rows, norm: l.inputNorm, stateBuf: stBuf, bound: &bound)
            var e: MTLComputeCommandEncoder
            if rows == 1 {
                e = pass.begin("b self_attn_one"); e.setComputePipelineState(dec.selfAttnOne)
            } else {
                e = pass.begin("b prep"); e.setComputePipelineState(dec.prep)
            }
            bound.bind(e, dqkv, offset: 0, index: 0); bound.bind(e, model.buffer, offset: l.qNorm, index: 1)
            bound.bind(e, model.buffer, offset: l.kNorm, index: 2); bound.bind(e, decCosSin, offset: 0, index: 3)
            bound.bind(e, ckBuf, offset: l.cache, index: 4); bound.bind(e, cvBuf, offset: l.cache, index: 5)
            bound.bind(e, stBuf, offset: 0, index: 6); bound.bytes(e, &eps, length: 4, index: 7)
            if rows == 1 {
                bound.bind(e, dah, offset: 0, index: 8)
                e.dispatchThreadgroups(MTLSize(width: dec.selfAttnOneGroups, height: 1, depth: 1), threadsPerThreadgroup: selfAttnOneSize)
            } else {
                bound.bytes(e, &M, length: 4, index: 8)
                e.dispatchThreadgroups(MTLSize(width: dc.heads + dc.kv_heads, height: rows, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                e = pass.begin("b self_attn"); e.setComputePipelineState(dec.selfAttn)
                bound.bind(e, dqkv, offset: 0, index: 0); bound.bind(e, ckBuf, offset: l.cache, index: 1)
                bound.bind(e, cvBuf, offset: l.cache, index: 2); bound.bind(e, dah, offset: 0, index: 3)
                bound.bind(e, stBuf, offset: 0, index: 4); bound.bytes(e, &M, length: 4, index: 5)
                e.dispatchThreadgroups(heads, threadsPerThreadgroup: selfAttnSize)
            }
            gemv(pass, "b self.o", l.selfO, x: dah, out: xd, N: DD, K: DD, rows: rows, stateBuf: stBuf, bound: &bound)
            gemv(pass, "b cross.q", l.crossQ, x: xd, out: dq, N: DD, K: DD, rows: rows, norm: l.crossNorm, stateBuf: stBuf, bound: &bound)
            e = pass.begin("b cross_attn"); e.setComputePipelineState(dec.crossAttn)
            bound.bind(e, dq, offset: 0, index: 0); bound.bind(e, model.buffer, offset: l.crossQNorm, index: 1)
            bound.bind(e, crossKV, offset: l.crossKV, index: 2); bound.bind(e, dah, offset: 0, index: 3)
            bound.bind(e, stBuf, offset: 0, index: 4); bound.bytes(e, &sBytes, length: 4, index: 5)
            bound.bytes(e, &eps, length: 4, index: 6); bound.bytes(e, &maxT3Bytes, length: 4, index: 7)
            e.dispatchThreadgroups(heads, threadsPerThreadgroup: crossAttnSize)
            gemv(pass, "b cross.o", l.crossO, x: dah, out: xd, N: DD, K: DD, rows: rows, stateBuf: stBuf, bound: &bound)
            gemv(pass, "b gate-up", l.gateUp, x: xd, out: dh, N: dc.ffn, K: DD, rows: rows, norm: l.mlpNorm, stateBuf: stBuf, bound: &bound)
            gemv(pass, "b down", l.down, x: dh, out: xd, N: DD, K: dc.ffn, rows: rows, stateBuf: stBuf, bound: &bound)
        }
        gemv(pass, "b head float", bs.headFloat, x: xd, xOffset: (rows - 1) * DD * 4, out: outLogits,
             N: dc.vocab, K: DD, rows: 1, norm: dec.finalNorm, stateBuf: stBuf, bound: &bound)
    }

    private func topKLogProbs(from buf: MTLBuffer, vocab: Int, k: Int) -> [(id: Int, logp: Double)] {
        let p = buf.contents().assumingMemoryBound(to: Float.self)
        var maxV: Float = -.infinity
        for i in 0..<vocab { if p[i] > maxV { maxV = p[i] } }
        var sumExp: Double = 0
        var topVals = [Float](repeating: -.infinity, count: k)
        var topIds = [Int](repeating: 0, count: k)
        for i in 0..<vocab {
            let v = p[i]
            sumExp += exp(Double(v - maxV))
            if v > topVals[k - 1] {
                var j = k - 1
                while j > 0 && v > topVals[j - 1] {
                    topVals[j] = topVals[j - 1]; topIds[j] = topIds[j - 1]; j -= 1
                }
                topVals[j] = v; topIds[j] = i
            }
        }
        let lse = Double(maxV) + log(sumExp)
        return (0..<k).map { (topIds[$0], Double(topVals[$0]) - lse) }
    }

    func transcribeChunkBeam(_ audio: ArraySlice<Float>, mode: Mode, language: String, beamWidth: Int, marginTau: Float,
                             lengthAlpha: Double, maxBeamTokens: Int?, isCancelled: () -> Bool) throws -> BeamResult {
        var timing = Timing()
        let (T, T1, T2, T3) = frames(audio.count)
        guard T >= 2 else {
            return BeamResult(text: "", greedyText: "", minMargin: 1e9, didBeam: false, timing: timing, tokens: 0, reachedEnd: true)
        }
        let prompt = try cfg.prompt(language, mode)
        let bs = beamState!
        let B = min(max(beamWidth, 1), BeamState.maxBeams)

        let t0 = Date()
        audio.withUnsafeBytes { _ = memcpy(audioBuf.contents(), $0.baseAddress!, $0.count) }
        timing.mel = Date().timeIntervalSince(t0)

        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for (i, id) in prompt.enumerated() { tok[i] = Int32(id) }
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        st[0] = Int32(prompt.count - 1); st[1] = 0; st[2] = Int32(prompt.count); st[3] = Int32(maxLen); st[4] = Int32(cfg.eos)
        let mPtr = bs.marginsBuf.contents().assumingMemoryBound(to: Float.self)
        mPtr[0] = 1e9

        let t1 = Date()
        let cb = gpu.queue.makeCommandBuffer()!
        let pass = Pass(cb, profiler: profiler)
        encodeMel(pass, samples: audio.count, T: T, audio: audioBuf, mel: melBuf, stats: melStats)
        encodeEncoder(pass, T: T, T1: T1, T2: T2, T3: T3)
        encodeCrossKV(pass, from: enc, T3: T3)
        encodeEmbedding(pass, rows: prompt.count)
        pass.end()
        cb.commit()

        let maxSteps = min(maxLen - prompt.count, Engine.tokenCap(encoderFrames: T3))
        initIndirectArgs(idle: false)
        var encodedSteps = 0
        var inflight: [MTLCommandBuffer] = [cb]
        var cancelled = false
        while encodedSteps < maxSteps && st[1] == 0 {
            while inflight.count >= 2 { inflight.removeFirst().waitUntilCompleted() }
            if st[1] != 0 { break }
            if isCancelled() { cancelled = true; break }
            let n = min(8, maxSteps - encodedSteps)
            let cbStep = gpu.queue.makeCommandBuffer()!
            let sp = Pass(cbStep, profiler: profiler)
            encodeScoredSteps(sp, bs: bs, score: .margin, count: n, S: T3, firstRows: encodedSteps == 0 ? prompt.count : 1)
            sp.end()
            cbStep.commit()
            inflight.append(cbStep)
            encodedSteps += n
        }
        for c in inflight { c.waitUntilCompleted() }
        if let err = cb.error ?? inflight.compactMap(\.error).first { throw err }
        if cancelled { throw CancellationError() }

        let greedyIds = (prompt.count..<Engine.tokensWritten(st, maxLen: maxLen)).map { Int(tok[$0]) }
        let greedyText = detok.decode(greedyIds)
        let minMargin = mPtr[0]
        timing.encoder = cb.gpuEndTime - cb.gpuStartTime
        timing.tokens = greedyIds.count
        timing.steps = encodedSteps

        if minMargin >= marginTau || B <= 1 {
            timing.decoder = Date().timeIntervalSince(t1) - timing.encoder
            return BeamResult(text: greedyText, greedyText: greedyText, minMargin: minMargin, didBeam: false, timing: timing,
                              tokens: greedyIds.count, reachedEnd: greedyIds.last == cfg.eos)
        }

        // Uncertain word detected -> Beam-B search directly over already-computed crossKV!
        struct ActiveBeam { var tokens: [Int]; var logP: Double; var slot: Int }
        var finished: [(tokens: [Int], logP: Double)] = []
        let bt0 = bs.beamTokens[0].contents().assumingMemoryBound(to: Int32.self)
        for (i, id) in prompt.enumerated() { bt0[i] = Int32(id) }
        let bs0 = bs.beamState[0].contents().assumingMemoryBound(to: Int32.self)
        bs0[0] = Int32(prompt.count - 1); bs0[1] = 0; bs0[2] = Int32(prompt.count); bs0[3] = Int32(maxLen); bs0[4] = Int32(cfg.eos)

        let cb0 = gpu.queue.makeCommandBuffer()!
        let pass0 = Pass(cb0, profiler: profiler)
        encodeOneBeamForward(pass0, bs: bs, kvSlot: 0, beamIdx: 0, S: T3, rows: prompt.count)
        pass0.end()
        cb0.commit(); cb0.waitUntilCompleted()
        if let err = cb0.error { throw err }

        let top0 = topKLogProbs(from: bs.beamLogits[0], vocab: cfg.decoder.vocab, k: B)
        var active: [ActiveBeam] = []
        var usedSlots = Set<Int>([0])
        var pendingCopies: [(src: Int, dst: Int, nPos: Int)] = []
        for (idx, item) in top0.enumerated() {
            if item.id == cfg.eos {
                finished.append(([item.id], item.logp))
            } else {
                let slot: Int
                if idx == 0 { slot = 0 }
                else {
                    slot = (0..<BeamState.maxBeams).first(where: { !usedSlots.contains($0) })!
                    usedSlots.insert(slot)
                    pendingCopies.append((0, slot, prompt.count))
                }
                active.append(ActiveBeam(tokens: [item.id], logP: item.logp, slot: slot))
            }
        }

        // Each step adds one token to a beam that holds one after the first expansion.
        let maxBeamSteps = min(maxSteps, maxBeamTokens.map { max($0 - 1, 0) } ?? max(greedyIds.count + 24, 32))
        var step = 0
        while !active.isEmpty && step < maxBeamSteps {
            if isCancelled() { throw CancellationError() }
            let pos = prompt.count + step
            let cbB = gpu.queue.makeCommandBuffer()!
            let passB = Pass(cbB, profiler: profiler)
            if !pendingCopies.isEmpty {
                var maxLenI32 = Int32(maxLen)
                for cp in pendingCopies {
                    let ec = passB.begin("copy_kv_beam")
                    ec.setComputePipelineState(bs.copyKVBeam)
                    ec.setBuffer(bs.beamK[cp.src], offset: 0, index: 0); ec.setBuffer(bs.beamV[cp.src], offset: 0, index: 1)
                    ec.setBuffer(bs.beamK[cp.dst], offset: 0, index: 2); ec.setBuffer(bs.beamV[cp.dst], offset: 0, index: 3)
                    ec.setBytes(&maxLenI32, length: 4, index: 4)
                    ec.dispatchThreadgroups(MTLSize(width: cp.nPos, height: cfg.decoder.layers * cfg.decoder.kv_heads, depth: 1),
                                            threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                }
                pendingCopies.removeAll()
            }
            for (bi, b) in active.enumerated() {
                let bt = bs.beamTokens[bi].contents().assumingMemoryBound(to: Int32.self)
                bt[pos] = Int32(b.tokens.last!)
                let bsb = bs.beamState[bi].contents().assumingMemoryBound(to: Int32.self)
                bsb[0] = Int32(pos); bsb[1] = 0; bsb[2] = Int32(pos + 1); bsb[3] = Int32(maxLen); bsb[4] = Int32(cfg.eos)
                encodeOneBeamForward(passB, bs: bs, kvSlot: b.slot, beamIdx: bi, S: T3, rows: 1)
            }
            passB.end(); cbB.commit(); cbB.waitUntilCompleted()
            if let err = cbB.error { throw err }

            struct Proposal { let parentSlot: Int; let tokens: [Int]; let logP: Double; let isEOS: Bool }
            var proposals: [Proposal] = []
            proposals.reserveCapacity(active.count * B)
            for (bi, b) in active.enumerated() {
                for item in topKLogProbs(from: bs.beamLogits[bi], vocab: cfg.decoder.vocab, k: B) {
                    proposals.append(Proposal(parentSlot: b.slot, tokens: b.tokens + [item.id],
                                              logP: b.logP + item.logp, isEOS: item.id == cfg.eos))
                }
            }
            proposals.sort { $0.logP > $1.logP }

            var survivors: [Proposal] = []
            for prop in proposals.prefix(B * 2) {
                if prop.isEOS { finished.append((prop.tokens, prop.logP)) }
                else if survivors.count < B { survivors.append(prop) }
            }
            if finished.count >= B {
                finished.sort { $0.logP > $1.logP }
                if let bestSurv = survivors.first, bestSurv.logP <= finished[B - 1].logP { break }
            }
            let srcSlots = Set(survivors.map(\.parentSlot))
            var busySlots = srcSlots
            var assignedReuse = Set<Int>()
            var nextActive: [ActiveBeam] = []
            for prop in survivors {
                if !assignedReuse.contains(prop.parentSlot) {
                    assignedReuse.insert(prop.parentSlot)
                    nextActive.append(ActiveBeam(tokens: prop.tokens, logP: prop.logP, slot: prop.parentSlot))
                } else {
                    let freeSlot = (0..<BeamState.maxBeams).first(where: { !busySlots.contains($0) })!
                    busySlots.insert(freeSlot)
                    pendingCopies.append((prop.parentSlot, freeSlot, pos + 1))
                    nextActive.append(ActiveBeam(tokens: prop.tokens, logP: prop.logP, slot: freeSlot))
                }
            }
            active = nextActive
            step += 1
        }
        for b in active { finished.append((b.tokens, b.logP)) }

        func normScore(_ f: (tokens: [Int], logP: Double)) -> Double {
            f.logP / pow(Double(max(f.tokens.count, 1)), lengthAlpha)
        }
        // A text that reached the end token wins over one that the budget or the early stop cut short.
        let ended = finished.filter { $0.tokens.last == cfg.eos }
        let best = (ended.isEmpty ? finished : ended).max { normScore($0) < normScore($1) }
        let winner = best.map { detok.decode($0.tokens) } ?? greedyText
        timing.decoder = Date().timeIntervalSince(t1) - timing.encoder
        return BeamResult(text: winner, greedyText: greedyText, minMargin: minMargin, didBeam: true, timing: timing,
                          tokens: best?.tokens.count ?? greedyIds.count, reachedEnd: (best?.tokens ?? greedyIds).last == cfg.eos)
    }
}
