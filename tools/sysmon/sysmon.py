#!/usr/bin/env python3
"""이 Mac 의 CPU·메모리·디스크 사용량을 브라우저로 보여 주는 작은 대시보드.

    python3 tools/sysmon/sysmon.py [--port 8811]     →  http://127.0.0.1:8811

표준 라이브러리만 쓴다. 127.0.0.1 에만 열리고, 읽기만 한다(프로세스를 끝내지 않는다).
측정은 `ps`·`vm_stat`·`sysctl` 로 한다 — `top` 은 그 자체가 무거워서 쓰지 않는다.
"""
import argparse
import json
import os
import re
import shutil
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# 끝내라고 권하면 안 되는 것들(시스템 구성 요소). 많이 쓰면 "재시작·설정으로 해결"이라고만 알린다.
SYSTEM = {
    "kernel_task", "WindowServer", "launchd", "airportd", "com.apple.airportd", "sysmond",
    "mds", "mds_stores", "mdworker", "mediaanalysisd", "photoanalysisd", "loginwindow",
    "Finder", "Dock", "ControlCenter", "bluetoothd", "coreaudiod", "syspolicyd", "diagnosticd",
}
CPU_HOT = 80.0      # 한 프로세스가 코어 하나의 80% 이상
MEM_BIG_MB = 1500   # 한 프로세스가 1.5 GB 이상


