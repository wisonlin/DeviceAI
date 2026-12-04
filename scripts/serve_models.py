"""Local network model transfer. This serves build/model-server only."""
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from functools import partial
from pathlib import Path

root = Path(__file__).resolve().parents[1] / "build/model-server"
if not (root / "catalog.json").exists():
    raise SystemExit("Run scripts/prepare_model_server.py first.")
server = ThreadingHTTPServer(("0.0.0.0", 8765), partial(SimpleHTTPRequestHandler, directory=str(root)))
print("DeviceAI model transfer listening on port 8765", flush=True)
server.serve_forever()
