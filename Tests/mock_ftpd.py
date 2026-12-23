#!/usr/bin/env python3
"""最小 FTP 服务器，仅用于验证 PhoneFiles 的 FTPClient 协议实现。
支持 USER/PASS/TYPE/FEAT/PWD/PASV/EPSV/LIST/MLSD/CWD/CDUP/SIZE/QUIT。
每个连接把收发的命令打印到 stdout，便于对照客户端行为。"""
import socket
import threading
import sys

HOST = "127.0.0.1"
PORT = 2121
# 加 --recursive-rmd 启动可模拟 SwiFTP：RMD 直接递归删除非空目录
RECURSIVE_RMD = "--recursive-rmd" in sys.argv

FILES = {
    "/": [
        ("type=dir;modify=20261214120000;", "DCIM"),
        ("type=dir;modify=20261214120000;", "Download"),
        ("type=file;size=1024;modify=20261214120000;", "note.txt"),
        ("type=file;size=2097152;modify=20261213100000;", "video.mp4"),
    ],
    "/DCIM": [
        ("type=dir;modify=20261214120000;", "100CANON"),
        ("type=file;size=4096;modify=20261212100000;", "IMG_0001.jpg"),
    ],
    "/DCIM/100CANON": [
        ("type=file;size=2048;modify=20261212100000;", "IMG_0002.jpg"),
    ],
}


