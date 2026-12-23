"""A small stand-in for Cloudflare R2 on this Mac. Checks every signature with Amazon's own library.
Prints its port. Made-up key: test-id / test-secret."""
import hashlib, http.server, urllib.parse
from botocore.auth import S3SigV4Auth
from botocore.awsrequest import AWSRequest
from botocore.credentials import Credentials

files, KEY = {}, Credentials("test-id", "test-secret")

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def answer(self, status, body=b"", **headers):
        self.send_response(status)
        for k, v in headers.items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(body))); self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)
    def handle_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        auth = dict(p.strip().split("=", 1) for p in self.headers["Authorization"].split(" ", 1)[1].split(","))
        signed = auth["SignedHeaders"].split(";")
        if hashlib.sha256(body).hexdigest() != self.headers["x-amz-content-sha256"]: return self.answer(400)
        request = AWSRequest(self.command, f"http://{self.headers['Host']}{self.path}", headers={h: self.headers[h] for h in signed}, data=body)
        request.context["timestamp"] = self.headers["x-amz-date"]
        signer = S3SigV4Auth(KEY, "s3", "auto")
        text = signer.string_to_sign(request, signer.canonical_request(request))
        if signer.signature(text, request) != auth["Signature"]: return self.answer(403)
        path, _, query = self.path.partition("?")
        path = urllib.parse.unquote(path)
        if not path.startswith("/passrat"): return self.answer(404)
        name = path[len("/passrat/"):]
        if name == "passrat/moved": return self.answer(307, Location="http://127.0.0.1:1/")
        if self.command == "GET" and not name:
            prefix = urllib.parse.parse_qs(query).get("prefix", [""])[0]
            return self.answer(200, ("<R>" + "".join(f"<Contents><Key>{k}</Key></Contents>" for k in sorted(files) if k.startswith(prefix)) + "</R>").encode())
        if self.command == "PUT": files[name] = body; return self.answer(200)
        if self.command == "DELETE": files.pop(name, None); return self.answer(204)
        if name not in files: return self.answer(404)
        tag = '"' + hashlib.md5(files[name]).hexdigest() + '"'
        if self.headers.get("If-None-Match") == tag: return self.answer(304)
        self.answer(200, files[name], ETag=tag)
    do_GET = do_PUT = do_DELETE = do_HEAD = handle_any

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
