#!/usr/bin/env python3
"""End-to-end test of a running Swirl server, speaking Wired 1.1 over TLS.

Usage: integration_test.py <host> <port> <admin-password> [<login-timeout> <transfer-timeout>]

The server should be freshly created (default accounts and folders) with
totalDownloads set to 1 so queueing can be exercised. To have the timeouts
checked as well, set loginTimeout and transferTimeout to a few seconds in
swirl.json and pass the same two numbers here.
"""
import hashlib
import os
import socket
import ssl
import sys
import time

EOT, FS, GS, RS = b"\x04", "\x1c", "\x1d", "\x1e"
HOST, PORT, ADMIN_PASSWORD = sys.argv[1], int(sys.argv[2]), sys.argv[3]
if len(sys.argv) not in (4, 6):
    sys.exit(__doc__)
LOGIN_TIMEOUT, TRANSFER_TIMEOUT = (int(sys.argv[4]), int(sys.argv[5])) if len(sys.argv) == 6 else (None, None)

failures = 0


def check(condition, label):
    global failures
    print(("  ok   " if condition else "  FAIL ") + label)
    if not condition:
        failures += 1


def tls_context():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def sha1(s):
    return hashlib.sha1(s.encode()).hexdigest()


def wired_checksum(data):
    return hashlib.sha1(data[:1048576]).hexdigest()


