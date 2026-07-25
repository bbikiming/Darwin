/*
 * AudioCue.cpp — `aplay` 기반 온보드 큐 재생 (2026-07-25).
 * 설계 근거는 AudioCue.h 주석 참조. Robot:: 프레임워크 의존 0 (POSIX 만 사용).
 */

#include "AudioCue.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

namespace Robotis {

const char* const AudioCue::DEFAULT_DIR = "/robotis/Data/df-audio/cues";
const char* const AudioCue::PLAYER      = "/usr/bin/aplay";

AudioCue::AudioCue()
    : m_ready(false), m_muted(false), m_pid(-1),
      m_cur_priority(AUDIO_LOW), m_id_count(0)
{
    m_dir[0] = '\0';
    memset(m_ids, 0, sizeof(m_ids));
    for (int i = 0; i < MAX_TRACKED_CUES; i++) m_last_ms[i] = -1;
}

AudioCue::~AudioCue()
{
    StopAll();
}

long long AudioCue::NowMs() const
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

bool AudioCue::Init(const char* dir)
{
    snprintf(m_dir, sizeof(m_dir), "%s", dir ? dir : DEFAULT_DIR);

    struct stat st;
    if (stat(m_dir, &st) != 0 || !S_ISDIR(st.st_mode)) {
        fprintf(stderr, "[AudioCue] 에셋 디렉터리 없음: %s — 음성 비활성\n", m_dir);
        m_ready = false;
        return false;
    }
    if (access(PLAYER, X_OK) != 0) {
        fprintf(stderr, "[AudioCue] %s 실행 불가 — 음성 비활성\n", PLAYER);
        m_ready = false;
        return false;
    }

    // 볼륨 세팅. `alsactl store` 는 /var/lib/alsa 쓰기(root) 를 요구해 재부팅 시
    // 믹서가 기본값(Master 66% = -22dB)으로 돌아간다. demo 는 root 로 도니 여기서
    // 매 기동 세팅하면 sudo 없이 영구 효과와 같아진다.
    //   86% = -9dB. 100%(0dB)로 두면 앰프가 포화해 오히려 지직거린다(실기 청취 확정).
    if (system("amixer -q set Master 86% unmute >/dev/null 2>&1") == -1)
        fprintf(stderr, "[AudioCue] amixer Master 실패 errno=%d\n", errno);
    if (system("amixer -q set PCM 100% >/dev/null 2>&1") == -1)
        fprintf(stderr, "[AudioCue] amixer PCM 실패 errno=%d\n", errno);

    m_ready = true;
    printf("[AudioCue] ready — dir=%s player=%s (Master 86%%)\n", m_dir, PLAYER);
    return true;
}

int AudioCue::SlotFor(const char* cue_id)
{
    for (int i = 0; i < m_id_count; i++)
        if (strncmp(m_ids[i], cue_id, sizeof(m_ids[0]) - 1) == 0) return i;
    if (m_id_count >= MAX_TRACKED_CUES) return -1;
    snprintf(m_ids[m_id_count], sizeof(m_ids[0]), "%s", cue_id);
    m_last_ms[m_id_count] = -1;
    return m_id_count++;
}

void AudioCue::Poll()
{
    if (m_pid <= 0) return;
    int status = 0;
    pid_t r = waitpid(m_pid, &status, WNOHANG);
    if (r == m_pid || (r < 0 && errno == ECHILD)) {
        // 끝났거나 이미 사라짐 — 슬롯 해제. **이 reap 이 공장 좀비 버그의 수정점이다.**
        m_pid = -1;
        m_cur_priority = AUDIO_LOW;
    }
}

bool AudioCue::Play(const char* cue_id, int priority, bool is_mode_cue)
{
    if (!m_ready || cue_id == 0 || cue_id[0] == '\0') return false;

    Poll();                       // 먼저 reap — busy 판정을 최신화한다.
    const long long now = NowMs();

    const int slot = SlotFor(cue_id);
    const long long last = (slot >= 0) ? m_last_ms[slot] : -1;

    if (!AudioShouldPlay(m_muted, is_mode_cue, priority,
                         Busy(), m_cur_priority,
                         now, last, AUDIO_RATE_LIMIT_MS))
        return false;

    char path[512];
    snprintf(path, sizeof(path), "%s/%s.wav", m_dir, cue_id);
    if (access(path, R_OK) != 0) {
        // 카탈로그에 없는 cue_id 는 **무음 no-op** — 절대 크래시하지 않는다.
        fprintf(stderr, "[AudioCue] 에셋 없음: %s (무시)\n", path);
        return false;
    }

    if (Busy()) {                 // 선점 확정 — 이전 클립을 끊는다.
        kill(m_pid, SIGKILL);
        int st = 0;
        waitpid(m_pid, &st, 0);   // 즉시 reap (SIGKILL 이라 지연 없음).
        m_pid = -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        fprintf(stderr, "[AudioCue] fork 실패 errno=%d\n", errno);
        return false;
    }
    if (pid == 0) {
        // 자식: stdio 를 끊어 데모 로그를 오염시키지 않는다.
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) { dup2(devnull, 1); dup2(devnull, 2); close(devnull); }
        // **fd 누수 차단 (2026-07-25 리뷰 HIGH)** — 이 프로세스는 httpd :8080 리스닝
        // 소켓, E-STOP/명령 UDP 리스너(SO_REUSEADDR 없음), /dev/ttyUSB0(CM-730),
        // /dev/video0 를 열고 있다. exec 로 넘어가면 aplay 가 그걸 전부 물고 산다.
        // 재배포로 demo 를 SIGTERM 하면 시그널 핸들러가 _exit(0) 라 자식이 고아로
        // 남고(최장 7.7s), 그 창에 새 demo 가 뜨면 httpd bind 가 EADDRINUSE 로
        // exit(EXIT_FAILURE) → **기동 자체가 실패**한다. 커널이 닫게 하는 게 정답이나
        // 프레임워크 open 지점 전부에 FD_CLOEXEC 를 거는 건 침습적이므로, 자식에서
        // 일괄로 닫는다. execl 직전이라 async-signal-safe 제약도 만족한다.
        const int maxfd = getdtablesize();
        for (int fd = 3; fd < maxfd; ++fd) close(fd);
        execl(PLAYER, "aplay", "-q", path, (char*)0);
        _exit(127);               // exec 실패 — 부모 로직을 건드리지 않고 종료.
    }

    m_pid = (int)pid;
    m_cur_priority = priority;
    if (slot >= 0) m_last_ms[slot] = now;
    return true;
}

void AudioCue::Wait()
{
    if (m_pid <= 0) return;
    int status = 0;
    while (waitpid(m_pid, &status, 0) < 0 && errno == EINTR) {
        // 시그널 인터럽트 — 재시도. (그 외 오류는 자식이 이미 사라진 것이므로 탈출.)
    }
    m_pid = -1;
    m_cur_priority = AUDIO_LOW;
}

void AudioCue::StopAll()
{
    if (m_pid > 0) {
        kill(m_pid, SIGKILL);
        int st = 0;
        waitpid(m_pid, &st, 0);
        m_pid = -1;
    }
    m_cur_priority = AUDIO_LOW;
}

}   // namespace Robotis
