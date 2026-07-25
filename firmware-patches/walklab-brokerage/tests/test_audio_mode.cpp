/*
 * test_audio_mode.cpp — AudioCue.h / ModeButton.h 순수 로직 호스트 테스트.
 *
 *   make -C firmware-patches/walklab-brokerage/tests
 *
 * 검증 범위:
 *   - AudioMutePasses  : 무음 모드 정책(완전 무음 + 모드 안내 예외)
 *   - AudioPreempts    : 우선순위 선점(동급 이하 무시)
 *   - AudioRateOk      : 동일 cue 레이트리밋 + 시계 역행 방어
 *   - AudioShouldPlay  : 종합 게이트
 *   - ModeBtnUpdate    : 디바운스 / SHORT / LONG / LONG 후 릴리스 에지 소비
 */

#include "../AudioCue.h"
#include "../BrokerageActions.h"
#include "../GamepadPilot.h"
#include "../ModeButton.h"

#include <stdio.h>
#include <string>

using namespace Robotis;

static int g_failures = 0;

static void check(bool cond, const char* what)
{
    if (!cond) { printf("  FAIL: %s\n", what); g_failures++; }
}

// ---------------------------------------------------------------- 무음 정책
static void test_mute(void)
{
    printf("[mute] 무음 모드 = 완전 무음, 모드 안내만 예외\n");
    check(AudioMutePasses(false, false), "음성 모드: 일반 큐 통과");
    check(AudioMutePasses(false, true),  "음성 모드: 모드 큐 통과");
    check(!AudioMutePasses(true, false), "무음 모드: 일반 큐 차단");
    check(AudioMutePasses(true, true),   "무음 모드: 모드 안내는 통과");

    // 사용자 확정(2026-07-25): E-STOP 도 무음 모드에선 억제한다.
    check(!AudioShouldPlay(true, false, AUDIO_CRITICAL, false, AUDIO_LOW, 1000, -1, 800),
          "무음 모드: CRITICAL(E-STOP)도 억제");
}

// --- 모드 안내는 어떤 게이트로도 막히지 않는다 (2026-07-25 리뷰 MEDIUM 확정) ---
// 무음 모드에서 사용자가 상태를 알 수 있는 유일한 피드백이므로 무조건 재생돼야 한다.
// 실제 억제 주체는 레이트리밋이 아니라 `busy && !AudioPreempts` 였다 —
// 직전 큐(예: 5.9s clap)가 재생 중이면 CRITICAL 이라도 동급 이하로 막혔다.
static void test_mode_cue_always_audible(void)
{
    printf("[mode-cue] 모드 안내는 레이트리밋·선점 게이트를 모두 우회\n");
    check(AudioShouldPlay(false, true, AUDIO_CRITICAL, true, AUDIO_CRITICAL, 1000, -1, 800),
          "동급 CRITICAL 재생 중이어도 모드 안내는 나간다");
    check(AudioShouldPlay(true, true, AUDIO_CRITICAL, true, AUDIO_CRITICAL, 1000, -1, 800),
          "무음 모드 + 재생 중이어도 모드 안내는 나간다");
    check(AudioShouldPlay(false, true, AUDIO_LOW, true, AUDIO_CRITICAL, 1200, 1000, 800),
          "레이트리밋 창 안이어도 모드 안내는 나간다");
    // 회귀 가드: 일반 큐는 여전히 막혀야 한다(우회가 새지 않았는가).
    check(!AudioShouldPlay(false, false, AUDIO_LOW, true, AUDIO_CRITICAL, 1200, 1000, 800),
          "일반 큐는 종전대로 차단");
}

// ------------------------------------------------------------------- 선점
static void test_preempt(void)
{
    printf("[preempt] 높은 우선순위만 선점, 동급 이하는 무시\n");
    check(AudioPreempts(AUDIO_CRITICAL, AUDIO_HIGH), "CRITICAL > HIGH");
    check(AudioPreempts(AUDIO_HIGH, AUDIO_LOW),      "HIGH > LOW");
    check(!AudioPreempts(AUDIO_MED, AUDIO_MED),      "동급은 선점 안 함");
    check(!AudioPreempts(AUDIO_LOW, AUDIO_HIGH),     "낮은 건 선점 안 함");

    check(AudioShouldPlay(false, false, AUDIO_CRITICAL, true, AUDIO_MED, 5000, -1, 800),
          "재생 중 CRITICAL 은 끼어든다");
    check(!AudioShouldPlay(false, false, AUDIO_MED, true, AUDIO_MED, 5000, -1, 800),
          "재생 중 동급은 버려진다(큐잉 없음)");
    check(AudioShouldPlay(false, false, AUDIO_LOW, false, AUDIO_LOW, 5000, -1, 800),
          "유휴 상태면 LOW 도 재생");
}

// -------------------------------------------------------------- 레이트리밋
static void test_rate(void)
{
    printf("[rate] 동일 cue 800ms 리밋\n");
    check(AudioRateOk(1000, -1, 800),   "최초 재생은 항상 통과");
    check(!AudioRateOk(1500, 1000, 800), "500ms 뒤 재발화 차단");
    check(AudioRateOk(1800, 1000, 800),  "800ms 경과 통과");
    check(AudioRateOk(1801, 1000, 800),  "801ms 경과 통과");
    check(AudioRateOk(500, 1000, 800),   "시계 역행 시 막지 않는다");

    check(!AudioShouldPlay(false, false, AUDIO_MED, false, AUDIO_LOW, 1200, 1000, 800),
          "D-패드 연타: 200ms 재입력 차단");
}

