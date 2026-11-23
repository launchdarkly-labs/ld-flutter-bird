#!/usr/bin/env python3
"""Provision the LaunchDarkly project for the demo. Usage: LD_API_TOKEN=api-... python3 tools/setup_ld.py"""
import json, os, time, urllib.request, urllib.error
TOKEN = os.environ["LD_API_TOKEN"]
P = "flutter-flappy-demo"
BASE = "https://app.launchdarkly.com/api/v2"

def call(method, path, body=None, hdr=None):
    h = {"Authorization": TOKEN, "Content-Type": "application/json"}
    if hdr: h.update(hdr)
    r = urllib.request.Request(BASE + path, method=method, headers=h,
                               data=json.dumps(body).encode() if body is not None else None)
    for attempt in range(8):
        try:
            with urllib.request.urlopen(r) as f: return f.status, f.read().decode()
        except urllib.error.HTTPError as e:
            if e.code == 429:
                time.sleep(float(e.headers.get("Retry-After", 2 + attempt * 2))); continue
            return e.code, e.read().decode()
    return 429, "gave up"

def V(v, name): return {"value": v, "name": name}
FLAGS = [
  ("gravity", "Gravity", "Downward acceleration (px/s^2)", [V(1500,"Normal"),V(900,"Moon"),V(2100,"Heavy")], 0),
  ("pipe-gap", "Pipe gap", "Vertical gap between pipes (px)", [V(190,"Normal"),V(260,"Easy"),V(145,"Hard")], 0),
  ("game-speed", "Game speed", "Horizontal scroll speed (px/s)", [V(170,"Normal"),V(120,"Slow"),V(250,"Fast")], 0),
  ("bird-skin", "Bird skin", "Which bird to render", [V("yellow","Yellow"),V("red","Red"),V("blue","Blue")], 0),
  ("game-theme", "Game theme", "JSON theme config (LaunchDarkly brand palettes)", [
      V({"name":"LD Dark","skyTop":"#181A1F","skyBottom":"#121D61","pipe":"#425EFF","title":"Flappy LD"},"LD Dark"),
      V({"name":"Release","skyTop":"#2E004D","skyBottom":"#0B144D","pipe":"#3DD6F5","title":"Flappy LD · Release"},"Release"),
      V({"name":"Experiment","skyTop":"#0B144D","skyBottom":"#238CA3","pipe":"#EBFF38","title":"Flappy LD · Experiment"},"Experiment")], 0),
  ("enable-powerups", "Enable power-ups", "Spawn shield power-ups", [V(True,"On"),V(False,"Off")], 1),
  # Kill switch: serve "Killed" to turn the leaderboard off (client AND server both read this flag).
  ("leaderboard-killswitch", "Leaderboard kill switch", "true = leaderboard disabled everywhere (app + server)", [V(False,"Running"),V(True,"Killed")], 0),
  ("show-debug-hud", "Show debug HUD", "Show flag evaluation reasons + SDK status", [V(True,"On"),V(False,"Off")], 1),
]
for key, name, desc, variations, off in FLAGS:
    kind = type(variations[0]["value"]).__name__
    s, b = call("POST", f"/flags/{P}", {
        "key": key, "name": name, "description": desc, "variations": variations,
        "clientSideAvailability": {"usingMobileKey": True, "usingEnvironmentId": True},
        "defaults": {"onVariation": 0, "offVariation": off if off < len(variations) else 0},
        "tags": ["flutter-demo"]})
    print("flag", key, s, "" if s < 300 else b[:150])

def patch(flag, env, ins):
    return call("PATCH", f"/flags/{P}/{flag}", {"environmentKey": env, "instructions": ins},
                {"Content-Type": "application/json; domain-model=launchdarkly.semanticpatch"})
def var_ids(flag):
    _, b = call("GET", f"/flags/{P}/{flag}")
    return [v["_id"] for v in json.loads(b)["variations"]]

def add_rule(label, flag, env, desc, clauses, variation_id):
    """Idempotent: skip if a rule with this description already exists (safe to re-run the script)."""
    _, b = call("GET", f"/flags/{P}/{flag}?env={env}")
    rules = json.loads(b).get("environments", {}).get(env, {}).get("rules", [])
    if any(r.get("description") == desc for r in rules):
        print("rule", label, env, "exists, skipped"); return
    print("rule", label, env, patch(flag, env, [{"kind":"addRule","description":desc,
        "clauses":clauses,"variationId":variation_id}])[0])

for env in ("production", "test"):
    for key, *_ in FLAGS:
        print("on", env, key, patch(key, env, [{"kind": "turnFlagOn"}])[0])
    # Rules (user context): beta testers -> blue bird + hard gap; Night theme for device.platform == ios
    bs = var_ids("bird-skin"); pg = var_ids("pipe-gap"); th = var_ids("game-theme")
    add_rule("skin", "bird-skin", env, "Beta testers get blue bird",
        [{"contextKind":"user","attribute":"beta","op":"in","values":[True]}], bs[2])
    add_rule("gap", "pipe-gap", env, "Beta testers: hard mode",
        [{"contextKind":"user","attribute":"beta","op":"in","values":[True]}], pg[2])
    add_rule("theme", "game-theme", env, "Release theme on iOS",
        [{"contextKind":"device","attribute":"platform","op":"in","values":["ios"]}], th[1])

# Context kind for multi-context demo
print("ctx kind", call("PUT", f"/projects/{P}/context-kinds/device", {"name":"Device","description":"The device running the game"})[0])
# Custom-event metrics for Experimentation
for key, name, kind, extra in [("game-over","Game over","custom",{}), ("score","Score","custom",{"unit":"points","successCriterion":"HigherThanBaseline"}),
                               ("flap","Flap","custom",{})]:
    body = {"key": key, "name": name, "kind": kind, "eventKey": key, "isNumeric": "unit" in extra, **extra}
    print("metric", key, call("POST", f"/metrics/{P}", body)[0])
