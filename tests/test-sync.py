#!/usr/bin/env python3
"""Isolated Python 3.9 regression tests. Never points execute() at the user's HOME."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import sys
import tempfile
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent
SCRIPT = ROOT.parent / "scripts/qwen4-client-context.py"
sync = runpy.run_path(str(SCRIPT))
MODEL, BASE, CTX, OUT = (sync[x] for x in ["MODEL","BASE","CONTEXT","OUTPUT"])
MUSE = "muse-glimmer-1.5-30b"
SECRET = "synthetic-private-marker"
NAME = "本机 Qwen4 35B-A3B DFlash2"
CONFIG = {"env": {"ANTHROPIC_MODEL":MODEL,"ANTHROPIC_BASE_URL":BASE,CTX:"32768","EXAMPLE":SECRET}}
CONFIG["env"]["CLAUDE_CODE_SUBAGENT_MODEL"] = MODEL
for role in ("OPUS","SONNET","HAIKU","FABLE"):
    field = "ANTHROPIC_DEFAULT_"+role+"_MODEL"
    CONFIG["env"][field] = MODEL
    CONFIG["env"][field+"_NAME"] = "Qwen4 35B-A3B"
NOTE = "本机 32K 上下文，其他标识 35B 和 8G"
FOREIGN = "leave this unchanged"
OTHER = {"env":{"ANTHROPIC_MODEL":MODEL,"ANTHROPIC_BASE_URL":"http://example.invalid:8000",CTX:"8192"}}

def put(path, text):
    path.parent.mkdir(parents=True,exist_ok=True)
    path.write_text(text)
    path.chmod(0o600)

def asjson(obj):
    return json.dumps(obj,ensure_ascii=False,indent=2)+"\n"

def fixture(home):
    assert home.parent.resolve() == ROOT
    paths=[]
    for profile in sync["PROFILES"]:
        indent = " "*(10 if profile=="desktop" else 8)
        path = home / ".dsh/profiles" / profile / "cordis.patch.yml"
        lines = [
            "- id: llm-pi-ai","  config:","    providers:","      local:",
            "        api: openai-completions","        baseURL: "+BASE+"/v1",
            "        apiKeyEnv: "+SECRET,'        reasoning: "off"',
            "        compat:", "          thinkingFormat: openai","          supportsReasoningEffort: true",
            "        models:",indent+"- id: "+MODEL,indent+"  contextWindow: 32768",
            indent+'  name: "Qwen4 35B-A3B (local DFlash2)" # keep this',
            indent+"  input:",indent+"  - text",indent+"  - image",
            indent+'  reasoningEfforts:',indent+'    "off": "off"',indent+"    high: high",
            "      remote:","        contextWindow: 32768 # "+FOREIGN,
            "- id: sample","  config:","    dummy: "+SECRET]
        if profile!="headless":
            provider = "local" if profile=="web" else "deepseek-account"
            lines[:0] = ["- id: agent-default-model","  config:","    provider: "+provider,
                         '    model: "'+MODEL+'" # keep this selection']
        put(path,"\n".join(lines)+"\n")
        paths.append(path)
    tmpl = home/"scripts/cc-switch-providers/qwen4-35b-splash.json"
    active = home/".claude/settings.json"
    put(tmpl,asjson({"app_type":"claude","name":NAME,"notes":NOTE,"settings_config":CONFIG,"other":SECRET}))
    put(active,asjson({"env":dict(CONFIG["env"],CLAUDE_CODE_MAX_OUTPUT_TOKENS="8192"),"untouched":42}))
    dbpath = home/".cc-switch/cc-switch.db"
    dbpath.parent.mkdir()
    dsh = {"name":"local","api":"openai-completions","baseURL":BASE+"/v1","options":{"baseURL":BASE+"/v1","secret":SECRET},
           "models":{MODEL:{"id":MODEL,"name":"Qwen4 35B-A3B (local DFlash2)",
                            "contextWindow":32768,"limit":{"context":32768},"input":["text","image"]}}}
    with contextlib.closing(sqlite3.connect(dbpath)) as db:
        db.execute("CREATE TABLE providers(id TEXT,app_type TEXT,name TEXT,settings_config TEXT,notes TEXT,is_current INTEGER,meta TEXT)")
        db.executemany("INSERT INTO providers VALUES (?,?,?,?,?,?,?)",[
            ("one","claude",NAME,json.dumps(CONFIG),NOTE,1,SECRET),
            ("two","dsh","local",json.dumps(dsh),None,0,SECRET),
            ("three","claude","remote",json.dumps(OTHER),NOTE,0,SECRET),
            ("four","dsh","remote",json.dumps(dsh),NOTE,1,SECRET)])
        db.execute("CREATE TABLE settings(key TEXT,value TEXT)")
        db.execute("INSERT INTO settings VALUES ('common_config_claude','8192')")
        db.commit()
    return paths,tmpl,active,dbpath

def invoke(home,level,check=False,profile=None):
    args = [sys.executable,"-B",str(SCRIPT),level]
    if check: args.append("--check")
    if profile: args.extend(["--profile",profile])
    result = subprocess.run(args,env={"PATH":"/usr/bin:/bin","HOME":str(home)},text=True,capture_output=True)
    assert SECRET not in result.stdout+result.stderr
    assert result.returncode==0,result.stdout+result.stderr
    return result.stdout

def dbr(path):
    with contextlib.closing(sqlite3.connect(path)) as db:
        assert db.execute("select * from settings").fetchall() == [("common_config_claude","8192")]
        return db.execute("select * from providers order by rowid").fetchall()

def state(home):
    return {p:(p.read_bytes(),p.stat().st_mtime_ns,p.stat().st_ino) for p in home.rglob("*") if p.is_file()}

def check_failure(home,exc):
    try:sync["execute"](home,"128K",False,"muse")
    except exc:pass
    else:raise AssertionError("Expected a rejected update")

def adapters(home,level,profile):
    result = subprocess.run([sys.executable,"-B",str(ROOT/"check.py"),"--context",level,
                             "--profile",profile,"--expect-upgraded"],
                            env={"HOME":str(home),"PATH":"/usr/bin:/bin"},text=True,capture_output=True)
    assert result.returncode==0,result.stderr
    assert result.stdout.count("fetch attempts 0")==2
    print("offline adapters",profile,level,"wire cap",int(level[:-1])*1024-25000-4096)

def exercise_switch():
    with tempfile.TemporaryDirectory(dir=ROOT,prefix=".fake-home-") as tmp:
        home=Path(tmp)
        yams,tmpl,active,dbpath=fixture(home)
        stock="Qwen4-35B-A3B Uncensored oQ4e · Splash + Inco DFlash2 · 本地 Anthropic /v1/messages · 256K"
        template=json.loads(tmpl.read_text())
        template["notes"]=stock
        put(tmpl,asjson(template))
        with contextlib.closing(sqlite3.connect(dbpath)) as db:
            db.execute("UPDATE providers SET notes=? WHERE id='one'",(stock,))
            db.commit()
        settings=json.loads(active.read_text())
        settings["env"]["ANTHROPIC_DEFAULT_HAIKU_MODEL"]="another-model"
        settings["env"]["ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME"]="private display"
        put(active,asjson(settings))
        invoke(home,"256K",profile="qat")
        baseline={p:p.read_bytes() for p in yams+[tmpl,active]}
        oldrows=dbr(dbpath)
        before=state(home)
        invoke(home,"128K",check=True,profile="muse")
        assert state(home)==before
        for back in ("qat","oq4e",None):
            assert MUSE in invoke(home,"128K",profile="muse")
            rows=dbr(dbpath)
            assert rows[2:]==oldrows[2:]
            assert [r[5:] for r in rows]==[r[5:] for r in oldrows]
            current=json.loads(tmpl.read_text())
            assert rows[0][2]==current["name"]=="本机 Muse Glimmer 1.5 30B DFlash2"
            assert "Muse Glimmer" in current["notes"]==rows[0][4] and "128K" in current["notes"]
            for cfg in (current["settings_config"],json.loads(rows[0][3]),json.loads(active.read_text())):
                env=cfg["env"]
                assert env["ANTHROPIC_MODEL"]==env["CLAUDE_CODE_SUBAGENT_MODEL"]==MUSE
                assert env[CTX]=="131072" and env[OUT]=="128000"
                for role in ("OPUS","SONNET","HAIKU","FABLE"):
                    field="ANTHROPIC_DEFAULT_"+role+"_MODEL"
                    if "untouched" in cfg and role=="HAIKU":
                        assert env[field]=="another-model" and env[field+"_NAME"]=="private display"
                    else:
                        assert env[field]==MUSE and env[field+"_NAME"]=="Muse Glimmer 1.5 30B"
            models=json.loads(rows[1][3])["models"]
            assert list(models)==[MUSE] and models[MUSE]["id"]==MUSE
            assert models[MUSE]["input"]==["text","image"] and models[MUSE]["limit"]["context"]==131072
            for path in yams:
                text=path.read_text()
                assert "- id: "+MUSE in text and "contextWindow: 131072" in text
                assert 'name: "Muse Glimmer 1.5 30B (local DFlash2)" # keep this' in text
                assert "32768 # "+FOREIGN in text
            assert 'model: "'+MODEL+'" # keep this selection' in yams[0].read_text()
            assert 'model: "'+MUSE+'" # keep this selection' in yams[1].read_text()
            if back=="qat" and "--adapters" in sys.argv:
                adapters(home,"128K","muse")
            before=state(home)
            assert "无需更改" in invoke(home,"128K",profile="muse")
            assert before==state(home)
            invoke(home,"256K",profile=back)
            assert dbr(dbpath)==oldrows and all(p.read_bytes()==data for p,data in baseline.items())
        for p in (home/".local/share/xinhu-manager/context-backups").glob("*.json"):
            assert not any(s in p.read_text() for s in (SECRET,NOTE,"another-model","private display"))
        print("PASS Qwen ↔ Muse, independent IDs, selected local only, exact restore and idempotence")
        put(active,asjson(OTHER))
        before=active.stat().st_ino
        invoke(home,"128K",profile="muse")
        assert active.stat().st_ino==before and active.read_text()==asjson(OTHER)
        print("PASS Muse skips unrelated active Claude client")
        with contextlib.closing(sqlite3.connect(dbpath)) as db:
            db.execute("UPDATE providers SET name=? WHERE id='three'",(NAME,))
            db.commit()
        before=state(home)
        try:sync["execute"](home,"128K",False,"qat")
        except sync["SyncError"]:pass
        else:raise AssertionError("expected a name collision")
        assert before==state(home)
        print("PASS duplicate Claude display name rejected before writes")

def main():
    exercise_switch()
    with tempfile.TemporaryDirectory(dir=ROOT,prefix=".fake-home-") as tmp:
        home = Path(tmp)
        yams,tmpl,active,dbpath = fixture(home)
        original_rows = dbr(dbpath)
        old = state(home)
        invoke(home,"128K",True)
        assert state(home)==old
        for level in sync["WINDOWS"]:
            cap = int(level[:-1])*1024
            invoke(home,level)
            rows = dbr(dbpath)
            assert rows[2:] == original_rows[2:]
            assert [r[5:] for r in rows] == [r[5:] for r in original_rows]
            assert rows[0][4]==NOTE.replace("32K",level)
            obj=json.loads(rows[1][3]);model=obj["models"][MODEL]
            assert obj["defaultMaxTokens"] == model["contextWindow"] == model["limit"]["context"] == cap
            assert "maxTokens" not in model and obj["options"]["secret"]==SECRET
            template=json.loads(tmpl.read_text())
            assert template["notes"]==NOTE.replace("32K",level)
            for cfg in (json.loads(active.read_text()),json.loads(rows[0][3]),template["settings_config"]):
                assert cfg["env"][CTX]==str(cap) and cfg["env"][OUT]=="128000" and cfg["env"]["EXAMPLE"]==SECRET
            for path in yams:
                text = path.read_text()
                assert text.count("defaultMaxTokens: "+str(cap))==1 and text.count("contextWindow: "+str(cap))==1
                assert "maxTokens:" not in text and "32768 # "+FOREIGN in text and SECRET in text
            for path in (home/".local/share/xinhu-manager/context-backups").glob("*.json"):
                assert SECRET not in path.read_text() and NOTE not in path.read_text() and path.stat().st_mode&0o777==0o600
            baseline = state(home)
            assert "无需更改" in invoke(home,level)
            assert baseline == state(home)
            if "--adapters" in sys.argv:
                adapters(home,level,"qat")
            print("PASS",level,"database, 3 profiles, Claude template/active, notes, backup privacy, no-op")
        put(active,asjson(OTHER))
        before=active.stat().st_ino
        invoke(home,"256K")
        assert active.stat().st_ino==before and active.read_text()==asjson(OTHER)
        print("PASS non-local active untouched")
    with tempfile.TemporaryDirectory(dir=ROOT,prefix=".fake-home-") as tmp:
        home = Path(tmp)
        yams,tmpl,active,dbpath = fixture(home)
        paths=yams+[tmpl,active]
        old={p:p.read_bytes() for p in paths}
        before=dbr(dbpath)
        real=os.replace
        def bad_replace(src,dst):
            if dst==tmpl:raise OSError("synthetic filesystem fault")
            real(src,dst)
        with patch.object(os,"replace",bad_replace):
            check_failure(home,OSError)
        assert dbr(dbpath)==before and all(p.read_bytes()==old[p] for p in paths)
        print("PASS rollback after injected file replacement error")
        def race(src,dst):
            real(src,dst)
            if dst==yams[0] and b"131072" in dst.read_bytes():
                yams[2].write_bytes(old[yams[2]]+b"# external writer\n")
        with patch.object(os,"replace",race):
            check_failure(home,sync["SyncError"])
        assert dbr(dbpath)==before and all(p.read_bytes()==old[p] for p in paths if p!=yams[2])
        assert yams[2].read_bytes().endswith(b"# external writer\n")
        print("PASS concurrent edit preserved and earlier edits rolled back")
        yams[1].write_text(yams[1].read_text().replace(BASE,"http://example.invalid:8000"))
        baseline=state(home)
        check_failure(home,sync["SyncError"])
        assert baseline==state(home)
        print("PASS unexpected endpoint rejected without edits")

if __name__=="__main__":main()
