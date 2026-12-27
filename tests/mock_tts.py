"""Stands in for Google's speech service. Checks each request against the documented format and answers with half a second of tone."""
import base64, io, json, math, struct, sys, wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

def tone():
    f = io.BytesIO(); w = wave.open(f, "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(24000)
    w.writeframes(b"".join(struct.pack("<h", int(8000 * math.sin(i / 10))) for i in range(12000))); w.close()
    return base64.b64encode(f.getvalue()).decode()

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        b = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        def send(code, o):
            d = json.dumps(o).encode(); self.send_response(code); self.send_header("Content-Length", str(len(d))); self.end_headers(); self.wfile.write(d)
        if self.headers.get("x-goog-api-key") != "test-key": return send(400, {"error": {"message": "API key not valid"}})
        try:
            assert self.path == "/v1beta/interactions", self.path
            assert b["model"].endswith("-tts") and b["response_format"] == {"type": "audio"} and b["store"] is False
            assert b["generation_config"]["speech_config"][0]["voice"]
            c = b["input"][0]["content"][0]
            assert b["input"][0]["type"] == "user_input" and c["type"] == "text" and c["text"] and c["annotations"][0]["type"] == "speech_metadata"
        except (AssertionError, KeyError, IndexError) as e: return send(400, {"error": {"message": f"bad request: {e!r}"}})
        send(200, {"steps": [{"type": "model_output", "content": [{"type": "audio", "mime_type": "audio/wav", "data": tone()}]}]})

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
