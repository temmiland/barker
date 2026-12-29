"""JMAP method handlers (RFC 8620/8621, subset)."""

import email as email_lib
import email.policy
import json
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime

from .config import ACCOUNT_ID, MAX_OBJECTS_IN_SET, NOW, USER
from .fixtures import BLOBS, EMAILS, MAILBOXES, UPLOADED_BLOBS, iso
from .state import COUNTERS, FAIL_WRITES, SimulatedNetworkFailure, changes_since, record_change, state


def preview(email):
    return " ".join(email["text"].split())[:160]


def unread_count(mailbox_id):
    return sum(
        1
        for e in EMAILS.values()
        if e["mailboxIds"].get(mailbox_id) and not e["keywords"].get("$seen")
    )


def total_count(mailbox_id):
    return sum(1 for e in EMAILS.values() if e["mailboxIds"].get(mailbox_id))


def raw_size(email):
    blob = BLOBS.get(email["blobId"]) or UPLOADED_BLOBS.get(email["blobId"])
    return len(blob[1]) if blob else len(email["text"])


def email_json(email, want_bodies):
    result = {
        "id": email["id"],
        "blobId": email["blobId"],
        "threadId": email["threadId"],
        "size": raw_size(email),
        "mailboxIds": email["mailboxIds"],
        "keywords": email["keywords"],
        "hasAttachment": email["hasAttachment"],
        "from": email["from"],
        "to": email["to"],
        "cc": email["cc"],
        "bcc": email["bcc"],
        "replyTo": email["replyTo"],
        "subject": email["subject"],
        "receivedAt": email["receivedAt"],
        "sentAt": email["sentAt"],
        "messageId": email["messageId"],
        "inReplyTo": email.get("inReplyTo", []),
        "references": email.get("references", []),
        "preview": preview(email),
    }
    if want_bodies:
        body_values = {"t": {"value": email["text"], "isTruncated": False}}
        text_body = [{"partId": "t", "blobId": None, "size": len(email["text"]),
                      "name": None, "type": "text/plain", "disposition": None, "cid": None}]
        html_body = []
        if email.get("html"):
            body_values["h"] = {"value": email["html"], "isTruncated": False}
            html_body = [{"partId": "h", "blobId": None, "size": len(email["html"]),
                          "name": None, "type": "text/html", "disposition": None, "cid": None}]
        else:
            # RFC 8621 allows the same part in both lists when there is no alternative.
            # Keeping the mock spec-compliant makes plain-only rendering regressions visible.
            html_body = list(text_body)
        result["bodyValues"] = body_values
        result["textBody"] = text_body
        result["htmlBody"] = html_body
        result["attachments"] = email["attachments"]
    return result


def apply_patch(email, patch):
    for key, value in patch.items():
        if key == "keywords":
            email["keywords"] = {k: True for k, v in (value or {}).items() if v}
        elif key == "mailboxIds":
            email["mailboxIds"] = {k: True for k, v in (value or {}).items() if v}
        elif key.startswith("keywords/"):
            keyword = key.split("/", 1)[1]
            if value:
                email["keywords"][keyword] = True
            else:
                email["keywords"].pop(keyword, None)
        elif key.startswith("mailboxIds/"):
            mailbox = key.split("/", 1)[1]
            if value:
                email["mailboxIds"][mailbox] = True
            else:
                email["mailboxIds"].pop(mailbox, None)


def handle_mailbox_get(args, ctx):
    ids = resolve_ids(args, ctx) if "#ids" in args else args.get("ids")
    boxes = []
    for mb in MAILBOXES:
        if ids is not None and mb["id"] not in ids:
            continue
        boxes.append({
            "id": mb["id"],
            "name": mb["name"],
            "parentId": mb.get("parentId"),
            "role": mb["role"],
            "sortOrder": mb["sortOrder"],
            "totalEmails": total_count(mb["id"]),
            "unreadEmails": unread_count(mb["id"]),
            "totalThreads": total_count(mb["id"]),
            "unreadThreads": unread_count(mb["id"]),
            "isSubscribed": mb.get("isSubscribed", True),
            "myRights": mb.get("myRights", {"mayRename": mb["role"] is None,
                                           "mayDelete": mb["role"] is None,
                                           "mayCreateChild": True}),
        })
    known = {mb["id"] for mb in MAILBOXES}
    return {"accountId": ACCOUNT_ID, "state": state(), "list": boxes,
            "notFound": [i for i in ids or [] if i not in known]}


