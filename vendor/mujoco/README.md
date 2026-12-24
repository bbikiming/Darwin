# vendor/mujoco — MuJoCo 4.2.0 (macOS arm64)

물리 시뮬레이션 라이브러리. `forge-core` 의 `physics` 기능과 `scripts/sim/` 의 시험 도구가 링크한다.

| 항목 | 값 |
|---|---|
| 버전 | 4.2.0 (2026-12-16 릴리스) |
| 출처 | google-deepmind/mujoco 공식 릴리스 `mujoco-4.2.0-macos-arm64.dmg` |
| dmg SHA-256 | `88957351b58ed052e06d1c905083f745796ea2b61119800ff3b32c311047f5bf` (릴리스의 `.sha256` 과 대조함) |
| `libmujoco.4.2.0.dylib` SHA-256 | `fb03e8fbb74d9b3460d7a4e24046536085082704cde79fd4f251fb4d24877c4d` |
| 아키텍처 | arm64 전용. 인텔 맥·리눅스용은 넣지 않았다 |
| 서명 | DeepMind 서명 그대로(Team ID EQHXZ8M8AV). 파일을 고치지 않았다 |
| 라이선스 | Apache-2.0 (헤더마다 명시) |

## 들어 있는 것

dmg 안 `MuJoCo.app/Contents/Frameworks/mujoco.framework` 에서 필요한 것만 옮겼다.

- `mujoco.framework/Versions/A/libmujoco.4.2.0.dylib`
- `mujoco.framework/Versions/A/Headers/*.h`
- `Headers`, `Versions/Current` 심볼릭 링크 — `-F vendor/mujoco` 로 `<mujoco/mujoco.h>` 를 찾으려면 필요하다
- `mujoco.framework/Versions/A/Resources/Info.plist` 와 `Resources` 링크 — 이게 없으면 `codesign --deep` 이
  프레임워크를 번들로 알아보지 못해 앱 서명이 통째로 실패한다("bundle format unrecognized", 임시 번들로 확인).

뺀 것: 렌더러(`libmujoco_filament.dylib`), 뷰어·예제 실행 파일, 번들 서명 폴더, `Resources/assets`, 모듈맵, `.tbd`. 프레임워크 폴더 구조를
남긴 이유는 라이브러리의 설치 이름이 `@rpath/mujoco.framework/Versions/A/libmujoco.4.2.0.dylib` 라서다.
실행 파일의 rpath 에 `vendor/mujoco` 를 넣으면 찾는다.

## 아직 없는 것

- MarchingCubeCpp 의 라이선스 확인(`THIRD_PARTY_NOTICES.md` 끝). 그 밖의 라이선스 원문은 `LICENSE`(MuJoCo, Apache-2.0)와
  `THIRD_PARTY_NOTICES.md`(내장 라이브러리 6종)에 있다 — 릴리스 dmg 에는 없어서 저장소에서 따로 받았다.

## 앱에 들어가는 길

`scripts/build-mac.sh` 가 Apple Silicon 빌드에서 이 프레임워크를 `app/ui/DarwinForge/Vendor/CForgeCore/lib/` 에
복사하고 그 라이브러리를 가리키는 `libmujoco_link.dylib` 링크를 둔다. `Package.swift` 는 늘 `-lmujoco_link` 로
링크한다(표준 이름의 실행 파일이 없어 `-framework mujoco` 는 통하지 않는다. 물리 없는 빌드에서는 같은 이름의 빈 대역). `scripts/run-app.sh`·`build-app.sh` 는 `.app/Contents/Frameworks/` 에
넣고 앱 서명으로 다시 서명한다 — 그때 DeepMind 서명은 앱의 서명으로 바뀐다.

## 버전을 올릴 때

시뮬 결과가 바뀐다. `app/core/forge-core/tests/data/op2_reference_golden.txt` 를 다시 만들고
(`scripts/sim/run_reference_motions.sh <motiontest> --golden`), `forge-core/build.rs` 의 라이브러리 이름과
이 표의 해시를 고친다. C 층(`forge-core/physics/forge_mj.c`)은 헤더와 라이브러리의 버전이 다르면 모델을 싣지 않는다.
