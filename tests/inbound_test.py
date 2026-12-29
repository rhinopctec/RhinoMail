"""Sends mail through the real Worker code, running in Cloudflare's local runtime.  Usage: inbound_test.py EMAIL PASSWORD"""
import imaplib, os, ssl, subprocess, sys, time, uuid
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

email, password = sys.argv[1:3]
WORKER = "http://127.0.0.1:8787"
RECEIVER = "http://127.0.0.1:8896/"
# An address that github.com's SPF record allows, so SPF only passes if the mail server sees the real sender.
SENDER, SENDER_IP, SENDER_HOST = "noreply@github.com", "192.30.252.192", "out-1.smtp.github.com"
tls = ssl._create_unverified_context()


def call(url, data=None, headers={}):
    try:
        with urlopen(Request(url, data, headers), timeout=100) as r:
            return r.status, r.read().decode()
    except HTTPError as e:
        return e.code, e.read().decode()


def send(token, to=email, extra=b"", via="cloudflare-email.net"):
    message = (
        f"Received: from {SENDER_HOST} ({SENDER_IP})\r\n        by {via} (cloudflare) id abc123\r\n"
        f"        for <{to}>; Sun, 27 Dec 2026 10:00:00 +0000\r\n"
        "Received: from forged.example (8.8.4.4) by cloudflare-email.net (cloudflare) id forged\r\n"
        f"From: Test <{SENDER}>\r\nTo: {to}\r\nSubject: test {token}\r\nMessage-ID: <{token}@github.com>\r\n"
        "Date: Sun, 27 Dec 2026 10:00:00 +0000\r\nMIME-Version: 1.0\r\n"
        "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n"
        "Hello Zoë\r\n.a line that starts with a dot\r\n"
    ).encode() + extra
    result = call(f"{WORKER}/cdn-cgi/local/email?" + urlencode({"from": SENDER, "to": to}), message)
    print("  worker:", *result)
    return result


def find(token, wait=60):
    end = time.time() + wait
    while time.time() < end:
        with imaplib.IMAP4_SSL("127.0.0.1", 993, ssl_context=tls) as box:
            box.login(email, password)
            box.select("INBOX")
            ids = box.search(None, "SUBJECT", f'"{token}"')[1][0].split()
            if ids:
                assert len(ids) == 1, "delivered more than once"
                return box.fetch(ids[0], "(RFC822)")[1][0][1].decode()
        time.sleep(3)


def docker(*args):
    subprocess.run(["sudo", "docker", *args], check=True, stdout=subprocess.DEVNULL)


def retry():
    status, text = call(f"{WORKER}/__scheduled?cron=*/15+*+*+*+*")
    print("  retry:", status, text)
    assert status == 200


def forwarded(count):
    """The Worker has sent this many copies in total to each target."""
    time.sleep(2)
    log = subprocess.run(["docker", "logs", "worker"], check=True, capture_output=True, text=True)
    lines = (log.stdout + log.stderr).splitlines()
    for target in ("copy@example.net", "second@example.net"):
        found = sum(f"forwarded {email} {target}" in line and "not forwarded" not in line for line in lines)
        assert found == count, f"{found} copies to {target}, expected {count}"


print("The receiver answers, but takes no mail without the secret")
assert call(RECEIVER)[0] == 200
assert call(RECEIVER, b"x", {"X-Envelope-From": SENDER, "X-Envelope-To": email})[0] == 401

print("A message arrives unchanged, with the real sender's address")
token = uuid.uuid4().hex
status, text = send(token)
assert status == 200, text
mail = find(token)
assert mail, "not in the inbox"
print(mail)
assert "Hello Zoë\r\n.a line that starts with a dot\r\n" in mail
assert f"{SENDER_HOST} [{SENDER_IP}]" in mail.split("by cloudflare-email.net")[0], "the mail server did not see the sender's address"

forwarded(1)

print("Mail is not lost if Cloudflare changes the line that names the sender's server")
token = uuid.uuid4().hex
assert send(token, via="mx.changed.example")[0] == 200
assert find(token, 30), "not in the inbox"
status, text = send(uuid.uuid4().hex, "someone@example.net", via="mx.changed.example")
assert "reject" in text.lower(), text

print("A 20 MB message arrives")
token = uuid.uuid4().hex
assert send(token, extra=(b"x" * 74 + b"\r\n") * 265000)[0] == 200
assert len(find(token)) > 20_000_000

print("Unknown mailboxes and other domains are refused")
for to in ("nobody-here@" + email.split("@")[1], "someone@example.net"):
    status, text = send(uuid.uuid4().hex, to)
    assert "reject" in text.lower(), text

print("Refused spam is not forwarded")
status, text = send(uuid.uuid4().hex, extra=b"XJS*C4JDBQADN1.NSBN3*2IDNEN*GTUBE-STANDARD-ANTI-UBE-TEST-EMAIL*C.34X\r\n")
assert "reject" in text.lower(), text
forwarded(3)

print("Mail is kept while the server is offline, and delivered once afterwards")
for container in ("rhinomail-inbound", "rhinomail"):
    token = uuid.uuid4().hex
    docker("stop", container)
    status, text = send(token)
    assert status == 200 and "reject" not in text.lower(), text
    retry()  # still offline: must stay kept
    docker("start", container)
    deadline = time.time() + 180
    while True:
        time.sleep(10)
        retry()
        try:
            if find(token, 8):
                break
        except (OSError, imaplib.IMAP4.error) as e:
            print("  not up yet:", e)
        assert time.time() < deadline, "the kept message never arrived"
    retry()
    time.sleep(3)
    assert find(token)  # find() fails if there are two

forwarded(5)  # once each, not again when it was delivered later

print("ALL PASSED")
