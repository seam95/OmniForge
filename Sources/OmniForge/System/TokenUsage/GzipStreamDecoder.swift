import Foundation
import zlib

/// gzip 文本流式逐行解压器（供 Magpie `usage-archive/usage-*.jsonl.gz` 使用）。
///
/// 零新增包依赖：直接调用 macOS 系统 `zlib`（`gzopen`/`gzread`/`gzclose`），
/// 原生支持多 member gzip 拼接；遇超长完整行跳过并继续，内存峰值恒定 ≤ chunkBytes，
/// 总解压量受 `maxDecodedBytes` 限制以防御 zip bomb。
enum GzipStreamDecoder {
    static let chunkBytes = 64 * 1024
    static let defaultMaxLineBytes = JSONLStreamReader.maxLineBytes
    static let defaultMaxDecodedBytes = 512 * 1024 * 1024

    /// 流式读取 `.gz` 文件，每遇到完整一行（不含 `\n`）即回调 `consume`。
    /// - Returns: `true` 表示读取完整结束；`false` 表示打开/解压失败或超过解压预算。
    @discardableResult
    static func forEachLine(
        fileURL: URL,
        maxLineBytes: Int = defaultMaxLineBytes,
        maxDecodedBytes: Int = defaultMaxDecodedBytes,
        consume: (String) -> Void
    ) -> Bool {
        // zlib 的 gzopen/gzread 对非 gzip 文件默认透传明文而非报错：
        // 先校验 gzip 魔数（0x1F 0x8B），防止损坏文件或非 gzip 文件被误判成功。
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return false
        }
        let magic = (try? handle.read(upToCount: 2)) ?? Data()
        try? handle.close()
        guard magic.count == 2, magic[0] == 0x1F, magic[1] == 0x8B else {
            return false
        }

        guard let gzFile = fileURL.path.withCString({ path in
            gzopen(path, "rb")
        }) else {
            return false
        }
        var closed = false
        defer {
            if !closed {
                _ = gzclose(gzFile)
            }
        }

        var buffer = [UInt8](repeating: 0, count: chunkBytes)
        var pending = Data()
        var totalDecodedBytes = 0
        var skippingOverlongLine = false

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return gzread(gzFile, base, UInt32(chunkBytes))
            }
            if bytesRead < 0 {
                return false
            }
            if bytesRead == 0 {
                break
            }
            if gzdirect(gzFile) != 0 {
                return false
            }
            let count = Int(bytesRead)
            totalDecodedBytes += count
            if totalDecodedBytes > maxDecodedBytes {
                return false
            }

            var rest = buffer[0..<count]
            if skippingOverlongLine {
                guard let newline = rest.firstIndex(of: UInt8(ascii: "\n")) else {
                    continue
                }
                rest = rest[rest.index(after: newline)...]
                skippingOverlongLine = false
            }

            // 仅在新增切片 rest 内扫描换行，避免接近 4MB 的大行每块重扫整个 pending（O(N²)）。
            while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
                let prefixBytes = rest[..<newline]
                if pending.isEmpty {
                    if prefixBytes.count <= maxLineBytes {
                        consume(String(decoding: prefixBytes, as: UTF8.self))
                    }
                } else if pending.count + prefixBytes.count <= maxLineBytes {
                    pending.append(contentsOf: prefixBytes)
                    consume(String(decoding: pending, as: UTF8.self))
                    pending.removeAll(keepingCapacity: true)
                } else {
                    pending.removeAll(keepingCapacity: false)
                }
                rest = rest[rest.index(after: newline)...]
            }

            if !rest.isEmpty {
                if pending.count + rest.count > maxLineBytes {
                    skippingOverlongLine = true
                    pending.removeAll(keepingCapacity: false)
                } else {
                    pending.append(contentsOf: rest)
                }
            }
        }

        // zlib 遇截断 gzip 文件时 gzread 会先返回已解压字节随后返回 0（而非 -1），
        // 真实错误 Z_BUF_ERROR 位于 gzerror 与 gzclose 中；必须双检通过才消费尾行并返回 true。
        var errnum: Int32 = Z_OK
        _ = gzerror(gzFile, &errnum)
        let reachedEOF = gzeof(gzFile) != 0
        let closeStatus = gzclose(gzFile)
        closed = true
        guard errnum == Z_OK, reachedEOF, closeStatus == Z_OK else {
            return false
        }

        // 最后一行若未以换行结尾且未超长，也正常消费。
        if !skippingOverlongLine, !pending.isEmpty, pending.count <= maxLineBytes {
            consume(String(decoding: pending, as: UTF8.self))
        }
        return true
    }
}
