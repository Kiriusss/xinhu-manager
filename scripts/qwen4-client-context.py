#!/usr/bin/env python3
"""Synchronize only the installed loopback Splash clients. Python 3.9+, standard library."""
import argparse
import contextlib
import datetime
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import sys
import tempfile
import uuid
from dataclasses import dataclass

MODEL = "qwen4-35b-a3b"
MUSE = "muse-glimmer-1.5-30b"
MODELS = {"qat": MODEL, "oq4e": MODEL, "muse": MUSE}
LABELS = {MODEL: "Qwen4 35B-A3B", MUSE: "Muse Glimmer 1.5 30B"}
DSH_NAMES = {k: v + " (local DFlash2)" for k, v in LABELS.items()}
PROVIDER_NAMES = {k: "本机 " + v + " DFlash2" for k, v in LABELS.items()}
MODEL_IDS = {k: k for k in LABELS}
CLAUDE_ROLES = ("OPUS", "SONNET", "HAIKU", "FABLE")
WINDOWS = ("128K", "256K", "384K", "512K")
BASE = "http://127.0.0.1:8000"
CONTEXT = "CLAUDE_CODE_MAX_CONTEXT_TOKENS"
OUTPUT = "CLAUDE_CODE_MAX_OUTPUT_TOKENS"
NOTE = re.compile(r"(?<![0-9A-Za-z])(?:32|64|128|256|384|512)[Kk](?![0-9A-Za-z])")
PROFILES = ("desktop", "web", "headless")


class SyncError(Exception):
    """Only static, non-sensitive diagnostics reach stdout or stderr."""


def require(condition, label):
    if not condition:
        raise SyncError(label)


def endpoint(url):
    return url in (BASE, BASE + "/", BASE + "/v1", BASE + "/v1/")


def old_number(value):
    # Only back up the former numeric settings. A null denotes an absent field.
    require(value is None or (type(value) in (int, str) and
            re.fullmatch("[0-9]{1,10}", str(value))), "目标字段并非数字")
    return value


def update(obj, field, target, prior, key):
    if obj.get(field) != target or type(obj.get(field)) is not type(target):
        prior[key] = old_number(obj.get(field))
        obj[field] = target


def switched(value, choices, target, prior, key):
    # Only translate exact, known values. Never copy arbitrary settings to a backup.
    if isinstance(value, str) and value in choices.values() and value != choices[target]:
        prior[key] = value
        return choices[target]
    return value


def notes(text, level, prior, target):
    if text is None:
        return None
    require(isinstance(text, str), "备注格式不受支持")
    new = NOTE.sub(level, text)
    if new != text:
        prior["notes.windows"] = NOTE.findall(text)
    # Preserve custom notes. Only the installed template's stock wording is reversible.
    stock = {
        MODEL: "Qwen4-35B-A3B Uncensored oQ4e · Splash + Inco DFlash2",
        MUSE: "Muse Glimmer 1.5 30B · Splash + DFlash2",
    }
    tail = " · 本地 Anthropic /v1/messages · " + level
    if new.endswith(tail):
        new = switched(new[:-len(tail)], stock, target, prior, "notes.model") + tail
    return new


def parse(raw):
    def unique(pairs):
        result = dict(pairs)
        require(len(result) == len(pairs), "JSON 出现重复字段")
        return result
    result = json.loads(raw, object_pairs_hook=unique)
    require(isinstance(result, dict), "配置格式不受支持")
    return result


def render(obj, before, pretty=False):
    if obj == parse(before):
        return before
    if pretty:
        text = json.dumps(obj, indent=2, ensure_ascii=False)
    else:
        spacing = (",", ":") if '": ' not in before else (", ", ": ")
        text = json.dumps(obj, ensure_ascii=False, separators=spacing)
    return text + ("\n" if before.endswith("\n") else "")


def claude(config, tokens, prior, target, optional=False):
    env = config.get("env")
    matches = (isinstance(env, dict) and endpoint(env.get("ANTHROPIC_BASE_URL"))
               and env.get("ANTHROPIC_MODEL") in MODEL_IDS)
    if not matches and optional:
        return False
    require(matches, "Claude 本机模型或地址不匹配")
    for key in ("ANTHROPIC_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL",
                *("ANTHROPIC_DEFAULT_" + role + "_MODEL" for role in CLAUDE_ROLES)):
        if key in env and env[key] in MODEL_IDS:
            env[key] = switched(env[key], MODEL_IDS, target, prior, key)
            if key + "_NAME" in env:
                env[key + "_NAME"] = switched(env[key + "_NAME"], LABELS, target,
                                               prior, key + "_NAME")
    update(env, CONTEXT, str(tokens), prior, CONTEXT)
    update(env, OUTPUT, "128000", prior, OUTPUT)
    return True


