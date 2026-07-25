/*
 * AudioCue.h — 온보드 음성 큐 재생기 (2026-07-25).
 *
 * 왜 공장 LinuxActionScript::PlayMP3 를 안 쓰는가 — 실기 프로브에서 세 결함 확인:
 *   1. `madplay` 가 glibc 힙 손상으로 크래시(재현 3/3, `corrupted size vs. prev_size`).
 *      디코더는 멀쩡하고(`-o wave:` 정상) ALSA 출력단만 깨졌다.
 *   2. fork 후 waitpid 를 안 해 `madplay <defunct>` 좀비가 누적된다(실기 관측 3개).
 *   3. 우선순위·레이트리밋 개념이 없어 무조건 이전 클립을 SIGKILL 한다.
 * → `aplay` + WAV 로 우회한다. 실측 오버헤드 ~70ms(200ms 클립 5회 0.27s 고정, 편차 ±5ms).
 *
 * 에셋: /robotis/Data/df-audio/cues/<cue_id>.wav (22.05kHz mono 16-bit, 피크 -3dBFS)
 *       Mac `tools/audio-cues/render.sh` 가 생성·배포. 로봇엔 TTS 엔진이 없다(파일 재생 전용).
 *
 * 이 헤더의 순수 함수(AudioShouldPlay 등)는 Robot:: 의존이 0 이라 호스트 테스트 대상이다.
 * (tests/test_audiocue.cpp — BrokerageActions.h 와 같은 패턴)
 */

#ifndef _AUDIO_CUE_H_
#define _AUDIO_CUE_H_

namespace Robotis {

/// 큐 우선순위. 높은 값이 낮은 값을 **선점**한다(동급 이하는 무시, 큐잉 없음).
/// 데모에서 소리가 밀려 쌓이면 상황과 어긋나므로 큐잉하지 않는다.
enum AudioPriority {
    AUDIO_LOW      = 0,   ///< 피드백성 (준비 완료 등)
    AUDIO_MED      = 1,   ///< 상태 전이 (시동·트래킹 토글·모션)
    AUDIO_HIGH     = 2,   ///< 안전 (낙상·워치독·배터리)
    AUDIO_CRITICAL = 3    ///< E-STOP
};

/// 동일 cue 재발화 최소 간격 — D-패드 연타로 음성이 겹치는 것을 막는다.
static const long long AUDIO_RATE_LIMIT_MS = 800;

/// **무음 모드 정책 (2026-07-25 사용자 확정)** — 완전 무음.
/// 모드 전환 안내만 예외다: 안 그러면 사용자가 지금 어느 모드인지 알 방법이 없다.
/// E-STOP 등 안전 큐도 무음 모드에선 억제한다 — 안전 상태는 LED + 모션 정지로 이미
/// 드러나며, "무음 모드인데 갑자기 소리가 난다"가 더 나쁜 놀람이다.
/// (E-STOP **동작 자체**는 음성과 완전히 독립이며 어떤 경우에도 지연되지 않는다.)
inline bool AudioMutePasses(bool muted, bool is_mode_cue)
{
    return !muted || is_mode_cue;
}

/// 선점 판정 — 더 높은 우선순위만 재생 중인 큐를 끊는다.
inline bool AudioPreempts(int new_priority, int current_priority)
{
    return new_priority > current_priority;
}

/// 동일 cue 레이트리밋. last_ms < 0 = 미재생(항상 통과).
inline bool AudioRateOk(long long now_ms, long long last_ms, long long gap_ms)
{
    if (last_ms < 0) return true;
    if (now_ms < last_ms) return true;          // 시계 역행 방어 — 막지 않는다.
    return (now_ms - last_ms) >= gap_ms;
}

/// 종합 게이트. 재생 여부를 이 한 함수가 결정한다(호스트 테스트의 주 대상).
inline bool AudioShouldPlay(bool muted, bool is_mode_cue, int new_priority,
                            bool busy, int current_priority,
                            long long now_ms, long long last_ms, long long gap_ms)
{
    if (!AudioMutePasses(muted, is_mode_cue))  return false;
    // **모드 안내는 무조건 재생 (2026-07-25 리뷰 MEDIUM 확정)**
    // 모드 안내는 무음 모드에서 사용자가 상태를 알 수 있는 **유일한** 피드백이다.
    // 이걸 레이트리밋이나 선점 게이트가 삼키면 "모드는 바뀌었는데 안내가 없는" 조합이
    // 생기고, 무음 모드에선 그 뒤로 어떤 소리도 안 나므로 복구 단서가 영영 없다.
    // 실제 억제 주체는 레이트리밋이 아니라 `busy && !AudioPreempts` 였다 —
    // 직전 큐(예: 5.9s clap)가 재생 중이면 CRITICAL 이라도 동급 이하로 막혔다.
    if (is_mode_cue)                           return true;
    if (!AudioRateOk(now_ms, last_ms, gap_ms)) return false;
    if (busy && !AudioPreempts(new_priority, current_priority)) return false;
    return true;
}

/// 큐 재생기. 싱글턴이 아니라 브로커리지가 멤버로 소유한다(수명 = walklab 세션).
class AudioCue {
public:
    static const char* const DEFAULT_DIR;   ///< /robotis/Data/df-audio/cues
    static const char* const PLAYER;        ///< /usr/bin/aplay