class Session(threading.Thread):
    def __init__(self, conn):
        super().__init__(daemon=True)
        self.conn = conn
        self.cwd = "/"
        self.pasv = None
        self.data_conn = None

    def send(self, text):
        print(f"  -> {text}", flush=True)
        self.conn.sendall((text + "\r\n").encode("utf-8"))

    def run(self):
        try:
            self.send("220 MockFTP ready")
            buf = b""
            while True:
                chunk = self.conn.recv(4096)
                if not chunk:
                    break
                buf += chunk
                while b"\r\n" in buf:
                    line, buf = buf.split(b"\r\n", 1)
                    cmd = line.decode("utf-8", "replace")
                    print(f"  <- {cmd}", flush=True)
                    if not self.handle(cmd):
                        return
        except Exception as e:
            print(f"  !! session error: {e}", flush=True)
        finally:
            try:
                self.conn.close()
            except Exception:
                pass

    def handle(self, line):
        parts = line.split(" ", 1)
        cmd = parts[0].upper()
        arg = parts[1] if len(parts) > 1 else ""

        if cmd == "USER":
            self.send("331 Password required")
        elif cmd == "PASS":
            self.send("230 Logged in")
        elif cmd == "TYPE":
            self.send("200 Type set")
        elif cmd == "FEAT":
            self.send("211-Features:")
            self.send(" MLSD")
            self.send(" SIZE")
            self.send("UTF8")
            self.send("211 End")
        elif cmd == "PWD":
            self.send(f'257 "{self.cwd}" is current directory')
        elif cmd == "CWD":
            target = arg if arg.startswith("/") else self.cwd.rstrip("/") + "/" + arg
            if target in FILES:
                self.cwd = target
                self.send("250 Directory changed")
            else:
                self.send("550 No such directory")
        elif cmd == "CDUP":
            self.cwd = "/" if self.cwd == "/" else self.cwd.rsplit("/", 1)[0] or "/"
            self.send("250 Directory changed")
        elif cmd == "SIZE":
            name = arg.split("/")[-1]
            found = next((f for f in FILES.get(self.cwd, []) if f[2] == name), None)
            if found and "size" in found[1]:
                size = found[1].split("size=")[1].split(";")[0]
                self.send(f"213 {size}")
            else:
                self.send("550 Not found")
        elif cmd in ("PASV", "EPSV"):
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.bind((HOST, 0))
            s.listen(1)
            p = s.getsockname()[1]
            self.pasv = s
            if cmd == "EPSV":
                self.send(f"229 Entering Extended Passive Mode (|||{p}|)")
            else:
                self.send(f"227 Entering Passive Mode (127,0,0,1,{p // 256},{p % 256})")
        elif cmd in ("LIST", "MLSD", "NLST"):
            if not self.pasv:
                self.send("425 Use PASV first")
                return True
            self.send("150 Opening data connection")
            self.data_conn, _ = self.pasv.accept()
            self.pasv.close()
            self.pasv = None
            entries = FILES.get(self.cwd, [])
            if cmd == "MLSD":
                payload = "".join(f"{facts} {name}\r\n" for facts, name in entries)
            else:
                payload = "".join(
                    f"-rw-r--r-- 1 u u {extract_size(facts)} Dec 14 12:00 {name}\r\n"
                    for facts, name in entries
                )
            self.data_conn.sendall(payload.encode("utf-8"))
            self.data_conn.close()
            self.data_conn = None
            self.send("226 Transfer complete")
        elif cmd == "RETR":
            if not self.pasv:
                self.send("425 Use PASV first")
                return True
            self.send("150 Opening data connection")
            self.data_conn, _ = self.pasv.accept()
            self.pasv.close()
            self.pasv = None
            self.data_conn.sendall(b"hello from mock ftp server\n")
            self.data_conn.close()
            self.data_conn = None
            self.send("226 Transfer complete")
        elif cmd == "STOR":
            if not self.pasv:
                self.send("425 Use PASV first")
                return True
            self.send("150 Opening data connection")
            self.data_conn, _ = self.pasv.accept()
            self.pasv.close()
            self.pasv = None
            self.data_conn.settimeout(8)
            total = 0
            try:
                while True:
                    d = self.data_conn.recv(65536)
                    if not d:
                        break
                    total += len(d)
            except socket.timeout:
                print("  !! STOR data timeout: client never closed data connection (no FIN)", flush=True)
            self.data_conn.close()
            self.data_conn = None
            print(f"  <- STOR received {total} bytes", flush=True)
            self.send("226 Transfer complete")
        elif cmd == "DELE":
            parent, name = split_path(self.cwd, arg)
            entries = FILES.get(parent, [])
            remaining = [e for e in entries if e[1] != name]
            if len(remaining) == len(entries) or any(e[1] == name and "dir" in e[0] for e in entries):
                self.send("550 No such file")
            else:
                FILES[parent] = remaining
                self.send("250 File deleted")
        elif cmd == "RMD":
            target = resolve_path(self.cwd, arg)
            if target not in FILES:
                self.send("550 No such directory")
            elif RECURSIVE_RMD:
                prefix = target + "/"
                for key in [k for k in FILES if k == target or k.startswith(prefix)]:
                    del FILES[key]
                parent, name = split_path(self.cwd, arg)
                FILES[parent] = [e for e in FILES.get(parent, []) if e[1] != name]
                self.send("250 Removed directory")
            elif any(e[1] not in (".", "..") for e in FILES[target]):
                self.send("550 Directory not empty")
            else:
                del FILES[target]
                parent, name = split_path(self.cwd, arg)
                FILES[parent] = [e for e in FILES.get(parent, []) if e[1] != name]
                self.send("250 Directory removed")
        elif cmd == "MKD":
            target = resolve_path(self.cwd, arg)
            parent, name = split_path(self.cwd, arg)
            if target in FILES:
                self.send("550 Already exists")
            else:
                FILES[target] = []
                FILES.setdefault(parent, []).append(("type=dir;modify=20261214120000;", name))
                self.send(f'257 "{target}" created')
        elif cmd == "QUIT":
            self.send("221 Goodbye")
            return False
        else:
            self.send(f"200 OK ({cmd})")
        return True


def resolve_path(cwd, arg):
    if arg.startswith("/"):
        target = arg
    else:
        target = cwd.rstrip("/") + "/" + arg
    if len(target) > 1 and target.endswith("/"):
        target = target.rstrip("/")
    return target


def split_path(cwd, arg):
    target = resolve_path(cwd, arg)
    if "/" not in target:
        return "/", target
    parent, name = target.rsplit("/", 1)
    return (parent or "/"), name


def extract_size(facts):
    if "size=" in facts:
        return facts.split("size=")[1].split(";")[0]
    return "0"


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((HOST, PORT))
    srv.listen(10)
    print(f"MockFTP listening on {HOST}:{PORT}", flush=True)
    while True:
        conn, _ = srv.accept()
        print("client connected", flush=True)
        Session(conn).start()


if __name__ == "__main__":
    main()
