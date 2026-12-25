#!/usr/bin/env python3
"""OP2 URDF(펼친 것) → MuJoCo MJCF 초판 생성기.

    python3 scripts/sim/gen_op2_mjcf.py <expanded.urdf> models/op2/op2.xml [--base-z 0.3417]

입력은 xacro 를 펼친 URDF 다(앱의 XacroExpander 로 만든다 — models/op2/README.md)
그리고 ROBOTIS 공식 질량 특성 자료(DARwIn-OP_Dynamics.zip, --mass-props 로 바꿀 수 있다).
표준 라이브러리만 쓴다.

질량·무게중심·관성은 공식 CAD 질량 특성에서 온다(MASS_PROPERTIES 의 주석). URDF 의 질량은
다리 링크 배정이 한 칸씩 밀려 있고 텐서는 자리표시값이라 쓰지 않는다.

이 모델이 **식별된 값이 아닌 것**:
  * 몸통의 관성 텐서 — 공식 값이 물리적으로 성립하기 어려워 메시 형상에서 계산했다(BODY_TENSOR_FROM_MESH).
  * 액추에이터 — 토크 한계와 감쇠는 MX-28 사양서에서 유도했고, kp·마찰은 OP3 논문 값(다른 서보),
    전기자 관성은 환산 추정이다. 모두 MX-28 을 직접 식별한 값이 아니다.
  * 충돌 — 링크 메시의 볼록 껍질끼리, 그리고 바닥과 충돌(발은 발바닥 상자가 바닥을 맡는다).
    껍질은 실제 부품보다 부풀어 있고,
    구조상 이웃과 공식 모션에서 겹치는 쌍은 뺐다(MEASURED_EXCLUDES 의 주석).
"""
import math
import os
import re
import struct
import sys
import xml.etree.ElementTree as ET
import zipfile

# 관절 범위(±deg). 출발점은 CORE/forge-core/src/joint/state.rs 의 소프트 한계이고,
# 공식 motion_4096.bin 이 실제로 쓰는 범위를 덮도록 세 관절을 넓혔다(주석의 값이 공식 모션의 최대):
#   hip_pitch 90 → 110 (기립 10 이 101°), hip_roll 45 → 65 (page 18 이 59°),
#   head_tilt 45 → 50 (page 24·25 가 46°).
# 측정한 기구 한계가 아니다. URDF 의 일괄 ±150° 는 쓰지 않는다.
SOFT_LIMIT_DEG = [
    ("sho_pitch", 180), ("sho_roll", 90), ("_el", 150), ("hip_yaw", 90), ("hip_roll", 65),
    ("hip_pitch", 110), ("knee", 150), ("ank_pitch", 90), ("ank_roll", 45),
    ("head_pan", 90), ("head_tilt", 50),
]
# JointId 순서(1..20) — 액추에이터·ctrl 벡터의 순서가 된다.
JOINT_ORDER = [
    "r_sho_pitch", "l_sho_pitch", "r_sho_roll", "l_sho_roll", "r_el", "l_el",
    "r_hip_yaw", "l_hip_yaw", "r_hip_roll", "l_hip_roll", "r_hip_pitch", "l_hip_pitch",
    "r_knee", "l_knee", "r_ank_pitch", "l_ank_pitch", "r_ank_roll", "l_ank_roll",
    "head_pan", "head_tilt",
]


def floats(text, default=(0.0, 0.0, 0.0)):
    return [float(x) for x in text.split()] if text else list(default)


def rpy_quat(rpy):
    """URDF rpy(고정축 X→Y→Z) → 쿼터니언 (w x y z)."""
    r, p, y = rpy
    cr, sr, cp, sp, cy, sy = (math.cos(r / 2), math.sin(r / 2), math.cos(p / 2),
                              math.sin(p / 2), math.cos(y / 2), math.sin(y / 2))
    return (cy * cp * cr + sy * sp * sr, cy * cp * sr - sy * sp * cr,
            cy * sp * cr + sy * cp * sr, sy * cp * cr - cy * sp * sr)


def fmt(values):
    return " ".join(f"{v:.9g}" for v in values)


def origin(elem):
    o = elem.find("origin") if elem is not None else None
    if o is None:
        return [0.0, 0.0, 0.0], (1.0, 0.0, 0.0, 0.0)
    return floats(o.get("xyz")), rpy_quat(floats(o.get("rpy")))


