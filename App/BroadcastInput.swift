#if os(iOS)
import Foundation
import TVMedia
import YingxiaAether

final class BroadcastInput: AetherStreamInput, @unchecked Sendable {
    private let source: OpaquePointer
    private let reader = NSLock()

    init(url: URL, headers: [String: String], dash: Bool) throws {
        let fields = headers.sorted { $0.key < $1.key }.compactMap { name, value -> String? in
            guard !name.isEmpty, !name.contains(":"), !name.contains(where: { $0.isWhitespace }),
                  !value.contains("\r"), !value.contains("\n") else { return nil }
            return "\(name): \(value)\r\n"
        }.joined()
        guard let source = tvm_broadcast_create(url.absoluteString, fields, dash ? 1 : 0) else {
            throw PlaybackFailure(message: "无法打开直播协议输入")
        }
        self.source = source
    }
    deinit { tvm_broadcast_free(source) }
    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        reader.withLock { tvm_broadcast_read(source, buffer, size) }
    }
    func cancel() { tvm_broadcast_cancel(source) }
}
#endif
