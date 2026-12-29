#!/usr/bin/env python3
"""Small JMAP mock server (RFC 8620/8621, subset) for testing Barker locally.

Start:    cd MockServer && python3 -m mock_jmap_server
Login:    demo@barker.app / demo   on host 127.0.0.1:8099

Implements: session discovery, Mailbox/get|set|changes, Email/query|get|set|changes,
Email/import, Thread/get, Identity/get, EmailSubmission/get|query|set (incl.
ifInState, onSuccessUpdateEmail and an explicit envelope), blob upload/download, and
an EventSource stream. For the tests in BarkerTests, `Debug/submissions` (not JMAP)
lists the accepted submissions, `Debug/faults` drops connections while sending and
`Debug/fault` makes one later call fail.

Environment: MOCK_FAIL_WRITES=1 drops every Email/set connection (offline
outbox), MOCK_MAX_UPLOAD / MOCK_MAX_ATTACHMENTS lower the announced limits.
"""

from http.server import ThreadingHTTPServer

from .config import HOST, PASSWORD, PORT, USER
from .handler import Handler

if __name__ == "__main__":
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"Mock JMAP server running at http://{HOST}:{PORT} (login: {USER} / {PASSWORD})")
    server.serve_forever()