def handle_mailbox_set(args, ctx):
    old_state = state()
    created, not_created = {}, {}
    for cid, obj in (args.get("create") or {}).items():
        COUNTERS["mailbox"] += 1
        new_id = f"new-mb-{COUNTERS['mailbox']}"
        MAILBOXES.append({
            "id": new_id,
            "name": obj.get("name") or "Neues Postfach",
            "role": None,
            "sortOrder": obj.get("sortOrder") or 0,
            "parentId": obj.get("parentId"),
            "isSubscribed": obj.get("isSubscribed", True),
        })
        record_change("Mailbox", created=[new_id])
        created[cid] = {"id": new_id}
    updated, not_updated, destroyed, not_destroyed = {}, {}, [], {}
    for mid, patch in (args.get("update") or {}).items():
        box = next((b for b in MAILBOXES if b["id"] == mid), None)
        error = None
        if box is None:
            error = "notFound"
        elif any(k not in {"name", "parentId", "isSubscribed"} for k in patch):
            error = "invalidProperties"
        elif any(k in patch for k in ["name", "parentId"]) and (
                box.get("role") or box.get("myRights", {}).get("mayRename") is False):
            error = "forbidden"
        elif "name" in patch and not str(patch["name"] or "").strip():
            error = "invalidProperties"
        elif patch.get("parentId"):
            by_id = {b["id"]: b for b in MAILBOXES}
            parent = by_id.get(patch["parentId"])
            if parent is None or parent.get("myRights", {}).get("mayCreateChild") is False:
                error = "invalidProperties"
            visited = {mid}
            cursor = patch["parentId"]
            while cursor:
                if cursor in visited:
                    error = "invalidProperties"
                    break
                visited.add(cursor)
                cursor = by_id.get(cursor, {}).get("parentId")
        if error:
            not_updated[mid] = {"type": error}
        else:
            box.update(patch)
            updated[mid] = None
            record_change("Mailbox", updated=[mid])
    for mid in args.get("destroy") or []:
        box = next((b for b in MAILBOXES if b["id"] == mid), None)
        members = [e for e in EMAILS.values() if e["mailboxIds"].get(mid)]
        if box is None:
            not_destroyed[mid] = {"type": "notFound"}
        elif box.get("role") or box.get("myRights", {}).get("mayDelete") is False:
            not_destroyed[mid] = {"type": "forbidden"}
        elif any(b.get("parentId") == mid for b in MAILBOXES):
            not_destroyed[mid] = {"type": "mailboxHasChild"}
        elif members and not args.get("onDestroyRemoveEmails", False):
            not_destroyed[mid] = {"type": "mailboxHasEmail"}
        else:
            for message in members:
                message["mailboxIds"].pop(mid)
                if message["mailboxIds"]:
                    record_change("Email", updated=[message["id"]])
                else:
                    del EMAILS[message["id"]]
                    record_change("Email", destroyed=[message["id"]])
            MAILBOXES.remove(box)
            destroyed.append(mid)
            record_change("Mailbox", destroyed=[mid])
    return {
        "accountId": ACCOUNT_ID, "oldState": old_state, "newState": state(),
        "created": created, "notCreated": not_created,
        "updated": updated, "notUpdated": not_updated,
        "destroyed": destroyed, "notDestroyed": not_destroyed,
    }


