#!/usr/bin/env python3
"""classify_walk_store 단위 테스트 — 임시 픽스처 디렉터리에서만 돈다.

실행: python3 -m unittest discover -s scripts/data-store -p 'test_*.py'
"""
from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import classify_walk_store as cws  # noqa: E402


def header(session_id: str, is_real: bool, schema_version=None) -> str:
    obj = {
        "sessionId": session_id,
        "startTimeIso": "2026-05-20T10:00:00.000Z",
        "preset": "march",
        "intensityLevelAtStart": 2,
        "appVersion": "test",
        "isRealRobot": is_real,
    }
    if schema_version is not None:
        obj["schemaVersion"] = schema_version
    return json.dumps(obj, separators=(",", ":"))


SAMPLE = json.dumps({"t": 100.0, "preset": "march", "imuRollDeg": 1.0}, separators=(",", ":"))
FOOTER = json.dumps({"type": "footer", "closedAtIso": "x", "totalSampleCount": 2},
                    separators=(",", ":"))


def trial(trial_id: str, is_real: bool, robot_link=None, schema_version=None, timeseries=False) -> str:
    config = {"preset": "march", "isRealRobot": is_real}
    if robot_link is not None:
        config["robotLink"] = robot_link
    obj = {"id": trial_id, "startedAtIso": "2026-05-21T10:00:00Z", "config": config}
    if schema_version is not None:
        obj["schemaVersion"] = schema_version
    if timeseries:
        obj["timeseries"] = {"jsonlRelativePath": "x.jsonl", "sampleCount": 2, "sampleRateHz": 10}
    return json.dumps(obj)


def write(root: str, relative: str, text: str) -> None:
    path = os.path.join(root, relative)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def tree_fingerprint(root: str) -> str:
    """디렉터리 전체의 (상대 경로, 크기, 수정 시각, 내용 해시) 지문 — 읽기 전용 검증용."""
    digest = hashlib.sha256()
    for directory, subdirs, files in sorted(os.walk(root)):
        subdirs.sort()
        digest.update(os.path.relpath(directory, root).encode())
        for name in sorted(files):
            path = os.path.join(directory, name)
            stat = os.stat(path)
            with open(path, "rb") as handle:
                content = hashlib.sha256(handle.read()).hexdigest()
            digest.update(f"{name}|{stat.st_size}|{stat.st_mtime_ns}|{content}".encode())
    return digest.hexdigest()


