#!/usr/bin/env bash
# DarwinForge Mac 빌드 스크립트 — 사용자 친화 버전.
#
# 흐름:
#   1) forge-core / forge-ffi / forge-cli 빌드 (release 또는 debug).
#   2) Vendor/CForgeCore/{include,lib} 채움.
#   3) (옵션) swift build로 SwiftUI 앱 빌드.
#
# Vendor/CForgeCore/include/forge_core.h:
#   - cbindgen이 build.rs에서 자동 생성한 결과 우선.
#   - 실패하면 repo에 체크인된 forge-ffi/forge_core.h.in을 fallback.
#
# Usage:
#   bash scripts/build-mac.sh                # release, 호스트 아키
#   bash scripts/build-mac.sh -u              # universal (arm64 + x86_64)
#   bash scripts/build-mac.sh -d              # debug
#   bash scripts/build-mac.sh --swift         # 추가로 swift build
#   bash scripts/build-mac.sh --swift -u      # universal + swift build
#   bash scripts/build-mac.sh --skip-rust     # Rust 빌드 스킵 (Vendor가 이미 채워져 있을 때)
#   bash scripts/build-mac.sh --run           # 빌드 후 swift run DarwinForgeApp
#   bash scripts/build-mac.sh --no-physics    # 물리 시뮬레이션(MuJoCo) 빼고 빌드
#   bash scripts/build-mac.sh --physics       # 물리 시뮬레이션을 반드시 넣기 (못 넣으면 실패)
#
# 물리 시뮬레이션: Apple Silicon 에서 호스트 아키로 빌드할 때는 기본으로 들어간다
# (vendor/mujoco 의 프레임워크를 Vendor/CForgeCore/lib 에 복사 → Package.swift 가 보고 링크).
# 인텔 맥과 -u(universal)에서는 빠지고, 앱은 그 기능을 숨긴다.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CARGO_DIR="$ROOT/app/core"
SWIFT_PKG="$ROOT/app/ui/DarwinForge"
SWIFT_VENDOR="$SWIFT_PKG/Vendor/CForgeCore"
# 로봇 STL 메시: SSOT = vendor/(git 추적), 앱 번들 = Resources/Meshes/(gitignore 산출물).
# fresh checkout/worktree 에선 Resources/Meshes 가 비어 로봇이 안 보인다(바닥만) —
# 빌드 때마다 vendor 에서 동기화해 재발 방지(2026-07-21).
MESH_SRC="$ROOT/vendor/robotis-op2-common/meshes"
MESH_DST="$SWIFT_PKG/Sources/DarwinForgeUI/Resources/Meshes"
# 물리 시뮬레이션 자료: 원본 = models/op2 + 공식 모션 파일, 앱 번들 = Resources/Simulation/(산출물).
MUJOCO_SRC="$ROOT/vendor/mujoco"
SIM_MODEL_SRC="$ROOT/models/op2"
SIM_MOTION_SRC="$ROOT/research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"
SIM_DST="$SWIFT_PKG/Sources/DarwinForgeUI/Resources/Simulation"

PROFILE="release"
PROFILE_FLAG="--release"
UNIVERSAL=0
SWIFT_BUILD=0
SWIFT_RUN=0
SKIP_RUST=0
PHYSICS="auto"

for arg in "$@"; do
  case "$arg" in
    -d|--debug)     PROFILE="debug";   PROFILE_FLAG="" ;;
    -u|--universal) UNIVERSAL=1 ;;
    --swift)        SWIFT_BUILD=1 ;;
    --run)          SWIFT_BUILD=1; SWIFT_RUN=1 ;;
    --skip-rust)    SKIP_RUST=1 ;;
    --physics)      PHYSICS="on" ;;
    --no-physics)   PHYSICS="off" ;;
    -h|--help)      grep '^#' "$0" | sed 's/^# \?//'; exit 0 ;;
    *) echo "Unknown arg: $arg" >&2; exit 64 ;;
  esac
done

mkdir -p "$SWIFT_VENDOR/include" "$SWIFT_VENDOR/lib"

# ── 물리 시뮬레이션을 넣을지 정한다 ─────────────────────────────────────────
# MuJoCo 프레임워크는 arm64 macOS 용 하나뿐이다. universal 빌드의 x86_64 쪽에는 넣을 수 없다.
PHYSICS_WHY=""
if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  PHYSICS_WHY="Apple Silicon macOS 가 아님"
elif [[ $UNIVERSAL -eq 1 ]]; then
  PHYSICS_WHY="-u(universal) 빌드"
