import argparse
import http.client
http.client._MAX_HEADERS = 1000
from http.server import HTTPServer, BaseHTTPRequestHandler
import socket
import threading
import time
import datetime
from urllib.parse import urlparse

class ChaosProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args) -> None:
        pass

    def _should_throttle(self, path: str) -> bool:
        return path.startswith("/remux") or path.startswith("/media")

    def do_GET(self) -> None:
        self._handle_request()

    def do_POST(self) -> None:
        self._handle_request()

    def do_PUT(self) -> None:
        self._handle_request()

    def do_DELETE(self) -> None:
        self._handle_request()

    def do_HEAD(self) -> None:
        self._handle_request()

    def do_OPTIONS(self) -> None:
        self._handle_request()

    def do_PATCH(self) -> None:
        self._handle_request()

    def _handle_request(self) -> None:
        start_time = time.time()
        parsed_url = urlparse(self.path)
        path_only = parsed_url.path
        clean_path = path_only

        # Commande de mesure : POST /_chaos/cut?for=5 coupe les flux média.
        if clean_path == "/_chaos/cut":
            for_s = float(parsed_url.query and dict(
                q.split("=", 1) for q in parsed_url.query.split("&") if "=" in q
            ).get("for", self.server.down_for_s) or self.server.down_for_s)
            self.server.down_until = time.time() + for_s
            body = f"cut {for_s}\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        is_ws = self.headers.get("Upgrade", "").lower() == "websocket" or "upgrade" in self.headers.get("Connection", "").lower()
        throttled = self._should_throttle(clean_path)

        server_state = self.server

        if throttled and server_state.down_until > time.time():
            try:
                self.connection.close()
            except Exception:
                pass
            return

        if server_state.delay_ms > 0:
            time.sleep(server_state.delay_ms / 1000.0)

        target_host, target_port = server_state.target

        if is_ws:
            self._handle_websocket(target_host, target_port, start_time, clean_path)
            return

        req_body = b""
        content_length = self.headers.get("Content-Length")
        if content_length:
            try:
                length = int(content_length)
                if length > 0:
                    req_body = self.rfile.read(length)
            except ValueError:
                pass

        headers_dict = {}
        for header, value in self.headers.items():
            h_lower = header.lower()
            if h_lower == "host":
                headers_dict[header] = f"{target_host}:{target_port}"
            elif h_lower == "connection":
                headers_dict[header] = "close"
            else:
                headers_dict[header] = value

        try:
            conn = http.client.HTTPConnection(target_host, target_port, timeout=600)
            conn.request(self.command, self.path, body=req_body if req_body else None, headers=headers_dict)
            resp = conn.getresponse()
        except Exception:
            self.send_error(502, "Bad Gateway")
            self._log_request(clean_path, 502, 0, start_time)
            return

        status_code = resp.status
        self.send_response(status_code)

        content_type = ""
        for header, value in resp.headers.items():
            if header.lower() == "content-type":
                content_type = value
            if header.lower() not in ("transfer-encoding", "connection"):
                self.send_header(header, value)
        self.send_header("Connection", "close")
        self.end_headers()

        bytes_sent = 0
        chunk_size = 8192
        rate_bps = (server_state.rate_kbps * 1024) if (throttled and server_state.rate_kbps > 0) else 0
        cut_after = server_state.cut_after_s if throttled else 0

        stream_start = time.time()
        bucket = float(chunk_size)
        last_bucket_update = time.time()

        try:
            while True:
                if cut_after > 0 and (time.time() - stream_start) >= cut_after:
                    if throttled:
                        server_state.down_until = time.time() + server_state.down_for_s
                    try:
                        self.connection.close()
                    except Exception:
                        pass
                    break

                data = resp.read(chunk_size)
                if not data:
                    break

                if rate_bps > 0:
                    now = time.time()
                    elapsed = now - last_bucket_update
                    last_bucket_update = now
                    bucket += elapsed * rate_bps
                    max_bucket = float(chunk_size) * 2
                    if bucket > max_bucket:
                        bucket = max_bucket

                    required = float(len(data))
                    if bucket < required:
                        deficit = required - bucket
                        sleep_time = deficit / rate_bps
                        if sleep_time > 0:
                            time.sleep(sleep_time)
                        bucket = 0.0
                    else:
                        bucket -= required

                self.wfile.write(data)
                bytes_sent += len(data)
        except Exception:
            pass
        finally:
            try:
                conn.close()
            except Exception:
                pass

        self._log_request(clean_path, status_code, bytes_sent, start_time)

    def _handle_websocket(self, target_host: str, target_port: int, start_time: float, clean_path: str) -> None:
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.connect((target_host, target_port))
        except Exception:
            self.send_error(502, "Bad Gateway")
            self._log_request(clean_path, 502, 0, start_time)
            return

        req_lines = [f"{self.command} {self.path} HTTP/1.1"]
        for header, value in self.headers.items():
            if header.lower() == "host":
                req_lines.append(f"{header}: {target_host}:{target_port}")
            else:
                req_lines.append(f"{header}: {value}")
        req_lines.append("\r\n")
        raw_req = "\r\n".join(req_lines).encode("utf-8")

        try:
            s.sendall(raw_req)
        except Exception:
            s.close()
            self._log_request(clean_path, 502, 0, start_time)
            return

        client_sock = self.request

        client_sock.setblocking(False)
        s.setblocking(False)

        bytes_sent = 0

        def forward(source: socket.socket, destination: socket.socket, is_to_client: bool) -> int:
            nonlocal bytes_sent
            total_forwarded = 0
            while True:
                try:
                    data = source.recv(8192)
                    if not data:
                        break
                    destination.sendall(data)
                    if is_to_client:
                        total_forwarded += len(data)
                except BlockingIOError:
                    break
                except Exception:
                    break
            return total_forwarded

        running = True
        status_captured = 101

        def monitor():
            nonlocal running
            while running:
                rlist = [client_sock, s]
                try:
                    import select
                    readable, _, _ = select.select(rlist, [], [], 1.0)
                    for sock in readable:
                        if sock is client_sock:
                            data = client_sock.recv(8192)
                            if not data:
                                running = False
                                break
                            s.sendall(data)
                        elif sock is s:
                            data = s.recv(8192)
                            if not data:
                                running = False
                                break
                            client_sock.sendall(data)
                            nonlocal bytes_sent
                            bytes_sent += len(data)
                except Exception:
                    running = False
                    break

        t = threading.Thread(target=monitor, daemon=True)
        t.start()
        t.join()

        try:
            s.close()
        except Exception:
            pass

        self._log_request(clean_path, status_captured, bytes_sent, start_time)

    def _log_request(self, path: str, status: int, bytes_sent: int, start_time: float) -> None:
        duration_ms = int((time.time() - start_time) * 1000)
        iso_time = datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec='seconds')
        log_line = f"{iso_time} | {self.command} | {path} | {status} | {bytes_sent} bytes | {duration_ms} ms\n"
        
        server_state = self.server
        if server_state.log_file:
            try:
                with open(server_state.log_file, "a", encoding="utf-8") as f:
                    f.write(log_line)
            except Exception:
                pass


