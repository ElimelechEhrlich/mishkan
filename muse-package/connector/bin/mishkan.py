#!/usr/bin/env python3
"""Client for the Mishkan Muse Edge Functions (read and full access).

Usage:
    python3 mishkan.py <action> [params-json]
    python3 mishkan.py upload_attachment <item_id> <file>
    python3 mishkan.py upload_picture <entity_id> <image>
    python3 mishkan.py download_attachment <attachment_id> <output-file>
    python3 mishkan.py download_picture <entity_id> <output-file>

Read actions work with a read or full key. Write actions require a full
key and a client_request_id; when params omit it, a fresh UUID is added.
File actions go to the muse-files function. Signed URLs are used inside
this helper and never printed. The API key is supplied by Muse's secure
credential store as a surrogate; it never appears here or in arguments.
"""

import json
import mimetypes
import os
import sys
import urllib.error
import urllib.request
import uuid

sys.path.insert(0, "/opt/muse/skills/custom-connector-setup/bin")
from dynamic_credentials import add_surrogate_to_request, read_json_response

BASE = "https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1"
HOST = "klvcksqvhchbuuvjphyu.supabase.co"

READ_ACTIONS = {
    "overview", "list_items", "search_items", "get_item", "list_entities",
    "shopping_list", "list_members", "list_history", "list_deleted_items",
    "list_departments", "list_staples", "get_entity",
    # Stage 4 file reads (muse-files)
    "get_attachment_url", "get_entity_picture_url",
}

WRITE_ACTIONS = {
    # Stage 1: items, history, undo
    "create_item", "update_item", "move_item", "complete_item",
    "reopen_item", "delete_item", "restore_item", "duplicate_item",
    "convert_item", "undo_action", "batch",
    # Stage 2: reminders, repeats, occurrences, Google Calendar
    "add_reminder", "update_reminder", "delete_reminder",
    "snooze_reminder", "cancel_snooze", "set_repeat", "stop_repeat",
    "resume_repeat", "complete_occurrence", "skip_occurrence",
    "move_occurrence", "unmark_occurrence", "unmove_occurrence",
    "set_google_calendar", "set_calendar_feed",
    "create_appointment_series",
    # Stage 3: debts, shopping, entities and domains, item details
    "create_debt", "update_debt", "pay_debt_month", "skip_debt_month",
    "add_debt_payment", "delete_debt_payment", "close_debt",
    "reopen_debt", "add_shopping_items", "choose_department",
    "add_department", "rename_department", "delete_department",
    "order_departments", "rename_staple", "delete_staple",
    "merge_staples", "unmerge_staple", "mark_staples_apart",
    "create_shopping_run", "create_entity", "update_entity",
    "delete_entity", "create_domain", "update_domain", "delete_domain",
    "create_list", "delete_list", "add_list_value", "delete_list_value",
    "add_item_data", "update_item_data", "delete_item_data",
    "move_item_data", "add_tracker_entry", "update_tracker_entry",
    "delete_tracker_entry", "add_condition", "add_dependency",
    "set_condition_met", "delete_prerequisite",
    # Stage 4 file writes (muse-files)
    "create_attachment_upload", "complete_attachment_upload",
    "create_picture_upload", "complete_picture_upload",
    "delete_attachment", "delete_entity_picture",
}

FILE_ACTIONS = {
    "get_attachment_url", "get_entity_picture_url",
    "create_attachment_upload", "complete_attachment_upload",
    "create_picture_upload", "complete_picture_upload",
    "delete_attachment", "delete_entity_picture",
}

ACTIONS = READ_ACTIONS | WRITE_ACTIONS
COMMANDS = {"upload_attachment", "upload_picture",
            "download_attachment", "download_picture"}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        raise RuntimeError("redirect refused, verify the endpoint")


def call(action, params):
    """One API call. Returns (status, payload)."""
    params = dict(params)
    payload = {"action": action, "params": params}
    if action in WRITE_ACTIONS:
        payload["client_request_id"] = (
            params.pop("client_request_id", None) or str(uuid.uuid4()))
        payload["params"] = params
    endpoint = BASE + ("/muse-files" if action in FILE_ACTIONS else "/muse")
    request = urllib.request.Request(
        endpoint, data=json.dumps(payload).encode("utf-8"), method="POST",
        headers={"Content-Type": "application/json"})
    add_surrogate_to_request(request, "custom.mishkan", allowed_hosts=[HOST])
    try:
        with urllib.request.build_opener(NoRedirect()).open(
                request, timeout=30) as response:
            return response.status, read_json_response(response)
    except urllib.error.HTTPError as error:
        try:
            return error.code, json.loads(
                error.read().decode("utf-8", "replace"))
        except Exception:
            return error.code, {}