def dsh(config, tokens, prior, target):
    require(config.get("api") == "openai-completions" and endpoint(config.get("baseURL"))
            and config.get("name", "local") == "local", "CC Switch 的 local 地址或协议不匹配")
    options = config.get("options", {})
    require(isinstance(options, dict) and
            ("baseURL" not in options or endpoint(options["baseURL"])), "CC Switch 的 local 备用地址不匹配")
    models = config.get("models")
    require(isinstance(models, dict) and len(models) == 1, "CC Switch 的 local 模型数量不匹配")
    current, model = next(iter(models.items()))
    require(current in MODEL_IDS and isinstance(model, dict) and
            model.get("id") == current, "CC Switch 的 local 模型不匹配")
    model["id"] = switched(current, MODEL_IDS, target, prior, "model.id")
    if "name" in model:
        model["name"] = switched(model["name"], DSH_NAMES, target, prior, "model.name")
    config["models"] = {target: model}
    require(isinstance(model.get("limit", {}), dict), "CC Switch 的模型容量结构不匹配")
    update(config, "defaultMaxTokens", tokens, prior, "defaultMaxTokens")
    update(model, "contextWindow", tokens, prior, "model.contextWindow")
    update(model.setdefault("limit", {}), "context", tokens, prior, "model.limit.context")


# The installed YAML uses either indented lists or indentation-less sequences.
# Match just the llm-pi-ai > providers > local block, leaving all other bytes intact.
def yaml_patch(raw, tokens, prior, target):
    lines = raw.splitlines(keepends=True)
    def indent(i):
        return len(lines[i]) - len(lines[i].lstrip(" "))
    def clean(i):
        return re.split(r"\s+#", lines[i].strip(), 1)[0].strip()
    def meaningful(i):
        return bool(lines[i].strip()) and not lines[i].lstrip().startswith("#")
    def one(indices):
        found = list(indices)
        require(len(found) == 1, "DSH 中缺少目标字段或出现重复项")
        return found[0]
    def scalar(i):
        v = clean(i).split(":", 1)[1].strip()
        return v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'" else v
    def block(parent):
        for i in range(parent + 1, len(lines)):
            if not meaningful(i):
                continue
            if indent(i) <= indent(parent):
                break
            yield i
    def child(parent, name):
        return one(i for i in block(parent) if indent(i) == indent(parent) + 2
                   and clean(i) == name + ":")
    def rename(i, choices, key):
        old = scalar(i)
        new = switched(old, choices, target, prior, key)
        if old != new:
            prefix, value = lines[i].split(":", 1)
            lines[i] = prefix + ":" + value.replace(old, new, 1)
    def plugins(name):
        return [i for i in range(len(lines)) if meaningful(i)
                and clean(i).startswith("- id:") and scalar(i) == name]
    plugin = one(plugins("llm-pi-ai"))
    local = child(child(child(plugin, "config"), "providers"), "local")
    rows = list(block(local))
    depth = indent(local) + 2
    keys = [i for i in rows if indent(i) == depth and not clean(i).startswith("-")]
    def field(name):
        return one(i for i in keys if clean(i).startswith(name + ":"))
    require(endpoint(scalar(field("baseURL"))) and scalar(field("api")) == "openai-completions",
            "DSH 的 local 端点或协议不匹配")
    models = field("models")
    require(clean(models) == "models:", "DSH 模型列表需要块式格式")
    end = min([i for i in keys if i > models] + [rows[-1] + 1])
    entries = [i for i in rows if models < i < end and indent(i) in (depth, depth + 2)
               and clean(i).startswith("- ")]
    first = one(i for i in entries if indent(i) == indent(entries[0]))
    require(clean(first).startswith("- id:") and scalar(first) in MODEL_IDS, "DSH 的 local 模型不匹配")
    rename(first, MODEL_IDS, "model.id")
    names = [i for i in rows if first < i < end and indent(i) == indent(first) + 2
             and clean(i).startswith("name:")]
    if names:
        rename(one(names), DSH_NAMES, "model.name")
    # A selected local model follows this switch. Other default providers and
    # session-specific overrides do not belong to this local server.
    defaults = plugins("agent-default-model")
    if defaults:
        config = child(one(defaults), "config")
        items = [i for i in block(config) if indent(i) == indent(config) + 2]
        providers = [i for i in items if clean(i).startswith("provider:")]
        if providers and scalar(one(providers)) == "local":
            rename(one(i for i in items if clean(i).startswith("model:")), MODEL_IDS, "default.model")
    context = one(i for i in rows if first < i < end and indent(i) == indent(first) + 2
                  and clean(i).startswith("contextWindow:"))
    def number(i, key):
        match = re.fullmatch(r"([ ]*[A-Za-z]+:[ ]*)([0-9]+)([ \t]*(?:#[^\r\n]*)?)(\r?\n)?", lines[i])
        require(match is not None, "DSH 上下文字段格式不受支持")
        if int(match[2]) != tokens:
            prior[key] = int(match[2])
            lines[i] = match[1] + str(tokens) + match[3] + (match[4] or "")
    number(context, "model.contextWindow")
    defaults = [i for i in keys if clean(i).startswith("defaultMaxTokens:")]
    if defaults:
        number(one(defaults), "defaultMaxTokens")
    else:
        prior["defaultMaxTokens"] = None
        nl = "\r\n" if lines[models].endswith("\r\n") else "\n"
        lines.insert(models, " " * depth + "defaultMaxTokens: " + str(tokens) + nl)
    return "".join(lines)


