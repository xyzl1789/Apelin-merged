/// 每个玻璃表面的帧占用状态；调用方用锁保护，只有 GPU 完成后才释放槽位。
/// 票据标识每一次借用，旧尺寸或重复到达的完成回调不能释放新一帧。
struct GlassFrameSlots {
    struct Ticket: Equatable {
        let index: Int
        fileprivate let id: UInt64
    }

    private var reservations: [UInt64?]
    private var nextIndex = 0
    private var nextID: UInt64 = 0

    init(capacity: Int = 3) {
        precondition(capacity > 0)
        reservations = Array(repeating: nil, count: capacity)
    }

    mutating func acquire() -> Ticket? {
        for offset in 0 ..< reservations.count {
            let index = (nextIndex + offset) % reservations.count
            guard reservations[index] == nil else { continue }
            nextID &+= 1
            reservations[index] = nextID
            nextIndex = (index + 1) % reservations.count
            return Ticket(index: index, id: nextID)
        }
        // GPU 落后时跳过这一帧，不阻塞主线程，也不覆盖仍在读取的纹理。
        return nil
    }

    mutating func release(_ ticket: Ticket) {
        guard reservations.indices.contains(ticket.index),
              reservations[ticket.index] == ticket.id
        else { return }
        reservations[ticket.index] = nil
    }

    mutating func reset() {
        reservations = Array(repeating: nil, count: reservations.count)
        nextIndex = 0
        // 不重置票据编号，防止旧尺寸的完成回调释放重建后的同一槽位。
    }
}