class ChaosProxyServer(HTTPServer):
    def __init__(self, server_address, handler_class, target, rate_kbps, delay_ms, cut_after_s, down_for_s, log_file):
        super().__init__(server_address, handler_class)
        self.target = target
        self.rate_kbps = rate_kbps
        self.delay_ms = delay_ms
        self.cut_after_s = cut_after_s
        self.down_for_s = down_for_s
        self.log_file = log_file
        self.down_until = 0.0


def parse_host_port(val: str) -> tuple[str, int]:
    parts = val.split(":")
    if len(parts) != 2:
        raise argparse.ArgumentTypeError("Format doit être HOST:PORT")
    host = parts[0]
    try:
        port = int(parts[1])
    except ValueError:
        raise argparse.ArgumentTypeError("Port invalide")
    return host, port


def main() -> None:
    parser = argparse.ArgumentParser(description="HTTP/1.1 Chaos Proxy")
    parser.add_argument("--listen", default="127.0.0.1:18080", type=parse_host_port)
    parser.add_argument("--target", required=True, type=parse_host_port)
    parser.add_argument("--rate-kbps", default=0, type=int)
    parser.add_argument("--delay-ms", default=0, type=int)
    parser.add_argument("--cut-after-s", default=0, type=int)
    parser.add_argument("--down-for-s", default=5, type=int)
    parser.add_argument("--log", default=None, type=str)

    args = parser.parse_args()

    print(f"proxy listen={args.listen[0]}:{args.listen[1]} target={args.target[0]}:{args.target[1]} rate={args.rate_kbps}kbps", flush=True)

    server = ChaosProxyServer(
        server_address=args.listen,
        handler_class=ChaosProxyHandler,
        target=args.target,
        rate_kbps=args.rate_kbps,
        delay_ms=args.delay_ms,
        cut_after_s=args.cut_after_s,
        down_for_s=args.down_for_s,
        log_file=args.log
    )

    server.allow_reuse_address = True
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