def quat_rotate(q, v):
    w, x, y, z = q
    tx, ty, tz = 2 * (y * v[2] - z * v[1]), 2 * (z * v[0] - x * v[2]), 2 * (x * v[1] - y * v[0])
    return (v[0] + w * tx + y * tz - z * ty, v[1] + w * ty + z * tx - x * tz,
            v[2] + w * tz + x * ty - y * tx)


def stl_vertices(path, scale, pos, quat):
    """이진 STL 의 꼭짓점을 링크 좌표로 돌려준다."""
    data = open(path, "rb").read()
    count = struct.unpack_from("<I", data, 80)[0]
    if len(data) != 84 + 50 * count:
        raise SystemExit(f"{path}: 이진 STL 이 아니다")
    raw = set()
    for i in range(count):
        f = struct.unpack_from("<12f", data, 84 + 50 * i)
        raw.update((f[3:6], f[6:9], f[9:12]))
    return [tuple(p + c for p, c in zip(pos, quat_rotate(quat, [a * k for a, k in zip(v, scale)])))
            for v in raw]


# 발바닥 판 두께. 메시의 발바닥은 평면(0.2 mm 이내)이고 그 위 2 mm 가 판이다(상자는 3 mm).
SOLE_THICKNESS = 0.003
MESH_DIR = "../../vendor/robotis-op2-common/meshes"      # op2.xml 기준 상대 경로


