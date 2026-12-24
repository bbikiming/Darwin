import Foundation

/// 관절 버스(`ConnectionStore.bus`)가 없는 두 상태.
///
/// # 왜 필요한가
///
/// `bus == nil` 하나로 문구를 고르면 SSH 온보드 보행 모드에서도 "드라이런 / 실 로봇
/// 미연결 / 명령이 전송되지 않아요" 라고 쓰게 된다. 그 모드는 버스가 *원래* 없지만
/// (`ConnectionMode.walk`) 로봇은 연결돼 있고 WalkLab·조종석의 보행·정지 명령이 실제로
/// 나간다 — 걷고 있는 로봇 옆에서 "아무 명령도 안 나간다" 고 말하는 셈이다.
/// 버스가 없을 때의 문구는 `bus == nil` 이 아니라 이 값으로 고른다.
public enum NoBusState: String, Equatable, Sendable, CaseIterable {
    /// 라이브 연결 없음 — 어떤 명령도 로봇에 닿지 않는다 (드라이런).
    case notConnected
    /// SSH 온보드 보행 모드 — 로봇 연결됨. 나가지 않는 것은 Mac 의 관절·자세 직접 명령뿐.
    case onboardWalk

    /// 연결 모드에서 파생.
    ///
    /// `.jointEdit`(버스 있음)는 이 문구를 쓰는 분기에 오지 않는다. 그래도 값을 골라야
    /// 한다면 "미연결" 이라는 거짓보다 "로봇 연결됨" 쪽이 안전한 오류라 `.onboardWalk`.
    public static func from(_ mode: ConnectionMode) -> NoBusState {
        switch mode {
        case .offline:          return .notConnected
        case .walk, .jointEdit: return .onboardWalk
        }
    }

    /// 연결 모드 + 온보드 명령 경로.
    ///
    /// 연결 모드는 텔레메트리에서 나오므로, 텔레메트리가 끊긴 동안에는 온보드 보행 명령이
    /// 나갈 수 있는데도 `.offline` 이 된다. 그때 "드라이런 — 명령 미전송" 이라고 쓰지 않도록
    /// 명령 경로가 열려 있으면 `.onboardWalk` 문구를 고른다. 그 문구의 "로봇 연결됨" 은
    /// 이 경우 확인된 사실이 아니지만, "아무 명령도 안 나간다" 는 거짓보다 안전한 쪽이다.
    public static func resolve(mode: ConnectionMode, onboardCommandPathOpen: Bool) -> NoBusState {
        if mode == .offline && onboardCommandPathOpen { return .onboardWalk }
        return from(mode)
    }
}

extension ConnectionStore {
    /// 버스가 없는 분기에서 문구를 고를 때 쓰는 상태 (`currentMode` + 온보드 명령 경로).
    public var noBusState: NoBusState {
        NoBusState.resolve(mode: currentMode, onboardCommandPathOpen: onboardCommandPathOpen)
    }
}

extension KoreanUX {
    /// 관절 버스가 없을 때의 문구 — 상태별로 한곳에 모아 화면마다 말이 어긋나지 않게 한다.
    ///
    /// `.notConnected` 쪽은 "드라이런 — 명령 미전송" 을, `.onboardWalk` 쪽은 "로봇은 연결돼
    /// 있고, 이 명령(관절·자세)만 안 나갔다" 를 말한다. 뒤쪽에서 "드라이런 모드" · "실 로봇
    /// 미연결" 을 쓰지 않는다.
    public enum NoBus {
        /// 관절 직접 명령이 나가는 유일한 모드 안내 (대화 응답 꼬리).
        static let jointEditOnly = "관절 직접 명령은 관절편집 모드에서만 전송돼요."

        /// 대화 응답 앞 표식 — 실 로봇으로 나간 명령이 아님을 표시.
        public static func tag(_ state: NoBusState) -> String {
            switch state {
            case .notConnected: return Mode.dryRunTag
            case .onboardWalk:  return "[미전송 · 보행 모드]"
            }
        }

        // MARK: Pilot

        public static func pilotActionBarSubtitle(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "드라이런 — 실 로봇 미연결 (자세 기구학 미리보기만)"
            case .onboardWalk:
                return "보행(온보드) 모드 — 로봇 연결됨. 자세 버튼은 전송되지 않고 기구학 미리보기만"
            }
        }