def run(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def sysctl(name, default=0):
    try:
        return int(run("sysctl", "-n", name).strip())
    except ValueError:
        return default


def processes():
    rows = []
    for line in run("ps", "-Aceo", "pid=,pcpu=,rss=,comm=").splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4:
            try:
                rows.append({"pid": int(parts[0]), "cpu": float(parts[1]),
                             "mem_mb": int(parts[2]) / 1024, "name": parts[3].strip()})
            except ValueError:
                continue
    return rows


def memory(total):
    stat = run("vm_stat")
    page = int((re.search(r"page size of (\d+)", stat) or [0, 16384])[1])
    pages = {k.strip(): int(v) for k, v in re.findall(r"^(.+?):\s+(\d+)\.", stat, re.M)}
    # 활성 + 고정 + 압축 = 실제로 비울 수 없는 양. 비활성·캐시는 필요하면 내준다.
    used = (pages.get("Pages active", 0) + pages.get("Pages wired down", 0)
            + pages.get("Pages occupied by compressor", 0)) * page
    swap = re.search(r"used = ([\d.]+)M", run("sysctl", "-n", "vm.swapusage"))
    return {"used_gb": used / 2**30, "total_gb": total / 2**30,
            "pct": 100 * used / total if total else 0,
            "swap_mb": float(swap[1]) if swap else 0.0}


def level(value, warn, bad):
    return "bad" if value >= bad else "warn" if value >= warn else "ok"


def snapshot():
    cores = sysctl("hw.ncpu", os.cpu_count() or 1)
    procs = processes()
    cpu_pct = min(100.0, sum(p["cpu"] for p in procs) / cores)
    mem = memory(sysctl("hw.memsize"))
    load = os.getloadavg()
    disk = shutil.disk_usage("/System/Volumes/Data")
    disk_free_gb = disk.free / 2**30

    advice = []
    for p in sorted(procs, key=lambda p: -p["cpu"]):
        if p["cpu"] >= CPU_HOT:
            if p["name"] in SYSTEM:
                advice.append(f"{p['name']} 가 CPU {p['cpu']:.0f}% 를 쓰고 있어요 — 시스템 구성 요소라 끝내지 말고, "
                              "관련 기능(Wi-Fi·Spotlight 등)을 껐다 켜거나 재시동해 보세요.")
            else:
                advice.append(f"{p['name']} (PID {p['pid']}) 가 CPU {p['cpu']:.0f}% 를 쓰고 있어요 — 쓰지 않는다면 종료를 권해요.")
    if mem["pct"] >= 75 or mem["swap_mb"] >= 1024:
        for p in sorted(procs, key=lambda p: -p["mem_mb"])[:4]:
            if p["mem_mb"] >= MEM_BIG_MB and p["name"] not in SYSTEM:
                advice.append(f"{p['name']} (PID {p['pid']}) 가 메모리 {p['mem_mb'] / 1024:.1f} GB 를 쓰고 있어요 — 종료를 권해요.")
    if disk_free_gb < 15:
        advice.append(f"시동 디스크 여유가 {disk_free_gb:.0f} GB 뿐이에요 — 빌드 산출물·캐시를 정리하세요.")

    levels = {
        "cpu": level(cpu_pct, 60, 85),
        "load": level(load[0] / cores, 0.8, 1.2),
        "mem": "bad" if mem["swap_mb"] >= 2048 else level(mem["pct"], 75, 90),
        "disk": "bad" if disk_free_gb < 8 else "warn" if disk_free_gb < 15 else "ok",
    }
    order = ["ok", "warn", "bad"]
    return {
        "cores": cores, "cpu_pct": cpu_pct, "load": load, "mem": mem,
        "disk_free_gb": disk_free_gb, "disk_total_gb": disk.total / 2**30,
        "levels": levels, "overall": max(levels.values(), key=order.index), "advice": advice,
        "top_cpu": sorted(procs, key=lambda p: -p["cpu"])[:8],
        "top_mem": sorted(procs, key=lambda p: -p["mem_mb"])[:8],
    }


PAGE = r"""<!doctype html><html lang="ko"><meta charset="utf-8"><title>Mac 사용량</title>
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
:root{--bg:#f7f7f5;--card:#fff;--ink:#1d1d1f;--sub:#6b6b70;--line:#e4e4e0;--track:#ecece8;--bar:#3b6fd4;
--ok:#1f8a4c;--warn:#b26a00;--bad:#c0362c}
@media(prefers-color-scheme:dark){:root{--bg:#161618;--card:#202023;--ink:#f2f2f3;--sub:#a0a0a6;--line:#303035;
--track:#2c2c31;--bar:#6f9bf0;--ok:#4cc27d;--warn:#e0a03c;--bad:#f0746a}}
*{box-sizing:border-box}body{margin:0;padding:20px;background:var(--bg);color:var(--ink);
font:14px/1.45 -apple-system,BlinkMacSystemFont,"Apple SD Gothic Neo",sans-serif}
h1{font-size:17px;margin:0}h2{font-size:13px;margin:0 0 8px;color:var(--sub);font-weight:600}
header{display:flex;align-items:baseline;gap:12px;margin-bottom:14px;flex-wrap:wrap}
#when{color:var(--sub);font-size:12px}
.grid{display:grid;gap:12px;grid-template-columns:repeat(auto-fit,minmax(200px,1fr))}
.two{display:grid;gap:12px;grid-template-columns:repeat(auto-fit,minmax(320px,1fr));margin-top:12px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:14px}
.big{font-size:26px;font-weight:650;font-variant-numeric:tabular-nums}.note{color:var(--sub);font-size:12px}
.meter{height:8px;border-radius:4px;background:var(--track);margin:8px 0 6px;overflow:hidden}
.meter i{display:block;height:100%;border-radius:4px;background:var(--bar)}
.st{font-size:12px;font-weight:600}.ok{color:var(--ok)}.warn{color:var(--warn)}.bad{color:var(--bad)}
table{width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}
td,th{padding:4px 6px;text-align:left;border-top:1px solid var(--line);font-size:13px}
th{color:var(--sub);font-weight:600;border-top:0}td.n,th.n{text-align:right;white-space:nowrap}
td.b{width:38%}td.b div{height:6px;border-radius:3px;background:var(--bar);min-width:2px}
tr:hover td{background:var(--track)}ul{margin:0;padding-left:18px}li{margin:4px 0}
</style>
<header><h1>Mac 사용량</h1><span id="overall" class="st"></span><span id="when"></span></header>
<div class="grid" id="tiles"></div>
<div class="card" style="margin-top:12px"><h2>권장</h2><div id="advice"></div></div>
<div class="two"><div class="card"><h2>CPU 많이 쓰는 프로그램 (코어 하나 = 100%)</h2><table id="cpu"></table></div>
<div class="card"><h2>메모리 많이 쓰는 프로그램</h2><table id="mem"></table></div></div>
<script>
const LABEL={ok:"✓ 안정",warn:"▲ 주의",bad:"● 과부하"};
const esc=s=>String(s).replace(/[&<>"]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;"}[c]));
const tile=(title,big,pct,lv,note)=>`<div class="card"><h2>${title}</h2><div class="big">${big}</div>
<div class="meter"><i style="width:${Math.max(0,Math.min(100,pct))}%"></i></div>
<span class="st ${lv}">${LABEL[lv]}</span> <span class="note">${note}</span></div>`;
const rows=(list,key,fmt,max)=>`<tr><th>프로그램</th><th class="n">PID</th><th class="n">${key=="cpu"?"CPU":"메모리"}</th><th></th></tr>`+
list.map(p=>`<tr title="${esc(p.name)} · PID ${p.pid}"><td>${esc(p.name)}</td><td class="n">${p.pid}</td><td class="n">${fmt(p[key])}</td>
<td class="b"><div style="width:${Math.min(100,100*p[key]/max)}%"></div></td></tr>`).join("");
async function tick(){
  let d;try{d=await (await fetch("/api")).json()}catch(e){document.getElementById("when").textContent="측정 서버에 닿지 않아요";return}
  const m=d.mem,per=d.load[0]/d.cores;
  document.getElementById("overall").className="st "+d.overall;
  document.getElementById("overall").textContent=LABEL[d.overall];
  document.getElementById("when").textContent=new Date().toLocaleTimeString()+" · 5초마다 갱신";
  document.getElementById("tiles").innerHTML=
    tile("CPU 사용",d.cpu_pct.toFixed(0)+"%",d.cpu_pct,d.levels.cpu,`코어 ${d.cores}개 전체 기준`)+
    tile("부하 (1분 평균)",d.load[0].toFixed(1),100*per/1.5,d.levels.load,`코어 수 ${d.cores} 를 넘으면 밀려요`)+
    tile("메모리",m.used_gb.toFixed(1)+" GB",m.pct,d.levels.mem,`전체 ${m.total_gb.toFixed(0)} GB · 스왑 ${m.swap_mb.toFixed(0)} MB`)+
    tile("시동 디스크 여유",d.disk_free_gb.toFixed(0)+" GB",100-100*d.disk_free_gb/d.disk_total_gb,d.levels.disk,`전체 ${d.disk_total_gb.toFixed(0)} GB 중 사용량`);
  document.getElementById("advice").innerHTML=d.advice.length?"<ul>"+d.advice.map(a=>"<li>"+esc(a)+"</li>").join("")+"</ul>"
    :'<span class="note">지금은 종료를 권할 프로그램이 없어요.</span>';
  document.getElementById("cpu").innerHTML=rows(d.top_cpu,"cpu",v=>v.toFixed(0)+"%",Math.max(100,d.top_cpu[0]?.cpu||0));
  document.getElementById("mem").innerHTML=rows(d.top_mem,"mem_mb",v=>v>=1024?(v/1024).toFixed(1)+" GB":v.toFixed(0)+" MB",d.top_mem[0]?.mem_mb||1);
}
tick();setInterval(()=>{if(!document.hidden)tick()},5000);
</script></html>"""


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/api":
            body, kind = json.dumps(snapshot()).encode(), "application/json"
        elif self.path in ("/", "/index.html"):
            body, kind = PAGE.encode(), "text/html; charset=utf-8"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--port", type=int, default=8811)
    port = parser.parse_args().port
    print(f"http://127.0.0.1:{port}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