def emit(status, payload):
    if 200 <= status < 300:
        print(json.dumps(payload, ensure_ascii=False))
        return 0
    print(json.dumps({"error": "http_error", "status": status,
                      "body": payload}, ensure_ascii=False))
    return 1


def picture_bytes(path):
    """A small square JPEG, as the app makes in the browser (320x320)."""
    from PIL import Image, ImageOps
    with Image.open(path) as image:
        image = ImageOps.exif_transpose(image).convert("RGB")
        image = ImageOps.fit(image, (320, 320))
        import io
        buffer = io.BytesIO()
        image.save(buffer, "JPEG", quality=85)
        return buffer.getvalue()


def upload(kind, owner_id, path):
    if kind == "picture":
        data = picture_bytes(path)
        file_name = os.path.splitext(os.path.basename(path))[0] + ".jpg"
        content_type = "image/jpeg"
        create, complete = "create_picture_upload", "complete_picture_upload"
        params = {"entity_id": owner_id, "file_name": file_name,
                  "content_type": content_type, "size": len(data)}
    else:
        with open(path, "rb") as handle:
            data = handle.read()
        file_name = os.path.basename(path)
        content_type = mimetypes.guess_type(file_name)[0] or \
            "application/octet-stream"
        create, complete = ("create_attachment_upload",
                            "complete_attachment_upload")
        params = {"item_id": owner_id, "file_name": file_name,
                  "content_type": content_type, "size": len(data)}
    status, payload = call(create, params)
    if not 200 <= status < 300:
        return emit(status, payload)
    info = payload.get("data", {})
    upload_info = info.get("upload", {})
    request = urllib.request.Request(
        upload_info["url"], data=data,
        method=upload_info.get("method", "PUT"),
        headers=upload_info.get("headers", {"Content-Type": content_type}))
    try:
        with urllib.request.build_opener(NoRedirect()).open(
                request, timeout=120) as response:
            response.read()
    except urllib.error.HTTPError as error:
        print(json.dumps({"error": "upload_failed",
                          "status": error.code}, ensure_ascii=False))
        return 1
    status, payload = call(complete, {"upload_id": info["upload_id"]})
    return emit(status, payload)


def download(kind, owner_id, out_path):
    if kind == "picture":
        status, payload = call("get_entity_picture_url",
                               {"entity_id": owner_id})
    else:
        status, payload = call("get_attachment_url", {"id": owner_id})
    if not 200 <= status < 300:
        return emit(status, payload)
    url = payload.get("data", {}).get("url")
    request = urllib.request.Request(url, method="GET")
    with urllib.request.build_opener(NoRedirect()).open(
            request, timeout=120) as response:
        data = response.read()
    with open(out_path, "wb") as handle:
        handle.write(data)
    meta = {k: v for k, v in payload.get("data", {}).items() if k != "url"}
    print(json.dumps({"saved_to": out_path, "bytes": len(data),
                      "file": meta}, ensure_ascii=False))
    return 0


def main() -> int:
    if len(sys.argv) < 2:
        print(json.dumps({"error": "usage", "actions": sorted(ACTIONS),
                          "commands": sorted(COMMANDS)},
                         ensure_ascii=False))
        return 2
    name = sys.argv[1]
    try:
        if name in COMMANDS:
            if len(sys.argv) != 4:
                print(json.dumps({"error": "usage",
                                  "command": f"{name} <id> <file>"}))
                return 2
            kind = "picture" if name.endswith("picture") else "attachment"
            if name.startswith("upload"):
                return upload(kind, sys.argv[2], sys.argv[3])
            return download(kind, sys.argv[2], sys.argv[3])
        if name not in ACTIONS:
            print(json.dumps({"error": "usage", "actions": sorted(ACTIONS),
                              "commands": sorted(COMMANDS)},
                             ensure_ascii=False))
            return 2
        params = {}
        if len(sys.argv) > 2:
            params = json.loads(sys.argv[2])
            if not isinstance(params, dict):
                raise ValueError("params must be a JSON object")
        status, payload = call(name, params)
        return emit(status, payload)
    except (ValueError, json.JSONDecodeError) as error:
        print(json.dumps({"error": "bad_params", "detail": str(error)}))
        return 2
    except Exception as error:  # credential missing, network, file, ...
        print(json.dumps({"error": "request_failed",
                          "detail": str(error)}, ensure_ascii=False))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