class Conn:
    def __init__(self, login="guest", password="", nick="tester", expect_login=True, send_login=True):
        raw = socket.create_connection((HOST, PORT), timeout=10)
        self.sock = tls_context().wrap_socket(raw)
        self.buf = b""
        self.id = None
        self.send("HELLO")
        self.server_info = self.expect(200)
        if self.server_info is None:
            return
        self.send("NICK", nick)
        self.send("STATUS", "testing")
        self.send("CLIENT", "TestClient/1.0 (Python; 3; any)")
        if not send_login:
            return
        self.send("USER", login)
        self.send("PASS", sha1(password) if password else "")
        if expect_login:
            msg = self.expect(201)
            self.id = int(msg[0])

    def send(self, name, *fields):
        line = name + (" " + FS.join(str(f) for f in fields) if fields else "")
        self.sock.sendall(line.encode() + EOT)

    def recv(self, timeout=5):
        self.sock.settimeout(timeout)
        while EOT not in self.buf:
            try:
                chunk = self.sock.recv(65536)
            except (socket.timeout, ssl.SSLError):
                return None
            if not chunk:
                return None
            self.buf += chunk
        frame, self.buf = self.buf.split(EOT, 1)
        text = frame.decode()
        code, _, rest = text.partition(" ")
        return int(code), (rest.split(FS) if rest else [])

    def expect(self, code, timeout=5):
        """Read messages until `code` arrives; returns its fields or None."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            msg = self.recv(max(0.1, deadline - time.time()))
            if msg is None:
                return None
            if msg[0] == code:
                return msg[1]
            self.last_skipped = msg
        return None

    def collect(self, item_code, done_code, timeout=5):
        items = []
        while True:
            msg = self.recv(timeout)
            if msg is None:
                return items, None
            if msg[0] == item_code:
                items.append(msg[1])
            elif msg[0] == done_code:
                return items, msg[1]

    def drain(self, wait=0.3):
        out = []
        while True:
            m = self.recv(wait)
            if m is None:
                return out
            out.append(m)

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass


def transfer_socket(key):
    raw = socket.create_connection((HOST, PORT + 1), timeout=10)
    s = tls_context().wrap_socket(raw)
    s.sendall(b"TRANSFER " + key.encode() + EOT)
    return s


def seconds_until_closed(sock, limit):
    """How long the server takes to close `sock`, or None if it is still open after `limit` seconds."""
    start = time.time()
    sock.settimeout(limit)
    try:
        while sock.recv(65536):
            pass
    except socket.timeout:
        return None
    except (ssl.SSLError, OSError):
        pass
    return time.time() - start


def download(conn, path, offset=0):
    conn.send("GET", path, offset)
    ready = conn.expect(400)
    s = transfer_socket(ready[2])
    data = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    s.close()
    return ready, data


def upload(conn, path, data, stop_after=None):
    conn.send("PUT", path, len(data), wired_checksum(data))
    msg = conn.recv()
    if msg[0] != 400:
        return msg
    offset = int(msg[1][1])
    s = transfer_socket(msg[1][2])
    end = len(data) if stop_after is None else stop_after
    s.sendall(data[offset:end])
    if stop_after is None:
        # Server closes the connection once the full size has arrived.
        s.settimeout(10)
        try:
            while s.recv(1024):
                pass
        except Exception:
            pass
    s.close()
    time.sleep(0.3)
    return msg


print("Login")
bad = Conn("admin", "wrong", expect_login=False)
check(bad.expect(510) is not None, "wrong password gives 510 Login Failed")
bad.close()

admin = Conn("admin", ADMIN_PASSWORD, nick="Admin")
check(admin.id is not None, f"admin logs in (id {admin.id})")
check(admin.server_info[1] == "1.1" and len(admin.server_info) == 7, "200 Server Information has 7 fields, protocol 1.1")

guest = Conn(nick="Guesty")
check(guest.id is not None, f"guest logs in with empty password (id {guest.id})")
join = admin.expect(302)
check(join is not None and join[1] == str(guest.id) and join[5] == "Guesty" and len(join) == 11,
      "admin sees 302 Client Join for guest with 11 fields")

print("Session")
guest.send("WHO", 1)
users, done = guest.collect(310, 311)
check(done == ["1"] and {u[5] for u in users} == {"Admin", "Guesty"}, "WHO 1 lists both users")
guest.send("PING")
check(guest.expect(202) == ["Pong"], "PING gives 202 Pong")
guest.send("BANNER")
check(guest.expect(203) is not None, "BANNER gives 203")
guest.send("PRIVILEGES")
p = guest.expect(602)
check(p is not None and len(p) == 23, "PRIVILEGES gives 23-field 602")
guest.send("FROBNICATE")
check(guest.expect(501) == ["Command Not Recognized"], "unknown command gives 501")
anon = Conn(expect_login=False, send_login=False)
anon.send("WHO", 1)
check(anon.expect(516) is not None, "commands before login give 516")
anon.close()
early = tls_context().wrap_socket(socket.create_connection((HOST, PORT), timeout=10))
early.sendall(b"NICK Nobody" + EOT + b"USER guest" + EOT + b"PASS" + EOT + b"WHO 1" + EOT + b"HELLO" + EOT)
early.settimeout(5)
check(early.recv(100).startswith(b"200 "), "commands before HELLO are ignored")
early.close()
guest.send("USER", "admin")
guest.send("CLIENT", "Other/9.9 (x; y; z)")
guest.send("PING")
guest.expect(202)
admin.send("INFO", guest.id)
info = admin.expect(308)
check(info is not None and info[5] == "guest" and info[8].startswith("TestClient/"),
      "USER and CLIENT after login change nothing")

print("Chat")
admin.drain()
guest.send("SAY", 1, "hello world")
check(admin.expect(300) == ["1", str(guest.id), "hello world"], "SAY reaches other user as 300")
check(guest.expect(300) is not None, "sender also receives its own 300")
guest.send("ME", 1, "waves")
check(admin.expect(301) == ["1", str(guest.id), "waves"], "ME gives 301")
guest.send("MSG", admin.id, "psst")
check(admin.expect(305) == [str(guest.id), "psst"], "MSG gives 305 to recipient")
guest.send("MSG", 9999, "nobody")
check(guest.expect(512) is not None, "MSG to unknown user gives 512")
guest.send("NICK", "Guest2")
s = admin.expect(304)
check(s is not None and s[4] == "Guest2" and len(s) == 6, "NICK change broadcasts 304 with status field")
guest.send("ICON", 3, "aW1hZ2U=")
check(admin.expect(340) == [str(guest.id), "aW1hZ2U="], "ICON with image gives 340")
guest.send("TOPIC", 1, "guest topic")
check(guest.expect(516) is not None, "guest without change-topic gets 516 on public TOPIC")
admin.send("TOPIC", 1, "left", "right")
t = admin.expect(341)
check(t is not None and t[5:] == ["left", "right"], "a topic is kept whole, like a chat line")
guest.expect(341)
admin.send("TOPIC", 1, "Welcome!")
t = guest.expect(341)
check(t is not None and t[0] == "1" and t[5] == "Welcome!" and len(t) == 6, "admin TOPIC broadcasts 341")
admin.send("BROADCAST", "attention")
check(guest.expect(309) == [str(admin.id), "attention"], "BROADCAST gives 309")
guest.send("BROADCAST", "nope")
check(guest.expect(516) is not None, "guest BROADCAST gives 516")

print("Private chat")
admin.drain(); guest.drain()
admin.send("PRIVCHAT")
chat = admin.expect(330)[0]
check(int(chat) > 1, f"PRIVCHAT creates chat {chat}")
others = []
for _ in range(24):
    admin.send("PRIVCHAT")
    others.append(admin.expect(330)[0])
check(all(1 < int(c) <= 2**31 - 1 for c in others + [chat]), "chat ids stay in the range a signed 32-bit client can read")
for c in others:
    admin.send("LEAVE", c)
guest.send("SAY", chat, "sneaky")
check(guest.expect(516) is not None, "non-member can't SAY into private chat")
guest.send("JOIN", chat)
check(guest.expect(516) is not None, "can't JOIN without an invitation")
admin.send("INVITE", guest.id, chat)
check(guest.expect(331) == [chat, str(admin.id)], "INVITE gives 331 to invitee")
admin.send("TOPIC", chat, "secret plans")
guest.send("JOIN", chat)
check(admin.expect(302) is not None, "JOIN gives 302 to chat members")
check(guest.expect(341) is not None, "joiner gets 341 chat topic")
guest.send("WHO", chat)
users, _ = guest.collect(310, 311)
check(len(users) == 2, "WHO on private chat lists 2 users")
admin.send("SAY", chat, "hi in private")
check(guest.expect(300) == [chat, str(admin.id), "hi in private"], "private SAY delivered")
guest.send("LEAVE", chat)
check(admin.expect(303) == [chat, str(guest.id)], "LEAVE gives 303")
admin.send("PRIVCHAT")
chat2 = admin.expect(330)[0]
admin.send("INVITE", guest.id, chat2)
guest.expect(331)
guest.send("DECLINE", chat2)
check(admin.expect(332) == [chat2, str(guest.id)], "DECLINE gives 332")

print("News")
guest.send("POST", "first post")
n = admin.expect(322)
check(n is not None and n[0] == "Guest2" and n[2] == "first post", "POST broadcasts 322")
admin.send("POST", "second post")
admin.expect(322)
guest.send("NEWS")
posts, done = guest.collect(320, 321)
check([p[2] for p in posts] == ["second post", "first post"] and done == ["Done"], "NEWS lists posts newest first")
guest.send("CLEARNEWS")
check(guest.expect(516) is not None, "guest CLEARNEWS gives 516")

print("Info")
guest.send("INFO", admin.id)
info = guest.expect(308)
check(info is not None and len(info) == 17 and info[4] == "Admin" and info[9].startswith("TLS"),
      "INFO gives 17-field 308 with cipher name")

print("Files")
admin.send("LIST", "/")
entries, done = admin.collect(410, 411)
names = {e[0]: e for e in entries}
check(set(names) == {"/Uploads", "/Drop Box"}, "LIST / shows Uploads and Drop Box")
check(names["/Uploads"][1] == "2" and names["/Drop Box"][1] == "3", "folder types 2 (uploads) and 3 (drop box)")
check(len(entries[0]) == 5, "410 has 1.1 created/modified fields")
guest.send("LIST", "/../../etc")
check(guest.expect(520) is not None, "path traversal gives 520")
guest.send("FOLDER", "/Top")
check(guest.expect(516) is not None, "guest can't create folders outside Uploads")
guest.send("FOLDER", "/Uploads/Stuff")
guest.send("LIST", "/Uploads")
entries, done = guest.collect(410, 411)
check(any(e[0] == "/Uploads/Stuff" for e in entries), "guest can create folder inside Uploads")
check(next((e[1] for e in entries if e[0] == "/Uploads/Stuff"), None) == "2", "a folder made in an uploads folder is one too")
check(int(done[1]) > 0, "411 reports free space where guest can upload")
guest.send("LIST", "/")
_, done = guest.collect(410, 411)
check(done[1] == "0", "411 reports 0 free space where guest can't upload")

small = os.urandom(200_000)
r = upload(guest, "/Uploads/small.bin", small)
check(r[0] == 400 and r[1][1] == "0", "PUT small file gives 400 at offset 0")
guest.send("STAT", "/Uploads/small.bin")
st = guest.expect(402)
check(st is not None and st[2] == str(len(small)) and st[5] == wired_checksum(small), "uploaded file has right size and checksum")
r = upload(guest, "/Uploads/small.bin", small)
check(r[0] == 521, "PUT onto existing file gives 521")
r = upload(guest, "/notallowed.bin", small)
check(r[0] == 516, "guest PUT outside Uploads gives 516")

_, data = download(guest, "/Uploads/small.bin")
check(data == small, "GET returns identical bytes")
ready, data = download(guest, "/Uploads/small.bin", 150_000)
check(ready[1] == "150000" and data == small[150_000:], "GET with offset resumes correctly")

print("Resumed upload")
big = os.urandom(3_000_000)
upload(guest, "/Uploads/big.bin", big, stop_after=1_500_000)
time.sleep(0.5)
guest.send("LIST", "/Uploads")
entries, _ = guest.collect(410, 411)
check(any(e[0] == "/Uploads/big.bin.WiredTransfer" for e in entries), "interrupted upload leaves .WiredTransfer file")
r = upload(guest, "/Uploads/big.bin", big)
check(r[0] == 400 and int(r[1][1]) >= 1_048_576, f"resumed PUT starts at offset {r[1][1] if r[0] == 400 else '?'}")
guest.send("STAT", "/Uploads/big.bin")
st = guest.expect(402)
check(st is not None and st[2] == str(len(big)), "resumed upload completes with full size")
_, data = download(admin, "/Uploads/big.bin")
check(data == big, "resumed upload content is intact")
other = os.urandom(3_000_000)
upload(guest, "/Uploads/mismatch.bin", other, stop_after=1_200_000)
time.sleep(0.5)
guest.send("PUT", "/Uploads/mismatch.bin", len(big), wired_checksum(big))
check(guest.expect(522) is not None, "resume with different content gives 522 Checksum Mismatch")
guest.send("PUT", "/Uploads/mismatch.bin", 1000, wired_checksum(other))
check(guest.expect(522) is not None, "PUT smaller than the existing partial file gives 522")
guest.send("LIST", "/Uploads")
entries, _ = guest.collect(410, 411)
check(any(e[0] == "/Uploads/mismatch.bin.WiredTransfer" and int(e[2]) == 1_200_000 for e in entries),
      "a refused PUT leaves the partial file alone")

print("Upload collisions")
put = ("PUT /Uploads/twice.bin" + FS + "1000" + FS).encode() + EOT
guest.sock.sendall(put + put)
replies = [m for m in guest.drain(1.0) if m[0] in (400, 521)]
check(sorted(m[0] for m in replies) == [400, 521], "two PUTs for one path in a row give one 400 and one 521")
guest.send("PUT", "/Uploads/TWICE.bin", 1000, "")
check(guest.expect(521) is not None, "PUT for a case variant of an upload in progress gives 521")
guest.send("PUT", "/Uploads/twice.bin.WiredTransfer", 1000, "")
check(guest.expect(521) is not None, "PUT onto the partial file of an upload in progress gives 521")
for ready in (m[1] for m in replies if m[0] == 400):
    s = transfer_socket(ready[2])
    s.sendall(b"x" * 1000)
    s.close()
time.sleep(0.3)

# A "/" joined to a neighbouring combining or prepending character is one
# character in a string, but still a separator in a path. FOLDER answers
# nothing when it works, so every probe must come back with an error.
guest.send("FOLDER", "/Uploads/a\u0600")
replies = []
for command in (("LIST", "/Uploads/a\u0600/.."), ("FOLDER", "/Uploads/a\u0600/.hidden"), ("FOLDER", "/Uploads/a\u0600/.wired"),
                ("FOLDER", "/Uploads/.\u0301x"), ("FOLDER", "/Uploads/\u200c.hidden"), ("FOLDER", "/Uploads/\ufeffx"),
                ("MOVE", "/Uploads/Stuff", "/Uploads/Stuff/\u0301x")):
    (admin if command[0] == "MOVE" else guest).send(*command)
    reply = (admin if command[0] == "MOVE" else guest).recv(2)
    replies.append(reply[0] if reply else None)
check(replies == [520] * 6 + [516], f"path components hidden in a character are still checked (got {replies})")

print("Drop box")
upload(guest, "/Drop Box/secret.txt", b"for admins only")
guest.send("LIST", "/Drop Box")
entries, _ = guest.collect(410, 411)
check(entries == [], "guest sees empty drop box listing")
admin.send("LIST", "/Drop Box")
entries, _ = admin.collect(410, 411)
check([e[0] for e in entries] == ["/Drop Box/secret.txt"], "admin sees drop box contents")
guest.send("LISTRECURSIVE", "/")
entries, done = guest.collect(410, 411)
paths = [e[0] for e in entries]
check(done is not None and done[0] == "/" and {"/Drop Box", "/Uploads", "/Uploads/Stuff", "/Uploads/small.bin"} <= set(paths)
      and paths.index("/Uploads") < paths.index("/Uploads/Stuff") and not any(p.startswith("/Drop Box/") for p in paths),
      "LISTRECURSIVE lists the whole tree, without what is in a drop box")
guest.send("FOLDER", "/Drop Box/Made")
guest.send("LISTRECURSIVE", "/Drop Box")
entries, done = guest.collect(410, 411)
check(entries == [] and done is not None and done[0] == "/Drop Box" and int(done[1]) > 0,
      "LISTRECURSIVE of a drop box is empty for who may only put things in")
admin.send("LISTRECURSIVE", "/Drop Box")
entries, done = admin.collect(410, 411)
check([e[:2] for e in entries] == [["/Drop Box/Made", "3"], ["/Drop Box/secret.txt", "0"]] and done is not None and done[0] == "/Drop Box",
      "LISTRECURSIVE of a drop box for who may look into it; a folder made in it is a drop box too")
admin.send("DELETE", "/Drop Box/Made")
time.sleep(0.3)
guest.send("LISTRECURSIVE", "/nowhere")
check(guest.expect(520) is not None, "LISTRECURSIVE of a missing folder gives 520")
guest.send("GET", "/Drop Box/secret.txt", 0)
existing = guest.recv()
guest.send("GET", "/Drop Box/nothing.txt", 0)
check(existing is not None and existing[0] == 520 and guest.recv() == existing,
      "guest gets the same 520 for a file in a drop box whether it exists or not")
admin.send("FOLDER", "/Drop Box/inner")
admin.send("LIST", "/Drop Box")
admin.collect(410, 411)
guest.send("LIST", "/Drop Box/inner")
inner = guest.collect(410, 411)
guest.send("LIST", "/Drop Box/nothing")
nothing = guest.collect(410, 411)
check(all(done is not None and entries == [] and int(done[1]) > 0 for entries, done in (inner, nothing)),
      "guest gets the same empty listing for a folder in a drop box whether it exists or not")
sizes = {}
for conn in (guest, admin):
    conn.send("LIST", "/")
    entries, _ = conn.collect(410, 411)
    sizes[conn] = next((e[2] for e in entries if e[0] == "/Drop Box"), None)
check(sizes[guest] == "0" and sizes[admin] == "2", "the number of items in a drop box is only shown to those who may look into it")

print("Search / move / comment / type / delete")
guest.send("SEARCH", "SMALL")
results, done = guest.collect(420, 421)
check([r[0] for r in results] == ["/Uploads/small.bin"] and done == ["Done"], "SEARCH is case-insensitive")
guest.send("SEARCH", "secret")
results, _ = guest.collect(420, 421)
check(results == [], "SEARCH hides drop box contents from guest")
guest.send("MOVE", "/Uploads/small.bin", "/Uploads/x.bin")
check(guest.expect(516) is not None, "guest MOVE gives 516")
admin.send("COMMENT", "/Uploads/small.bin", "a fine file")
admin.send("MOVE", "/Uploads/small.bin", "/Uploads/Stuff/renamed.bin")
admin.send("STAT", "/Uploads/Stuff/renamed.bin")
st = admin.expect(402)
check(st is not None and st[6] == "a fine file", "MOVE works and carries the comment")
admin.send("MOVE", "/Uploads/Stuff/renamed.bin", "/Uploads/Stuff/RENAMED.bin")
admin.send("LIST", "/Uploads/Stuff")
items, _ = admin.collect(410, 411)
admin.send("STAT", "/Uploads/Stuff/RENAMED.bin")
st = admin.expect(402)
check([i[0] for i in items] == ["/Uploads/Stuff/RENAMED.bin"] and st is not None and st[6] == "a fine file",
      "case-only rename works and keeps the comment")
admin.send("MOVE", "/Uploads/big.bin", "/Uploads/Stuff/RENAMED.bin")
moved = admin.expect(521)
admin.send("STAT", "/Uploads/big.bin")
check(moved is not None and admin.expect(402) is not None, "MOVE onto another file gives 521 and moves nothing")
admin.send("COMMENT", "/Uploads/big.bin", "one\x1emismatch.bin.WiredTransfer" + FS + "two\x1dthree")
comments = []
for path in ("/Uploads/big.bin", "/Uploads/mismatch.bin.WiredTransfer"):
    admin.send("STAT", path)
    st = admin.expect(402)
    comments.append(st[6:] if st else None)
check(comments == [["one mismatch.bin.WiredTransfer two three"], [""]],
      f"separators in a comment stay inside it and don't reach another file (got {comments})")
admin.send("FOLDER", "/Public")
admin.send("TYPE", "/Public", 2)
admin.send("STAT", "/Public")
st = admin.expect(402)
check(st is not None and st[1] == "2", "TYPE sets folder type")
admin.send("DELETE", "/Uploads/Stuff")
time.sleep(0.3)
admin.send("STAT", "/Uploads/Stuff")
check(admin.expect(520) is not None, "DELETE is recursive")

print("Queue")
admin.drain(); guest.drain()
admin.send("GET", "/Uploads/big.bin", 0)
first = admin.expect(400)
guest.send("GET", "/Uploads/big.bin", 0)
q = guest.expect(401)
check(q == ["/Uploads/big.bin", "1"], "second download waits in queue at position 1")
guest.send("GET", "/Uploads/big.bin", 0)
check(guest.expect(401) == ["/Uploads/big.bin", "2"], "asking for the same file again is answered too")
s = transfer_socket(first[2])
while s.recv(65536):
    pass
s.close()
r = guest.expect(400, timeout=10)
check(r is not None, "queued download gets 400 when the slot frees up")
s = transfer_socket(r[2]); s.close()
r = guest.expect(400, timeout=10)
check(r is not None, "and the repeated request gets its turn")
if r is not None:
    s = transfer_socket(r[2]); s.close()

print("Timeouts")
if LOGIN_TIMEOUT is None:
    print("  skipped: no timeouts given on the command line")
else:
    # The server looks for stalled transfers every 10 seconds.
    tick = 10
    quiet = tls_context().wrap_socket(socket.create_connection((HOST, PORT), timeout=10))
    quiet.sendall(b"HELLO" + EOT)
    took = seconds_until_closed(quiet, LOGIN_TIMEOUT + 5)
    check(took is not None and took >= LOGIN_TIMEOUT - 1, "a connection that doesn't log in is closed after loginTimeout")
    quiet.close()
    quiet = tls_context().wrap_socket(socket.create_connection((HOST, PORT + 1), timeout=10))
    took = seconds_until_closed(quiet, TRANSFER_TIMEOUT + 5)
    check(took is not None and took >= TRANSFER_TIMEOUT - 1,
          "a transfer connection that doesn't send TRANSFER is closed after transferTimeout")
    quiet.close()
    # Three transfers side by side: an upload and a download that stop, and an
    # upload that keeps sending a little every second.
    sockets = {}
    for name, conn, command in (("stalled", guest, ("PUT", "/Uploads/stalled.bin", 1000, "")),
                                ("slow", guest, ("PUT", "/Uploads/slow.bin", 1000, "")),
                                ("unread", admin, ("GET", "/Uploads/big.bin", 0))):
        conn.send(*command)
        ready = conn.expect(400)
        sockets[name] = transfer_socket(ready[2]) if ready else None
    check(all(sockets.values()), "three transfers start")
    if all(sockets.values()):
        sockets["stalled"].sendall(b"x" * 10)
        sent = 0
        for _ in range(TRANSFER_TIMEOUT + tick + 3):
            sockets["slow"].sendall(b"x" * 10)
            sent += 10
            time.sleep(1)
        check(seconds_until_closed(sockets["stalled"], 1) is not None, "an upload that stops sending is ended after transferTimeout")
        sockets["unread"].settimeout(5)
        received, closed = 0, False
        try:
            while not closed:
                chunk = sockets["unread"].recv(1 << 20)
                received += len(chunk)
                closed = not chunk
        except socket.timeout:
            pass
        except (ssl.SSLError, OSError):
            closed = True
        check(closed and received < len(big), "a download that isn't read is ended after transferTimeout")
        sockets["slow"].sendall(b"x" * (1000 - sent))
        seconds_until_closed(sockets["slow"], 5)
        guest.send("STAT", "/Uploads/slow.bin")
        st = guest.expect(402)
        check(st is not None and st[2] == "1000", "an upload that keeps sending slowly is not ended")
    for s in sockets.values():
        if s:
            s.close()
    admin.drain(); guest.drain()

print("Accounts")
admin.drain(); guest.drain()
guest.send("USERS")
check(guest.expect(516) is not None, "guest USERS gives 516")
admin.send("CREATEGROUP", "friends", *([1] * 17 + [0] * 5 + [1]))
admin.send("CREATEUSER", "alice", sha1("pw"), "", 1, 0, 1)
admin.send("USERS")
users, _ = admin.collect(610, 611)
check({u[0] for u in users} == {"admin", "guest", "alice"}, "USERS lists accounts")
admin.send("GROUPS")
groups, _ = admin.collect(620, 621)
check([g[0] for g in groups] == ["friends"], "GROUPS lists groups")
admin.send("READUSER", "alice")
u = admin.expect(600)
check(u is not None and u[1] == sha1("pw") and len(u) == 26 and u[3] == "1" and u[5] == "1",
      "READUSER returns partial privileges padded to 23")
admin.send("CREATEUSER", "alice", "", "", 1)
check(admin.expect(514) is not None, "duplicate CREATEUSER gives 514")
alice = Conn("alice", "pw", nick="Alice")
check(alice.id is not None, "new account can log in")
admin.drain()
admin.send("EDITUSER", "alice", sha1("pw"), "friends", *([0] * 23))
p = alice.expect(602)
check(p is not None and p[1] == "1", "editing account pushes new 602 to logged-in user (group privileges)")
admin.send("READGROUP", "friends")
g = admin.expect(601)
check(g is not None and g[0] == "friends" and len(g) == 24, "READGROUP returns group")
admin.send("DELETEUSER", "nobody")
check(admin.expect(513) is not None, "DELETEUSER unknown gives 513")
replies = []
for name in ("#hash", " spaced", "spaced "):
    admin.send("CREATEUSER", name, "", "")
    reply = admin.recv(2)
    replies.append(reply[0] if reply else None)
check(replies == [503] * 3, f"account names that wouldn't survive a reload give 503 (got {replies})")
admin.send("CREATEUSER", "leaver", "", "", 1, 0, 1)
leaver = Conn("leaver", nick="Leaver")
leaver.drain(); admin.drain()
admin.send("DELETEUSER", "leaver")
left = leaver.expect(602)
leaver.sock.settimeout(5)
try:
    closed = leaver.sock.recv(100) == b""
except socket.timeout:
    closed = False
except (ssl.SSLError, OSError):
    closed = True
check(left is not None and set(left) == {"0"} and closed,
      "whoever is logged in with a deleted account loses its privileges and is disconnected")
leaver.close()
admin.drain(); guest.drain()

print("Elevation")
mod_privileges = [0] * 23
mod_privileges[11:14] = [1, 1, 1]               # create-, edit- and delete-accounts
mod_privileges[18] = 1000                       # download-speed
admin.send("CREATEUSER", "mod", sha1("pw"), "", *mod_privileges)
mod = Conn("mod", "pw", nick="Mod")
mod.send("EDITUSER", "mod", sha1("pw"), "friends", *mod_privileges)
check(mod.expect(516) is not None, "without elevate-privileges, joining a group with more privileges gives 516")
mod.send("CREATEUSER", "mole", "", "friends", *mod_privileges)
check(mod.expect(516) is not None, "without elevate-privileges, creating an account in such a group gives 516")
unlimited = list(mod_privileges)
unlimited[18] = 0
mod.send("CREATEUSER", "fast", "", "", *unlimited)
check(mod.expect(516) is not None, "without elevate-privileges, granting a looser speed limit gives 516")
mod.send("CREATEUSER", "peer", "", "", *mod_privileges)
mod.send("READUSER", "peer")
check(mod.expect(600) is not None, "without elevate-privileges, granting what the editor holds works")
mod.send("READUSER", "admin")
check(mod.expect(516) is not None, "without elevate-privileges, reading an account with more privileges gives 516")
admin.send("CREATEGROUP", "parked", *mod_privileges)
admin.send("EDITUSER", "alice", sha1("pw"), "parked", *([1] * 18 + [0] * 5))
mod.send("DELETEGROUP", "parked")
check(mod.expect(516) is not None, "without elevate-privileges, deleting a group whose members would gain privileges gives 516")
admin.send("EDITUSER", "alice", sha1("pw"), "friends", *([0] * 23))
mod.close()
admin.drain()

print("Drop box, other accounts")
readonly_privileges = [1, 0, 0, 0, 1] + [0] * 18       # get-user-info and download
admin.send("CREATEUSER", "reader", "", "", *readonly_privileges)
reader = Conn("reader", nick="Reader")
reader.drain()
reader.send("FOLDER", "/Drop Box/inner/x")
existing = reader.recv()
reader.send("FOLDER", "/Drop Box/nothing/x")
check(existing is not None and existing[0] == 516 and reader.recv() == existing,
      "FOLDER gives an account without upload rights the same 516 whatever exists in a drop box")
reader.close()
editor_privileges = [0] * 23
editor_privileges[8] = editor_privileges[9] = 1         # alter-files and delete-files, but not view-dropboxes
admin.send("CREATEUSER", "editor", "", "", *editor_privileges)
editor = Conn("editor", nick="Editor")
editor.drain()
replies = []
for command in (("MOVE", "/Drop Box/secret.txt", "/Uploads/out.txt"), ("MOVE", "/Drop Box/nothing.txt", "/Uploads/out.txt"),
                ("MOVE", "/Uploads/big.bin", "/Drop Box/in.bin"), ("DELETE", "/Drop Box/secret.txt"),
                ("DELETE", "/Drop Box/nothing.txt"), ("COMMENT", "/Drop Box/secret.txt", "seen"),
                ("STAT", "/Drop Box/secret.txt"), ("TYPE", "/Drop Box/inner", 1)):
    editor.send(*command)
    reply = editor.recv()
    replies.append(reply[0] if reply else None)
check(replies == [520] * 8, f"MOVE, DELETE, COMMENT, STAT and TYPE give 520 for anything inside a drop box (got {replies})")
editor.send("TYPE", "/Drop Box", 1)
check(editor.expect(516) is not None, "TYPE on the drop box itself gives 516 without view-dropboxes")
editor.send("STAT", "/Drop Box")
st = editor.expect(402)
check(st is not None and st[1] == "3" and st[2] == "0", "the drop box is still a drop box and shows as holding nothing")
admin.send("LIST", "/Drop Box")
entries, _ = admin.collect(410, 411)
check(sorted(e[0] for e in entries) == ["/Drop Box/inner", "/Drop Box/secret.txt"], "nothing in the drop box was moved or deleted")
editor.close()
admin.drain(); guest.drain()

print("Order of replies")
admin.drain(); guest.drain()
stale = 0
for round in range(5):
    for i in range(40):
        admin.send("FOLDER", f"/Uploads/Bulk/{i}" if i else "/Uploads/Bulk")
    admin.sock.sendall(b"DELETE /Uploads/Bulk" + EOT + b"LIST /Uploads" + EOT)
    entries, _ = admin.collect(410, 411)
    stale += any(e[0] == "/Uploads/Bulk" for e in entries)
check(stale == 0, "a LIST sent right behind a DELETE doesn't show what was deleted")
big = [Conn(nick="Big"), Conn(nick="Bigger")]
for b in big:
    b.send("ICON", 0, "A" * 100_000)    # two entries of the user list that each fill a flush of the reply
admin.drain(1.0); guest.drain(); alice.drain(); big[0].drain(1.0)
big[0].sock.sendall(b"LIST /" + EOT + b"WHO 1" + EOT + b"PING" + EOT)
codes = []
while 202 not in codes:
    m = big[0].recv()
    if m is None:
        break
    codes.append(m[0])
check(codes[-2:] == [311, 202], "a command that was waiting isn't answered in the middle of a long reply")
for b in big:
    b.close()
admin.drain(); guest.drain(); alice.drain()

print("Slow readers")
flood = Conn(nick="Flood")
flood.send("ICON", 0, "A" * 200_000)        # makes every user list about 200 KB long
admin.drain(1.0); guest.drain()
flood.sock.sendall((b"WHO 1" + EOT) * 100 + b"MSG " + str(admin.id).encode() + FS.encode() + b"done" + EOT)
check(admin.expect(305, timeout=3) is None, "the commands of a client that isn't reading its replies wait")
served = None
deadline = time.time() + 30
flood.sock.settimeout(0.2)
while served is None and time.time() < deadline:
    try:
        flood.sock.recv(1 << 20)
    except (socket.timeout, ssl.SSLError):
        served = admin.expect(305, timeout=0.2)
check(served is not None, "and are handled once it has read them")
flood.close()
limit = 262_144
long = Conn(expect_login=False, send_login=False)
long.send("NICK", "A" * (limit - len("NICK ")))
long.send("PING")
check(long.expect(202) is not None, "a command of exactly 262144 bytes is accepted")
long.send("NICK", "A" * (limit - len("NICK ") + 1))
long.sock.settimeout(5)
try:
    cut = long.sock.recv(100) == b""
except socket.timeout:
    cut = False
except (ssl.SSLError, OSError):
    cut = True
check(cut, "a command one byte longer closes the connection")
long.close()
deaf = Conn(nick="Deaf")
admin.drain(); guest.drain()
admin.send("PRIVCHAT")
room = admin.expect(330)[0]
admin.send("INVITE", deaf.id, room)
deaf.expect(331)
deaf.send("JOIN", room)
admin.expect(302)
line = "x" * 250_000
left = None
for _ in range(240):            # up to 60 MB for Deaf, which reads none of it
    admin.send("SAY", room, line)
    while left is None:         # until this line comes back, so the admin never falls behind
        m = admin.recv(10)
        if m is None or m[0] == 300:
            break
        if m[0] == 303 and m[1] == [room, str(deaf.id)]:
            left = m
    if left is not None:
        break
deadline = time.time() + 10     # the connection closes a few seconds after the limit is reached
while left is None and time.time() < deadline:
    m = admin.recv(1)
    if m is not None and m[0] == 303 and m[1] == [room, str(deaf.id)]:
        left = m
check(left is not None, "a client that lets 32 MiB of others' messages pile up is disconnected")
admin.send("LEAVE", room)
deaf.close()
admin.drain(); guest.drain()

print("Speed limit")
privileges = [0] * 23
privileges[4] = 1          # download
privileges[18] = 20000     # download speed, bytes per second
admin.send("CREATEUSER", "slow", sha1("pw"), "", *privileges)
slow = Conn("slow", "pw", nick="Slow")
slow.drain()
slow.send("GET", "/Uploads/big.bin", 0)
ready = slow.expect(400)
early = later = 0
if ready is not None:
    start = time.time()
    s = transfer_socket(ready[2])
    s.settimeout(0.2)
    while time.time() - start < 2.5:
        try:
            chunk = s.recv(65536)
        except socket.timeout:
            continue
        if not chunk:
            break
        if time.time() - start < 0.5:
            early += len(chunk)
        else:
            later += len(chunk)
    s.close()
slow.close()
check(0 < early <= 25000 and 20000 <= later <= 60000,
      "a limited download flows by the second (%d bytes at once, %d in the two seconds after)" % (early, later))
admin.send("DELETEUSER", "slow")
time.sleep(0.3)

print("Kick / ban")
admin.drain(); guest.drain(); alice.drain()
guest.send("KICK", alice.id, "go")
check(guest.expect(516) is not None, "guest KICK gives 516")
alice.send("KICK", admin.id, "revolt")
check(alice.expect(515) is not None, "kicking a cannot-be-kicked admin gives 515")
admin.send("KICK", alice.id, "bye")
k = guest.expect(306)
check(k == [str(alice.id), str(admin.id), "bye"], "KICK broadcasts 306")
check(alice.recv(2) is not None and alice.recv(2) is None, "kicked client is disconnected")
deaf = Conn(nick="Deaf")
deaf.send("ICON", 0, "A" * 200_000)
admin.drain(1.0); guest.drain()
for _ in range(40):
    deaf.send("WHO", 1)     # far more replies than the socket buffers hold, and none of them read
time.sleep(1.0)
admin.send("KICK", deaf.id, "bye")
check(admin.expect(306) is not None, "KICK of a client that isn't reading broadcasts 306")
deaf.send("MSG", admin.id, "still here")
check(admin.expect(305, timeout=1) is None, "a kicked client's commands are ignored")
admin.send("KICK", deaf.id, "again")
check(admin.expect(512) is not None, "a kicked client can't be kicked again")
time.sleep(6)               # longer than the server waits for its last writes to go out
deaf.sock.settimeout(5)
received, closed = 0, False
try:
    while not closed:
        chunk = deaf.sock.recv(1 << 20)
        received += len(chunk)
        closed = not chunk
except socket.timeout:
    pass
except (ssl.SSLError, OSError):
    closed = True
check(closed and received < 20_000_000, "a kicked client that isn't reading is disconnected without waiting for it")
admin.send("BAN", guest.id, "banned!")
check(admin.expect(307) == [str(guest.id), str(admin.id), "banned!"], "BAN broadcasts 307")
time.sleep(0.3)
again = Conn(expect_login=False)
check(again.server_info is None and getattr(again, "last_skipped", (0,))[0] == 511, "banned IP gets 511 on HELLO")
again.close()

admin.close()
print()
print("All checks passed" if failures == 0 else f"{failures} check(s) FAILED")
sys.exit(1 if failures else 0)
