"""Connection/session constants for the mock server."""

import base64
import os
from datetime import datetime, timezone

HOST = "127.0.0.1"
PORT = 8099
ACCOUNT_ID = "a1"
USER = "demo@barker.app"
PASSWORD = "demo"
AUTH = "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()
# Second test user just for locally trying out the multi-account UI (shares
# mailboxes/mail with the first account for simplicity).
USER2 = "team@barker.app"
PASSWORD2 = "team"
AUTH2 = "Basic " + base64.b64encode(f"{USER2}:{PASSWORD2}".encode()).decode()

NOW = datetime.now(timezone.utc)

# Attachment limits (#104). Lower them to try Compose's size checks, e.g.
# MOCK_MAX_UPLOAD=100000 or MOCK_MAX_ATTACHMENTS=100000 (in octets).
MAX_SIZE_UPLOAD = int(os.environ.get("MOCK_MAX_UPLOAD") or 50_000_000)
MAX_SIZE_ATTACHMENTS_PER_EMAIL = int(os.environ.get("MOCK_MAX_ATTACHMENTS") or 50_000_000)
MAX_OBJECTS_IN_SET = 500

SESSION = {
    "capabilities": {
        "urn:ietf:params:jmap:core": {
            "maxSizeUpload": MAX_SIZE_UPLOAD,
            "maxConcurrentUpload": 4,
            "maxSizeRequest": 10_000_000,
            "maxConcurrentRequests": 4,
            "maxCallsInRequest": 16,
            "maxObjectsInGet": 500,
            "maxObjectsInSet": MAX_OBJECTS_IN_SET,
            "collationAlgorithms": ["i;unicode-casemap"],
        },
        "urn:ietf:params:jmap:mail": {},
        "urn:ietf:params:jmap:submission": {},
    },
    "accounts": {
        ACCOUNT_ID: {
            "name": USER,
            "isPersonal": True,
            "isReadOnly": False,
            "accountCapabilities": {
                "urn:ietf:params:jmap:mail": {
                    "maxSizeAttachmentsPerEmail": MAX_SIZE_ATTACHMENTS_PER_EMAIL,
                },
                "urn:ietf:params:jmap:submission": {},
            },
        }
    },
    "primaryAccounts": {
        "urn:ietf:params:jmap:core": ACCOUNT_ID,
        "urn:ietf:params:jmap:mail": ACCOUNT_ID,
        "urn:ietf:params:jmap:submission": ACCOUNT_ID,
    },
    "username": USER,
    "apiUrl": f"http://{HOST}:{PORT}/jmap",
    "downloadUrl": f"http://{HOST}:{PORT}/download/{{accountId}}/{{blobId}}/{{name}}?type={{type}}",
    "uploadUrl": f"http://{HOST}:{PORT}/upload/{{accountId}}",
    "eventSourceUrl": f"http://{HOST}:{PORT}/eventsource",
    "state": "session-1",
}