def identity(st):
    return (st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def read_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        st = os.fstat(fd)
        require(stat.S_ISREG(st.st_mode), "配置路径并非常规文件")
        raw = f.read()
        require(identity(st) == identity(os.fstat(fd)) == identity(path.lstat()), "读取时配置发生变化")
    return raw, identity(st)


@dataclass
class FileEdit:
    label: str
    path: Path
    before: bytes
    stamp: tuple
    after: bytes
    installed: tuple = None

    def verify(self):
        pair = (self.after, self.installed) if self.installed else (self.before, self.stamp)
        require(read_file(self.path) == pair, self.label + " 已被其他进程修改")

    def replace(self, data):
        fd, tmp = tempfile.mkstemp(prefix=".qwen-context-", dir=self.path.parent)
        try:
            with os.fdopen(fd, "wb") as f:
                os.fchmod(fd, stat.S_IMODE(self.stamp[2]) & 0o777)
                f.write(data)
                f.flush()
                os.fsync(fd)
                written = os.fstat(fd)
            self.verify()
            os.replace(tmp, self.path)
            self.installed = identity(written)
            actual = self.path.lstat()
            require(identity(actual)[:5] == identity(written)[:5], self.label + " 替换后发生并发写入")
            self.installed = identity(actual)
        finally:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(tmp)


def plan_files(home, level, tokens, old, target):
    files = []
    def load(label, path, patch):
        before, stamp = read_file(path)
        prior = {}
        new = patch(before.decode("utf-8"), prior)
        edit = FileEdit(label, path, before, stamp, new.encode("utf-8"))
        if edit.before != edit.after:
            require(bool(prior), "计划出现非目标修改")
            old[label] = prior
        files.append(edit)
    for profile in PROFILES:
        path = home / ".dsh/profiles" / profile / "cordis.patch.yml"
        load("dsh." + profile, path, lambda raw, prior: yaml_patch(raw, tokens, prior, target))

    def template(raw, prior):
        nonlocal name
        source = parse(raw)
        name = source.get("name")
        require(source.get("app_type") == "claude" and isinstance(name, str) and name,
                "本机 Claude 模板身份不匹配")
        claude(source["settings_config"], tokens, prior, target)
        source["name"] = switched(name, PROVIDER_NAMES, target, prior, "provider.name")
        if "notes" in source:
            source["notes"] = notes(source["notes"], level, prior, target)
        return render(source, raw, pretty=True)

    name = None
    load("claude.template", home / "scripts/cc-switch-providers/qwen4-35b-splash.json", template)
    current = home / ".claude/settings.json"
    active = False
    def current_settings(raw, prior):
        nonlocal active
        settings = parse(raw)
        active = claude(settings, tokens, prior, target, optional=True)
        return render(settings, raw, pretty=True)
    if os.path.lexists(current):
        load("claude.active", current, current_settings)
    return files, name, active


def db_state(db, name):
    rows = db.execute("""SELECT app_type,id,name,settings_config,notes FROM providers
                          WHERE (app_type='dsh' AND name='local')
                             OR (app_type='claude' AND name=?) ORDER BY app_type""", (name,)).fetchall()
    require([r[0] for r in rows] == ["claude", "dsh"], "CC Switch 本机提供者缺失或重复")
    return rows


def db_plan(rows, tokens, level, old, target):
    result = []
    for kind, row_id, name, raw, note in rows:
        config, prior = parse(raw), {}
        (dsh if kind == "dsh" else claude)(config, tokens, prior, target)
        if kind == "claude":
            name = switched(name, PROVIDER_NAMES, target, prior, "provider.name")
        new_note = notes(note, level, prior, target)
        if prior:
            old["cc-switch." + kind] = prior
        result.append((kind, row_id, name, render(config, raw), new_note))
    return result


def backup(home, old):
    directory = home / ".local/share/xinhu-manager/context-backups"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = directory / (datetime.datetime.now().strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:8] + ".json")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as out:
        json.dump(old, out, indent=2)
        out.write("\n")
        out.flush()
        os.fsync(out.fileno())
    return path


