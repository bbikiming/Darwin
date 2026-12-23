#!/usr/bin/env python3
"""DarwinForge 보행 데이터 저장소 분류기 — **읽기 전용**.

A01 (Phase 0). 주어진 저장 루트(`.../DarwinForge`)를 훑어 무엇이 들어 있는지 센다.
아무것도 지우거나 옮기거나 고쳐 쓰지 않는다: 파일은 읽기 모드로만 열고, 결과는 표준
출력으로만 낸다. 정리(삭제)는 이 보고서를 본 사람이 따로 결정할 일이다.

세는 것
  sessions/        *.jsonl 을 실기 / 시뮬 / 판독 불가로 가르고, 그 안에서 "헤더뿐"
                   (sample 0줄)인 것을 따로 센다. sessions/real/ 과 평면 디렉터리 모두.
  trials/          *.trial.json 을 index.json 이 가리키는 것(indexed)과 가리키지 않는
                   것(orphan)으로 가르고, 각각 실기 / 시뮬로 센다. index 에는 있는데
                   파일이 없는 항목(dangling)도 센다.
  FallEvents/      fall-*.jsonl 의 manifest 출처(real / sim / 미기록).

출처 판정 (앱의 `WalkSessionStore.provenance` 와 같은 규칙)
  세션: sessions/real/ 안이면 실기. 아니면 헤더(첫 줄)의 isRealRobot.
  trial: config.isRealRobot.

사용
  python3 scripts/data-store/classify_walk_store.py --root <저장 루트>
  python3 scripts/data-store/classify_walk_store.py --root <저장 루트> --json

테스트
  python3 -m unittest discover -s scripts/data-store -p 'test_*.py'
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from typing import Any, Dict, List, Optional, Tuple

REAL_DIR = "real"
SUMMARY_SUFFIX = ".summary.json"
TRIAL_SUFFIX = ".trial.json"
HEADER_MAX_BYTES = 1_048_576  # 앱의 헤더 안전 한도와 같다.


def _read_json(path: str) -> Optional[Any]:
    """JSON 파일을 읽는다. 못 읽으면 None (예외를 밖으로 내지 않는다)."""
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError, UnicodeDecodeError):
        return None


def _scan_jsonl(path: str) -> Tuple[Optional[dict], int, bool]:
    """jsonl 을 한 줄씩 흘려 읽는다 → (헤더 dict 또는 None, sample 줄 수, footer 유무).

    파일 전체를 메모리에 올리지 않는다(세션은 수십 MB 일 수 있다). 헤더가 JSON 객체로
    읽히지 않으면 헤더는 None 이고, 나머지 줄 수는 그대로 센다.
    """
    header: Optional[dict] = None
    body_lines = 0
    last_line = b""
    try:
        with open(path, "rb") as handle:
            first = handle.readline(HEADER_MAX_BYTES)
            if first.strip():
                try:
                    parsed = json.loads(first.decode("utf-8"))
                    if isinstance(parsed, dict) and "sessionId" in parsed:
                        header = parsed
                except (ValueError, UnicodeDecodeError):
                    header = None
            for raw in handle:
                if raw.strip():
                    body_lines += 1
                    last_line = raw
    except OSError:
        return None, 0, False
    has_footer = b'"type":"footer"' in last_line.replace(b" ", b"")
    samples = body_lines - 1 if has_footer else body_lines
    return header, max(samples, 0), has_footer


def classify_sessions(root: str) -> Dict[str, Any]:
    sessions_dir = os.path.join(root, "sessions")
    result: Dict[str, Any] = {
        "directoryExists": os.path.isdir(sessions_dir),
        "total": 0,
        "real": 0,
        "sim": 0,
        "unreadable": 0,
        "empty": 0,
        "headerOnly": 0,
        "realHeaderOnly": 0,
        "simHeaderOnly": 0,
        "realWithSamples": 0,
        "simWithSamples": 0,
        "realSamples": 0,
        "simSamples": 0,
        "inRealDirectory": 0,
        "legacyRealInFlatDirectory": 0,
        "withoutSchemaVersion": 0,
        "withSummary": 0,
        "orphanSummaries": 0,
        "files": [],
    }
    if not result["directoryExists"]:
        return result

    locations = [("flat", sessions_dir), (REAL_DIR, os.path.join(sessions_dir, REAL_DIR))]
    for location, directory in locations:
        if not os.path.isdir(directory):
            continue
        names = sorted(os.listdir(directory))
        jsonl_stems = set()
        for name in names:
            path = os.path.join(directory, name)
            if not name.endswith(".jsonl") or not os.path.isfile(path):
                continue
            stem = name[: -len(".jsonl")]
            jsonl_stems.add(stem)
            size = os.path.getsize(path)
            header, samples, has_footer = _scan_jsonl(path)
            has_summary = os.path.isfile(os.path.join(directory, stem + SUMMARY_SUFFIX))

            if location == REAL_DIR:
                category = "real"  # 위치가 곧 출처다 — 로거는 실기일 때만 여기에 쓴다.
            elif header is None:
                category = "unreadable"
            else:
                category = "real" if header.get("isRealRobot") is True else "sim"

            result["total"] += 1
            result[category] += 1
            if size == 0:
                result["empty"] += 1
            if location == REAL_DIR:
                result["inRealDirectory"] += 1
            elif category == "real":
                result["legacyRealInFlatDirectory"] += 1
            if header is not None and "schemaVersion" not in header:
                result["withoutSchemaVersion"] += 1
            if has_summary:
                result["withSummary"] += 1
            if category in ("real", "sim"):
                if header is not None and samples == 0:
                    result["headerOnly"] += 1
                    result[category + "HeaderOnly"] += 1
                elif samples > 0:
                    result[category + "WithSamples"] += 1
                    result[category + "Samples"] += samples
            result["files"].append({
                "path": os.path.relpath(path, root),
                "category": category,
                "location": location,
                "bytes": size,
                "samples": samples,
                "hasFooter": has_footer,
                "hasSummary": has_summary,
                "schemaVersion": None if header is None else header.get("schemaVersion"),
                "preset": None if header is None else header.get("preset"),
            })
        for name in names:
            if name.endswith(SUMMARY_SUFFIX) and name[: -len(SUMMARY_SUFFIX)] not in jsonl_stems:
                result["orphanSummaries"] += 1
    return result


def classify_trials(root: str) -> Dict[str, Any]:
    trials_dir = os.path.join(root, "trials")
    result: Dict[str, Any] = {
        "directoryExists": os.path.isdir(trials_dir),
        "indexReadable": False,
        "indexEntries": 0,
        "indexEntriesReal": 0,
        "indexEntriesSim": 0,
        "danglingIndexEntries": 0,
        "trialFiles": 0,
        "indexed": 0,
        "orphan": 0,
        "indexedReal": 0,
        "indexedSim": 0,
        "orphanReal": 0,
        "orphanSim": 0,
        "unreadable": 0,
        "withTimeseriesRef": 0,
        "withoutSchemaVersion": 0,
        "robotLink": {},
    }
    if not result["directoryExists"]:
        return result

    index_ids = set()
    index = _read_json(os.path.join(trials_dir, "index.json"))
    if isinstance(index, list):
        result["indexReadable"] = True
        for entry in index:
            if not isinstance(entry, dict) or "id" not in entry:
                continue
            index_ids.add(str(entry["id"]))
            result["indexEntries"] += 1
            if entry.get("isRealRobot") is True:
                result["indexEntriesReal"] += 1
            else:
                result["indexEntriesSim"] += 1

    file_ids = set()
    for name in sorted(os.listdir(trials_dir)):
        path = os.path.join(trials_dir, name)
        if not name.endswith(TRIAL_SUFFIX) or not os.path.isfile(path):
            continue
        trial_id = name[: -len(TRIAL_SUFFIX)]
        file_ids.add(trial_id)
        result["trialFiles"] += 1
        bucket = "indexed" if trial_id in index_ids else "orphan"
        result[bucket] += 1

        trial = _read_json(path)
        config = trial.get("config") if isinstance(trial, dict) else None
        if not isinstance(config, dict):
            result["unreadable"] += 1
            continue
        result[bucket + ("Real" if config.get("isRealRobot") is True else "Sim")] += 1
        if isinstance(trial.get("timeseries"), dict):
            result["withTimeseriesRef"] += 1
        if "schemaVersion" not in trial:
            result["withoutSchemaVersion"] += 1
        link = config.get("robotLink")
        key = link if isinstance(link, str) else "unrecorded"
        result["robotLink"][key] = result["robotLink"].get(key, 0) + 1

    result["danglingIndexEntries"] = len(index_ids - file_ids)
    return result


def classify_fall_events(root: str) -> Dict[str, Any]:
    falls_dir = os.path.join(root, "FallEvents")
    result: Dict[str, Any] = {
        "directoryExists": os.path.isdir(falls_dir),
        "sessionDirectories": 0,
        "files": 0,
        "real": 0,
        "sim": 0,
        "provenanceUnrecorded": 0,
        "unreadable": 0,
    }
    if not result["directoryExists"]:
        return result
    for session in sorted(os.listdir(falls_dir)):
        session_dir = os.path.join(falls_dir, session)
        if not os.path.isdir(session_dir):
            continue
        result["sessionDirectories"] += 1
        for name in sorted(os.listdir(session_dir)):
            path = os.path.join(session_dir, name)
            if not (name.startswith("fall-") and name.endswith(".jsonl") and os.path.isfile(path)):
                continue
            result["files"] += 1
            manifest: Optional[dict] = None
            try:
                with open(path, "rb") as handle:
                    parsed = json.loads(handle.readline(HEADER_MAX_BYTES).decode("utf-8"))
                    if isinstance(parsed, dict):
                        manifest = parsed
            except (OSError, ValueError, UnicodeDecodeError):
                manifest = None
            if manifest is None:
                result["unreadable"] += 1
            elif manifest.get("provenance") == "real":
                result["real"] += 1
            elif manifest.get("provenance") == "sim":
                result["sim"] += 1
            else:
                result["provenanceUnrecorded"] += 1
    return result


def classify_store(root: str) -> Dict[str, Any]:
    """저장 루트 하나를 분류한다. 읽기만 한다."""
    return {
        "root": os.path.abspath(root),
        "rootExists": os.path.isdir(root),
        "sessions": classify_sessions(root),
        "trials": classify_trials(root),
        "fallEvents": classify_fall_events(root),
    }


def format_report(report: Dict[str, Any]) -> str:
    s, t, f = report["sessions"], report["trials"], report["fallEvents"]
    lines: List[str] = [
        f"저장 루트: {report['root']}" + ("" if report["rootExists"] else "  (없음)"),
        "",
        "[세션] sessions/*.jsonl",
        f"  전체 {s['total']}개 — 실기 {s['real']} / 시뮬 {s['sim']} / 판독 불가 {s['unreadable']}"
        f" (0바이트 {s['empty']})",
        f"  헤더뿐(sample 0줄) {s['headerOnly']}개 — 실기 {s['realHeaderOnly']} / 시뮬 {s['simHeaderOnly']}",
        f"  sample 있는 세션 — 실기 {s['realWithSamples']}개({s['realSamples']}줄)"
        f" / 시뮬 {s['simWithSamples']}개({s['simSamples']}줄)",
        f"  위치 — sessions/real/ {s['inRealDirectory']}개,"
        f" 평면 디렉터리에 남은 실기 {s['legacyRealInFlatDirectory']}개",
        f"  schemaVersion 없는(종전 형식) 헤더 {s['withoutSchemaVersion']}개,"
        f" summary 있는 세션 {s['withSummary']}개, 짝 없는 summary {s['orphanSummaries']}개",
        "",
        "[trial] trials/*.trial.json",
        f"  파일 {t['trialFiles']}개 — index 에 있음 {t['indexed']} / index 에 없음(orphan) {t['orphan']}"
        f" / 판독 불가 {t['unreadable']}",
        f"  index 에 있는 파일 — 실기 {t['indexedReal']} / 시뮬 {t['indexedSim']}",
        f"  orphan 파일 — 실기 {t['orphanReal']} / 시뮬 {t['orphanSim']}",
        f"  index.json — {'읽힘' if t['indexReadable'] else '없음 또는 판독 불가'},"
        f" 항목 {t['indexEntries']}개(실기 {t['indexEntriesReal']} / 시뮬 {t['indexEntriesSim']}),"
        f" 파일 없는 항목 {t['danglingIndexEntries']}개",
        f"  timeseries 참조 있는 trial {t['withTimeseriesRef']}개,"
        f" schemaVersion 없는 trial {t['withoutSchemaVersion']}개",
        "  연결 경로(robotLink) — "
        + (", ".join(f"{k} {v}" for k, v in sorted(t["robotLink"].items())) or "없음"),
        "",
        "[낙상] FallEvents/*/fall-*.jsonl",
        f"  세션 디렉터리 {f['sessionDirectories']}개, 파일 {f['files']}개 — 실기 {f['real']}"
        f" / 시뮬 {f['sim']} / 출처 미기록(종전 형식) {f['provenanceUnrecorded']}"
        f" / 판독 불가 {f['unreadable']}",
        "",
        "이 도구는 아무것도 지우거나 옮기지 않았다.",
    ]
    return "\n".join(lines)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="DarwinForge 보행 데이터 저장소 분류기 (읽기 전용 — 삭제·이동 없음)")
    parser.add_argument("--root", required=True,
                        help="저장 루트 (예: ~/Library/Application Support/DarwinForge)")
    parser.add_argument("--json", action="store_true", help="JSON 으로 출력(파일별 목록 포함)")
    args = parser.parse_args(argv)

    root = os.path.expanduser(args.root)
    if not os.path.isdir(root):
        print(f"저장 루트가 없다: {root}", file=sys.stderr)
        return 2
    report = classify_store(root)
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2, sort_keys=True))
    else:
        print(format_report(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
