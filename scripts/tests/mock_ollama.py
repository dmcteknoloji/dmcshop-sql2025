#!/usr/bin/env python3
"""Test icin sahte Ollama /api/embeddings ucu.

Kullanim: mock_ollama.py PORT SAYAC_DOSYASI [BASARILI_ISTEK_SAYISI]
- Ilk BASARILI_ISTEK_SAYISI istege 1024 boyutlu vektor doner, sonrakilere 500.
- Sayi verilmezse hepsine vektor doner. 0 verilirse hepsine 500.
- SAYAC_DOSYASI her istekte toplam istek sayisiyla yeniden yazilir.
"""
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port = int(sys.argv[1])
counter_file = sys.argv[2]
ok_limit = int(sys.argv[3]) if len(sys.argv) > 3 else None
lock = threading.Lock()
state = {"n": 0}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def read_body(self):
        # .NET istemcisi govdeyi Content-Length ile de, chunked de gonderebilir.
        # Okunmayan bayt kalirsa keep-alive baglantisinda sonraki istek bozulur.
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            while True:
                size = int(self.rfile.readline().strip() or b"0", 16)
                if size == 0:
                    self.rfile.readline()
                    break
                self.rfile.read(size)
                self.rfile.readline()
        else:
            self.rfile.read(int(self.headers.get("Content-Length", 0)))

    def do_POST(self):
        self.read_body()
        if self.path == "/api/chat":
            body = json.dumps({"message": {"role": "assistant", "content": "Sahte yanit"}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        with lock:
            state["n"] += 1
            n = state["n"]
            with open(counter_file, "w") as f:
                f.write(str(n))
        if ok_limit is not None and n > ok_limit:
            body = b'{"error":"model not found (sahte hata)"}'
            self.send_response(500)
        else:
            vec = [((n * 31 + i) % 97) / 97.0 + 0.01 for i in range(1024)]
            body = json.dumps({"embedding": vec}).encode()
            self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


class Server(ThreadingHTTPServer):
    request_queue_size = 256  # varsayilan 5, eszamanli baglantida reset aliniyor
    daemon_threads = True


# MOCK_BIND=0.0.0.0 verilirse konteynerlerden de erisilir (varsayilan yalniz yerel)
Server((os.environ.get("MOCK_BIND", "127.0.0.1"), port), Handler).serve_forever()