def connect(path, mode):
    return sqlite3.connect(path.as_uri() + "?mode=" + mode, uri=True, timeout=5, isolation_level=None)


def execute(home, level, check, profile="qat"):
    tokens = int(level[:-1]) * 1024
    old = {}
    model_id = MODELS[profile]
    files, name, active = plan_files(home, level, tokens, old, model_id)
    path = home / ".cc-switch/cc-switch.db"
    require(stat.S_ISREG(path.lstat().st_mode), "CC Switch 数据库不是常规文件")
    with contextlib.closing(connect(path, "ro")) as reader:
        rows = db_state(reader, name)
        target = db_plan(rows, tokens, level, old, model_id)
        new_name = target[0][2]
        if new_name != name:
            require(not reader.execute("SELECT 1 FROM providers WHERE app_type='claude' AND name=?",
                                       (new_name,)).fetchone(), "CC Switch 已存在同名 Claude 提供者")
    pending = [item for item in files if item.before != item.after]
    summary = f"{model_id} · {level} ({tokens}) · Claude 活动配置{'为本机' if active else '已跳过'}"
    if not old or check:
        for item in files:
            item.verify()
        print(("预检通过" if check else "无需更改") + " · " + summary +
              (" · 待更新 " + ", ".join(old) if old else " · 所有目标已同步"))
        return

    with contextlib.closing(connect(path, "rw")) as db:
        db.execute("BEGIN IMMEDIATE")
        try:
            require(db_state(db, name) == rows, "CC Switch 配置已并发变化")
            for item in files:
                item.verify()
            saved = backup(home, old)
            for previous, desired in zip(rows, target):
                if previous == desired:
                    continue
                kind, row_id, provider_name, raw, note = desired
                count = db.execute("""UPDATE providers SET name=?,settings_config=?,notes=?
                                        WHERE app_type=? AND id=? AND settings_config=? AND notes IS ?""",
                                   (provider_name, raw, note, kind, row_id, previous[3], previous[4])).rowcount
                require(count == 1, "CC Switch 记录已变化")
            for item in pending:
                item.replace(item.after)
            for item in files:
                item.verify()
            require(db_state(db, new_name) == target, "CC Switch 更新复核失败")
            db.commit()
        except BaseException as exc:
            failed = []
            for item in reversed(pending):
                if item.installed is not None:
                    try:
                        item.replace(item.before)
                    except Exception:
                        failed.append(item.label)
            db.rollback()
            if failed:
                raise SyncError("并发变更或文件错误，保留外部修改，需复核 " + ", ".join(failed)) from exc
            raise
    print("已同步 · " + summary + " · 旧设置备份 " + saved.name)


def main():
    parser = argparse.ArgumentParser(description="按当前模型与服务窗口同步本机 Splash 客户端")
    parser.add_argument("level", choices=WINDOWS)
    parser.add_argument("--profile", choices=tuple(MODELS), default="qat", help="当前本机模型配置")
    parser.add_argument("--check", action="store_true", help="只读预检，不修改配置")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        execute(Path.home(), args.level, args.check, args.profile)
    except SyncError as exc:
        print("同步未完成 · " + str(exc), file=sys.stderr)
        return 1
    except (Exception, KeyboardInterrupt) as exc:
        print("同步未完成 · " + type(exc).__name__ + " · 检查配置格式、权限及并发修改", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