def handle_email_query(args, ctx):
    filt = args.get("filter") or {}
    mailbox_id = filt.get("inMailbox")
    text = (filt.get("text") or "").lower()
    sender = (filt.get("from") or "").lower()
    subject = (filt.get("subject") or "").lower()
    attachment_name = (filt.get("attachmentName") or "").lower()
    candidates = list(EMAILS.values())
    if mailbox_id:
        candidates = [e for e in candidates if e["mailboxIds"].get(mailbox_id)]
    if text:
        candidates = [
            e for e in candidates
            if text in e["subject"].lower()
            or text in e["text"].lower()
            or any(text in (a.get("name") or "").lower() or text in (a.get("email") or "").lower()
                   for a in e["from"])
        ]
    if sender:
        candidates = [
            e for e in candidates
            if any(sender in (a.get("name") or "").lower() or sender in (a.get("email") or "").lower()
                   for a in e["from"])
        ]
    if subject:
        candidates = [e for e in candidates if subject in e["subject"].lower()]
    if "minSize" in filt:
        candidates = [e for e in candidates if raw_size(e) >= filt["minSize"]]
    if "maxSize" in filt:
        candidates = [e for e in candidates if raw_size(e) < filt["maxSize"]]
    if attachment_name:
        candidates = [
            e for e in candidates
            if any(attachment_name in (attachment.get("name") or "").lower()
                   for attachment in e["attachments"])
        ]
    candidates.sort(key=lambda e: e["receivedAt"], reverse=True)
    position = args.get("position") or 0
    limit = args.get("limit") or 50
    ids = [e["id"] for e in candidates[position:position + limit]]
    return {
        "accountId": ACCOUNT_ID,
        "queryState": state(),
        "canCalculateChanges": False,
        "position": position,
        "ids": ids,
        "total": len(candidates),
    }


def resolve_ids(args, ctx):
    if "ids" in args:
        return args["ids"]
    ref = args.get("#ids")
    if ref:
        for name, prior_args, tag in ctx["responses"]:
            if tag == ref.get("resultOf") and name == ref.get("name"):
                return prior_args.get((ref.get("path") or "/ids").lstrip("/"), [])
    return []


def handle_email_get(args, ctx):
    ids = resolve_ids(args, ctx)
    props = args.get("properties") or []
    want_bodies = (
        "bodyValues" in props
        or args.get("fetchHTMLBodyValues")
        or args.get("fetchTextBodyValues")
    )
    found, not_found = [], []
    for eid in ids or []:
        if eid in EMAILS:
            found.append(email_json(EMAILS[eid], want_bodies))
        else:
            not_found.append(eid)
    return {"accountId": ACCOUNT_ID, "state": state(), "list": found, "notFound": not_found}


def created_attachments(parts):
    """Attachment parts of an Email/set create, resolved against the blob store so
    the created mail lists them with their real size (RFC 8621 §4.6)."""
    result = []
    for part in parts or []:
        blob = BLOBS.get(part.get("blobId")) or UPLOADED_BLOBS.get(part.get("blobId"))
        if not blob:
            return None
        result.append({
            "partId": None, "blobId": part["blobId"], "size": len(blob[1]),
            "name": part.get("name"), "type": part.get("type") or blob[0],
            "disposition": part.get("disposition") or "attachment", "cid": part.get("cid"),
        })
    return result


def imported_attachments(msg):
    """Attachments of an imported raw message, stored as blobs like uploads. Like a
    real server, this includes the smime.p7s of a signed message - the app hides it."""
    result = []
    for part in msg.walk():
        if part.is_multipart() or part.get_content_disposition() != "attachment":
            continue
        payload = part.get_payload(decode=True) or b""
        COUNTERS["email"] += 1
        blob_id = f"part-{COUNTERS['email']}"
        UPLOADED_BLOBS[blob_id] = (part.get_content_type(), payload)
        result.append({
            "partId": None, "blobId": blob_id, "size": len(payload),
            "name": part.get_filename(), "type": part.get_content_type(),
            "disposition": "attachment", "cid": None,
        })
    return result


