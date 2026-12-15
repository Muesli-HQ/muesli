import Foundation
import Darwin
import Metal

/// Read-only loader for Hugging Face `.safetensors` files.
/// Always prefers zero-copy `mmap` -> `MTLBuffer(bytesNoCopy:)` (kernels use byte-addressed loads
/// so arbitrary header alignments like `dataStart % 4 == 3` never require a RAM copy), falling back
/// to a single page-aligned `pread` only if `mmap` or `bytesNoCopy` fails.
final class SafetensorsLoader {
    struct TensorInfo {
        let dtype: String
        let shape: [Int]
        let offset: Int // byte offset inside `buffer`
        let byteCount: Int
    }

    let tensors: [String: TensorInfo]
    let buffer: MTLBuffer
    let isZeroCopyMmap: Bool

    static let maxHeaderBytes = 64 * 1024 * 1024

    /// Header-only validation (used by unit tests without needing a GPU buffer).
    static func parseHeader(url: URL) throws -> (tensors: [String: (dtype: String, shape: [Int], dataOffsets: [Int])], dataStart: Int, fileSize: Int) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw LFM3MetalError.missingWeights(url.path)
        }
        defer { close(fd) }
        return try parseHeader(fd: fd, path: url.path)
    }

    private static func preadExact(fd: Int32, dst: UnsafeMutableRawPointer, count: Int, offset: Int) -> Bool {
        var done = 0
        while done < count {
            let n = pread(fd, dst.advanced(by: done), count - done, off_t(offset + done))
            if n > 0 {
                done += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func parseHeader(fd: Int32, path: String) throws -> (tensors: [String: (dtype: String, shape: [Int], dataOffsets: [Int])], dataStart: Int, fileSize: Int) {
        var st = stat()
        guard fstat(fd, &st) == 0, let size = Int(exactly: st.st_size), size > 8 else {
            throw LFM3MetalError.invalidWeights("Invalid safetensors file size: \(path)")
        }

        var headerLenLE: UInt64 = 0
        let readLenOK = withUnsafeMutableBytes(of: &headerLenLE) { buf in
            preadExact(fd: fd, dst: buf.baseAddress!, count: 8, offset: 0)
        }
        guard readLenOK else {
            throw LFM3MetalError.invalidWeights("Failed to read safetensors header length: \(path)")
        }
        guard let headerLen = Int(exactly: UInt64(littleEndian: headerLenLE)),
              headerLen > 0, headerLen <= maxHeaderBytes, headerLen <= size - 8 else {
            throw LFM3MetalError.invalidWeights("Corrupt safetensors header length in \(path)")
        }

        var headerBytes = Data(count: headerLen)
        let readHeaderOK = headerBytes.withUnsafeMutableBytes { buf in
            preadExact(fd: fd, dst: buf.baseAddress!, count: headerLen, offset: 8)
        }
        guard readHeaderOK else {
            throw LFM3MetalError.invalidWeights("Failed to read safetensors header JSON: \(path)")
        }

        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: headerBytes)
        } catch {
            throw LFM3MetalError.invalidWeights("Corrupt safetensors JSON header: \(error)")
        }
        guard let dict = rawObj as? [String: Any] else {
            throw LFM3MetalError.invalidWeights("Safetensors header is not a JSON object")
        }

        let dataStartOffset = 8 + headerLen
        let dataBytes = size - dataStartOffset
        var parsed: [String: (dtype: String, shape: [Int], dataOffsets: [Int])] = [:]
        parsed.reserveCapacity(dict.count)

        for (key, value) in dict {
            if key == "__metadata__" { continue }
            guard let entry = value as? [String: Any],
                  let dtype = entry["dtype"] as? String,
                  let shape = entry["shape"] as? [Int],
                  let offsets = entry["data_offsets"] as? [Int],
                  offsets.count == 2,
                  offsets[0] >= 0, offsets[1] >= offsets[0], offsets[1] <= dataBytes else {
                throw LFM3MetalError.invalidWeights("Invalid tensor entry '\(key)' in \(path)")
            }
            parsed[key] = (dtype, shape, offsets)
        }
        let sortedRanges = parsed.values
            .map { ($0.dataOffsets[0], $0.dataOffsets[1]) }
            .sorted { a, b in a.0 != b.0 ? a.0 < b.0 : a.1 < b.1 }
        var prevEnd = 0
        for (start, end) in sortedRanges {
            guard start >= prevEnd else {
                throw LFM3MetalError.invalidWeights("Overlapping tensor byte ranges in \(path)")
            }
            prevEnd = end
        }
        return (parsed, dataStartOffset, size)
    }

    init(url: URL, device: MTLDevice) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw LFM3MetalError.missingWeights(url.path)
        }
        defer { close(fd) }

        let (rawTensors, dataStart, fileSize) = try Self.parseHeader(fd: fd, path: url.path)
        let dataBytes = fileSize - dataStart
        let pageSize = Int(getpagesize())

        // Always use zero-copy mmap -> MTLBuffer(bytesNoCopy:); Kernels.metal uses byte-addressed
        // loads so arbitrary safetensors header alignments (like LFM3's dataStart % 4 == 3) never double-buffer.
        if fileSize <= device.maxBufferLength {
            let mappedLen = ((fileSize + pageSize - 1) / pageSize) * pageSize
            let mapped = mmap(nil, mappedLen, PROT_READ, MAP_PRIVATE, fd, 0)
            if mapped != MAP_FAILED, let ptr = mapped {
                if let mtlBuf = device.makeBuffer(
                    bytesNoCopy: ptr,
                    length: mappedLen,
                    options: .storageModeShared,
                    deallocator: { p, len in munmap(p, len) }
                ) {
                    var mappedTensors: [String: TensorInfo] = [:]
                    mappedTensors.reserveCapacity(rawTensors.count)
                    for (k, v) in rawTensors {
                        mappedTensors[k] = TensorInfo(
                            dtype: v.dtype,
                            shape: v.shape,
                            offset: dataStart + v.dataOffsets[0],
                            byteCount: v.dataOffsets[1] - v.dataOffsets[0]
                        )
                    }
                    self.tensors = mappedTensors
                    self.buffer = mtlBuf
                    self.isZeroCopyMmap = true
                    return
                }
                munmap(ptr, mappedLen)
            }
        }

        guard dataBytes > 0, dataBytes <= device.maxBufferLength else {
            throw LFM3MetalError.invalidWeights("Invalid weight payload size \(dataBytes)")
        }
        let alignedLen = ((dataBytes + pageSize - 1) / pageSize) * pageSize
        guard alignedLen <= device.maxBufferLength else {
            throw LFM3MetalError.invalidWeights("Aligned weight payload \(alignedLen) exceeds Metal maxBufferLength")
        }
        var rawPtr: UnsafeMutableRawPointer?
        guard posix_memalign(&rawPtr, pageSize, alignedLen) == 0, let dst = rawPtr else {
            throw LFM3MetalError.invalidWeights("Failed to allocate \(alignedLen)-byte aligned weight buffer")
        }
        _ = fcntl(fd, F_NOCACHE, 1)
        var totalRead = 0
        let chunkMax = 64 * 1024 * 1024
        while totalRead < dataBytes {
            let toRead = min(chunkMax, dataBytes - totalRead)
            guard Self.preadExact(fd: fd, dst: dst.advanced(by: totalRead), count: toRead, offset: dataStart + totalRead) else {
                free(dst)
                throw LFM3MetalError.invalidWeights("Failed to read safetensors payload at offset \(totalRead)")
            }
            totalRead += toRead
        }
        guard let mtlBuf = device.makeBuffer(
            bytesNoCopy: dst,
            length: alignedLen,
            options: .storageModeShared,
            deallocator: { ptr, _ in free(ptr) }
        ) else {
            free(dst)
            throw LFM3MetalError.invalidWeights("Failed to wrap \(alignedLen)-byte buffer as Metal bytesNoCopy")
        }
        var mappedTensors: [String: TensorInfo] = [:]
        mappedTensors.reserveCapacity(rawTensors.count)
        for (k, v) in rawTensors {
            mappedTensors[k] = TensorInfo(
                dtype: v.dtype,
                shape: v.shape,
                offset: v.dataOffsets[0],
                byteCount: v.dataOffsets[1] - v.dataOffsets[0]
            )
        }
        self.tensors = mappedTensors
        self.buffer = mtlBuf
        self.isZeroCopyMmap = false
    }

    func require(_ name: String, dtype: String, shape: [Int]) throws -> Int {
        guard let info = tensors[name] else {
            throw LFM3MetalError.invalidWeights("Missing tensor: \(name)")
        }
        guard info.dtype == dtype else {
            throw LFM3MetalError.invalidWeights("Tensor \(name) dtype \(info.dtype) != expected \(dtype)")
        }
        guard info.shape == shape else {
            throw LFM3MetalError.invalidWeights("Tensor \(name) shape \(info.shape) != expected \(shape)")
        }
        let elemBytes: Int
        switch dtype {
        case "F16", "BF16": elemBytes = 2
        case "F32", "U32", "I32": elemBytes = 4
        case "U8", "I8": elemBytes = 1
        default: throw LFM3MetalError.invalidWeights("Unsupported dtype \(dtype) for \(name)")
        }
        var elementCount = 1
        for dim in shape {
            guard dim >= 0 else {
                throw LFM3MetalError.invalidWeights("Negative dimension in tensor \(name)")
            }
            let (prod, overflow) = elementCount.multipliedReportingOverflow(by: dim)
            guard !overflow else {
                throw LFM3MetalError.invalidWeights("Tensor \(name) element count overflows Int")
            }
            elementCount = prod
        }
        let (expectedBytes, bytesOverflow) = elementCount.multipliedReportingOverflow(by: elemBytes)
        guard !bytesOverflow, info.byteCount == expectedBytes else {
            throw LFM3MetalError.invalidWeights("Tensor \(name) byteCount \(info.byteCount) mismatch")
        }
        return info.offset
    }
}