def sole_box(vertices):
    """발 메시의 가장 낮은 면에 맞춘 상자 (pos, half-size). 바닥과의 접촉은 이 상자가 맡는다.

    메시 볼록 껍질을 바닥에 대면 접촉점이 실제 모서리보다 최대 9 mm 안쪽에 잡히고 좌우가 달랐다
    (2026-12-24 측정). 상자는 바닥면의 외접 직사각형이라 둥근 모서리에서 실제보다 3~5 mm 넓다.
    """
    zmin = min(v[2] for v in vertices)
    bottom = [v for v in vertices if v[2] < zmin + 0.0002]
    lo = [min(v[i] for v in bottom) for i in (0, 1)]
    hi = [max(v[i] for v in bottom) for i in (0, 1)]
    pos = [(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, zmin + SOLE_THICKNESS / 2]
    return pos, [(hi[0] - lo[0]) / 2, (hi[1] - lo[1]) / 2, SOLE_THICKNESS / 2]


# ── 질량 특성 ─────────────────────────────────────────────────────────────────────────────
# 출처: ROBOTIS 공식 DARwIn-OP_Dynamics.zip — 부품별 CAD 질량 특성(mp_<부품>.txt: 질량 g,
# 무게중심 mm, 무게중심 기준 관성 텐서 g·mm²)과 좌표계 그림(mp_<부품>.jpg). 왼쪽 부품만 있다.
# 합계 2.925 kg 으로 공식 사양의 2.9 kg 과 맞는다(URDF 합 3.107 kg 은 다리 배정 오류로 0.18 kg 많다).
#
# 좌표계는 자료에 적혀 있지 않아 **추론**했다(2026-12-25). 근거:
#   * 축: 자료의 (X, Y, Z) = 링크의 (왼쪽, 위, 앞) → 링크 좌표 (x, y, z) = (Z, X, Y).
#     발의 무게중심이 발목에서 X +9.5 mm 인데 발판은 발목에서 바깥쪽으로 10.5 mm 치우쳐 있고,
#     머리 측면 그림에서 Z 가 얼굴 쪽이다. 이 대응으로 12개 부품 전부의 관성 대각 성분 순서와
#     큰 비대각 성분의 부호가 메시에서 계산한 값과 맞았다.
#   * 원점: 대부분 그 링크의 관절 중심. 넷은 자식 관절 쪽이다 — 그렇게 놓아야 무게중심이
#     부품 안에 들어온다(관절 중심으로 두면 부품 밖 반대편에 떨어진다).
#   * 머리만 좌표계가 부모(목) 기준이다: 그림에서 머리가 33° 숙여져 있고(URDF 의 head_tilt 관절
#     rpy 와 같은 각), 그렇게 풀어야 무게중심이 메시 중심에서 11 mm(아니면 22 mm) 떨어진다.
# 맞춘 뒤 무게중심과 메시(균일 밀도) 중심의 거리는 부품별 2~15 mm 다.
#
# 이 자료는 1세대(DARwIn-OP) CAD 다. OP2 는 몸통 안의 PC 가 다르므로 몸통의 질량·무게중심은
# 실제 OP2 와 다를 수 있다. 팔다리 기구는 같다.
#
# 링크 이름 → (부품, 링크 좌표에서 본 자료 원점 [m], 부모 기준 좌표계인가)
MASS_PROPERTIES = {
    "body_link":        ("body",        (0.0, 0.0, 0.0),        False),
    "head_pan_link":    ("neck",        (0.0, 0.0, 0.03),       False),   # 원점 = head_tilt 축
    "head_tilt_link":   ("head",        (0.0, 0.0, 0.0),        True),
    "l_sho_pitch_link": ("shoulder_l",  (0.0, 0.0245, -0.016),  False),   # 원점 = sho_roll 축
    "l_sho_roll_link":  ("arm_upper_l", (0.0, 0.0, 0.0),        False),
    "l_el_link":        ("arm_lower_l", (0.0, 0.0, 0.0),        False),
    "l_hip_yaw_link":   ("pelv_y_l",    (0.0, 0.0, -0.0315),    False),   # 원점 = hip_roll 축
    "l_hip_roll_link":  ("pelv_l",      (0.0, 0.0, 0.0),        False),
    "l_hip_pitch_link": ("thigh_l",     (0.0, 0.0, 0.0),        False),
    "l_knee_link":      ("tibia_l",     (0.0, 0.0, -0.093),     False),   # 원점 = ank_pitch 축
    "l_ank_pitch_link": ("ankle_l",     (0.0, 0.0, 0.0),        False),
    "l_ank_roll_link":  ("foot_l",      (0.0, 0.0, 0.0),        False),
}
# 몸통의 공식 관성 텐서는 쓰지 않는다. 요축 6.38e-3 kg·m² 은 "질량 전부가 가장 먼 꼭짓점 한 점에
# 있을 때"의 상한 6.89e-3 의 93 % 이고, 좌우 대칭인 몸통에 좌우-앞뒤 곱 2.03e-3 이 붙어 있다.
# 메시를 균일 밀도 고체로 보고 계산한 텐서(1.98, 1.74, 1.92)e-3 를 공식 무게중심에 놓는다.
BODY_TENSOR_FROM_MESH = "body_link"
DEFAULT_MASS_PROPS = ("../../research/robotis-official/ROBOTIS-OP-Series-Data/"
                      "ROBOTIS-OP, ROBOTIS-OP2/Hardware/Mechanics/DARwIn-OP_Dynamics.zip")


def read_mass_property(archive, part):
    """mp_<part>.txt → (질량 kg, 무게중심 m, 텐서 3x3 kg·m²) — 자료의 좌표계 그대로."""
    text = archive.read(f"mp_{part}.txt").decode("utf-8-sig")
    n = [float(x) for x in re.findall(r"[-+]?\d\.\d+e[-+]\d+", text)]
    if len(n) != 13:
        raise SystemExit(f"mp_{part}.txt: 숫자 13개를 기대했는데 {len(n)}개다")
    tensor = [[n[4 + 3 * i + j] * 1e-9 for j in range(3)] for i in range(3)]
    for i in range(3):
        for j in range(i):
            if abs(tensor[i][j] - tensor[j][i]) > 1e-12:
                raise SystemExit(f"mp_{part}.txt: 텐서가 대칭이 아니다")
    return n[0] * 1e-3, [v * 1e-3 for v in n[1:4]], tensor


def mat_mul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]


def transpose(a):
    return [[a[j][i] for j in range(3)] for i in range(3)]


def quat_matrix(q):
    return transpose([list(quat_rotate(q, e)) for e in ((1, 0, 0), (0, 1, 0), (0, 0, 1))])


AXES = [[0, 0, 1], [1, 0, 0], [0, 1, 0]]          # 링크 (x, y, z) = 자료 (Z, X, Y)


