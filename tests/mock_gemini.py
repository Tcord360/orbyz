"""Stands in for Gemini's Interactions API and checks each request against Google's documented format."""
import base64, json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
sent, turn, tried = [], 0, []

def check_text(b):
    assert [t["name"] for t in b["tools"]] == ["act"]
    fixed = len(b["system_instruction"]) + len(json.dumps(b["tools"])); assert fixed < 3200, fixed
    h = b["input"]
    assert [s for s in h if s["type"] in ("thought", "function_call", "model_output")] == sent
    assert [s["id"] for s in h if s["type"] == "function_call"] == [s["call_id"] for s in h if s["type"] == "function_result"]
    last = [c["type"] for c in (h[-1].get("result") or h[-1]["content"])]
    assert last == (["text", "image"] if turn == 2 else ["text"]), last  # turn 2 answers take_screenshot
    assert json.dumps(h).count("Frontmost app") == 1, "only the newest screen"
    assert json.dumps(h).count('"image/png"') == (1 if turn == 2 else 0), "old pictures must go"
    return json.dumps(h).count('"image/png"')

def check(b, headers):
    assert b["model"] == "gemini-helium" and b["store"] is False and b["system_instruction"]
    t = b["tools"][0]
    assert t == {"type": "computer_use", "environment": "desktop", "enable_prompt_injection_detection": True}, t
    assert [x["name"] for x in b["tools"][1:]] == ["open_app", "open_url", "ask_user"]
    assert b["generation_config"] == {"thinking_level": "low"}
    h = b["input"]
    assert h[0]["type"] == "user_input"
    model = [s for s in h if s["type"] in ("thought", "function_call", "model_output")]
    assert model == sent, "model steps were not returned unchanged"
    calls = [s["id"] for s in h if s["type"] == "function_call"]
    results = [s["call_id"] for s in h if s["type"] == "function_result"]
    assert calls == results, "every call needs a result"
    images = [c for s in h for c in (s.get("content") if s["type"] == "user_input" else s.get("result")) or []
              if s["type"] in ("user_input", "function_result") and c["type"] == "image"]
    for i in images:
        assert i["mime_type"] == "image/png" and base64.b64decode(i["data"]).startswith(b"\x89PNG"), "images must be PNG"
    for s in h:
        if s["type"] == "function_result":
            assert any(c["type"] == "image" for c in s["result"]), "Computer Use Model requires function response to contain an image"
    images = [i for i in images if len(i["data"]) > 1000]  # not the blank stand-ins
    assert 1 <= len(images) <= 8, len(images)
    text = json.dumps(h)
    assert text.count("Frontmost app") == len(images), "old lists of controls must go together with their screenshots"
    if turn == 1:  # answering the call that asked for confirmation
        assert json.loads(h[-1]["result"][0]["text"])["safety_acknowledgement"] is True
    return len(images)

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, code, obj):
        d = json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Length", str(len(d))); self.end_headers(); self.wfile.write(d)
    def do_POST(self):
        global turn
        b = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        key = self.headers["x-goog-api-key"]; tried.append(key)
        if key != "test-key": return self.out(429, {"error": {"code": 429, "message": "quota"}})
        if b["tools"][-1].get("name") == "use_computer":  # plain chat
            if b["generation_config"] != {"thinking_level": "minimal"}: return self.out(400, {"error": {"message": "chat should think little"}})
            text = json.dumps(b["input"])
            if "image" in text or len(b["tools"]) not in (5, 6) or b["store"] is not False: return self.out(400, {"error": {"message": "chat must not send images"}})
            pick = next((t for w, t in (("Safari", "open_app"), ("YouTube", "open_url"), ("Claude", "hide_app"), ("wikipedia", "open_url"), ("Calculator", "use_computer"), ("Notes", "use_computer")) if w in text), None)
            step = {"type": "function_call", "id": "u", "name": pick, "arguments": {}} if pick else {"type": "model_output", "content": [{"type": "text", "text": "Paris."}]}
            return self.out(200, {"status": "completed", "steps": [step]})
        text = b["tools"][0]["type"] == "function"
        try: n = check_text(b) if text else check(b, self.headers)
        except AssertionError as e:
            print("MOCK FAIL", e, flush=True); return self.out(400, {"error": {"message": f"bad request: {e}"}})
        turn += 1
        if turn >= 12:
            steps = [{"type": "model_output", "content": [{"type": "text", "text": "Finished."}]}]
        else:
            a = {"x": 700, "y": 750, "intent": "Press Continue"}
            if turn == 1: a["safety_decision"] = {"decision": "require_confirmation", "explanation": "test"}
            steps = [{"type": "thought", "signature": f"sig{turn}"}, {"type": "function_call", "id": f"c{turn}", "name": "click", "arguments": a}]
            if text: steps[-1].update(name="act", arguments={"actions": ["look"] if turn == 2 else ["click 700,750", "wait 0"]})
            if turn == 3: steps.append({"type": "function_call", "id": "c3b", "name": "act" if text else "wait", "arguments": {"actions": ["wait 1"]} if text else {"seconds": 1}})
        sent.extend(steps)
        print(f"turn {turn}: format ok, {n} images, first key tried {tried[0]}", flush=True)
        self.out(200, {"id": "x", "status": "completed", "steps": steps})
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