def handle_email_set(args, ctx):
    if FAIL_WRITES:
        raise SimulatedNetworkFailure()
    if sum(len(args.get(key) or []) for key in ("create", "update", "destroy")) > MAX_OBJECTS_IN_SET:
        return {"__error__": {"type": "requestTooLarge"}}
    updated, not_updated = {}, {}
    created, not_created = {}, {}
    destroyed, not_destroyed = [], {}

    known_mailboxes = {box["id"] for box in MAILBOXES}
    for eid, patch in (args.get("update") or {}).items():
        if eid not in EMAILS:
            not_updated[eid] = {"type": "notFound"}
            continue
        # Like a real server (RFC 8621 §4.6): a mail can't be filed into a mailbox that
        # doesn't exist - e.g. one another device deleted while this change was queued.
        targets = set((patch or {}).get("mailboxIds") or {}) | {
            key.split("/", 1)[1] for key, value in (patch or {}).items() if key.startswith("mailboxIds/") and value
        }
        if targets - known_mailboxes:
            not_updated[eid] = {"type": "invalidProperties", "properties": ["mailboxIds"]}
            continue
        apply_patch(EMAILS[eid], patch or {})
        updated[eid] = None

    for cid, obj in (args.get("create") or {}).items():
        attachments = created_attachments(obj.get("attachments"))
        if attachments is None:
            not_created[cid] = {"type": "blobNotFound"}
            continue
        COUNTERS["email"] += 1
        new_id = f"new-{COUNTERS['email']}"
        body_values = obj.get("bodyValues") or {}
        text = ""
        for part in obj.get("textBody") or []:
            value = body_values.get(part.get("partId") or "", {})
            text += value.get("value", "")
        EMAILS[new_id] = {
            "id": new_id,
            "blobId": f"raw-{new_id}",
            "threadId": f"th-{new_id}",
            "mailboxIds": {k: True for k, v in (obj.get("mailboxIds") or {}).items() if v},
            "keywords": {k: True for k, v in (obj.get("keywords") or {}).items() if v},
            "hasAttachment": bool(attachments),
            "from": obj.get("from") or [{"name": "Demo Nutzer", "email": USER}],
            "to": obj.get("to") or [],
            "cc": obj.get("cc") or [],
            "bcc": obj.get("bcc") or [],
            "replyTo": [],
            "subject": obj.get("subject") or "",
            "receivedAt": iso(datetime.now(timezone.utc)),
            "sentAt": iso(datetime.now(timezone.utc)),
            "messageId": obj.get("messageId") or [f"<{new_id}@mock.barker.app>"],
            "inReplyTo": obj.get("inReplyTo", []),
            "references": obj.get("references", []),
            "text": text,
            "html": None,
            "attachments": attachments,
        }
        ctx["created"][f"#{cid}"] = new_id
        created[cid] = {"id": new_id, "blobId": f"raw-{new_id}", "threadId": f"th-{new_id}", "size": len(text)}

    for eid in args.get("destroy") or []:
        if eid in EMAILS:
            del EMAILS[eid]
            destroyed.append(eid)
        else:
            not_destroyed[eid] = {"type": "notFound"}

    old = state()
    # Mailbox counters change too - hence the extra Mailbox update.
    record_change("Email",
                  created=[c["id"] for c in created.values()],
                  updated=list(updated.keys()),
                  destroyed=destroyed)
    record_change("Mailbox", updated=[box["id"] for box in MAILBOXES])
    return {
        "accountId": ACCOUNT_ID,
        "oldState": old,
        "newState": state(),
        "created": created,
        "notCreated": not_created,
        "updated": updated,
        "notUpdated": not_updated,
        "destroyed": destroyed,
        "notDestroyed": not_destroyed,
    }


