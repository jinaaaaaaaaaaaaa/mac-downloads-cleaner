#!/usr/bin/python3
"""Render the cleaner's --report JSON as a readable Korean dry-run report."""
import collections
import datetime
import json
from pathlib import Path
import sys


def render(events):
    starts = [e for e in events if e["event"] == "start"]
    summaries = [e for e in events if e["event"] == "summary"]
    lines = ["# Downloads dry-run 결과", ""]
    if starts:
        start = starts[0]
        when = datetime.datetime.fromisoformat(start["time"].replace("Z", "+00:00")).astimezone(datetime.timezone(datetime.timedelta(hours=9)))
        lines += ["실행 시각: " + when.strftime("%Y-%m-%d %H:%M:%S KST"), "", "모드: " + start["mode"], ""]
    if summaries:
        s = summaries[-1]
        lines += ["| 항목 | 수 |", "|---|---:|",
                  "| 확인한 항목 | " + s["scanned"] + " |",
                  "| 안전 조건을 통과한 일반 파일 | " + s["eligible"] + " |",
                  "| SHA-256을 새로 계산한 파일 | " + s["hashed"] + " |",
                  "| 캐시를 사용한 파일 | " + s["cacheHits"] + " |",
                  "| SHA-256·바이트 비교로 내용 중복이 확정된 그룹 | " + str(sum(e["event"] == "identical-content-group" for e in events)) + " |",
                  "| 최신 판단까지 통과한 정리 예정 그룹 | " + s["duplicateGroups"] + " |",
                  "| 안전 판단으로 보존한 그룹 | " + s.get("preservedGroups", "0") + " |",
                  "| 휴지통 이동 예정 | " + str(sum(e["event"] == "would-trash" for e in events)) + " |",
                  "| 이름 변경 예정 | " + str(sum(e["event"] == "would-rename" for e in events)) + " |",
                  "| 오류 | " + s["errors"] + " |", ""]
    for event in events:
        kind = event["event"]
        if kind == "identical-content-group":
            lines += ["## 내용 중복 확정", "", "SHA-256: `" + event["sha256"] + "`", "", event["members"], ""]
        elif kind == "time-metadata":
            lines += ["### 파일 시간 메타데이터", "", "`" + event["path"] + "`", "",
                      "| 원천 | 상태 | 한국 시각(KST) | 조회 경로 / 이유 |", "|---|---|---|---|"]
            fields = json.loads(event["values"])["fields"]
            for key in ["kMDItemDownloadedDate", "kMDItemDateAdded", "filesystem-birth", "filesystem-mtime"]:
                f = fields[key]
                stamp = "—"
                if f.get("ns") is not None:
                    stamp = datetime.datetime.fromtimestamp(f["ns"] / 1e9, datetime.timezone(datetime.timedelta(hours=9))).isoformat()
                lines.append("| " + key + " | " + f["status"] + " | " + stamp + " | " + f["origin"] + " " + f["reason"] + " |")
            lines.append("")
            if event["values"] != event["effectiveValues"]:
                lines += ["프로그램의 이전 rename 기록으로 보정한 원래 판단값: `" + event["effectiveValues"] + "`", ""]
        elif kind == "time-selection":
            when = datetime.datetime.fromtimestamp(int(event["selectedNS"]) / 1e9, datetime.timezone(datetime.timedelta(hours=9)))
            lines += ["판단 기준: `" + event["path"] + "` → **" + event["source"] + "**, " + when.isoformat(),
                      "", "Fallback: " + event["fallback"], ""]
        elif kind == "rename-time-restored":
            lines += ["이전 rename의 원래 판단 시각 유지: `" + event["path"] + "` (" + event["source"] + ", " + event["selectedTime"] + ")", ""]
        elif kind == "duplicate-group":
            lines += ["## 중복 그룹", "", "유지 예정: `" + event["keep"] + "`", "", "최신 기준: " + event["timeBasis"], ""]
        elif kind == "normalization-evidence":
            lines += ["Suffix 제거 근거: 같은 SHA-256·바이트 중복 그룹에 원래 이름 `" + event["originalGroupMember"] + "`가 존재함.", ""]
        elif kind == "would-trash":
            lines += ["휴지통 이동 예정: `" + event["path"] + "` (" + event["reason"] + ")", ""]
        elif kind == "would-rename":
            lines += ["이름 변경 예정: `" + event["from"] + "` → `" + event["to"] + "`", ""]
        elif kind in ("skip-group", "skip-rename", "error"):
            reason = event.get("reason", "")
            if reason.startswith("incomplete-group-metadata:"):
                lines += ["**그룹 전체 보존:** 일부 파일에만 `" + reason.split(":", 1)[1] + "`가 있어 같은 원천으로 안전하게 비교할 수 없습니다.", ""]
            elif reason.startswith("conflicting-order:"):
                lines += ["**그룹 전체 보존:** 메타데이터 원천에 따라 최신 순서가 서로 반대입니다.", ""]
            elif reason.startswith("unreliable-metadata:"):
                lines += ["**그룹 전체 보존:** 날짜 조회 실패 또는 비정상 값이 있습니다.", ""]
            elif reason == "no-common-receipt-date":
                lines += ["**그룹 전체 보존:** 공통 수신 날짜가 없습니다. birth/mtime만으로 최신 수신을 확정하지 않습니다.", ""]
            lines += ["확인 필요: " + json.dumps(event, ensure_ascii=False), ""]
    skips = [e for e in events if e["event"] == "skip"]
    if skips:
        lines += ["## 건너뛴 항목", ""]
        for reason, count in sorted(collections.Counter(e["reason"] for e in skips).items()):
            lines.append("- " + reason + ": " + str(count))
        lines.append("")
        for event in skips:
            lines.append("- `" + event["path"] + "`: " + event["reason"])
        lines.append("")
    lines += ["dry-run은 Downloads의 파일 이동·이름 변경을 실행하지 않습니다. 로그·해시 캐시·결과 보고서만 프로젝트에 저장합니다.", ""]
    return "\n".join(lines)


if __name__ == "__main__":
    source = Path(sys.argv[1])
    destination = Path(sys.argv[2]) if len(sys.argv) > 2 else source.with_suffix(".md")
    destination.write_text(render(json.loads(source.read_text())))
    print(destination)