elif [[ ! -d "$MUJOCO_SRC/mujoco.framework" ]]; then
  PHYSICS_WHY="vendor/mujoco/mujoco.framework 없음"
fi
if [[ "$PHYSICS" == "on" && -n "$PHYSICS_WHY" ]]; then
  echo "  error: --physics 를 줬지만 넣을 수 없음: $PHYSICS_WHY" >&2
  exit 1
fi
if [[ "$PHYSICS" == "auto" ]]; then
  if [[ -z "$PHYSICS_WHY" ]]; then PHYSICS="on"; else PHYSICS="off"; fi
fi
FEATURE_FLAGS=""
if [[ "$PHYSICS" == "on" ]]; then FEATURE_FLAGS="--features physics"; fi

if [[ $SKIP_RUST -eq 0 ]]; then
  echo "▶ forge-core / forge-ffi / forge-cli — $PROFILE 빌드"
  cd "$CARGO_DIR"

  if [[ $UNIVERSAL -eq 1 ]]; then
    if [[ "$(uname)" != "Darwin" ]]; then
      echo "  warning: -u (universal)는 macOS에서만 의미 있음. 현재: $(uname)" >&2
    fi
    rustup target add aarch64-apple-darwin x86_64-apple-darwin >/dev/null 2>&1 || true

    echo "  ▷ aarch64-apple-darwin"
    cargo build $PROFILE_FLAG --target aarch64-apple-darwin -p forge-core -p forge-ffi -p forge-cli
    echo "  ▷ x86_64-apple-darwin"
    cargo build $PROFILE_FLAG --target x86_64-apple-darwin  -p forge-core -p forge-ffi -p forge-cli

    A="$CARGO_DIR/target/aarch64-apple-darwin/$PROFILE/libforge_core.a"
    X="$CARGO_DIR/target/x86_64-apple-darwin/$PROFILE/libforge_core.a"
    if [[ ! -f "$A" || ! -f "$X" ]]; then
      echo "  error: arch별 libforge_core.a 일부 없음." >&2
      exit 1
    fi
    mkdir -p "$CARGO_DIR/target/universal/$PROFILE"
    UNI="$CARGO_DIR/target/universal/$PROFILE/libforge_core.a"
    if ! command -v lipo >/dev/null 2>&1; then
      echo "  error: lipo (Apple Xcode CLT 일부) 없음. -u 옵션은 macOS 전용." >&2
      exit 1
    fi
    echo "  ▷ lipo → universal"
    lipo -create -output "$UNI" "$A" "$X"
    STATIC_FINAL="$UNI"
  else
    cargo build $PROFILE_FLAG $FEATURE_FLAGS -p forge-core -p forge-ffi -p forge-cli
    STATIC_FINAL="$CARGO_DIR/target/$PROFILE/libforge_core.a"
  fi

  echo "▶ Vendor/CForgeCore/lib/libforge_core.a 복사"
  # SwiftPM 은 -L 로 찾는 라이브러리를 입력으로 추적하지 않는다. 헤더가 그대로면 Rust 만 바뀐 빌드에서
  # 앱·시험 실행 파일을 다시 링크하지 않아 옛 코어가 든 채로 남는다(2026-12-24 확인). 라이브러리
  # 내용이 바뀌었으면 링크 산출물을 지워 다음 swift build 가 다시 링크하게 한다.
  # (물리를 넣었다 빼면 정적 라이브러리 내용도 달라지므로 이 검사 하나로 그 경우까지 잡힌다.)
  if ! cmp -s "$STATIC_FINAL" "$SWIFT_VENDOR/lib/libforge_core.a"; then
    find "$SWIFT_PKG/.build" -type f \( -name "DarwinForgeApp" -o -name "DarwinForgePackageTests" \) \
      -not -path "*.dSYM/*" -delete 2>/dev/null || true
  fi
  cp "$STATIC_FINAL" "$SWIFT_VENDOR/lib/libforge_core.a"

  # 물리 시뮬레이션: Package.swift 는 늘 `-lmujoco_link` 로 링크한다. 그 이름으로 여기에 놓는 것이
  # 물리 포함이면 MuJoCo 라이브러리를 가리키는 링크(.dylib), 아니면 빈 대역(.a)이다.
  # 이렇게 하는 이유: SwiftPM 은 Package.swift 의 평가도, 모듈맵·헤더의 변화도 믿을 만하게 다시 보지
  # 않는다(둘 다 시도했고 물리를 넣었다 뺐다 하면 옛 설정으로 링크했다). 링크할 때 파일을 보는 것만 확실하다.
  # 프레임워크에는 표준 이름의 실행 파일이 없어 `-framework mujoco` 는 통하지 않는다.
  rm -rf "$SWIFT_VENDOR/lib/mujoco.framework" "$SWIFT_VENDOR/lib/libmujoco_link.dylib" "$SWIFT_VENDOR/lib/libmujoco_link.a"
  if [[ "$PHYSICS" == "on" ]]; then
    cp -R "$MUJOCO_SRC/mujoco.framework" "$SWIFT_VENDOR/lib/"
    MUJOCO_DYLIB="$(cd "$SWIFT_VENDOR/lib" && ls mujoco.framework/Versions/A/libmujoco.*.dylib | head -1)"
    ln -s "$MUJOCO_DYLIB" "$SWIFT_VENDOR/lib/libmujoco_link.dylib"
    echo "▶ 물리 시뮬레이션 포함: mujoco.framework → Vendor/CForgeCore/lib"
  else
    STUB_DIR="$(mktemp -d)"
    STUB_ARCH=""
    if [[ $UNIVERSAL -eq 1 ]]; then STUB_ARCH="-arch arm64 -arch x86_64"; fi
    printf 'static int forge_mujoco_link_stub __attribute__((unused));\n' > "$STUB_DIR/stub.c"
    /usr/bin/cc $STUB_ARCH -c "$STUB_DIR/stub.c" -o "$STUB_DIR/stub.o"
    /usr/bin/libtool -static -o "$SWIFT_VENDOR/lib/libmujoco_link.a" "$STUB_DIR/stub.o" 2>/dev/null
    rm -f "$STUB_DIR/stub.c" "$STUB_DIR/stub.o"; rmdir "$STUB_DIR"
    echo "▶ 물리 시뮬레이션 제외${PHYSICS_WHY:+ ($PHYSICS_WHY)}"
  fi

  # 헤더: cbindgen 산출물 우선, fallback으로 forge-ffi/forge_core.h.in.
  # 다중 stale 빌드 dir (구 universal target, 옛 debug) 이 남아 있을 때
  # `find | head -1` 는 filesystem 순서로 stale 헤더를 픽업할 수 있다.
  # → `-exec ls -t1 {} +` 로 paths 일괄 모아 mtime 내림차순 정렬 후 최신 1건.
  HEADER=$(find "$CARGO_DIR/target" -name "forge_core.h" -path "*/build/forge-ffi-*/out/*" \
           -exec ls -t1 {} + 2>/dev/null | head -1)
  if [[ -n "${HEADER:-}" && -f "$HEADER" ]]; then
    cp "$HEADER" "$SWIFT_VENDOR/include/forge_core.h"
    echo "  ▷ forge_core.h ← cbindgen 자동 생성 (latest by mtime)"
  elif [[ -f "$CARGO_DIR/forge-ffi/forge_core.h.in" ]]; then
    cp "$CARGO_DIR/forge-ffi/forge_core.h.in" "$SWIFT_VENDOR/include/forge_core.h"
    echo "  ▷ forge_core.h ← forge-ffi/forge_core.h.in fallback"
  else
    echo "  error: forge_core.h 출처 없음" >&2
    exit 1
  fi
