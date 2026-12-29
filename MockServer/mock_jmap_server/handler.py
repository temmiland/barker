"""HTTP handler: session discovery, /jmap, blob upload/download, and EventSource."""

import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler
from urllib.parse import unquote

from .config import ACCOUNT_ID, AUTH, AUTH2, MAX_SIZE_UPLOAD, SESSION, USER, USER2
from .fixtures import BLOBS, UPLOADED_BLOBS
from .methods import METHODS, take_fault
from .state import COUNTERS, SimulatedNetworkFailure, state

# Requests arrive on several threads, but the methods work on shared, unguarded state.
METHODS_LOCK = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("[mock-jmap] %s\n" % (fmt % args))

    def _authorized(self):
        if self.headers.get("Authorization") in (AUTH, AUTH2):
            return True
        self._respond(401, {"error": "unauthorized"},
                      extra={"WWW-Authenticate": 'Basic realm="barker-mock"'})
        return False

    def _current_user(self):
        return USER2 if self.headers.get("Authorization") == AUTH2 else USER

    def _respond(self, code, payload, extra=None, raw=None, content_type="application/json"):
        body = raw if raw is not None else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def _handle_eventsource(self):
        """Minimal EventSource endpoint (RFC 8620 §7.1): polls STATE every 500ms and
        sends a `state` event on change, for as long as the connection stays open."""
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

        def send_chunk(raw):
            chunk = f"{len(raw):x}\r\n".encode() + raw + b"\r\n"
            self.wfile.write(chunk)
            self.wfile.flush()

        try:
            send_chunk(b": connected\n\n")
            last_seen = state()
            while True:
                time.sleep(0.5)
                current = state()
                if current != last_seen:
                    last_seen = current
                    payload = json.dumps({
                        "@type": "StateChange",
                        "changed": {ACCOUNT_ID: {"Email": current, "Mailbox": current}},
                    }).encode()
                    send_chunk(f"event: state\ndata: ".encode() + payload + b"\n\n")
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        if not self._authorized():
            return
        if self.path.split("?")[0] == "/eventsource":
            self._handle_eventsource()
            return
        if self.path == "/.well-known/jmap":
            session = dict(SESSION)
            session["username"] = self._current_user()
            self._respond(200, session)
            return
        if self.path.startswith("/download/"):
            parts = self.path.split("?")[0].split("/")
            # /download/{accountId}/{blobId}/{name}
            if len(parts) >= 5:
                blob_id = unquote(parts[3])
                blob = BLOBS.get(blob_id) or UPLOADED_BLOBS.get(blob_id)
                if blob:
                    self._respond(200, None, raw=blob[1], content_type=blob[0])
                    return
            self._respond(404, {"error": "blobNotFound"})
            return
        self._respond(404, {"error": "notFound"})

    def do_POST(self):
        if not self._authorized():
            return
        if self.path.split("?")[0].startswith("/upload/"):
            # /upload/{accountId} (RFC 8620 §6.1) - upload raw bytes, e.g. an already
            # signed RFC 5322 message for Email/import (see JMAPClient.uploadBlob).
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length)
            if length > MAX_SIZE_UPLOAD:
                # What a real server does past its announced maxSizeUpload.
                self._respond(413, {"type": "urn:ietf:params:jmap:error:limit", "limit": "maxSizeUpload"})
                return
            COUNTERS["email"] += 1
            blob_id = f"upload-{COUNTERS['email']}"
            content_type = self.headers.get("Content-Type") or "application/octet-stream"
            UPLOADED_BLOBS[blob_id] = (content_type, body)
            self._respond(200, {
                "accountId": ACCOUNT_ID, "blobId": blob_id, "type": content_type, "size": len(body),
            })
            return
        if self.path != "/jmap":
            self._respond(404, {"error": "notFound"})
            return
        length = int(self.headers.get("Content-Length") or 0)
        try:
            request = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self._respond(400, {"error": "badRequest"})
            return
        try:
            with METHODS_LOCK:
                responses = self._run(request.get("methodCalls", []))
        except SimulatedNetworkFailure:
            # Close the connection with no response - a network error for the client.
            print("[mock-jmap] simulated failure: dropping the connection")
            self.close_connection = True
            return
        self._respond(200, {"methodResponses": responses, "sessionState": "session-1"})

    def _run(self, calls):
        ctx = {"responses": [], "created": {}, "submission_emails": {}}
        for call in calls:
            if len(call) != 3:
                continue
            name, args, tag = call
            handler = METHODS.get(name)
            if handler is None:
                ctx["responses"].append(["error", {"type": "unknownMethod"}, tag])
                continue
            fault = take_fault(name, args)
            if fault and not fault.get("applied"):
                ctx["responses"].append([*fault["respond"], tag])
                continue
            try:
                result = handler(args or {}, ctx)
                if fault:
                    ctx["responses"].append([*fault["respond"], tag])
                    continue
                # Handlers signal a domain-level error (e.g. cannotCalculateChanges) via
                # __error__ - in the protocol that's an "error" response instead of the method.
                if isinstance(result, dict) and "__error__" in result:
                    ctx["responses"].append(["error", result["__error__"], tag])
                else:
                    ctx["responses"].append([name, result, tag])
            except SimulatedNetworkFailure:
                raise
            except Exception as exc:  # pragma: no cover
                ctx["responses"].append(
                    ["error", {"type": "serverFail", "description": str(exc)}, tag]
                )
        return ctx["responses"]