        /// ARM 요청이 버스 없이 들어왔을 때.
        public static func armNotApplicable(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "드라이런 모드 — ARM 불필요, 버튼 누르면 기구학 미리보기"
            case .onboardWalk:
                return "보행(온보드) 모드 — 자세 버튼은 전송되지 않아 ARM 대상이 아니에요 "
                    + "(기구학 미리보기만). 로봇은 연결돼 있어요"
            }
        }

        /// ARM 도중 자세 송출이 `.notConnected` 로 돌아왔을 때.
        public static func armFellBackToPreview(_ state: NoBusState) -> String {
            switch state {
            case .notConnected: return "드라이런 모드 — ARM 불필요"
            case .onboardWalk:  return "보행(온보드) 모드 — 자세 명령 미전송 (로봇은 연결돼 있어요)"
            }
        }

        public static func armStageLabel(_ state: NoBusState) -> String {
            switch state {
            case .notConnected: return "드라이런 준비 — 실 로봇 미연결"
            case .onboardWalk:  return "미리보기 준비 — 보행(온보드) 모드, 자세 명령 미전송"
            }
        }

        public static func motionPreviewOnly(_ name: String, _ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "\(name) — 기구학 미리보기 (실 로봇 미연결, 명령 미전송)"
            case .onboardWalk:
                return "\(name) — 기구학 미리보기만 (보행(온보드) 모드 — 자세 명령 미전송, 로봇은 연결돼 있음)"
            }
        }

        public static func poseSendSkipped(_ label: String, _ state: NoBusState) -> String {
            switch state {
            case .notConnected: return "로봇 미연결 — '\(label)' 송출 skip"
            case .onboardWalk:  return "보행(온보드) 모드 — 관절 버스가 없어 '\(label)' 송출 skip"
            }
        }

        /// D-pad Stop — 버스가 없으면 walkReady 자세가 화면에만 그려진다.
        /// 보행 모드에서는 이 버튼이 걷는 로봇을 멈추지 못한다는 사실을 숨기지 않는다.
        public static func dpadStop(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "Stop 드라이런 — 실 로봇 미연결 (walkReady 시각만)"
            case .onboardWalk:
                return "Stop 미전송 — 보행(온보드) 모드에서 이 버튼은 로봇에 닿지 않아요 (walkReady 시각만). "
                    + "로봇을 멈추려면 WalkLab·조종석의 정지나 긴급 정지를 쓰세요"
            }
        }

        public static func dpadDirectionUnavailable(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "실 로봇 미연결 — D-pad 방향 송출 불가 (sim 미리보기는 ARM 후)"
            case .onboardWalk:
                return "보행(온보드) 모드 — D-pad 방향은 관절 버스가 있어야 송출돼요 (보행 조종은 WalkLab·조종석)"
            }
        }

        // MARK: WalkLab

        public static func walkPreflightLink(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "드라이런 모드 — 실 로봇 미연결, 명령 미전송"
            case .onboardWalk:
                return "SSH 온보드로 로봇 연결됨 — Mac 관절 버스는 없음 (보행은 온보드 엔진으로만 전송)"
            }
        }

        public static func walkPreflightCradle(_ state: NoBusState) -> String {
            switch state {
            case .notConnected: return "드라이런 모드 — 거치 확인 불필요"
            case .onboardWalk:  return "보행(온보드) 모드 — 거치 확인은 Mac 관절 버스 송출에만 적용"
            }
        }

        public static func walkPoseNotSent(_ eventLabel: String, _ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "ℹ️ 드라이런 모드 — 로봇 미연결, 명령 미전송 (\(eventLabel))"
            case .onboardWalk:
                return "ℹ️ 보행(온보드) 모드 — Mac 자세 명령 미전송 (\(eventLabel))"
            }
        }

        /// Mac 키프레임 보행 cycle 이 버스가 없어 시작되지 못했을 때.
        public static func walkCycleNotSent(_ presetLabel: String, _ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "🛑 드라이런만 — 로봇 미연결. \(presetLabel) 보행 신호는 송출 안 됨. 사이드바에서 연결 후 재시도"
            case .onboardWalk:
                return "🛑 \(presetLabel) 보행 신호 송출 안 됨 — 로봇은 SSH 온보드로 연결돼 있지만 "
                    + "Mac 보행 엔진에 필요한 관절 버스가 없어요"
            }
        }

        // MARK: 대화 응답 (IntentDispatcher)

        public static func posePreviewOnly(_ displayName: String, _ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "ℹ '\(displayName)' 기구학 미리보기만 진행 (실 로봇 미연결 — 명령 미전송)"
            case .onboardWalk:
                return "ℹ '\(displayName)' 기구학 미리보기만 진행 (보행(온보드) 모드 — 자세 명령 미전송, 로봇은 연결돼 있음)"
            }
        }

        /// 버스로만 할 수 있는 조회·진단 (`what` = "ping을 보낼", "스캔할" …).
        public static func busOnlyQueryUnavailable(_ what: String, _ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "로봇이 연결되어 있지 않아요. 드라이런 모드에서는 \(what) 수 없어요."
            case .onboardWalk:
                return "보행(온보드) 모드에서는 관절 버스가 없어 \(what) 수 없어요. 관절편집 모드로 전환하면 가능해요."
            }
        }

        /// 버스로만 읽을 수 있는 값 (보드·관절 상태).
        public static func busOnlyReadUnavailable(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "로봇이 연결되어 있지 않아요."
            case .onboardWalk:
                return "보행(온보드) 모드에서는 관절 버스가 없어 이 값을 직접 읽을 수 없어요. 관절편집 모드로 전환하면 가능해요."
            }
        }

        public static func jointMoveNotSent(joint: String, position: Int, _ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "\(tag(state)) \(joint)을(를) \(position)으로 보낼 거예요. 실 로봇 연결 후 진행돼요."
            case .onboardWalk:
                return "\(tag(state)) \(joint)을(를) \(position)으로 보내지 않았어요. \(jointEditOnly)"
            }
        }

        public static func torqueNotSent(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return "로봇이 연결되어 있지 않아 토크 명령을 보내지 않았어요."
            case .onboardWalk:
                return "보행(온보드) 모드라 토크 명령을 보내지 않았어요. 로봇은 연결돼 있어요 — \(jointEditOnly)"
            }
        }

        public static func wakeUpNotSent(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return tag(state) + " " + Motion.wakeUpStart
            case .onboardWalk:
                return "\(tag(state)) 깨우기(토크 ON) 명령을 보내지 않았어요. \(jointEditOnly)"
            }
        }

        /// 보행 모드에서 "잠자기" 는 아무것도 멈추지 않는다 — 멈춘 것처럼 들리면 안 된다.
        public static func sleepNotSent(_ state: NoBusState) -> String {
            switch state {
            case .notConnected:
                return tag(state) + " " + Motion.sleepStart
            case .onboardWalk:
                return "\(tag(state)) 잠자기(토크 해제) 명령을 보내지 않았어요 — 로봇은 연결된 채 그대로예요. "
                    + "지금 멈춰야 하면 긴급 정지를 쓰세요."
            }
        }
    }
}
