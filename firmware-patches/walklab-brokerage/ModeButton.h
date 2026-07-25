/*
 * ModeButton.h — 후면 MODE 버튼 에지 검출 (2026-07-25). 헤더 온리, Robot:: 의존 0.
 *
 * === 왜 필요한가: 기존 배선은 동작하지 않는다 ===
 * WalkLabBrokerage.cpp 의 "후면 MODE 버튼 정지" 는 `StatusCheck::m_is_started == 0` 을
 * 폴링하는데, `StatusCheck::Check()` 는 main.cpp 의 while(1) 안에서만 호출된다. walklab 은
 * **그 루프에 도달하기 전** Run() 에서 블로킹하므로(main.cpp:229), 세션 동안 m_is_started 를
 * 0 으로 만드는 주체가 아무도 없다. 진입 직전 1 로 세팅된 뒤 그대로 고정된다.
 * → MODE 버튼은 walklab 중 **무동작**이었다.
 *
 * 다만 원시 버튼 값은 살아 있다: MotionManager.cpp:339 가 8ms 모션 타이머에서 CM730
 * bulk-read 버퍼로 `MotionStatus::BUTTON` 을 계속 갱신한다. 그래서 브로커리지가 이 값을
 * 직접 에지 검출한다. (BTN_MODE = 1, BTN_START = 2 — StatusCheck.h:31-32)
 *
 * === 동작 ===
 *   짧게 누름 (<1500ms) → MODE_BTN_SHORT : 음성 ON ↔ OFF 토글
 *   길게 누름 (≥1500ms) → MODE_BTN_LONG  : walklab 종료
 * 롱프레스는 **홀드 중 임계를 넘는 즉시** 발화한다(릴리스를 기다리지 않는다) — 사용자가
 * "언제 떼야 하지" 를 고민하지 않게. 그리고 그 누름의 릴리스는 SHORT 를 만들지 않는다.
 */

#ifndef _MODE_BUTTON_H_
#define _MODE_BUTTON_H_

namespace Robotis {

enum ModeBtnEvent {
    MODE_BTN_NONE  = 0,
    MODE_BTN_SHORT = 1,
    MODE_BTN_LONG  = 2
};

/// CM730 P_BUTTON 비트 (StatusCheck.h 와 동일 — 헤더 의존을 만들지 않으려 재선언).
static const int MODE_BTN_BIT   = 1;   ///< BTN_MODE
static const int START_BTN_BIT  = 2;   ///< BTN_START

static const long long MODE_BTN_DEBOUNCE_MS = 50;
static const long long MODE_BTN_LONG_MS     = 1500;

struct ModeBtnState {
    bool      stable;      ///< 디바운스를 통과한 눌림 상태
    bool      raw;         ///< 마지막으로 본 원시 상태
    long long raw_since;   ///< raw 가 바뀐 시각
    long long press_ms;    ///< stable 눌림 시작 시각 (미눌림 = -1)
    bool      long_fired;  ///< 이번 누름에서 LONG 이 이미 나갔는가
};

inline void ModeBtnInit(ModeBtnState& s)
{
    s.stable = false;
    s.raw = false;
    s.raw_since = 0;
    s.press_ms = -1;
    s.long_fired = false;
}

/// @param raw  이번 폴링의 원시 눌림 여부 ((MotionStatus::BUTTON & MODE_BTN_BIT) != 0)
/// @param now  단조 증가 ms
/// @return ModeBtnEvent
inline int ModeBtnUpdate(ModeBtnState& s, bool raw, long long now)
{
    if (raw != s.raw) {          // 원시 변화 — 디바운스 타이머 재시작
        s.raw = raw;
        s.raw_since = now;
    }

    if (s.raw != s.stable && (now - s.raw_since) >= MODE_BTN_DEBOUNCE_MS) {
        s.stable = s.raw;
        if (s.stable) {          // 눌림 확정
            s.press_ms = now;
            s.long_fired = false;
        } else {                 // 릴리스 확정
            const bool fire_short = !s.long_fired;
            s.press_ms = -1;
            s.long_fired = false;
            if (fire_short) return MODE_BTN_SHORT;
            return MODE_BTN_NONE;   // LONG 이 이미 나간 누름 — 에지 소비
        }
    }

    if (s.stable && !s.long_fired && s.press_ms >= 0 &&
        (now - s.press_ms) >= MODE_BTN_LONG_MS) {
        s.long_fired = true;
        return MODE_BTN_LONG;
    }

    return MODE_BTN_NONE;
}

}   // namespace Robotis

#endif