class ClassifyWalkStoreTests(unittest.TestCase):

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="df-classify-")
        self.root = self._tmp.name
        self.addCleanup(self._tmp.cleanup)

    def build_fixture(self) -> None:
        r = self.root
        # ── sessions (평면) ────────────────────────────────────────────────
        # 시뮬, sample 2 + footer + summary.
        write(r, "sessions/a-march.jsonl",
              "\n".join([header("a", False, 2), SAMPLE, SAMPLE, FOOTER]) + "\n")
        write(r, "sessions/a-march.summary.json", "{}")
        # 시뮬, 헤더뿐(테스트 부산물의 전형).
        write(r, "sessions/b-march.jsonl", header("b", False) + "\n")
        # 시뮬, 헤더 + footer 만 — sample 0줄이므로 헤더뿐으로 센다.
        write(r, "sessions/c-march.jsonl", "\n".join([header("c", False), FOOTER]) + "\n")
        # 평면 디렉터리에 남은 legacy 실기, sample 3줄(footer 없음 — 비정상 종료).
        write(r, "sessions/d-march.jsonl",
              "\n".join([header("d", True), SAMPLE, SAMPLE, SAMPLE]) + "\n")
        # 0바이트.
        write(r, "sessions/e-march.jsonl", "")
        # 헤더가 깨진 파일.
        write(r, "sessions/f-march.jsonl", "not json\n" + SAMPLE + "\n")
        # 짝 jsonl 없는 summary.
        write(r, "sessions/zz-march.summary.json", "{}")
        # ── sessions/real ─────────────────────────────────────────────────
        write(r, "sessions/real/g-slowWalk.jsonl",
              "\n".join([header("g", True, 2), SAMPLE, FOOTER]) + "\n")
        write(r, "sessions/real/h-slowWalk.jsonl", header("h", True, 2) + "\n")
        # ── trials ────────────────────────────────────────────────────────
        write(r, "trials/index.json", json.dumps([
            {"id": "t-real", "isRealRobot": True},
            {"id": "t-sim", "isRealRobot": False},
            {"id": "t-ghost", "isRealRobot": False},      # 파일 없음 → dangling
        ]))
        write(r, "trials/t-real.trial.json", trial("t-real", True, "directBus", 2, timeseries=True))
        write(r, "trials/t-sim.trial.json", trial("t-sim", False, "none", 2))
        write(r, "trials/o-sim-1.trial.json", trial("o-sim-1", False))          # orphan, 종전 형식
        write(r, "trials/o-sim-2.trial.json", trial("o-sim-2", False, "onboard", 2))
        write(r, "trials/o-real.trial.json", trial("o-real", True))             # orphan 실기
        write(r, "trials/o-broken.trial.json", "{ this is not json")
        write(r, "trials/notes.txt", "trial 아님")
        # ── FallEvents ────────────────────────────────────────────────────
        write(r, "FallEvents/s1/fall-2026-05-30T12-00-00Z.jsonl",
              json.dumps({"sessionId": "s1", "provenance": "real", "schemaVersion": 2}) + "\n" + SAMPLE + "\n")
        write(r, "FallEvents/s2/fall-2026-05-30T12-00-01Z.jsonl",
              json.dumps({"sessionId": "s2", "provenance": "sim"}) + "\n")
        write(r, "FallEvents/s3/fall-2026-05-30T12-00-02Z.jsonl",
              json.dumps({"sessionId": "s3"}) + "\n")                             # 종전 형식
        write(r, "FallEvents/s3/fall-2026-05-30T12-00-03Z.jsonl", "garbage\n")

    # ── 세션 ──────────────────────────────────────────────────────────────

    def test_sessions_are_split_into_real_sim_and_header_only(self) -> None:
        self.build_fixture()
        s = cws.classify_sessions(self.root)
        self.assertEqual(s["total"], 8)
        self.assertEqual(s["real"], 3)            # d(legacy 평면) + g + h
        self.assertEqual(s["sim"], 3)             # a + b + c
        self.assertEqual(s["unreadable"], 2)      # e(0바이트) + f(깨진 헤더)
        self.assertEqual(s["empty"], 1)
        self.assertEqual(s["headerOnly"], 3)      # b + c + h
        self.assertEqual(s["simHeaderOnly"], 2)
        self.assertEqual(s["realHeaderOnly"], 1)
        self.assertEqual(s["simWithSamples"], 1)
        self.assertEqual(s["simSamples"], 2)
        self.assertEqual(s["realWithSamples"], 2)
        self.assertEqual(s["realSamples"], 4)     # d 3줄 + g 1줄
        self.assertEqual(s["inRealDirectory"], 2)
        self.assertEqual(s["legacyRealInFlatDirectory"], 1)
        self.assertEqual(s["withoutSchemaVersion"], 3)   # b, c, d
        self.assertEqual(s["withSummary"], 1)
        self.assertEqual(s["orphanSummaries"], 1)

    def test_footer_line_is_not_counted_as_a_sample(self) -> None:
        self.build_fixture()
        files = {f["path"]: f for f in cws.classify_sessions(self.root)["files"]}
        a = files[os.path.join("sessions", "a-march.jsonl")]
        self.assertEqual(a["samples"], 2)
        self.assertTrue(a["hasFooter"])
        d = files[os.path.join("sessions", "d-march.jsonl")]
        self.assertEqual(d["samples"], 3)
        self.assertFalse(d["hasFooter"])
        self.assertEqual(d["category"], "real")
        self.assertEqual(d["location"], "flat")

    # ── trial ─────────────────────────────────────────────────────────────

    def test_trials_are_split_into_indexed_and_orphan(self) -> None:
        self.build_fixture()
        t = cws.classify_trials(self.root)
        self.assertEqual(t["trialFiles"], 6)
        self.assertEqual(t["indexed"], 2)
        self.assertEqual(t["orphan"], 4)          # index 에 없는 파일도 센다
        self.assertEqual(t["indexedReal"], 1)
        self.assertEqual(t["indexedSim"], 1)
        self.assertEqual(t["orphanReal"], 1)
        self.assertEqual(t["orphanSim"], 2)
        self.assertEqual(t["unreadable"], 1)      # o-broken (orphan 으로는 세어짐)
        self.assertTrue(t["indexReadable"])
        self.assertEqual(t["indexEntries"], 3)
        self.assertEqual(t["indexEntriesReal"], 1)
        self.assertEqual(t["indexEntriesSim"], 2)
        self.assertEqual(t["danglingIndexEntries"], 1)
        self.assertEqual(t["withTimeseriesRef"], 1)
        self.assertEqual(t["withoutSchemaVersion"], 2)   # o-sim-1, o-real
        self.assertEqual(t["robotLink"], {"directBus": 1, "none": 1, "onboard": 1, "unrecorded": 2})

    def test_missing_or_corrupt_index_makes_every_trial_an_orphan(self) -> None:
        write(self.root, "trials/x.trial.json", trial("x", False))
        write(self.root, "trials/y.trial.json", trial("y", True))
        t = cws.classify_trials(self.root)
        self.assertFalse(t["indexReadable"])
        self.assertEqual((t["indexed"], t["orphan"]), (0, 2))
        self.assertEqual((t["orphanReal"], t["orphanSim"]), (1, 1))

        write(self.root, "trials/index.json", "{ broken")
        t = cws.classify_trials(self.root)
        self.assertFalse(t["indexReadable"])
        self.assertEqual(t["orphan"], 2)

    # ── 낙상 ──────────────────────────────────────────────────────────────

    def test_fall_events_are_split_by_manifest_provenance(self) -> None:
        self.build_fixture()
        f = cws.classify_fall_events(self.root)
        self.assertEqual(f["sessionDirectories"], 3)
        self.assertEqual(f["files"], 4)
        self.assertEqual(f["real"], 1)
        self.assertEqual(f["sim"], 1)
        self.assertEqual(f["provenanceUnrecorded"], 1)
        self.assertEqual(f["unreadable"], 1)

    # ── 읽기 전용 ─────────────────────────────────────────────────────────

    def test_classification_never_modifies_the_store(self) -> None:
        self.build_fixture()
        before = tree_fingerprint(self.root)
        cws.classify_store(self.root)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(cws.main(["--root", self.root]), 0)
            self.assertEqual(cws.main(["--root", self.root, "--json"]), 0)
        self.assertEqual(tree_fingerprint(self.root), before, "분류기가 저장소를 바꿨다")
        self.assertIn("아무것도 지우거나 옮기지 않았다", out.getvalue())

    def test_empty_store_reports_zeros_without_creating_directories(self) -> None:
        report = cws.classify_store(self.root)
        self.assertFalse(report["sessions"]["directoryExists"])
        self.assertFalse(report["trials"]["directoryExists"])
        self.assertFalse(report["fallEvents"]["directoryExists"])
        self.assertEqual(report["sessions"]["total"], 0)
        self.assertEqual(report["trials"]["trialFiles"], 0)
        self.assertEqual(os.listdir(self.root), [], "없는 디렉터리를 만들면 안 된다")

    def test_missing_root_is_an_error_not_a_created_directory(self) -> None:
        missing = os.path.join(self.root, "nope")
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(cws.main(["--root", missing]), 2)
        self.assertFalse(os.path.exists(missing))

    def test_json_output_round_trips_and_text_report_shows_headline_counts(self) -> None:
        self.build_fixture()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            cws.main(["--root", self.root, "--json"])
        parsed = json.loads(out.getvalue())
        self.assertEqual(parsed["sessions"]["real"], 3)
        self.assertEqual(parsed["trials"]["orphan"], 4)

        text = cws.format_report(cws.classify_store(self.root))
        self.assertIn("실기 3 / 시뮬 3 / 판독 불가 2", text)
        self.assertIn("index 에 있음 2 / index 에 없음(orphan) 4", text)


if __name__ == "__main__":
    unittest.main()