else
  echo "▶ Rust 빌드 스킵 (--skip-rust). Vendor/ 그대로 사용."
  if [[ ! -s "$SWIFT_VENDOR/lib/libforge_core.a" || ! -s "$SWIFT_VENDOR/include/forge_core.h" ]]; then
    echo "  error: Vendor/CForgeCore/{lib,include}이 비어 있음. --skip-rust 제거 후 재시도." >&2
    exit 1
  fi
  if [[ ! -e "$SWIFT_VENDOR/lib/libmujoco_link.dylib" && ! -e "$SWIFT_VENDOR/lib/libmujoco_link.a" ]]; then
    echo "  error: Vendor/CForgeCore/lib 에 libmujoco_link 가 없음(옛 Vendor). --skip-rust 없이 한 번 빌드할 것." >&2
    exit 1
  fi
fi

# module.modulemap (내용이 바뀔 때만 갱신)
MODULEMAP_NEW="module CForgeCore {
    header \"forge_core.h\"
    link \"forge_core\"
    export *
}"
if [[ "$(cat "$SWIFT_VENDOR/include/module.modulemap" 2>/dev/null)" != "$MODULEMAP_NEW" ]]; then
  printf '%s\n' "$MODULEMAP_NEW" > "$SWIFT_VENDOR/include/module.modulemap"
fi

