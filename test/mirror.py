# For worker.sh: an HTTP proxy with the user "scan" and the password "a#b" on port 3128, and a mirror of the signatures with TLS
# on port 8443. Both write their requests to the log.
import base64, functools, http.server, socket, ssl, threading


class Mirror(http.server.SimpleHTTPRequestHandler):
    def log_request(self, code="-", size="-"):
        print("mirror", int(code), self.path, flush=True)


class Proxy(http.server.BaseHTTPRequestHandler):
    def do_CONNECT(self):
        ok = self.headers.get("Proxy-Authorization") == "Basic " + base64.b64encode(b"scan:a#b").decode()
        print("proxy", "ok" if ok else "wrong password", self.path, flush=True)
        if not ok:
            return self.send_error(407)
        host, port = self.path.rsplit(":", 1)
        with socket.create_connection((host, int(port)), 20) as server:
            self.send_response(200)
            self.end_headers()
            threading.Thread(target=copy, args=(self.connection, server), daemon=True).start()
            copy(server, self.connection)
        self.close_connection = True


def copy(a, b):
    try:
        while data := a.recv(65536):
            b.sendall(data)
        b.shutdown(socket.SHUT_WR)
    except OSError:
        pass


mirror = http.server.ThreadingHTTPServer(("", 8443), functools.partial(Mirror, directory="/mirror"))
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("/tls/tls.crt", "/tls/tls.key")
mirror.socket = tls.wrap_socket(mirror.socket, server_side=True)
threading.Thread(target=mirror.serve_forever, daemon=True).start()
http.server.ThreadingHTTPServer(("", 3128), Proxy).serve_forever()