def handle_email_import(args, ctx):
    """Email/import (RFC 8621 §4.8) - counterpart to the structured Email/set create.
    Used by the signed send path (see JMAPClient.sendSigned) and by the cross-account
    move (#11, see SyncEngine.applyCopyToAccount), both of which take an
    already-finished raw RFC 5322 message via blobId instead of individual properties."""
    created, not_created = {}, {}
    for cid, obj in (args.get("emails") or {}).items():
        blob_id = obj.get("blobId")
        blob = BLOBS.get(blob_id) or UPLOADED_BLOBS.get(blob_id)
        if not blob:
            not_created[cid] = {"type": "blobNotFound"}
            continue
        raw_bytes = blob[1]
        msg = email_lib.message_from_bytes(raw_bytes, policy=email.policy.default)

        COUNTERS["email"] += 1
        new_id = f"imported-{COUNTERS['email']}"
        # Per RFC 8621 §4.8, an explicitly supplied receivedAt wins over whatever the
        # raw message's own Date header says - the cross-account move relies on this to
        # keep a copied mail sorted where it originally belonged instead of at "now".
        received_at = NOW
        explicit_received_at = obj.get("receivedAt")
        if explicit_received_at:
            try:
                received_at = datetime.strptime(explicit_received_at, "%Y-%m-%dT%H:%M:%SZ").replace(
                    tzinfo=timezone.utc
                )
            except (TypeError, ValueError):
                explicit_received_at = None
        if not explicit_received_at:
            try:
                date_hdr = msg.get("date")
                if date_hdr:
                    received_at = parsedate_to_datetime(str(date_hdr))
            except (TypeError, ValueError):
                pass

        text_body = ""
        try:
            body_part = msg.get_body(preferencelist=("plain",))
            if body_part is not None:
                text_body = body_part.get_content()
        except Exception:
            text_body = "(could not parse body)"

        attachments = imported_attachments(msg)
        from_header = str(msg.get("from") or "")
        EMAILS[new_id] = {
            "id": new_id,
            "blobId": blob_id,
            "threadId": f"th-{new_id}",
            "mailboxIds": {k: True for k, v in (obj.get("mailboxIds") or {}).items() if v},
            "keywords": {k: True for k, v in (obj.get("keywords") or {}).items() if v},
            "hasAttachment": bool(attachments),
            "from": [{"name": None, "email": from_header}] if from_header else [],
            "to": [],
            "cc": [],
            "bcc": [],
            "replyTo": [],
            "subject": str(msg.get("subject") or ""),
            "receivedAt": iso(received_at),
            "sentAt": iso(received_at),
            "messageId": [str(msg.get("message-id") or f"<{new_id}@mock.barker.app>")],
            "text": text_body,
            "html": None,
            "attachments": attachments,
        }
        ctx["created"][f"#{cid}"] = new_id
        created[cid] = {"id": new_id, "blobId": blob_id, "threadId": f"th-{new_id}", "size": len(raw_bytes)}

    old = state()
    record_change("Email", created=[c["id"] for c in created.values()])
    return {
        "accountId": ACCOUNT_ID,
        "oldState": old,
        "newState": state(),
        "created": created,
        "notCreated": not_created,
    }


def handle_email_changes(args, ctx):
    result = changes_since("Email", args.get("sinceState") or "", args.get("maxChanges") or 500)
    if result is None:
        return {"__error__": {"type": "cannotCalculateChanges"}}
    return {
        "accountId": ACCOUNT_ID,
        "oldState": args.get("sinceState"),
        "newState": state(),
        **result,
    }


def handle_mailbox_changes(args, ctx):
    result = changes_since("Mailbox", args.get("sinceState") or "", args.get("maxChanges") or 500)
    if result is None:
        return {"__error__": {"type": "cannotCalculateChanges"}}
    return {
        "accountId": ACCOUNT_ID,
        "oldState": args.get("sinceState"),
        "newState": state(),
        "updatedProperties": None,
        **result,
    }


def handle_thread_get(args, ctx):
    ids = resolve_ids(args, ctx)
    threads = []
    for tid in ids or []:
        email_ids = sorted(
            (e["id"] for e in EMAILS.values() if e["threadId"] == tid),
            key=lambda eid: EMAILS[eid]["receivedAt"],
        )
        threads.append({"id": tid, "emailIds": email_ids})
    return {"accountId": ACCOUNT_ID, "state": state(), "list": threads, "notFound": []}


def handle_identity_get(args, ctx):
    return {
        "accountId": ACCOUNT_ID,
        "state": state(),
        "list": [{"id": "i1", "name": "Demo Nutzer", "email": USER,
                  "replyTo": None, "bcc": None, "mayDelete": False}],
        "notFound": [],
    }


