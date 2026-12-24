#!/usr/bin/env python3
"""Minimal 1Password Connect stub for the docker_compose role test.

Serves just enough of the Connect API for onepassword.connect.field_info:
GET /v1/vaults, item lookup by title, item by id. The token is ignored.
The second field has an empty value so the role's empty-value guard can be
exercised.
"""
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

VAULT = {"id": "stub-vault-id", "name": "stub-vault"}
ITEM = {
    "id": "stub-item-id",
    "title": "stub-item",
    "fields": [
        {"id": "f1", "type": "CONCEALED", "label": "STUB_FIELD",
         "value": "stub-secret-value"},
        {"id": "f2", "type": "CONCEALED", "label": "STUB_EMPTY_FIELD",
         "value": ""},
    ],
}


class Handler(BaseHTTPRequestHandler):
    def _json(self, payload):
        body = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/v1/vaults":
            self._json([VAULT])
        elif re.fullmatch(r"/v1/vaults/[^/]+/items", path):
            self._json([{"id": ITEM["id"], "title": ITEM["title"]}])
        elif re.fullmatch(r"/v1/vaults/[^/]+/items/[^/]+", path):
            self._json(ITEM)
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):
        pass  # keep the harness output clean


if __name__ == "__main__":
    HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()