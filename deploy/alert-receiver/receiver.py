"""Minimal Alertmanager webhook receiver for local development.

Prints one log line per alert so you can see exactly what Alertmanager sends
and verify routing. Standard library only. Not for production: it has no
authentication and stores nothing. Replace it with Slack, email or PagerDuty
(see docs/alertmanager-receivers.md).

View received alerts:  docker-compose logs -f alert-receiver
"""
import json
from http.server import BaseHTTPRequestHandler, HTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length)
        try:
            payload = json.loads(raw)
        except json.JSONDecodeError:
            print(f"ALERT-RECEIVER path={self.path} invalid JSON body", flush=True)
            self.send_response(400)
            self.end_headers()
            return

        for alert in payload.get("alerts", []):
            labels = alert.get("labels", {})
            annotations = alert.get("annotations", {})
            print(
                "ALERT-RECEIVER "
                f"path={self.path} "
                f"status={alert.get('status')} "
                f"alertname={labels.get('alertname')} "
                f"severity={labels.get('severity')} "
                f"summary={annotations.get('summary')!r} "
                f"runbook={annotations.get('runbook')}",
                flush=True,
            )
        self.send_response(200)
        self.end_headers()

    def log_message(self, fmt, *args):
        # Silence the default per-request access log; we print alerts instead.
        pass


if __name__ == "__main__":
    print("ALERT-RECEIVER listening on :5001", flush=True)
    HTTPServer(("0.0.0.0", 5001), Handler).serve_forever()