def solid_mesh_tensor(path, scale, pos, quat):
    """닫힌 메시를 균일 밀도 고체로 본 단위 질량당 관성 텐서(무게중심 기준, 링크 좌표)."""
    data = open(path, "rb").read()
    count = struct.unpack_from("<I", data, 80)[0]
    vol, first, second = 0.0, [0.0] * 3, [[0.0] * 3 for _ in range(3)]
    for i in range(count):
        f = struct.unpack_from("<12f", data, 84 + 50 * i)
        a, b, c = (tuple(p + q for p, q in zip(pos, quat_rotate(quat, [v * k for v, k in zip(f[3 + 3 * t:6 + 3 * t], scale)])))
                   for t in range(3))
        det = (a[0] * (b[1] * c[2] - b[2] * c[1]) - a[1] * (b[0] * c[2] - b[2] * c[0])
               + a[2] * (b[0] * c[1] - b[1] * c[0]))
        vol += det / 6
        for k in range(3):
            first[k] += det / 24 * (a[k] + b[k] + c[k])
        for p in range(3):
            for q in range(3):
                second[p][q] += det / 120 * (
                    2 * (a[p] * a[q] + b[p] * b[q] + c[p] * c[q]) + a[p] * b[q] + a[q] * b[p]
                    + a[p] * c[q] + a[q] * c[p] + b[p] * c[q] + b[q] * c[p])
    if vol <= 0:
        raise SystemExit(f"{path}: 닫힌 메시가 아니다(부피 {vol})")
    centre = [v / vol for v in first]
    s = [[second[p][q] / vol - centre[p] * centre[q] for q in range(3)] for p in range(3)]
    trace = s[0][0] + s[1][1] + s[2][2]
    return [[(trace if p == q else 0.0) - s[p][q] for q in range(3)] for p in range(3)]


def link_inertial(archive, link, joint_quat, mesh_tensor):
    """링크의 (질량, 무게중심, 텐서) — 링크 좌표. 오른쪽 링크는 왼쪽 부품을 좌우로 뒤집는다."""
    mirrored = link.startswith("r_")
    part, offset, parent_frame = MASS_PROPERTIES["l_" + link[2:] if mirrored else link]
    mass, cog, tensor = read_mass_property(archive, part)
    rot = AXES
    if parent_frame:                               # 부모 좌표 → 링크 좌표: 관절 회전의 역
        rot = mat_mul(transpose(quat_matrix(joint_quat)), AXES)
    cog = [sum(rot[i][k] * cog[k] for k in range(3)) + offset[i] for i in range(3)]
    tensor = mat_mul(mat_mul(rot, tensor), transpose(rot))
    if link == BODY_TENSOR_FROM_MESH:
        tensor = [[mass * v for v in row] for row in mesh_tensor()]
    if mirrored:                                   # y → −y
        cog[1] = -cog[1]
        for i, j in ((0, 1), (1, 2)):
            tensor[i][j] = tensor[j][i] = -tensor[i][j]
    return mass, cog, tensor


def limit_for(joint):
    for key, deg in SOFT_LIMIT_DEG:
        if key in joint:
            return math.radians(deg)
    raise SystemExit(f"no soft limit for joint {joint}")


# 자기충돌에서 빼는 쌍 — 구조상 이웃(부모-자식은 MuJoCo 가 알아서 빼고, 조부모-손자는 생성기가 뺀다)
# 말고도 껍질이 겹치는 쌍. 근거는 공식 motion_4096.bin 의 시나리오 쪽을 자세만 넣어 훑은 최소 거리다
# (motiontest --scan). 실제 로봇에서 걸리지 않는 동작에서 볼록 껍질이 5 mm 넘게 겹치면,
# 그 겹침은 껍질이 실제 부품보다 부푼 탓으로 보고 뺀다. 좌우 중 깊은 쪽 값을 적었다.
#   hip_roll ↔ ank_pitch : −17.1 mm (물구나무 17, 무릎을 완전히 접을 때)
#   body     ↔ hip_pitch :  −6.2 mm (기립 10, 고관절 피치 101°)
# 이 쌍들이 막아야 할 자세는 무릎·고관절 피치의 관절 범위가 대신 막는다.
MEASURED_EXCLUDES = [("{s}_hip_roll_link", "{s}_ank_pitch_link"), ("body_link", "{s}_hip_pitch_link")]