    AudioCue();
    ~AudioCue();

    /// 에셋 디렉터리 확인 + 믹서 볼륨 세팅. 실패해도 no-op 로 계속 동작한다.
    /// @param dir  0 이면 DEFAULT_DIR.
    /// @return 디렉터리가 읽히면 true.
    bool Init(const char* dir = 0);

    /// 큐 발화. 게이트를 통과하면 fork+execl(aplay). **블로킹하지 않는다.**
    /// @param cue_id      확장자 없는 파일명 (예: "kick_left")
    /// @param priority    AudioPriority
    /// @param is_mode_cue 무음 모드에서도 나가야 하는 모드 안내면 true
    /// @return 실제로 재생을 시작했으면 true.
    bool Play(const char* cue_id, int priority, bool is_mode_cue = false);

    /// 매 폴링마다 호출 — 끝난 자식을 reap 한다(**좀비 방지**). 블로킹하지 않는다.
    void Poll();

    /// 재생이 끝날 때까지 **블로킹**하고 reap 한다.
    /// 폴링 루프가 없는 호출자(main.cpp 부팅 시퀀스)를 위한 것 — Play 후 Poll 이 다시
    /// 불리지 않으면 자식이 좀비로 남는다(실기 회귀 관측 2026-07-25). 부팅 안내는
    /// 어차피 순차 실행이라 대기 비용이 무해하다. (공장 PlayMP3Wait 와 같은 의미.)
    void Wait();

    /// 재생 중이면 중단. (walklab 종료 등)
    void StopAll();

    void SetMuted(bool muted) { m_muted = muted; }
    bool IsMuted() const      { return m_muted; }
    bool IsReady() const      { return m_ready; }

private:
    AudioCue(const AudioCue&);
    AudioCue& operator=(const AudioCue&);

    /// 지금 재생 중인 자식이 살아 있는지 (Poll 이 갱신).
    bool Busy() const { return m_pid > 0; }

    static const int MAX_TRACKED_CUES = 64;   ///< 레이트리밋 링(에셋 49종 + 여유)

    char      m_dir[256];
    bool      m_ready;
    bool      m_muted;
    int       m_pid;              ///< 재생 중 자식 pid, 없으면 -1
    int       m_cur_priority;
    char      m_ids[MAX_TRACKED_CUES][32];    ///< 레이트리밋 대상 cue_id
    long long m_last_ms[MAX_TRACKED_CUES];
    int       m_id_count;

    long long NowMs() const;
    int  SlotFor(const char* cue_id);   ///< 없으면 신규 할당, 가득 차면 -1
};

}   // namespace Robotis

#endif
