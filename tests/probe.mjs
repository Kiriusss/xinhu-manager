// Executed by check.py under Node's read-only, network-denied permission model.
import assert from "node:assert/strict";
import fs from "node:fs";
import {createRequire} from "node:module";
const channel = process.argv[2];
const scenarioName = process.argv[3];
assert.ok(["128K","256K","384K","512K"].includes(scenarioName));
const target = Number.parseInt(scenarioName,10)*1024;
assert.equal(process.permission.has("net"), false);
assert.equal(process.permission.has("child"), false);
let fetchAttempts = 0;
globalThis.fetch = async () => { fetchAttempts++; throw Error("Offline test forbids fetch"); };
const {resolveProfiles} = await import("./adapter.mjs");
const {estimateContextTokens} = await import("./node_modules/@earendil-works/pi-ai/dist/utils/estimate.js");
const yaml = createRequire(import.meta.url)("/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules/yaml");
const {version} = JSON.parse(fs.readFileSync("./node_modules/@deepseek-ai/dsh-llm-pi-ai/package.json"));
const raw = JSON.parse(fs.readFileSync(0, "utf8"));
const id = process.argv[4];
assert.ok(["qwen4-35b-a3b","muse-glimmer-1.5-30b"].includes(id));
const context = {
    messages: [
        {role:"user", content:"z".repeat(87490), timestamp:1},
        {role:"assistant", content:[{type:"text",text:"ok"}], timestamp:2,
         api:"openai-completions", provider:"local", model:id, stopReason:"stop",
         usage:{input:24998, output:1, cacheRead:0, cacheWrite:0, totalTokens:24999,
                cost:{input:0,output:0,cacheRead:0,cacheWrite:0,total:0}}},
        {role:"user", content:"x", timestamp:3}
    ]
};
const estimate = estimateContextTokens(context).tokens;
assert.equal(estimate, 25000);
console.log(channel, version, "estimated input", estimate, "network denied");
console.log("profile   scenario   context   modelCap   reserved   field                    wireCap");
async function test(profile, scenario, local) {
    const route = resolveProfiles({local}).get("local");
    const model = route.piProvider.getModels().find(x => x.id === id);
    assert.equal(model.contextWindow,local.models[0].contextWindow);
    const reserved = route.configuredMaxTokens.get(id);
    const marker = "DSH_TEST_STOP_BEFORE_NETWORK";
    let payload = null;
    const stream = route.piProvider.streamSimple(model,context,{
        apiKey: "offline-synthetic-only", maxRetries:0,
        ...(reserved === undefined ? {} : {maxTokens:reserved}),
        onPayload(params) {
            assert.equal(payload,null);
            assert.equal(params.model,id);
            const keys = ["max_tokens","max_completion_tokens"].filter(k => Number.isInteger(params[k]));
            assert.equal(keys.length,1);
            payload = {field:keys[0],limit:params[keys[0]]};
            throw Error(marker);
        }
    });
    const result = await stream.result();
    assert.equal(result.stopReason,"error");
    assert.ok(result.errorMessage?.includes(marker),result.errorMessage);
    assert.ok(payload,"Missing onPayload hook");
    assert.equal(fetchAttempts,0);
    const expected = Math.min(model.maxTokens, Math.max(1, model.contextWindow - estimate - 4096));
    assert.equal(payload.limit,expected);
    console.log(profile.padEnd(10)+scenario.padEnd(11)+String(model.contextWindow).padEnd(10)+
        String(model.maxTokens).padEnd(11)+String(reserved ?? "-").padEnd(11)+
        payload.field.padEnd(25)+payload.limit);
    if (scenario === "32K") assert.equal(payload.limit,3672);
    if (scenario === scenarioName || (scenario === "installed" && process.argv.includes("--expect-upgraded"))) {
        assert.equal(local.defaultMaxTokens,target);
        assert.equal(reserved,undefined);
        assert.equal(model.contextWindow,target);
        assert.equal(payload.limit,target-estimate-4096);
    }
}
for (const [profile, safeYAML] of Object.entries(raw)) {
    const {local} = yaml.parse(safeYAML);
    assert.equal(local.api,"openai-completions");
    assert.equal(local.models.length,1);
    assert.equal(local.models[0].id,id);
    local.baseURL = "https://offline.invalid/v1";
    local.models[0].name = id;
    for (const scenario of ["32K",scenarioName,"installed"]) {
        const p = structuredClone(local);
        if (scenario !== "installed") {
            delete p.models[0].maxTokens;
            p.models[0].contextWindow = scenario === "32K" ? 32768 : target;
            if (scenario === "32K") delete p.defaultMaxTokens;
            else p.defaultMaxTokens = target;
        }
        await test(profile, scenario, p);
    }
}
console.log("PASS",channel,"fetch attempts",fetchAttempts);