def main():
    raw = sys.argv[1:]
    options = {"--base-z": "0.3417", "--mass-props": None}
    for flag in options:                          # 값까지 함께 걷어 낸다.
        if flag in raw:
            k = raw.index(flag)
            options[flag] = raw[k + 1]
            raw = raw[:k] + raw[k + 2:]
    args = [a for a in raw if not a.startswith("--")]
    base_z = float(options["--base-z"])
    urdf, out_path = args
    mass_props = options["--mass-props"] or os.path.normpath(
        os.path.join(os.path.dirname(os.path.abspath(out_path)), DEFAULT_MASS_PROPS))
    archive = zipfile.ZipFile(mass_props)
    mesh_dir = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(out_path)), MESH_DIR))
    robot = ET.parse(urdf).getroot()
    links = {l.get("name"): l for l in robot.findall("link")}
    children = {}
    for j in robot.findall("joint"):
        if j.find("parent") is None:
            continue                      # transmission 안의 <joint name=…/>
        children.setdefault(j.find("parent").get("link"), []).append(j)

    meshes, lines = [], []
    parent_of = {}

    total_mass = [0.0]

    def emit_link_geoms(name, indent, joint_quat=(1.0, 0.0, 0.0, 0.0)):
        link = links[name]
        visual = link.find("visual")
        if visual is None or visual.find("geometry/mesh") is None:
            return
        mesh_file = visual.find("geometry/mesh").get("filename").rsplit("/", 1)[-1]
        mesh_name = mesh_file[:-4]
        scale = visual.find("geometry/mesh").get("scale", "1 1 1")
        if (mesh_name, mesh_file, scale) not in meshes:
            meshes.append((mesh_name, mesh_file, scale))
        pos, quat = origin(visual)
        mesh_path = os.path.join(mesh_dir, mesh_file)
        mass, cog, t = link_inertial(
            archive, name, joint_quat,
            lambda: solid_mesh_tensor(mesh_path, floats(scale), pos, quat))
        total_mass[0] += mass
        lines.append(f'{indent}<inertial pos="{fmt(cog)}" mass="{mass:.8g}" fullinertia="'
                     f'{fmt([t[0][0], t[1][1], t[2][2], t[0][1], t[0][2], t[1][2]])}"/>')
        is_foot = name.endswith("ank_roll_link")
        lines.append(f'{indent}<geom name="{name}_geom" type="mesh" mesh="{mesh_name}" '
                     f'pos="{fmt(pos)}" quat="{fmt(quat)}"'
                     + (' class="foot_hull"' if is_foot else '') + '/>')
        if is_foot:
            verts = stl_vertices(mesh_path, floats(scale), pos, quat)
            bpos, bsize = sole_box(verts)
            lines.append(f'{indent}<geom name="{name[0]}_sole" class="sole" type="box" '
                         f'pos="{fmt(bpos)}" size="{fmt(bsize)}"/>')

    def emit_body(joint, indent):
        child = joint.find("child").get("link")
        pos, quat = origin(joint)
        if joint.get("type") == "fixed":
            # 질량 없는 고정 프레임(카메라) — site 로 남긴다.
            lines.append(f'{indent}<site name="{child}" pos="{fmt(pos)}" quat="{fmt(quat)}"/>')
            return
        name = joint.get("name")
        lim = limit_for(name)
        parent_of[child] = joint.find("parent").get("link")
        lines.append(f'{indent}<body name="{child}" pos="{fmt(pos)}" quat="{fmt(quat)}">')
        lines.append(f'{indent}  <joint name="{name}" axis="{joint.find("axis").get("xyz")}" '
                     f'range="{-lim:.6g} {lim:.6g}"/>')
        emit_link_geoms(child, indent + "  ", quat)
        for sub in children.get(child, []):
            emit_body(sub, indent + "  ")
        lines.append(f"{indent}</body>")

    root = "body_link"
    lines.append(f'    <body name="{root}" pos="0 0 {base_z:.6g}">')
    lines.append('      <freejoint name="root"/>')
    lines.append('      <site name="imu" pos="0 0 0"/>')
    emit_link_geoms(root, "      ")
    for sub in children.get(root, []):
        emit_body(sub, "      ")
    lines.append("    </body>")

    joints = [j.get("name") for j in robot.findall("joint")
              if j.get("type") == "revolute"]
    if sorted(joints) != sorted(JOINT_ORDER):
        raise SystemExit(f"joint set mismatch: {sorted(set(joints) ^ set(JOINT_ORDER))}")

    out = ['<!-- 생성 파일: scripts/sim/gen_op2_mjcf.py. 직접 고치지 말 것. -->',
           '<!-- 질량·무게중심·관성은 ROBOTIS 공식 CAD 질량 특성(좌표계는 추론, 몸통 텐서만 메시에서 계산). -->',
           '<!-- 액추에이터 게인·마찰은 OP3 논문 값, 토크·감쇠는 MX-28 사양 — 식별 전. -->',
           '<mujoco model="robotis_op2">',
           '  <!-- inertiafromgeom="false": 관성은 <inertial> 에서만 온다. 빠뜨린 링크는 컴파일 오류가 된다. -->',
           f'  <compiler angle="radian" meshdir="{MESH_DIR}" autolimits="true" inertiafromgeom="false"/>',
           '  <option timestep="0.002"/>',
           '',
           '  <default>',
           '    <!-- MX-28 사양(12 V: 정지 토크 2.5 N·m, 무부하 55 rpm = 5.76 rad/s)에서 유도한 1차 모델. -->',
           '    <!--   damping  = 2.5 / 5.76 = 0.434: DC 모터의 토크-속도 직선(역기전력). forcerange 와 함께 -->',
           '    <!--              "속도가 오를수록 낼 수 있는 토크가 준다"를 만든다. OP3 값 1.084 를 쓰면 -->',
           '    <!--              최고 속도가 2.3 rad/s 로 묶여 공식 모션(물구나무 17)이 실패한다. -->',
           '    <!--   armature = 0.0134: OP3 식별값 0.045 를 감속비 제곱 (193/353.5)^2 로 환산한 추정. -->',
           '    <!--   frictionloss 0.03, kp 21.1: OP3 논문 값 그대로(자리표시). 식별 전. -->',
           '    <joint damping="0.434" armature="0.0134" frictionloss="0.03"/>',
           '    <position kp="21.1" forcerange="-2.5 2.5"/>',
           '    <!-- 충돌 비트: 1 = 바닥, 2 = 몸끼리. 바닥은 contype 0 / conaffinity 1 (scene.xml). -->',
           '    <!-- 보통의 링크: 바닥과도 서로도 충돌. 빼는 쌍은 아래 <contact>. -->',
           '    <geom contype="3" conaffinity="2" rgba="0.82 0.82 0.85 1"/>',
           '    <!-- 발: 메시 껍질은 몸끼리만, 바닥은 보이지 않는 발바닥 상자가 맡는다(group 3 = 숨김). -->',
           '    <default class="foot_hull"><geom contype="2" conaffinity="2"/></default>',
           '    <default class="sole"><geom contype="1" conaffinity="0" mass="0" group="3" rgba="0.1 0.8 0.3 0.4"/></default>',
           '    <mesh inertia="convex"/>',
           '    <site size="0.004" rgba="1 0 0 1"/>',
           '  </default>',
           '',
           '  <asset>']
    out += [f'    <mesh name="{n}" file="{f}" scale="{s}"/>' for n, f, s in meshes]
    out += ['  </asset>', '', '  <worldbody>'] + lines + ['  </worldbody>', '', '  <actuator>']
    for name in JOINT_ORDER:
        lim = limit_for(name)
        out.append(f'    <position name="{name}_act" joint="{name}" '
                   f'ctrlrange="{-lim:.6g} {lim:.6g}"/>')
    out += ['  </actuator>', '', '  <contact>',
            '    <!-- 조부모-손자: 같은 관절 뭉치에 붙은 이웃이라 껍질이 원래 겹친다. -->']
    for child, parent in parent_of.items():
        if parent in parent_of:
            out.append(f'    <exclude body1="{parent_of[parent]}" body2="{child}"/>')
    out.append('    <!-- 공식 모션에서 5 mm 넘게 겹치는 쌍(측정). -->')
    for a, b in MEASURED_EXCLUDES:
        for side in ("l", "r"):
            out.append(f'    <exclude body1="{a.format(s=side)}" body2="{b.format(s=side)}"/>')
    out += ['  </contact>', '', '  <sensor>',
            '    <gyro name="gyro" site="imu"/>',
            '    <accelerometer name="accel" site="imu"/>',
            '    <framequat name="orientation" objtype="site" objname="imu"/>',
            '  </sensor>', '</mujoco>', '']
    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(out))
    print(f"total mass {total_mass[0]:.4f} kg", file=sys.stderr)


if __name__ == "__main__":
    main()