# ── 로봇 STL 메시 동기화 (vendor SSOT → 앱 번들, 2026-07-21) ─────────────────
# Resources/Meshes/*.stl 은 gitignore 산출물이라 fresh 워크트리/체크아웃엔 없다.
# 없으면 3D 뷰포트에 로봇이 렌더되지 않고 바닥만 보인다(반복 재발한 함정).
# vendor(git 추적)에서 항상 동기화해 이 클래스의 이슈를 원천 차단한다.
if [[ -d "$MESH_SRC" ]]; then
  mesh_count=$(find "$MESH_SRC" -maxdepth 1 -name '*.stl' | wc -l | tr -d ' ')
  if [[ "$mesh_count" -gt 0 ]]; then
    mkdir -p "$MESH_DST"
    cp -f "$MESH_SRC"/*.stl "$MESH_DST"/
    echo "▶ 로봇 메시 동기화: $mesh_count 개 STL ($MESH_SRC → Resources/Meshes)"
  else
    echo "  ⚠ 경고: $MESH_SRC 에 STL 이 없음 — 로봇이 렌더되지 않을 수 있음(vendor 확인)." >&2
  fi
else
  echo "  ⚠ 경고: vendor 메시 디렉터리 없음($MESH_SRC) — 로봇 미렌더 가능." >&2
fi

# ── 물리 시뮬레이션 자료 동기화 (원본 → 앱 번들) ─────────────────────────────
# 모델은 메시를 상대 경로로 찾는다. 저장소에서는 vendor 를, 번들 안에서는 옆 폴더(Meshes)를
# 가리켜야 하므로 그 한 줄만 바꿔 복사한다. 메시 자체는 위에서 복사한 것을 같이 쓴다.
mkdir -p "$SIM_DST"
if [[ -f "$SIM_MODEL_SRC/op2.xml" && -f "$SIM_MODEL_SRC/scene.xml" && -f "$SIM_MOTION_SRC" ]]; then
  sed -E 's|meshdir="[^"]*"|meshdir="../Meshes"|' "$SIM_MODEL_SRC/op2.xml" > "$SIM_DST/op2.xml"
  if ! grep -q 'meshdir="../Meshes"' "$SIM_DST/op2.xml"; then
    echo "  error: op2.xml 에서 meshdir 을 찾지 못함 — 생성기 출력 형식이 바뀌었는지 확인." >&2
    exit 1
  fi
  cp -f "$SIM_MODEL_SRC/scene.xml" "$SIM_DST/scene.xml"
  cp -f "$SIM_MOTION_SRC" "$SIM_DST/motion_4096.bin"
  cp -f "$ROOT/research/robotis-official/ROBOTIS-OP2/LICENSE" "$SIM_DST/LICENSE-ROBOTIS-OP2.txt"
  cp -f "$MUJOCO_SRC/LICENSE" "$SIM_DST/LICENSE-MuJoCo.txt"
  cp -f "$MUJOCO_SRC/THIRD_PARTY_NOTICES.md" "$SIM_DST/THIRD_PARTY_NOTICES-MuJoCo.md"
  echo "▶ 시뮬레이션 자료 동기화: 모델 2 + 공식 모션 파일 + 라이선스 3 → Resources/Simulation"
else
  echo "  ⚠ 경고: 시뮬레이션 자료 원본 없음(models/op2 또는 공식 모션 파일) — 앱의 시뮬 검사가 '자료 없음'으로 뜸." >&2
fi

echo
echo "✓ Vendor/CForgeCore 준비 완료:"
echo "  $SWIFT_VENDOR/include/forge_core.h"
echo "  $SWIFT_VENDOR/include/module.modulemap"
echo "  $SWIFT_VENDOR/lib/libforge_core.a ($(du -h "$SWIFT_VENDOR/lib/libforge_core.a" 2>/dev/null | cut -f1))"

if [[ $SWIFT_BUILD -eq 1 ]]; then
  echo
  echo "▶ swift build"
  cd "$SWIFT_PKG"
  if ! command -v swift >/dev/null 2>&1; then
    echo "  error: swift 미설치 — 'xcode-select --install' 후 재시도" >&2
    exit 1
  fi
  swift build
  echo "✓ Swift Package 빌드 완료"

  if [[ $SWIFT_RUN -eq 1 ]]; then
    echo
    echo "▶ swift run DarwinForgeApp"
    swift run DarwinForgeApp
  else
    echo
    echo "▶ 다음 명령으로 앱 실행:"
    echo "    swift run --package-path app/ui/DarwinForge DarwinForgeApp"
    echo "  또는 Xcode에서:"
    echo "    xed app/ui/DarwinForge/Package.swift"
  fi
fi

echo
echo "✓ 끝"
