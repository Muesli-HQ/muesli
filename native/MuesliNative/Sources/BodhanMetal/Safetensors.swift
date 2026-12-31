import Foundation
import Darwin

/// Minimal read-only mmap reader for Hugging Face `.safetensors` files.
final class SafetensorsFile {
    struct TensorInfo: Decodable {
        let dtype: String
        let shape: [Int]
        let data_offsets: [Int]

        var byteCount: Int { data_offsets[1] - data_offsets[0] }
    }

    let tensors: [String: TensorInfo]
    private let basePtr: UnsafeMutableRawPointer
    private let fileSize: Int
    private let dataStart: Int

    init(url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw BodhanMetalError.missingWeights(url.path)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, let size = Int(exactly: st.st_size), size > 8 else {
            throw BodhanMetalError.invalidWeights("Invalid safetensors file size: \(url.path)")
        }

        let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
        guard mapped != MAP_FAILED, let ptr = mapped else {
            throw BodhanMetalError.invalidWeights("Failed to mmap safetensors: \(url.path)")
        }

        var headerLenLE: UInt64 = 0
        memcpy(&headerLenLE, ptr, 8)
        guard let headerLen = Int(exactly: UInt64(littleEndian: headerLenLE)),
              headerLen > 0, headerLen <= size - 8 else {
            munmap(ptr, size)
            throw BodhanMetalError.invalidWeights("Corrupt safetensors header length in \(url.path)")
        }

        let headerData = Data(bytesNoCopy: ptr.advanced(by: 8), count: headerLen, deallocator: .none)
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: headerData)
        } catch {
            munmap(ptr, size)
            throw BodhanMetalError.invalidWeights("Corrupt safetensors JSON header: \(error)")
        }
        guard let dict = rawObj as? [String: Any] else {
            munmap(ptr, size)
            throw BodhanMetalError.invalidWeights("Safetensors header is not a JSON object")
        }

        let dataStartOffset = 8 + headerLen
        let dataBytes = size - dataStartOffset
        var parsed: [String: TensorInfo] = [:]
        parsed.reserveCapacity(dict.count)

        for (key, value) in dict {
            if key == "__metadata__" { continue }
            guard let entry = value as? [String: Any],
                  let dtype = entry["dtype"] as? String,
                  let shape = entry["shape"] as? [Int],
                  let offsets = entry["data_offsets"] as? [Int],
                  offsets.count == 2,
                  offsets[0] >= 0, offsets[1] >= offsets[0], offsets[1] <= dataBytes else {
                munmap(ptr, size)
                throw BodhanMetalError.invalidWeights("Invalid tensor entry '\(key)' in \(url.path)")
            }
            parsed[key] = TensorInfo(dtype: dtype, shape: shape, data_offsets: offsets)
        }

        self.tensors = parsed
        self.basePtr = ptr
        self.fileSize = size
        self.dataStart = dataStartOffset
    }

    deinit {
        munmap(basePtr, fileSize)
    }

    func require(_ name: String, dtype: String, shape: [Int]) throws -> (ptr: UnsafeRawPointer, bytes: Int) {
        guard let info = tensors[name] else {
            throw BodhanMetalError.invalidWeights("Missing tensor: \(name)")
        }
        guard info.dtype == dtype else {
            throw BodhanMetalError.invalidWeights("Tensor \(name) dtype \(info.dtype) != expected \(dtype)")
        }
        guard info.shape == shape else {
            throw BodhanMetalError.invalidWeights("Tensor \(name) shape \(info.shape) != expected \(shape)")
        }
        let expectedElemBytes: Int
        switch dtype {
        case "F16", "BF16": expectedElemBytes = 2
        case "F32", "U32", "I32": expectedElemBytes = 4
        case "U8", "I8": expectedElemBytes = 1
        default: throw BodhanMetalError.invalidWeights("Unsupported dtype \(dtype) for \(name)")
        }
        let expectedBytes = shape.reduce(1, *) * expectedElemBytes
        guard info.byteCount == expectedBytes else {
            throw BodhanMetalError.invalidWeights("Tensor \(name) byteCount \(info.byteCount) != \(expectedBytes)")
        }
        return (UnsafeRawPointer(basePtr.advanced(by: dataStart + info.data_offsets[0])), info.byteCount)
    }
}
