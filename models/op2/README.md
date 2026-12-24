# OP2 MuJoCo 모델 (초판, 식별 전)

설계: [모션 학습 파이프라인 설계서](../../docs/design/2026-12-24-motion-learning-pipeline.md) §5.1, L1 단계.

| 파일 | 내용 |
|---|---|
| `op2.xml` | 로봇 모델. **생성 파일** — `scripts/sim/gen_op2_mjcf.py` 가 만든다. 직접 고치지 않는다. |
| `scene.xml` | `op2.xml` + 바닥·조명. 시험은 이 파일로 한다. |
| `op2_expanded.urdf` | `vendor/robotis-op2-common/urdf/robotis_op2.urdf.xacro` 를 앱의 `XacroExpander` 로 펼친 것. 생성기의 입력. |

메시는 복사하지 않고 `vendor/robotis-op2-common/meshes` 를 상대 경로로 참조한다.

## 이 모델을 믿으면 안 되는 부분

- **관성**: URDF 의 텐서는 자리표시값(`ixx=1 iyy=1 izz=0`)이라 버렸다. 링크 메시의 볼록 껍질에
  균일 밀도를 가정하고 URDF 질량에 맞춘 값이다. 실제 로봇은 서보·배터리가 한쪽에 몰려 있어 다르다.
- **액추에이터**: kp 21.1, 감쇠 1.084, 전기자 0.045, 마찰 0.03 은 OP3 축구 논문의 값이고
  MX-28 의 값이 아니다. 토크 한계만 MX-28 정격(2.5 N·m @ 12 V)이다.
- **충돌**: 링크 메시의 볼록 껍질이 바닥하고만 충돌한다. 자기충돌이 없고, 발바닥도 상자가 아니다.
- **질량 합계**: 3.107 kg. 리포 문서의 3.127 kg 과 0.02 kg 다르다(펼친 URDF 에 `*_back_link` 가 없다).
- 영점 오프셋, 백래시, 지연, 전압 의존은 들어 있지 않다.

따라서 이 모델에서 나온 결과에 "시뮬 검증됨"을 붙이지 않는다(로드맵 AD9).

## 다시 만들기

```sh
python3 scripts/sim/gen_op2_mjcf.py models/op2/op2_expanded.urdf models/op2/op2.xml
```

`op2_expanded.urdf` 자체를 다시 만들려면 `XacroExpander.expand(fileURL:)` 의 결과를
`xmlString(options: [.nodePrettyPrint])` 로 저장한다(일회용 테스트로 했다. 전용 명령은 아직 없다).

## 점검 (2026-12-24, MuJoCo 4.2.0 macOS arm64, Apple M1 Max)

MuJoCo 는 리포에 들어 있지 않다. 공식 릴리스의 `MuJoCo.app` 안 프레임워크에 링크해 돌렸다.

```sh
F=<MuJoCo.app>/Contents/Frameworks
clang -O2 -F$F $F/mujoco.framework/Versions/A/libmujoco.4.2.0.dylib -Wl,-rpath,$F \
  -o standtest scripts/sim/standtest.c
./standtest models/op2/scene.xml 10        # 가만히 서 있기
./standtest models/op2/scene.xml 6 10      # 2초 시점에 0.1초 동안 10 N 으로 밀기
```

| 시험 | 결과 |
|---|---|
| 컴파일 | 통과. 26 자유도(관절 20 + 자유 관절 6), 액추에이터 20 |
| 10초 직립(모든 목표 0) | 서 있음. 최대 기울기 0.42°, 최대 관절 토크 0.07 N·m |
| 밀기 2 / 5 / 10 N × 0.1초 | 서 있음. 최대 기울기 0.63° / 2.52° / 7.56° |
| 밀기 20 N × 0.1초 | 넘어짐 |
| 같은 실행 두 번 | 출력이 바이트 단위로 같음 |
| 처리량(`testspeed`, 5만 스텝) | 1스레드 초당 약 50,000 스텝, 8스레드 합계 약 394,000 스텝 |

밀기 결과는 자리표시 액추에이터 값에서 나온 것이라 실제 로봇의 버팀과 비교할 수 없다.