// ------------------------------------------------------------ MODE 버튼
static void test_mode_button(void)
{
    printf("[button] 디바운스 / SHORT / LONG\n");
    ModeBtnState s;

    // --- 채터링은 이벤트를 만들지 않는다 (디바운스 50ms 미만)
    ModeBtnInit(s);
    check(ModeBtnUpdate(s, true,  0)  == MODE_BTN_NONE, "누름 직후엔 확정 안 함");
    check(ModeBtnUpdate(s, false, 20) == MODE_BTN_NONE, "20ms 채터 무시");
    check(ModeBtnUpdate(s, false, 100) == MODE_BTN_NONE, "릴리스 확정돼도 눌린 적 없음");

    // --- 짧게 누름 → SHORT
    ModeBtnInit(s);
    check(ModeBtnUpdate(s, true, 0)    == MODE_BTN_NONE, "t=0 누름");
    check(ModeBtnUpdate(s, true, 60)   == MODE_BTN_NONE, "t=60 눌림 확정(이벤트 없음)");
    check(ModeBtnUpdate(s, false, 300) == MODE_BTN_NONE, "t=300 릴리스 raw 변화");
    check(ModeBtnUpdate(s, false, 360) == MODE_BTN_SHORT, "t=360 릴리스 확정 → SHORT");

    // --- 길게 누름 → 홀드 중 LONG, 릴리스는 SHORT 를 만들지 않는다
    ModeBtnInit(s);
    ModeBtnUpdate(s, true, 0);
    check(ModeBtnUpdate(s, true, 60)   == MODE_BTN_NONE, "눌림 확정");
    check(ModeBtnUpdate(s, true, 1000) == MODE_BTN_NONE, "1000ms 는 아직 LONG 아님");
    check(ModeBtnUpdate(s, true, 1560) == MODE_BTN_LONG, "누름후 1500ms 경과 → LONG");
    check(ModeBtnUpdate(s, true, 2000) == MODE_BTN_NONE, "LONG 은 한 번만");
    ModeBtnUpdate(s, false, 2100);
    check(ModeBtnUpdate(s, false, 2200) == MODE_BTN_NONE,
          "LONG 후 릴리스는 SHORT 를 만들지 않는다(에지 소비)");

    // --- LONG 후 다시 짧게 누르면 정상적으로 SHORT
    check(ModeBtnUpdate(s, true, 3000) == MODE_BTN_NONE, "재누름");
    check(ModeBtnUpdate(s, true, 3060) == MODE_BTN_NONE, "재누름 확정");
    ModeBtnUpdate(s, false, 3200);
    check(ModeBtnUpdate(s, false, 3300) == MODE_BTN_SHORT, "다음 누름은 다시 SHORT");
}

// -------------------------------------------- side → cue id (에셋 이름 정합)
static void test_side_to_cue(void)
{
    printf("[cue] side → cue id, 에셋 카탈로그와 1:1\n");
    check(std::string(ActionSideToCue(GP_KICK_LEFT))  == "kick_left",  "킥 좌");
    check(std::string(ActionSideToCue(GP_KICK_RIGHT)) == "kick_right", "킥 우");
    check(std::string(ActionSideToCue(GP_ACTION_STAND)) == "stand",    "서기");
    check(std::string(ActionSideToCue(GP_ACTION_SIT))   == "sit",      "앉기");
    check(std::string(ActionSideToCue(GP_ACTION_PASS_LEFT))  == "pass_left",  "패스 좌");
    check(std::string(ActionSideToCue(GP_ACTION_PASS_RIGHT)) == "pass_right", "패스 우");
    check(std::string(ActionSideToCue(GP_ACTION_GREET)) == "greet", "인사(msync)");
    check(std::string(ActionSideToCue(GP_ACTION_CLAP))  == "clap",  "박수(msync)");
    check(std::string(ActionSideToCue(GP_ACTION_WAVE))  == "wave",  "손흔들기(msync)");
    // 공장 번역 'oops'(어이쿠)와 충돌하지 않도록 분리된 id 여야 한다.
    check(std::string(ActionSideToCue(GP_ACTION_OOPS)) == "oops_motion",
          "당황 모션은 oops 가 아니라 oops_motion");
    check(std::string(ActionSideToCue(-1)) == "", "미지 side = 빈 문자열(무음 no-op)");

    // 모든 유효 side 가 비어있지 않은 cue 를 갖는다(누락 방지).
    const int sides[] = { GP_KICK_LEFT, GP_KICK_RIGHT, GP_ACTION_STAND, GP_ACTION_SIT,
                          GP_ACTION_PASS_LEFT, GP_ACTION_PASS_RIGHT, GP_ACTION_GREET,
                          GP_ACTION_CLAP, GP_ACTION_OOPS, GP_ACTION_WAVE };
    for (unsigned i = 0; i < sizeof(sides)/sizeof(sides[0]); i++)
        check(ActionSideToCue(sides[i])[0] != '\0', "유효 side 는 cue 를 갖는다");
}

int main(void)
{
    printf("=== test_audio_mode ===\n");
    test_side_to_cue();
    test_mute();
    test_mode_cue_always_audible();
    test_preempt();
    test_rate();
    test_mode_button();
    if (g_failures == 0) { printf("PASS — 전 항목 통과\n"); return 0; }
    printf("FAIL — %d건\n", g_failures);
    return 1;
}
