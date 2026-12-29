"""A stand-in for Lifna and its object storage, so transfers are tested over real HTTP.

Settings are read from environment variables:
  FAKE_TYPE            environment type (default: staging)
  FAKE_ACCEPTS         "0" when the environment refuses uploads
  FAKE_PART_BYTES      size of an upload part (default: 10)
  FAKE_DROP_PART       number of a part that storage refuses until the file "storage-up" exists
  FAKE_RESULT          final status of a transfer (default: complete)
  FAKE_ARCHIVE         file served for downloads
"""
import hashlib
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

root = sys.argv[1]
part_bytes = int(os.environ.get("FAKE_PART_BYTES", "10"))
transfers = {}
base = ""


class Lifna(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, body, status=200):
        payload = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def handle_request(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        with open(os.path.join(root, "requests.log"), "a") as log:
            log.write(f"{self.command} {self.path} auth={'yes' if self.headers.get('Authorization') else 'no'}\n")
        if self.path.startswith("/storage/"):
            return self.storage(body)
        if self.headers.get("Authorization") != "Bearer lft_test_secret":
            return self.answer({"message": "Invalid Lifna local access token."}, 401)
        path = self.path.split("/environments/develop", 1)[1]
        if path == "":
            return self.answer({"environment": {
                "type": os.environ.get("FAKE_TYPE", "staging"),
                "transfers": os.environ.get("FAKE_TRANSFERS", "1") == "1",
                "backs_up_first": os.environ.get("FAKE_BACKS_UP", "1") == "1",
                "accepts_uploads": os.environ.get("FAKE_ACCEPTS", "1") == "1",
            }})
        if self.command == "POST" and path == "/transfers":
            asked = json.loads(body)
            transfer = {"id": f"t{len(transfers) + 1}", "asked": asked, "status": "uploading", "polls": 0, "parts": {}}
            if asked["direction"] == "pull":
                transfer["status"] = "working"
            transfers[transfer["id"]] = transfer
            with open(os.path.join(root, "asked.json"), "w") as file:
                json.dump(asked, file)
            return self.answer(self.payload(transfer), 201)
        transfer = transfers.get(path.split("/")[2])
        if transfer is None:
            return self.answer({"message": "Unknown transfer."}, 404)
        if path.endswith("/complete"):
            transfer["status"] = "working"
            kind = next(iter(transfer["asked"]["archives"]))
            data = b"".join(transfer["parts"][number] for number in sorted(transfer["parts"]))
            with open(os.path.join(root, "received"), "wb") as file:
                file.write(data)
            if hashlib.sha256(data).hexdigest() != transfer["asked"]["archives"][kind]["sha256"]:
                return self.answer({"message": "Wrong contents."}, 422)
            return self.answer(self.payload(transfer), 202)
        if self.command == "GET" and transfer["status"] == "working":
            transfer["polls"] += 1
            if transfer["polls"] > 1:
                transfer["status"] = os.environ.get("FAKE_RESULT", "complete")
        return self.answer(self.payload(transfer))

    do_GET = do_POST = do_PUT = do_DELETE = handle_request

    def payload(self, transfer):
        body = {"id": transfer["id"], "status": transfer["status"], "message": f"It is {transfer['status']}."}
        if transfer["asked"]["direction"] == "pull":
            body["scrubbed"] = True
            if transfer["status"] == "complete":
                kind = transfer["asked"]["kinds"][0]
                with open(os.environ["FAKE_ARCHIVE"], "rb") as file:
                    data = file.read()
                body["downloads"] = {kind: {"url": f"{base}/storage/copy", "sha256": hashlib.sha256(data).hexdigest()}}
        elif transfer["status"] == "uploading":
            body["uploads"] = {}
            for kind, archive in transfer["asked"]["archives"].items():
                parts = []
                for number, start in enumerate(range(0, archive["bytes"], part_bytes), 1):
                    if number not in transfer["parts"]:
                        size = min(part_bytes, archive["bytes"] - start)
                        url = f"{base}/storage/{transfer['id']}/{number}?sig=a%2Fb&x=1"
                        parts.append({"number": number, "bytes": size, "url": url})
                body["uploads"][kind] = {"part_bytes": part_bytes, "parts": parts}
        return body

    def storage(self, body):
        if self.command == "GET":
            with open(os.environ["FAKE_ARCHIVE"], "rb") as file:
                data = file.read()
            if os.environ.get("FAKE_DAMAGED"):
                data = data[:-1] + b"?"
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return None
        _, _, transfer, number = self.path.split("?")[0].split("/")
        if number == os.environ.get("FAKE_DROP_PART") and not os.path.exists(os.path.join(root, "storage-up")):
            return self.answer({}, 403)
        transfers[transfer]["parts"][int(number)] = body
        return self.answer({})


server = ThreadingHTTPServer(("127.0.0.1", 0), Lifna)
base = f"http://127.0.0.1:{server.server_port}"
with open(os.path.join(root, "address.tmp"), "w") as file:
    file.write(base)
os.rename(os.path.join(root, "address.tmp"), os.path.join(root, "address"))
server.serve_forever()
