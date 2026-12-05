/// 只验证帧占用的生产模型，不冒充 Metal 渲染、性能或真机外观验收。
@main
enum GlassFrameSlotsCheck {
    static func main() {
        var slots = GlassFrameSlots()
        let first = slots.acquire()!
        let second = slots.acquire()!
        let third = slots.acquire()!
        precondition(Set([first.index, second.index, third.index]).count == 3)
        precondition(slots.acquire() == nil, "占满后应跳帧，不能覆盖在途纹理")

        // GPU 可以迟迟不完成第一帧；先完成第二帧也只能借出第二槽。
        slots.release(second)
        let reused = slots.acquire()!
        precondition(reused.index == second.index && reused != second)
        precondition(slots.acquire() == nil)
        slots.release(second)
        precondition(slots.acquire() == nil, "重复的旧完成回调不能释放新帧")

        slots.release(first)
        slots.release(third)
        slots.release(reused)
        precondition(slots.acquire() != nil, "失败路径和正常完成均可归还槽位")

        // 尺寸变化会重建纹理；旧票据归还不能改变新资源的占用状态。
        slots.reset()
        let resized = (0 ..< 3).map { _ in slots.acquire()! }
        slots.release(first)
        slots.release(second)
        slots.release(third)
        slots.release(reused)
        precondition(slots.acquire() == nil, "旧尺寸回调不能释放新尺寸的纹理")
        slots.release(resized[0])
        let resizedAgain = slots.acquire()!
        precondition(resizedAgain.index == resized[0].index)
        precondition(resizedAgain != resized[0])

        var single = GlassFrameSlots(capacity: 1)
        for _ in 0 ..< 1000 {
            let ticket = single.acquire()!
            precondition(single.acquire() == nil)
            single.release(ticket)
            single.release(ticket)
        }
        print("通过：帧占满跳过、乱序完成、票据隔离、尺寸重建和重复释放")
    }
}
