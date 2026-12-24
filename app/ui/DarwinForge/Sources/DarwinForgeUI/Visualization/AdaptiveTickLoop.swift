import Foundation

/// 뷰포트의 60 Hz tick. 할 일이 없으면 10 Hz 로 늦추고, 생기면 바로 60 Hz 로 돌아온다.
///
/// 종전에는 3D 화면마다 60 Hz 타이머 둘(카메라·뷰큐브)이 쉬지 않고 돌았다 — tick 본문은 idle 이면
/// 바로 돌아갔지만 메인 스레드는 초당 120번 깨어났다. 완전히 멈추지 않는 이유: 상태를 바꾸는 경로
/// (입력·프리셋·창 크기·턴테이블)가 많아, 하나라도 깨우기를 빠뜨리면 뷰포트가 굳는다. 느린 tick 이
/// 남아 있으면 빠뜨려도 0.1초 안에 스스로 알아챈다. 입력 핸들러는 `wake()` 로 그 지연마저 없앤다.
final class AdaptiveTickLoop {
    static let fastInterval: TimeInterval = 1.0 / 60.0
    static let slowInterval: TimeInterval = 0.1
    /// 이만큼 연달아 조용하면 늦춘다(0.5초) — 관성이 잠깐 멎었다 이어지는 사이에 오르내리지 않게.
    static let quietTicksBeforeSlowing = 30

    private let isQuiet: () -> Bool
    private let tick: () -> Void
    private var timer: Timer?
    private var quietTicks = 0
    private(set) var isFast = true

    /// - Parameters:
    ///   - isQuiet: 지금 할 일이 없는가(가려져 있거나 완전히 멎었거나).
    ///   - tick: 한 프레임의 일. 빠를 때도 느릴 때도 불린다(조용하면 스스로 바로 돌아가야 한다).
    init(isQuiet: @escaping () -> Bool, tick: @escaping () -> Void) {
        self.isQuiet = isQuiet
        self.tick = tick
    }

    deinit { timer?.invalidate() }

    func start() {
        quietTicks = 0
        schedule(fast: true)
    }

    /// 입력이 들어왔다 — 다음 프레임부터 60 Hz.
    func wake() {
        quietTicks = 0
        if !isFast { schedule(fast: true) }
    }

    /// 타이머가 부른다(테스트에서도 직접 부른다).
    func fire() {
        if isQuiet() {
            quietTicks += 1
            if isFast, quietTicks >= Self.quietTicksBeforeSlowing { schedule(fast: false) }
        } else {
            quietTicks = 0
            if !isFast { schedule(fast: true) }
        }
        tick()
    }

    private func schedule(fast: Bool) {
        timer?.invalidate()
        isFast = fast
        let interval = fast ? Self.fastInterval : Self.slowInterval
        let next = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.fire() }
        // 느릴 때는 시스템이 다른 깨어남과 묶을 수 있게 여유를 준다.
        next.tolerance = fast ? 0 : interval * 0.3
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }
}