# Every accepted submission, in order - read back by tests through `Debug/submissions`
# to check who a mail was actually sent to (the SMTP envelope, RFC 8621 §7).
SUBMISSIONS = []

# Set by tests through `Debug/faults`. "submission" drops the connection of every
# EmailSubmission/set: "before" it is processed, or "after", so that only the answer is
# lost. With "thenUnreachable", every EmailSubmission/get after that is dropped too.
FAULTS = {"submission": None, "thenUnreachable": False, "unreachable": False}


def submission_state():
    return f"sub{len(SUBMISSIONS)}"


def envelope_recipients(obj, email):
    """Who the server would deliver to: the explicit envelope, else - as RFC 8621 §7.5
    derives it - the To/Cc/Bcc header fields of the mail."""
    envelope = obj.get("envelope")
    if envelope:
        return [addr.get("email") for addr in envelope.get("rcptTo") or []]
    return [addr.get("email") for field in ("to", "cc", "bcc") for addr in email.get(field) or []]


def handle_submission_set(args, ctx):
    FAULTS["unreachable"] = FAULTS["thenUnreachable"]
    if FAULTS["submission"] == "before":
        raise SimulatedNetworkFailure()
    result = submission_set(args, ctx)
    if FAULTS["submission"] == "after":
        raise SimulatedNetworkFailure()
    return result


def submission_set(args, ctx):
    old_state = submission_state()
    if args.get("ifInState") not in (None, old_state):
        return {"__error__": {"type": "stateMismatch"}}
    created, not_created = {}, {}
    for cid, obj in (args.get("create") or {}).items():
        email_id = obj.get("emailId") or ""
        if email_id.startswith("#"):
            email_id = ctx["created"].get(email_id, "")
        if email_id not in EMAILS:
            not_created[cid] = {"type": "invalidProperties", "description": "Email not found"}
            continue
        sub_id = f"sub-{email_id}"
        created[cid] = {"id": sub_id, "undoStatus": "final"}
        ctx["submission_emails"][f"#{cid}"] = email_id
        SUBMISSIONS.append({
            "id": sub_id,
            "emailId": email_id,
            "subject": EMAILS[email_id]["subject"],
            "envelope": obj.get("envelope"),
            "recipients": envelope_recipients(obj, EMAILS[email_id]),
        })

    # Apply onSuccessUpdateEmail
    touched = []
    for ref, patch in (args.get("onSuccessUpdateEmail") or {}).items():
        email_id = ctx["submission_emails"].get(ref)
        if email_id and email_id in EMAILS:
            apply_patch(EMAILS[email_id], patch or {})
            touched.append(email_id)

    record_change("Email", updated=touched)
    return {
        "accountId": ACCOUNT_ID,
        "oldState": old_state,
        "newState": submission_state(),
        "created": created,
        "notCreated": not_created,
        "updated": {},
        "notUpdated": {},
        "destroyed": [],
        "notDestroyed": {},
    }


def handle_submission_query(args, ctx):
    email_ids = (args.get("filter") or {}).get("emailIds")
    ids = [s["id"] for s in SUBMISSIONS if email_ids is None or s["emailId"] in email_ids]
    return {
        "accountId": ACCOUNT_ID, "queryState": submission_state(), "canCalculateChanges": False,
        "position": 0, "ids": ids,
    }


def handle_submission_get(args, ctx):
    if FAULTS["unreachable"]:
        raise SimulatedNetworkFailure()
    wanted = resolve_ids(args, ctx)
    found = [{"id": s["id"], "emailId": s["emailId"], "undoStatus": "final"}
             for s in SUBMISSIONS if s["id"] in wanted]
    known = {s["id"] for s in found}
    return {
        "accountId": ACCOUNT_ID, "state": submission_state(), "list": found,
        "notFound": [i for i in wanted if i not in known],
    }


def handle_debug_faults(args, ctx):
    """Test-only, not JMAP: replaces the simulated failures (see FAULTS)."""
    FAULTS.update({
        "submission": args.get("submission"),
        "thenUnreachable": bool(args.get("thenUnreachable")),
        "unreachable": False,
    })
    return {}


