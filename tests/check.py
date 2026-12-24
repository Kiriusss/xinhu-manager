#!/usr/bin/env python3
"""Offline DSH output-budget regression. No user messages or live keys are passed to Node."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
ASAR = Path("/Applications/DeepSeek Harness.app/Contents/Resources/app.asar")
CLI = Path("/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules")
ADAPTER = Path("@deepseek-ai/dsh-llm-pi-ai/lib/index.js")
NODE = Path("/opt/homebrew/bin/node")
MODELS = {"qat": "qwen4-35b-a3b", "oq4e": "qwen4-35b-a3b", "muse": "muse-glimmer-1.5-30b"}
LOCAL_ID = re.compile(r"""- id: (["']?)(qwen4-35b-a3b|muse-glimmer-1\.5-30b)\1""")
PROFILES = ("desktop", "web", "headless")

# Keep only non-sensitive YAML lines for local. In particular do not forward the
# original URL, apiKeyEnv, any credential field, headers, or any other provider.
ALLOWED = re.compile(
    r"""(?:models|input|reasoningEfforts|compat):|"""
    r"""- (?:text|image)|"""
    r"""(?:contextWindow|defaultMaxTokens|maxTokens|streamIdleTimeoutMs): [0-9]+|"""
    r"""(?:api: openai-completions|supportsReasoningEffort: (?:true|false)|"""
    r"""thinkingFormat: openai|maxTokensField: max_(?:completion_)?tokens)|"""
    r"""(?:reasoning|["']?(?:off|low|high|xhigh)["']?): ["']?(?:off|low|high|xhigh)["']?"""
)

def safe_profile(profile):
    path = Path.home() / ".dsh/profiles" / profile / "cordis.patch.yml"
    indent = None
    rows = []
    with path.open(encoding="utf-8") as source:
        for line in source:
            text = line.strip()
            if not text or text.startswith("#"):
                continue
            spaces = len(line) - len(line.lstrip())
            if indent is None:
                if text == "local:":
                    indent = spaces
                    rows.append("local:")
                continue
            if spaces <= indent:
                break
            if text.startswith("- id:"):
                if not LOCAL_ID.fullmatch(text):
                    raise ValueError("local profile contains an unexpected model")
                rows.append(line[indent:].rstrip())
            elif ALLOWED.fullmatch(text):
                rows.append(line[indent:].rstrip())
    if not rows:
        raise ValueError(f"No local provider in {profile}")
    return "\n".join(rows) + "\n"

def files(tree, parent=Path()):
    for name, node in tree["files"].items():
        if not name or name in (".", "..") or "/" in name:
            raise ValueError("Unexpected ASAR path")
        path = parent / name
        if "files" in node:
            yield from files(node, path)
        elif "offset" in node and path.suffix in (".js", ".mjs", ".cjs", ".json"):
            yield path, int(node["offset"]), int(node["size"])

def desktop_modules(target):
    with ASAR.open("rb") as source:
        _, header, _, size = struct.unpack("<IIII", source.read(16))
        meta = json.loads(source.read(size))
        tree = meta["files"]["dsh"]["files"]["node_modules"]
        for relative, offset, length in files(tree):
            output = target / relative
            output.parent.mkdir(parents=True, exist_ok=True)
            source.seek(8 + header + offset)
            output.write_bytes(source.read(length))

def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--context", choices=("128K", "256K", "384K", "512K"), default="128K",
                        help="window to compare against 32K")
    parser.add_argument("--expect-upgraded", action="store_true",
                        help="also require every profile on disk to match the chosen window")
    parser.add_argument("--profile", choices=tuple(MODELS),
                        help="require the matching model ID, or detect it from the local provider")
    args = parser.parse_args()
    profiles = {p: safe_profile(p) for p in PROFILES}
    ids = {match[2] for text in profiles.values() for line in text.splitlines()
           if (match := LOCAL_ID.fullmatch(line.strip()))}
    if len(ids) != 1 or (args.profile and MODELS[args.profile] not in ids):
        raise ValueError("local DSH profiles have inconsistent or unexpected model IDs")
    model = ids.pop()
    with tempfile.TemporaryDirectory(prefix=".scratch-", dir=ROOT) as workspace:
        scratch = Path(workspace)
        home = scratch / "home"
        home.mkdir()
        env = {"HOME": str(home), "TMPDIR": str(home), "PATH": "/usr/bin:/bin",
               "NODE_NO_WARNINGS": "1"}
        for channel in ("desktop", "cli"):
            job = scratch / channel
            job.mkdir()
            modules = job / "node_modules"
            if channel == "desktop":
                desktop_modules(modules)
            else:
                modules.symlink_to(CLI, target_is_directory=True)
            source = (modules / ADAPTER).read_text()
            if "function resolveProfiles(" not in source:
                raise ValueError("Installed adapter changed, review the test entry point")
            # Test-only ESM copy. No modifications to the installed packages.
            (job / "adapter.mjs").write_text(source + "\nexport { resolveProfiles };\n")
            shutil.copyfile(ROOT / "probe.mjs", job / "probe.mjs")
            command = [str(NODE), "--permission", f"--allow-fs-read={job}",
                       f"--allow-fs-read={CLI}", "probe.mjs", channel, args.context, model]
            if args.expect_upgraded:
                command.append("--expect-upgraded")
            subprocess.run(command, cwd=job, env=env, text=True, input=json.dumps(profiles),
                           check=True, timeout=45)

if __name__ == "__main__":
    os.umask(0o077)
    run()