def handle_debug_submissions(args, ctx):
    """Test-only, not JMAP: the submissions accepted so far (see SUBMISSIONS)."""
    return {"list": SUBMISSIONS}


# Answers queued by tests through `Debug/fault`, each used once.
QUEUED_FAULTS = []


def handle_debug_fault(args, ctx):
    """Test-only, not JMAP: the next call of `method` whose arguments contain the text
    `match` (an id, so that no other test's call is hit) gets `respond` as its answer, a
    `[name, args]` pair. With `applied` the call still takes effect first - as when only
    the answer goes wrong."""
    QUEUED_FAULTS.append(args)
    return {}


def take_fault(method, args):
    for fault in QUEUED_FAULTS:
        if fault["method"] == method and fault["match"] in json.dumps(args):
            QUEUED_FAULTS.remove(fault)
            return fault
    return None


# PushSubscriptions by id. Registered only - the mock never pushes to their URLs.
PUSH_SUBSCRIPTIONS = {}


def handle_push_subscription_get(args, ctx):
    """PushSubscription/get (RFC 8620 §7.2.1): no accountId, and `url` is never returned."""
    ids = args.get("ids")
    found = [
        {"id": sid, "deviceClientId": sub["deviceClientId"], "expires": sub["expires"], "types": sub["types"]}
        for sid, sub in PUSH_SUBSCRIPTIONS.items() if ids is None or sid in ids
    ]
    return {"list": found, "notFound": [sid for sid in ids or [] if sid not in PUSH_SUBSCRIPTIONS]}


def handle_push_subscription_set(args, ctx):
    """PushSubscription/set (RFC 8620 §7.2.2), without the verification handshake."""
    created, not_created, updated, not_updated = {}, {}, {}, {}
    destroyed, not_destroyed = [], {}
    for key, obj in (args.get("create") or {}).items():
        if not obj.get("deviceClientId") or not str(obj.get("url", "")).startswith("https://"):
            not_created[key] = {"type": "invalidProperties", "properties": ["deviceClientId", "url"]}
            continue
        COUNTERS["push"] += 1
        sid = f"push-{COUNTERS['push']}"
        PUSH_SUBSCRIPTIONS[sid] = {
            "deviceClientId": obj["deviceClientId"], "url": obj["url"],
            "types": obj.get("types"), "expires": obj.get("expires"),
        }
        created[key] = {"id": sid, "expires": obj.get("expires")}
    for sid, patch in (args.get("update") or {}).items():
        if sid not in PUSH_SUBSCRIPTIONS:
            not_updated[sid] = {"type": "notFound"}
            continue
        if "expires" in patch:
            PUSH_SUBSCRIPTIONS[sid]["expires"] = patch["expires"]
        updated[sid] = None
    for sid in args.get("destroy") or []:
        if PUSH_SUBSCRIPTIONS.pop(sid, None) is None:
            not_destroyed[sid] = {"type": "notFound"}
        else:
            destroyed.append(sid)
    return {
        "created": created, "notCreated": not_created, "updated": updated, "notUpdated": not_updated,
        "destroyed": destroyed, "notDestroyed": not_destroyed,
    }


METHODS = {
    "Debug/fault": handle_debug_fault,
    "Debug/submissions": handle_debug_submissions,
    "Debug/faults": handle_debug_faults,
    "Mailbox/get": handle_mailbox_get,
    "Mailbox/set": handle_mailbox_set,
    "Mailbox/changes": handle_mailbox_changes,
    "Email/changes": handle_email_changes,
    "Email/query": handle_email_query,
    "Email/get": handle_email_get,
    "Email/set": handle_email_set,
    "Email/import": handle_email_import,
    "Thread/get": handle_thread_get,
    "Identity/get": handle_identity_get,
    "EmailSubmission/get": handle_submission_get,
    "EmailSubmission/query": handle_submission_query,
    "EmailSubmission/set": handle_submission_set,
    "PushSubscription/get": handle_push_subscription_get,
    "PushSubscription/set": handle_push_subscription_set,
}
