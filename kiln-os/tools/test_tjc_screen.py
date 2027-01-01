#!/usr/bin/env python3
"""The Neptune 4 Max's screen emulator and mirror (kiln_screen), on a laptop.

usage: python3 tools/test_tjc_screen.py [DL_DIR]
       (DL_DIR: Buildroot's download folder; default $BR2_DL_DIR, then
       buildroot/dl)

Part 1, standard library only:
  - the model: instructions, answers, drawings, the panel's packets;
  - the emulator on a pseudo-terminal, driven by a stand-in host that
    sends what python-nextion and display_connector send: its answers
    (comok, 01, 66, 70, 71), the web page's state, a click in the page
    arriving at the host as the screen's touch bytes (65, 72, 67);
  - the mirror's hooks on a stand-in protocol class, and its page
    refusing touches (403);
  - the screen firmware note (firmware.py): the comok answer, the four
    states (tested, untested, unsupported, not read), the status file,
    its hooks on stand-in classes never changing what they wrap;
  - the Fluidd tile (tile.py) against a fake Moonraker: register,
    disable, remove only Kiln's own entry;
  - the page script puts no printer text in as HTML;
  - S71neptune-display with stand-ins: SCREEN_MIRROR picks the module
    and the tile's register, disable or remove.
Part 2, with display_connector's pinned source and its Python libraries
in DL_DIR (display-connector, python-nextion, python-serial,
python-serial-asyncio-fast; each checked against its sha256, Kiln's
patches applied), skipped when they are not there:
  - model.py's page names and ids against display_connector's mapping;
  - the real display.py against the emulator and a fake Moonraker (Unix
    socket): the start-up, a status update, web clicks reaching it as
    touches (page changes, G-code to Moonraker, a number typed in, a
    touch position), Settings -> WLAN with nmcli answering as on Kiln OS
    (networks listed, no permission to change them: "Read only" and where
    Wi-Fi is set, no keyboard), and the same run under kiln_screen.mirror
    with its copy of the traffic matching the emulator's;
  - the real display.py under kiln_screen.firmware with the emulator
    reporting a tested, an untested and an unknown UI version: the status
    file, the warning in its logs, and the screen working each time;
  - the real display.py with no screen at first (/dev/null), then
    the emulator: Kiln's 0003 patch backs off, logs the failure once and
    finds the screen when it comes (its wait capped at 8 s for the test);
  - display_connector.log capped at 256 KB with one old copy (Kiln's 0004
    patch), 560 KB of errors written through its own logger.
aiohttp, watchdog and numpy are stand-ins in part 2 (display.py imports
them; thumbnails and config-file watching are not tested).
"""
import ast
import asyncio
import hashlib
import http.client
import http.server
import json
import os
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import tty

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PKG = os.path.join(REPO, "buildroot", "package", "display-connector")
sys.path.insert(0, PKG)
sys.dont_write_bytecode = True

from kiln_screen import emulator, firmware, mirror, tile, web  # noqa: E402
from kiln_screen import model as m  # noqa: E402

EOL = m.EOL
failed = []


def check(name, ok, detail=""):
    print("%s %s%s" % ("ok  " if ok else "FAIL", name,
                        "" if ok or not detail else ": %s" % (detail,)))
    if not ok:
        failed.append(name)


def wait_until(fn, timeout=10.0, step=0.05):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            value = fn()
        except Exception:  # not there yet: try again
            value = None
        if value:
            return value
        time.sleep(step)
    return None


def http_req(port, method, path, body=None, ctype="application/json"):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    headers = {}
    if body is not None:
        body = json.dumps(body).encode() if not isinstance(body, bytes) \
            else body
        headers["Content-Type"] = ctype
    conn.request(method, path, body=body, headers=headers)
    r = conn.getresponse()
    data = r.read()
    conn.close()
    return r.status, data


def state(port):
    return json.loads(http_req(port, "GET", "/state")[1])


# Part 1: the model

def test_model():
    scr = m.Model("emulator")
    a = scr.apply_command
    check("connect -> comok", a(b"connect") == ("comok", None))
    check("connect with the broadcast address -> comok",
          a(b"\xff\xffconnect") == ("comok", None))
    check("the reparse exit gets no answer",
          a(m.REPARSE_EXIT.encode()) == m.NONE)
    check("01 only after bkcmd=3",
          m.reply_bytes(m.ACK, scr.system["bkcmd"]) == b"")
    a(b"bkcmd=3")
    check("bkcmd=3 -> 01 FF FF FF",
          m.reply_bytes(m.ACK, scr.system["bkcmd"]) == b"\x01" + EOL)
    a(b"page main")
    check("page main", scr.page == "main" and scr.page_source == "host")
    check("sendme -> 66 01", m.reply_bytes(a(b"sendme"), 3) ==
          b"\x66\x01" + EOL)
    a(b"sleep=0")
    check("get sleep -> 71 0", m.reply_bytes(a(b"get sleep"), 3) ==
          b"\x71" + struct.pack("<i", 0) + EOL)
    check("get information.lversion.txt -> the firmware version",
          a(b"get information.lversion.txt") == ("string", "1.2.14"))
    a('main.nozzletemp.txt="215.3°C"'.encode())
    a(b"printpause.printprocess.val=42")
    a(b'b[3].txt="a \\"b\\"\\rnext"')
    a(b"p[11].b[4].pic=77")
    a(b"vis b[16],0")
    check("text on another page", scr.values["main"]["nozzletemp"]["txt"] ==
          "215.3°C")
    check("a number", scr.values["printpause"]["printprocess"]["val"] == 42)
    check("escapes \\\" and \\r in a string",
          scr.values["main"]["b[3]"]["txt"] == 'a "b"\nnext')
    check("p[N] pages by id", scr.values["set"]["b[4]"]["pic"] == 77)
    check("vis", scr.values["main"]["b[16]"]["vis"] == 0)
    check("get COMP.txt answers what was set",
          a(b"get main.nozzletemp.txt") == ("string", "215.3°C"))
    a(b"fill 13,47,24,4,1725")
    a(b'xstr 12,20,180,20,1,65535,10665,0,1,1,"Neptune 4 Max, \\"N4\\""')
    a(b"cls BLACK")
    check("cls clears the drawing to one colour",
          scr.draw == [{"op": "fill", "x": 0, "y": 0, "w": m.WIDTH,
                        "h": m.HEIGHT, "color": "#000000"}])
    a(b'xstr 24,104,224,50,1,65535,10665,1,1,1,"Shut, Down"')
    t = scr.draw[-1]
    check("xstr: a comma in the text, colours",
          t["text"] == "Shut, Down" and t["color"] == "#ffffff" and
          t["x"] == 24 and t["h"] == 50, t)
    a(b"page premove")
    check("a page change clears the drawing", scr.draw == [])
    a(b'askprint.cp0.write("abcd")')
    check("a thumbnail is counted", scr.thumbnails.get("askprint") == 4)
    snap = scr.snapshot()
    check("snapshot is JSON", json.loads(json.dumps(snap))["page"] ==
          "premove")
    check("rgb565", m.rgb565(1725) == "#00d6ee" and
          m.rgb565("WHITE") == "#ffffff", m.rgb565(1725))
    # The panel's packets
    scr.panel_bytes(m.touch_event(19, 1)[:4])
    check("half a packet waits", scr.last_touch is None)
    scr.panel_bytes(m.touch_event(19, 1)[4:])
    check("a 6-byte touch: page learned from it",
          scr.page == "printpause" and scr.page_source == "panel" and
          scr.last_touch["comp"] == 1)
    scr.panel_bytes(b"\x65\x01\x02\x01" + EOL)
    check("a 7-byte (Nextion) touch", scr.page == "main" and
          scr.last_touch["comp"] == 2)
    scr.panel_bytes(b"\x71\xff\xff\xff\xff" + EOL + b"junk" + EOL +
                    b"\x66\x08" + EOL)
    check("FF bytes inside a number, junk skipped, 66 page id",
          scr.page == "premove", scr.page)
    scr.panel_bytes(b"\x86" + EOL)
    check("sleep event", scr.system["sleep"] == 1)
    check("labels", m.action_label("printer.send_gcode('G28 X')") ==
          "Home X" and m.action_label("move_z_+") == "Z+" and
          m.action_label("page prepare_move") == "Move" and
          m.action_label("open_file_0") == "File 1")


# Part 1: the emulator on a pty, with a stand-in host

class Host:
    """The host's end of the pty, as display_connector's serial port."""

    def __init__(self, path):
        self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY)
        tty.setraw(self.fd)
        self.buf = b""

    def read_packet(self, timeout=2.0):
        end = time.monotonic() + timeout
        while EOL not in self.buf:
            left = end - time.monotonic()
            if left <= 0:
                return None
            r, _, _ = select.select([self.fd], [], [], left)
            if r:
                self.buf += os.read(self.fd, 4096)
        pkt, _, self.buf = self.buf.partition(EOL)
        return pkt

    def command(self, text):
        os.write(self.fd, text.encode() + EOL)
        return self.read_packet()

    def close(self):
        os.close(self.fd)


def test_emulator():
    scr = m.Model("emulator", actions=m.Actions(
        response={1: {2: "page prepare_move"}, 8: {12: "G28"}},
        inputs={95: {0: "set_temp_extruder_$"}},
        custom={"main": {(200, 0, 260, 50): "page shutdown_dialog"}}),
        touch=True)
    panel = emulator.Panel(scr).start()
    server = web.serve(scr, "127.0.0.1", 0, on_touch=panel.touch)
    port = server.server_address[1]
    host = Host(panel.path)
    try:
        os.write(host.fd, m.REPARSE_EXIT.encode() + EOL)
        r = host.command("connect")
        check("emulator: comok", r is not None and r.startswith(b"comok 1,"),
              r)
        check("emulator: 01 after bkcmd=3", host.command("bkcmd=3") ==
              b"\x01")
        check("emulator: page main -> 01", host.command("page main") ==
              b"\x01")
        check("emulator: sendme -> 66 01", host.command("sendme") ==
              b"\x66\x01")
        check("emulator: get sleep -> 71", host.command("get sleep") ==
              b"\x71" + struct.pack("<i", 0))
        r = host.command("get information.lversion.txt")
        check("emulator: get lversion -> 70 1.2.14", r == b"\x701.2.14", r)
        host.command('main.nozzletemp.txt="200.0°C"')
        s = state(port)
        check("web: the state follows", s["page"] == "main" and
              any(f["label"] == "Nozzle" and f["text"] == "200.0°C"
                  for f in s["fields"]), s["fields"])
        check("web: main's button and touch area from the tables",
              [b["label"] for b in s["buttons"]] == ["Move"] and
              s["hotspots"][0]["x0"] == 200)
        # a long poll returns when the model changes
        got = {}
        t = threading.Thread(target=lambda: got.update(
            s=json.loads(http_req(port, "GET", "/state?v=%d" %
                                  s["version"])[1])))
        t.start()
        time.sleep(0.3)
        host.command("page premove")
        t.join(10)
        check("web: a waiting poll wakes on a change",
              got.get("s", {}).get("page") == "premove")
        host.command("page main")
        st, _ = http_req(port, "POST", "/touch",
                         {"type": "touch", "page_id": 1, "comp": 2})
        check("web click -> 65 01 02 FF FF FF at the host",
              st == 200 and host.read_packet() == b"\x65\x01\x02")
        http_req(port, "POST", "/touch",
                 {"type": "number", "page_id": 95, "comp": 0, "value": 215})
        check("web number -> 72 5f 00 d7 00",
              host.read_packet() == b"\x72\x5f\x00" + struct.pack("<H", 215))
        http_req(port, "POST", "/touch", {"type": "xy", "x": 230, "y": 25})
        check("no positions before sendxy=1", host.read_packet(0.3) is None)
        host.command("sendxy=1")
        http_req(port, "POST", "/touch", {"type": "xy", "x": 230, "y": 25})
        p1, p2 = host.read_packet(), host.read_packet()
        check("web position -> 67 press and release",
              p1 == b"\x67" + struct.pack(">HHB", 230, 25, 1) and
              p2 == b"\x67" + struct.pack(">HHB", 230, 25, 0), (p1, p2))
        s = state(port)
        check("the model logs the touches it sent",
              s["last_touch"]["comp"] == 2 and
              any("touch at 230,25" in x[2] for x in s["log"]))
        st, _ = http_req(port, "POST", "/touch", b"type=touch",
                         ctype="application/x-www-form-urlencoded")
        check("web: a form post is refused (415)", st == 415)
        st, _ = http_req(port, "POST", "/touch",
                         {"type": "touch", "page_id": 300, "comp": 1})
        check("web: out of range is refused (400)", st == 400)
        st, body = http_req(port, "GET", "/")
        check("web: the page", st == 200 and b"screen.js" in body)
        st, _ = http_req(port, "GET", "/../model.py")
        check("web: nothing else is served", st == 404)
    finally:
        host.close()
        server.shutdown()
        panel.close()


def test_mirror_hooks():
    calls = []

    class Proto:
        def write(self, data, eol=True):
            calls.append(("w", data, eol))

        def data_received(self, data):
            calls.append(("r", data))

    scr = m.Model("mirror")
    install_ret = mirror.install(scr, Proto)
    p = Proto()
    p.write(b"page printpause")
    p.write(b'printpause.t0.txt="cube"')
    p.data_received(b"\x65\x1c\x01" + EOL)
    p.write(b"raw", eol=False)
    check("mirror: display_connector's own methods still run",
          [c[0] for c in calls] == ["w", "w", "r", "w"] and
          len(install_ret) == 2)
    check("mirror: commands and events reach the model",
          scr.values["printpause"]["t0"]["txt"] == "cube" and
          scr.page == "adjusttemp" and scr.page_source == "panel",
          scr.page)
    check("mirror: a raw write (firmware upload) is not parsed",
          scr.counts["host"] == 2)

    def boom(*a):
        raise RuntimeError("model broke")
    scr.apply_command = boom
    scr.panel_bytes = boom
    p.write(b"page main")
    p.data_received(b"\x01" + EOL)
    check("mirror: an error in the model never reaches display_connector",
          calls[-1] == ("r", b"\x01" + EOL))
    scr2 = m.Model("mirror")
    server = web.serve(scr2, "127.0.0.1", 0)
    port = server.server_address[1]
    try:
        st, body = http_req(port, "POST", "/touch",
                            {"type": "touch", "page_id": 1, "comp": 1})
        check("mirror page: touches refused (403, view only)", st == 403)
        check("mirror page: state says view only",
              state(port)["touch"] is False)
    finally:
        server.shutdown()


# Part 1: the screen firmware note

class FakeLogger:
    def __init__(self):
        self.lines = []

    def warning(self, text):
        self.lines.append(("warning", text))

    def error(self, text):
        self.lines.append(("error", text))


def test_firmware():
    fw = firmware
    up = ["1.2.11", "1.2.12", "1.2.14"]
    check("firmware: the tested list is 1.2.12 on Elegoo's UI, nothing "
          "on OpenNeptune's",
          fw.TESTED == {"elegoo": ("1.2.12",), "openneptune": ()}, fw.TESTED)
    check("firmware: comok -> model and runtime, no serial number",
          fw.parse_comok(b"comok 1,30601-0,TJC4827X243_011R,52,61488,"
                         b"ABCDEF0123456789,16777216") ==
          {"model": "TJC4827X243_011R", "runtime": "52"})
    check("firmware: a wrong or short answer -> nothing",
          fw.parse_comok(b"\x1a") == {} and fw.parse_comok(None) == {} and
          fw.parse_comok(b"comok 1,2") == {})
    st, msg = fw.judge("elegoo", "1.2.12", up)
    check("firmware: 1.2.12 -> tested", st == fw.TESTED_OK, msg)
    st, msg = fw.judge("elegoo", "1.2.14", up)
    check("firmware: 1.2.14 -> untested, names the tested version",
          st == fw.UNTESTED and "1.2.12" in msg and "1.2.14" in msg, msg)
    st, msg = fw.judge("elegoo", "1.3.0", up, {"openneptune": ["0.1.5"]})
    check("firmware: 1.3.0 -> unsupported, no display_type advice",
          st == fw.UNSUPPORTED and "display_type =" not in msg, msg)
    st, msg = fw.judge("elegoo", "0.1.5", up, {"openneptune": ["0.1.5"]})
    check("firmware: OpenNeptune's 0.1.5 run as elegoo -> unsupported, "
          "says which display_type",
          st == fw.UNSUPPORTED and "display_type = openneptune" in msg, msg)
    st, msg = fw.judge("openneptune", "0.1.5", ["0.1.5"], {"elegoo": up})
    check("firmware: OpenNeptune's own 0.1.5 -> untested (none tested yet)",
          st == fw.UNTESTED and "none yet" in msg, msg)
    st, msg = fw.judge("elegoo", "", up)
    check("firmware: no version -> not read", st == fw.NOT_READ, msg)

    tmp = tempfile.mkdtemp(prefix="fw-")
    try:
        path = os.path.join(tmp, "screen-firmware.txt")
        text = fw.report_text("elegoo", "1.2.14", up,
                              {"model": "TJC4827X243_011R",
                               "runtime": "52"})[2]
        check("firmware: the status file's lines",
              "screen model: TJC4827X243_011R\n" in text and
              "UI version: 1.2.14\n" in text and
              "display_type: elegoo\n" in text and
              "state: untested\n" in text and
              "tested with Kiln OS: 1.2.12\n" in text and
              text.endswith("report.\n"), text)
        check("firmware: written once, not again while it says the same",
              fw.write_status(text, path) is True and
              fw.write_status(text, path) is False and
              read_text(path) == text and os.listdir(tmp) ==
              ["screen-firmware.txt"], os.listdir(tmp))

        class Client:
            reply = b"comok 1,30601-0,TJC4827X243_011,99,61488,S,16777216"

            async def _attempt_connect_messages(self, delay):
                return self.reply

        class Comm:
            supported_firmware_versions = up
            answer = "1.2.12"

            def __init__(self):
                self.display = Client()
                self.logger = FakeLogger()
                self._firmware_version = None

            async def check_valid_version(self):
                if self.answer is None:
                    raise RuntimeError("no such variable")
                self._firmware_version = self.answer
                return self.answer in self.supported_firmware_versions

        class Open(Comm):
            supported_firmware_versions = ["0.1.5"]

        fw.install(Comm, Client, Open, path)

        def run(cls, answer, reply=Client.reply):
            c = cls()
            c.answer = answer
            c.display.reply = reply
            got = asyncio.run(c.display._attempt_connect_messages(0.1))
            try:
                ok = asyncio.run(c.check_valid_version())
            except RuntimeError as e:
                ok = e
            return c, got, ok, (read_text(path) if os.path.isfile(path)
                                else "")

        c, got, ok, text = run(Comm, "1.2.12")
        check("firmware hooks: a tested version -> file, no log line, "
              "the wrapped methods' own results",
              got == Client.reply and ok is True and c.logger.lines == [] and
              "state: tested\n" in text and
              "screen model: TJC4827X243_011\n" in text and
              "TJC runtime: 99\n" in text, (ok, c.logger.lines, text))
        c, got, ok, text = run(Comm, " 1.2.14\n")
        check("firmware hooks: an untested version -> a warning, not an "
              "error",
              ok is False and [k for k, _ in c.logger.lines] == ["warning"]
              and "UI version: 1.2.14\n" in text and
              "state: untested\n" in text, (c.logger.lines, text))
        c, got, ok, text = run(Comm, "0.1.5")
        check("firmware hooks: an unknown version -> an error line with "
              "the model and the advice",
              ok is False and [k for k, _ in c.logger.lines] == ["error"] and
              "TJC4827X243_011, UI 0.1.5 (elegoo)" in c.logger.lines[0][1]
              and "display_type = openneptune" in c.logger.lines[0][1] and
              "state: unsupported\n" in text, (c.logger.lines, text))
        c, got, ok, text = run(Open, "0.1.5")
        check("firmware hooks: the OpenNeptune class -> display_type "
              "openneptune", "display_type: openneptune\n" in text and
              "state: untested\n" in text, text)
        c, got, ok, text = run(Comm, None, b"\x1a")
        check("firmware hooks: the version check's error is passed on, "
              "and written down",
              isinstance(ok, RuntimeError) and got == b"\x1a" and
              "state: not read\n" in text and
              "error: RuntimeError: no such variable\n" in text and
              "screen model: not reported\n" in text and
              [k for k, _ in c.logger.lines] == ["error"], (ok, text))
        c, got, ok, text = run(Comm, None, b"\x1a")
        check("firmware hooks: the same result at the next try -> no "
              "second log line, the note still written",
              isinstance(ok, RuntimeError) and c.logger.lines == [] and
              "state: not read\n" in text, (c.logger.lines, text))
        os.remove(path)
        os.mkdir(path)  # the file can't be written
        c, got, ok, _ = run(Comm, "1.2.14")
        check("firmware hooks: an error in the note never reaches "
              "display_connector, and the warning is still logged",
              ok is True and got == Client.reply and
              [k for k, _ in c.logger.lines] == ["warning"], c.logger.lines)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# Part 1: the Fluidd tile against a fake Moonraker

class FakeMoonrakerHTTP(http.server.BaseHTTPRequestHandler):
    cams = []
    log = []

    def log_message(self, *a):
        pass

    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path.startswith("/server/webcams/list"):
            return self.reply(200, {"result": {"webcams": self.cams}})
        if self.path.startswith("/server/info"):
            return self.reply(200, {"result": {}})
        self.reply(404, {})

    def do_POST(self):
        import urllib.parse
        n = int(self.headers.get("Content-Length", "0"))
        form = dict(urllib.parse.parse_qsl(self.rfile.read(n).decode(),
                                           keep_blank_values=True))
        self.log.append(("post", form))
        old = [c for c in self.cams if c["name"] == form["name"]]
        if old and old[0]["source"] == "config":
            return self.reply(400, {"error": "config"})
        if old:
            old[0].update(form)
            old[0]["enabled"] = form["enabled"] == "true"
        else:
            cam = dict(form, source="database", uid="new%d" % len(self.cams),
                       enabled=form["enabled"] == "true")
            self.cams.append(cam)
        self.reply(200, {"result": {}})

    def do_DELETE(self):
        import urllib.parse
        u = urllib.parse.urlparse(self.path)
        uid = urllib.parse.parse_qs(u.query).get("uid", [""])[0]
        self.log.append(("delete", uid))
        self.cams[:] = [c for c in self.cams if c["uid"] != uid]
        self.reply(200, {"result": {}})


def test_tile():
    mr = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeMoonrakerHTTP)
    threading.Thread(target=mr.serve_forever, daemon=True).start()
    url = "http://127.0.0.1:%d" % mr.server_address[1]
    page = http.server.ThreadingHTTPServer(("127.0.0.1", 0),
                                           FakeMoonrakerHTTP)
    threading.Thread(target=page.serve_forever, daemon=True).start()
    page_url = "http://127.0.0.1:%d/server/info" % page.server_address[1]
    FakeMoonrakerHTTP.cams[:] = [
        {"uid": "u1", "name": "Bed", "source": "database",
         "service": "iframe", "stream_url": "/screen/", "snapshot_url": ""},
        {"uid": "u2", "name": "printer", "source": "config",
         "service": "mjpegstreamer-adaptive",
         "stream_url": "/webcam/stream", "snapshot_url": "/webcam/snapshot"},
    ]

    def run(*args):
        return tile.main(list(args) + ["--moonraker", url, "--wait", "1"])

    rc = run("register", "--page", page_url)
    cam = [c for c in FakeMoonrakerHTTP.cams if c["name"] == "screen"]
    check("tile: registered, enabled while the page answers",
          rc == 0 and cam and cam[0]["enabled"] is True and
          cam[0]["service"] == "iframe" and cam[0]["stream_url"] ==
          "/screen/" and cam[0]["aspect_ratio"] == "9:16" and
          cam[0]["snapshot_url"] == "", cam)
    rc = run("register", "--page", "http://127.0.0.1:1/", "--page-wait", "0")
    check("tile: disabled when the page doesn't answer",
          rc == 0 and cam[0]["enabled"] is False)
    run("register", "--page", page_url)
    run("disable")
    check("tile: disable", cam[0]["enabled"] is False)
    # the AD5X's own entry (S65ad5x-screen's URLs) is taken over by a
    # register, so S65's clean-up never matches it afterwards
    FakeMoonrakerHTTP.cams[:] = [c for c in FakeMoonrakerHTTP.cams
                                 if c["name"] != "screen"]
    FakeMoonrakerHTTP.cams.append(
        {"uid": "old", "name": "screen", "source": "database",
         "service": "iframe", "stream_url": "/screen/",
         "snapshot_url": "/screen/?action=snapshot"})
    run("register", "--page", page_url)
    old = [c for c in FakeMoonrakerHTTP.cams if c["uid"] == "old"][0]
    check("tile: an S65-style entry gets the mirror's fields",
          old["snapshot_url"] == "" and old["aspect_ratio"] == "9:16")
    FakeMoonrakerHTTP.log[:] = []
    rc = run("remove")
    check("tile: remove deletes Kiln's entry only",
          rc == 0 and FakeMoonrakerHTTP.log == [("delete", "old")] and
          [c["uid"] for c in FakeMoonrakerHTTP.cams] == ["u1", "u2"],
          FakeMoonrakerHTTP.log)
    rc = run("disable")
    check("tile: disable without an entry adds none",
          rc == 0 and len(FakeMoonrakerHTTP.cams) == 2)
    rc = tile.main(["register", "--moonraker", "http://127.0.0.1:1",
                    "--wait", "0"])
    check("tile: no Moonraker -> exit 1", rc == 1)
    mr.shutdown()
    page.shutdown()


def test_static():
    with open(os.path.join(PKG, "kiln_screen", "static", "screen.js"),
              encoding="utf-8") as f:
        js = f.read()
    check("page script: no innerHTML/outerHTML/insertAdjacentHTML",
          not any(x in js for x in ("innerHTML", "outerHTML",
                                    "insertAdjacentHTML", "eval(")))


S71 = os.path.join(REPO, "buildroot", "package", "neptune4max-system",
                   "rootfs", "etc", "init.d", "S71neptune-display")
COMMON_STUB = """\
PRINTER_USER=klipper
PD=$T/pd
DISPLAY_NICE=19
SSD_NOCHECK=x
DISPLAY=${DISPLAY:-yes}
SCREEN_MIRROR=${SCREEN_MIRROR:-no}
supervised_start() { echo "supervised_start $*" >> "$T/log"; }
supervised_stop() { echo "supervised_stop $1" >> "$T/log"; }
supervise() { echo "supervise $*" >> "$T/log"; }
other_cpus() { :; }
oom_adjust() { :; }
"""


def read_text(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def test_init_script():
    """S71neptune-display with stand-ins: which module runs, and what it
    asks of the tile, for SCREEN_MIRROR and DISPLAY."""
    tmp = tempfile.mkdtemp(prefix="s71-")
    try:
        dc = os.path.join(tmp, "dc")
        os.makedirs(os.path.join(dc, "kiln_screen"))
        for f in ("display.py", "kiln_screen/mirror.py",
                  "kiln_screen/tile.py"):
            open(os.path.join(dc, f), "w").close()
        os.makedirs(os.path.join(tmp, "pd", "config"))
        with open(os.path.join(tmp, "common.sh"), "w") as f:
            f.write(COMMON_STUB)
        py = os.path.join(tmp, "python3")
        with open(py, "w") as f:
            f.write('#!/bin/sh\necho "python3 $* (in $(pwd))" >> "$T/log"\n')
        os.chmod(py, 0o755)
        marker = os.path.join(tmp, "tjc-display")
        open(marker, "w").close()
        with open(S71, encoding="utf-8") as f:
            s = f.read()
        s = (s.replace(". /usr/lib/neptune/printer-common.sh",
                       ". $T/common.sh")
             .replace("DIR=/usr/lib/display_connector", "DIR=$T/dc")
             .replace("/usr/lib/kiln/device/tjc-display", marker)
             .replace("/usr/bin/python3", py)
             .replace("TTY=/dev/ttyS1", "TTY=$T/no-tty"))
        script = os.path.join(tmp, "s71")
        with open(script, "w") as f:
            f.write(s)

        def run(action, **env):
            log = os.path.join(tmp, "log")
            open(log, "w").close()
            subprocess.run(["sh", script, action], env=dict(
                os.environ, T=tmp, **env), capture_output=True, check=False)
            wait_until(lambda: action == "supervise" or
                       "kiln_screen.tile" in read_text(log), 3)
            time.sleep(0.1)
            return read_text(log)

        out = run("start")
        check("S71: mirror off -> display_connector, Kiln's tile removed",
              "supervised_start display" in out and
              "python3 -m kiln_screen.tile remove (in %s)" % dc in out, out)
        out = run("supervise")
        check("S71: mirror off -> python3 -m display",
              out.strip().endswith("-x %s -- -m display" % py), out)
        out = run("start", SCREEN_MIRROR="yes")
        check("S71: mirror on -> the tile is registered",
              "supervised_start display" in out and
              "kiln_screen.tile register" in out, out)
        out = run("supervise", SCREEN_MIRROR="yes")
        check("S71: mirror on -> python3 -m kiln_screen.mirror",
              out.strip().endswith("-- -m kiln_screen.mirror"), out)
        out = run("stop", SCREEN_MIRROR="yes")
        check("S71: stop with the mirror on -> tile disabled",
              "supervised_stop display" in out and
              "kiln_screen.tile disable --wait 5" in out, out)
        out = run("start", DISPLAY="no", SCREEN_MIRROR="yes")
        check("S71: DISPLAY=no -> nothing runs, tile removed",
              "supervised_start" not in out and
              "kiln_screen.tile remove" in out, out)
        open(os.path.join(dc, "kiln_screen", "firmware.py"), "w").close()
        out = run("supervise")
        check("S71: firmware.py there -> python3 -m kiln_screen.firmware",
              out.strip().endswith("-- -m kiln_screen.firmware"), out)
        out = run("supervise", SCREEN_MIRROR="yes")
        check("S71: ... and the mirror still wins with SCREEN_MIRROR",
              out.strip().endswith("-- -m kiln_screen.mirror"), out)
        os.remove(os.path.join(dc, "kiln_screen", "firmware.py"))
        os.remove(os.path.join(dc, "kiln_screen", "mirror.py"))
        out = run("supervise", SCREEN_MIRROR="yes")
        check("S71: no kiln_screen in the image -> python3 -m display",
              out.strip().endswith("-- -m display"), out)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# Part 2: the real display_connector

SOURCES = {
    # folder in DL, file, sha256 (from the package's .hash, or PyPI's)
    "display-connector": None,
    "python-nextion": None,
    "python-serial-asyncio-fast": None,
    "python-serial": ("pyserial-3.5.tar.gz", "3c77e014170dfffbd816e6ffc205e9"
                      "842efb10be9f58ec16d3e8675b4925cddb"),
}


def hash_entry(pkg):
    """(file, sha256) of a package's tarball from its .hash file."""
    path = os.path.join(REPO, "buildroot", "package", pkg, pkg + ".hash")
    with open(path, encoding="utf-8") as f:
        for line in f:
            p = line.split()
            if len(p) == 3 and p[0] == "sha256" and p[2].endswith(".tar.gz"):
                return p[2], p[1]
    return None


def fetch_sources(dl, tmp):
    """Extract the four tarballs into TMP; {pkg: folder} or None."""
    out = {}
    for pkg, fixed in SOURCES.items():
        name, sha = fixed or hash_entry(pkg)
        tb = os.path.join(dl, pkg, name)
        if not os.path.isfile(tb):
            print("SKIP part 2: no %s" % tb)
            return None
        with open(tb, "rb") as f:
            got = hashlib.sha256(f.read()).hexdigest()
        if got != sha:
            check("sha256 of %s" % name, False, got)
            return None
        dst = os.path.join(tmp, pkg)
        os.makedirs(dst)
        with tarfile.open(tb) as t:
            t.extractall(dst, filter="data")
        (top,) = os.listdir(dst)
        out[pkg] = os.path.join(dst, top)
    patches = os.path.join(REPO, "buildroot", "patches", "neptune4max",
                           "display-connector")
    for p in sorted(os.listdir(patches)):
        r = subprocess.run(["patch", "-s", "-p1", "-d",
                            out["display-connector"], "-i",
                            os.path.join(patches, p)], check=False)
        if r.returncode:
            check("patch %s applies" % p, False)
            return None
    return out


def test_tables(dc):
    """model.PAGES against display_connector's own tables."""
    # src/elegoo_display/mapper.py since upstream's split (2026-10-29),
    # src/elegoo_display.py before
    path = os.path.join(dc, "src", "elegoo_display", "mapper.py")
    if not os.path.isfile(path):
        path = os.path.join(dc, "src", "elegoo_display.py")
    with open(path, encoding="utf-8") as f:
        tree = ast.parse(f.read())
    mapping = None
    for node in ast.walk(tree):
        if isinstance(node, ast.ClassDef) and \
                node.name == "ElegooDisplayMapper":
            for stmt in node.body:
                if isinstance(stmt, ast.Assign) and \
                        stmt.targets[0].id == "page_mapping":
                    mapping = stmt.value
    sys.path.insert(0, dc)
    try:
        from src import mapping as dc_mapping
        from src import response_actions as ra
    finally:
        sys.path.remove(dc)
    pages = {}
    for k, v in zip(mapping.keys, mapping.values):
        pages[getattr(dc_mapping, k.id)] = v.value
    # the Neptune 4 Pro's two own pages (src/neptune4.py), and "set",
    # whose buttons display_connector still handles (response_actions 11)
    # after its settings page became set_4_max
    pages_pro = {"pretemp": "prepare_temp", "adjusttemp_pro":
                 "printing_filament"}
    if "set_4_max" in pages.values():
        pages_pro["set"] = "settings"
    expect = {hmi: logical for logical, hmi in pages.items()}
    expect.update(pages_pro)
    got = {hmi: v[1] for hmi, v in m.PAGES.items()}
    check("pages: the Elegoo mapping's names and logical names", got ==
          expect, set(got.items()) ^ set(expect.items()))
    ids = set(ra.response_actions) | set(ra.input_actions)
    check("pages: every page id display_connector acts on has a page",
          ids <= set(m.PAGE_BY_ID), ids - set(m.PAGE_BY_ID))
    check("pages: custom touch areas name known pages",
          set(ra.custom_touch_actions) <= set(expect.values()))
    unlabelled = sorted(
        a for t in ra.response_actions.values() for a in t.values()
        if a and a not in m.ACTION_LABELS and
        m.action_label(a) == a.replace("_", " ").capitalize())
    check("buttons: every action has an English label", not unlabelled,
          unlabelled)


STUBS = {
    "aiohttp/__init__.py": (
        "class ClientError(Exception):\n    pass\n"
        "class ClientTimeout:\n    def __init__(self, **kw):\n        pass\n"
        "class ClientSession:\n    def __init__(self, *a, **kw):\n"
        "        raise ClientError('aiohttp stand-in')\n"),
    "watchdog/__init__.py": "",
    "watchdog/observers.py": (
        "class Observer:\n"
        "    def schedule(self, *a, **kw):\n        pass\n"
        "    def start(self):\n        pass\n"
        "    def stop(self):\n        pass\n"
        "    def is_alive(self):\n        return False\n"
        "    def join(self, timeout=None):\n        pass\n"),
    # FileSystemEventHandler: display.py's own name filter since 2026-11
    "watchdog/events.py": (
        "class FileSystemEventHandler:\n"
        "    def __init__(self, *a, **kw):\n        pass\n"
        "    def dispatch(self, event):\n        pass\n"
        "class PatternMatchingEventHandler(FileSystemEventHandler):\n"
        "    pass\n"),
    "numpy/__init__.py": (
        "class _Any:\n"
        "    def __call__(self, *a, **kw):\n        return _Any()\n"
        "    def __getattr__(self, name):\n        return _Any()\n"
        "def __getattr__(name):\n    return _Any()\n"),
}
NMCLI_STUB = r"""#!/bin/sh
case "$*" in
"radio wifi") echo enabled ;;
*"general permissions"*)
	for p in network-control settings.modify.system wifi.scan \
		enable-disable-wifi; do
		echo "org.freedesktop.NetworkManager.$p:no"
	done ;;
*"dev wifi list"*) printf ' :Office:60:WPA2\n :Cafe:50:\n' ;;
*) exit 1 ;;
esac
"""
PIL_STUB = {
    "PIL/__init__.py": "",
    "PIL/Image.py": "def open(*a, **kw):\n    raise OSError('stand-in')\n",
    "PIL/ImageColor.py": "def getrgb(c):\n    return (0, 0, 0)\n",
}
STATUS = {
    "extruder": {"temperature": 215.25, "target": 215.0},
    "heater_bed": {"temperature": 60.0, "target": 60.0},
    "print_stats": {"state": "standby", "print_duration": 0.0,
                    "filename": "", "total_duration": 0.0, "info": {}},
    "motion_report": {"live_position": [10.0, 20.0, 5.0, 0.0],
                      "live_velocity": 0.0},
    "gcode_move": {"extrude_factor": 1.0, "speed_factor": 1.0,
                   "homing_origin": [0.0, 0.0, 0.0, 0.0]},
    "fan": {"speed": 0.0},
    "display_status": {"progress": 0.0},
    "configfile": {"config": {
        "stepper_x": {"position_max": "430"},
        "stepper_y": {"position_max": "430"},
        "stepper_z": {"position_max": "505"}}},
    "filament_switch_sensor filament_sensor": {"enabled": True},
}


class FakeMoonrakerUnix:
    """Moonraker's Unix socket (JSON-RPC, each message ended by 0x03), with
    the answers display_connector needs; G-code scripts are recorded."""

    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(path)
        self.sock.listen(4)
        self.gcodes = []
        self.methods = []
        self.conns = []
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            self.conns.append(conn)
            threading.Thread(target=self._serve, args=(conn,),
                             daemon=True).start()

    def _answer(self, method, params):
        if method == "printer.info":
            return {"software_version": "v0.13.0-827-gtest", "state": "ready"}
        if method == "server.connection.identify":
            return {"connection_id": 7}
        if method == "machine.system_info":
            return {"system_info": {"network": {}}}
        if method == "printer.objects.subscribe":
            return {"status": json.loads(json.dumps(STATUS)),
                    "eventtime": 1.0}
        if method == "server.files.get_directory":
            return {"dirs": [], "files": [
                {"filename": "cube_PLA_0.2_12m.gcode", "size": 10,
                 "modified": 2.0},
                {"filename": "benchy.gcode", "size": 20, "modified": 1.0}]}
        if method == "printer.gcode.script":
            self.gcodes.append(params.get("script"))
        return "ok"

    def _serve(self, conn):
        buf = b""
        while True:
            try:
                data = conn.recv(65536)
            except OSError:
                return
            if not data:
                return
            buf += data
            while b"\x03" in buf:
                raw, _, buf = buf.partition(b"\x03")
                msg = json.loads(raw)
                self.methods.append(msg.get("method"))
                if "id" in msg:
                    out = {"jsonrpc": "2.0", "id": msg["id"],
                           "result": self._answer(msg.get("method"),
                                                  msg.get("params", {}))}
                    conn.sendall(json.dumps(out).encode() + b"\x03")

    def push(self, status):
        msg = {"jsonrpc": "2.0", "method": "notify_status_update",
               "params": [status, 2.0]}
        for c in list(self.conns):
            try:
                c.sendall(json.dumps(msg).encode() + b"\x03")
            except OSError:
                pass

    def close(self):
        self.sock.close()
        for c in self.conns:
            c.close()


def run_display(src, tmp, module, pty, port=None, tag=""):
    home = os.path.join(tmp, "home-" + module.replace(".", "-") + tag)
    pd = os.path.join(home, "printer_data")
    for d in ("config", "logs", "comms"):
        os.makedirs(os.path.join(pd, d))
    with open(os.path.join(pd, "config", "display_connector.cfg"), "w",
              encoding="utf-8") as f:
        f.write("[general]\nprinter_model = N4Max\ndisplay_type = elegoo\n"
                "serial_port = %s\n[LOGGING]\nfile_log_level = ERROR\n"
                "[main_screen]\ndisplay_name = MODEL_NAME\n" % pty)
    stubs = os.path.join(tmp, "stubs")
    if not os.path.isdir(stubs):
        files = dict(STUBS)
        try:
            import PIL  # noqa: F401
        except ImportError:
            files.update(PIL_STUB)
        for rel, text in files.items():
            os.makedirs(os.path.dirname(os.path.join(stubs, rel)),
                        exist_ok=True)
            with open(os.path.join(stubs, rel), "w", encoding="utf-8") as f:
                f.write(text)
        # nmcli as on Kiln OS (display_connector's wifi.py asks it): the
        # radio on, two networks, and every permission "no" for the
        # service's user (auth-polkit=root-only, as the owner's printer
        # answered for user klipper); the rest fails (no wlan0 address)
        os.makedirs(os.path.join(stubs, "bin"))
        with open(os.path.join(stubs, "bin", "nmcli"), "w",
                  encoding="utf-8") as f:
            f.write(NMCLI_STUB)
        os.chmod(os.path.join(stubs, "bin", "nmcli"), 0o755)
    moon = FakeMoonrakerUnix(os.path.join(pd, "comms", "moonraker.sock"))
    env = dict(os.environ, HOME=home, PYTHONDONTWRITEBYTECODE="1",
               PATH=os.path.join(stubs, "bin") + os.pathsep +
               os.environ.get("PATH", ""),
               PYTHONPATH=os.pathsep.join([
                   stubs, src["python-nextion"], src["python-serial"],
                   src["python-serial-asyncio-fast"], PKG]))
    if port:
        env["KILN_SCREEN_PORT"] = str(port)
    # its output (tracebacks) in a file; the child keeps the descriptor
    log = os.open(os.path.join(tmp, module + tag + ".log"),
                  os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        proc = subprocess.Popen([sys.executable, "-m", module],
                                cwd=src["display-connector"], env=env,
                                stdout=log, stderr=subprocess.STDOUT)
    finally:
        os.close(log)
    proc.home = home
    return proc, moon


def stop(proc):
    """SIGTERM, as the supervisor stops it; True if it ended by itself."""
    proc.send_signal(signal.SIGTERM)
    try:
        proc.wait(15)
        return True
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        return False


def page_field(snap, comp):
    for f in snap["fields"]:
        if f["comp"] == comp:
            return f
    return None


def mirrored(port, page, comp):
    """COMP's text in the mirror's log of instructions for PAGE."""
    want = "%s.%s.txt=" % (page, comp)
    for _, d, text in reversed(state(port)["log"]):
        if d == ">" and text.startswith(want):
            return text[len(want):].strip('"')
    return None


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def test_display_connector(src, tmp):
    dc = src["display-connector"]
    scr = m.Model("emulator", actions=m.Actions.load(dc), touch=True)
    panel = emulator.Panel(scr).start()
    server = web.serve(scr, "127.0.0.1", 0, on_touch=panel.touch)
    port = server.server_address[1]
    proc, moon = run_display(src, tmp, "display", panel.path)

    def touch(page_id, comp):
        return http_req(port, "POST", "/touch",
                        {"type": "touch", "page_id": page_id, "comp": comp})

    def on_page(name, timeout=15):
        return wait_until(lambda: state(port)["page"] == name, timeout)

    try:
        ok = wait_until(lambda: scr.values.get("main", {}).get(
            "nozzletemp", {}).get("txt") == "215.2°C" or
            scr.values.get("main", {}).get("nozzletemp", {}).get("txt") ==
            "215.3°C", 30)
        s = state(port)
        check("display_connector: connects, page main, the nozzle from "
              "Moonraker's status", ok and s["page"] == "main",
              (s["page"], page_field(s, "nozzletemp")))
        check("display_connector: the printer's name and Klipper version",
              scr.values.get("information", {}).get("machine", {}).get(
                  "txt") == "Neptune 4 Max" and
              scr.values["information"]["b[10]"]["txt"] == "v0.13.0-827",
              scr.values.get("information"))
        check("display_connector: no unsupported-firmware warning",
              not any("WARNING" in str(d.get("text", "")) for d in s["draw"]))
        check("display_connector: main's buttons from its tables",
              [b["label"] for b in s["buttons"]] ==
              ["Print", "Move", "Settings", "Leveling"],
              [b["label"] for b in s["buttons"]])
        moon.push({"extruder": {"temperature": 199.96}})
        check("a status update reaches the page",
              wait_until(lambda: scr.values["main"]["nozzletemp"]["txt"] ==
                         "200.0°C", 10), scr.values["main"]["nozzletemp"])
        touch(1, 2)
        check("web click Move (page 1, component 2) -> page premove",
              on_page("premove"))
        check("... and display_connector filled it (move distance 1 mm)",
              wait_until(lambda: scr.values["premove"]["p0"]["pic"] == 11,
                         5))
        check("... its chosen step shown on its button",
              [b["label"] for b in state(port)["buttons"]
               if b["selected"]] == ["1 mm"])
        touch(8, 12)
        check("web click Home all -> G28 to Moonraker",
              wait_until(lambda: "G28" in moon.gcodes, 10), moon.gcodes)
        touch(8, 15)
        check("web click Temperature -> page pretemp_2",
              on_page("pretemp_2"))
        http_req(port, "POST", "/touch", {"type": "number", "page_id": 95,
                                          "comp": 0, "value": 205})
        check("web number 205 for the nozzle -> its G-code",
              wait_until(lambda: "SET_HEATER_TEMPERATURE HEATER=extruder "
                         "TARGET=205" in moon.gcodes, 10), moon.gcodes)
        touch(95, 0)
        ok = on_page("main", 5)
        s = state(port)
        check("web Back -> main", ok, (s["page"], s["log"][-8:]))
        touch(1, 1)
        files = []

        def file_buttons():
            files[:] = [b["label"] for b in state(port)["buttons"]
                        if b["action"].startswith("open_file")]
            return files[1:2] == ["benchy"]
        check("web click Print -> the file list, names on its buttons",
              on_page("file1") and wait_until(file_buttons, 10) and
              files[0].startswith("cube") and files[2:] == ["-"] * 3, files)
        check("... and not again as fields",
              all(f["hidden"] for f in state(port)["fields"]
                  if f["comp"] in ("b[18]", "b[19]")))
        touch(2, 0)
        on_page("main")
        http_req(port, "POST", "/touch", {"type": "xy", "x": 230, "y": 25})
        check("web position on main's power area -> its dialog, drawn",
              on_page("none_9") and wait_until(
                  lambda: any(d.get("text") == "Back"
                              for d in state(port)["draw"]), 5))
        http_req(port, "POST", "/touch", {"type": "xy", "x": 100, "y": 340})
        check("web position on the dialog's Back -> main", on_page("main"))
        # Settings -> WLAN on Kiln OS: networks listed, nothing changed
        # (patch 0002: no "restart the printer", which wouldn't help)
        touch(1, 3)
        check("web click Settings -> page set_4_max", on_page("set_4_max"))
        touch(126, 2)

        def wifi(page, comp):
            return str(scr.values.get(page, {}).get(comp, {}).get("txt"))
        check("web click WLAN -> wifi_list, the networks, \"Read only\"",
              on_page("wifi_list") and wait_until(
                  lambda: wifi("wifi_list", "b[27]") == "Read only" and
                  wifi("wifi_list", "b[4]") == "Office", 10),
              (state(port)["page"], scr.values.get("wifi_list")))
        touch(131, 1)
        check("web click a network -> where Wi-Fi is set, no keyboard",
              on_page("121") and wait_until(
                  lambda: "neptune.conf" in wifi("121", "b[3]"), 5) and
              "Restart" not in wifi("121", "b[3]"),
              (state(port)["page"], scr.values.get("121")))
        # display_connector ignores Wi-Fi taps while a Wi-Fi task runs,
        # and that one ends after navigate_to's 0.25 s page-swap hold
        time.sleep(1.0)
        http_req(port, "POST", "/touch", {"type": "xy", "x": 140, "y": 285})
        check("web position on its OK -> back to the list",
              on_page("wifi_list"), state(port)["page"])
        check("... and the password keyboard never opened",
              "keybdA" not in scr.values, sorted(scr.values))
    finally:
        stop(proc)
        moon.close()

    # The same display_connector under kiln_screen.mirror, with the
    # emulator as its screen: its copy must match what the screen got
    mport = free_port()
    proc, moon = run_display(src, tmp, "kiln_screen.mirror", panel.path,
                                  port=mport)
    try:
        ok = wait_until(lambda: state(mport)["page"] == "main" and
                        page_field(state(mport), "nozzletemp"), 30)
        check("mirror: display_connector runs, its page is served", ok)
        seen = []

        def same():
            ms, es = state(mport), state(port)
            seen[:] = [ms["page"], {f["comp"]: f["attrs"]
                                    for f in ms["fields"]},
                       es["page"], {f["comp"]: f["attrs"]
                                    for f in es["fields"]}]
            return seen[0] == seen[2] and seen[1] == seen[3]
        check("mirror: same page and fields as the screen got",
              wait_until(same, 10), seen)
        check("mirror: view only", state(mport)["touch"] is False and http_req(
            mport, "POST", "/touch", {"type": "touch", "page_id": 1,
                                      "comp": 2})[0] == 403)
        touch(1, 2)
        check("mirror: a touch on the screen is seen, and the page it led to",
              wait_until(lambda: state(mport)["last_touch"] and
                         state(mport)["last_touch"]["comp"] == 2 and
                         state(mport)["page"] == "premove", 10),
              state(mport)["last_touch"])
        moon.push({"extruder": {"temperature": 180.0}})
        check("mirror: a status update is mirrored",
              wait_until(lambda: mirrored(mport, "main", "nozzletemp") ==
                         "180.0°C", 10), mirrored(mport, "main",
                                                   "nozzletemp"))
        r = subprocess.run(["grep", "-c", "Traceback",
                            os.path.join(tmp, "kiln_screen.mirror.log")],
                           capture_output=True, text=True, check=False)
        check("mirror: no traceback in its output", r.stdout.strip() == "0",
              r.stdout)
        note = read_text(os.path.join(proc.home, "printer_data", "logs",
                                      "screen-firmware.txt"))
        check("mirror: the screen firmware note is written too",
              "UI version: 1.2.14\n" in note and
              "state: untested\n" in note, note)
        ended = stop(proc)
        out = read_text(os.path.join(tmp, "kiln_screen.mirror.log"))
        check("mirror: SIGTERM stops display_connector as without it",
              ended and "Service stopped" in out, out[-300:])
    finally:
        if proc.poll() is None:
            stop(proc)
        moon.close()
        server.shutdown()
        panel.close()


def test_firmware_service(src, tmp):
    """display.py under kiln_screen.firmware, the emulator reporting three
    UI versions: the note, the warnings, and the screen working."""
    for version, state_, level in (("1.2.12", "tested", None),
                                   ("1.2.14", "untested", "WARNING"),
                                   ("9.9.9", "unsupported", "ERROR")):
        firmware_service_run(src, tmp, version, state_, level)


def firmware_service_run(src, tmp, version, state_, level):
    dc = src["display-connector"]
    scr = m.Model("emulator", actions=m.Actions.load(dc), touch=True,
                  fw_version=version)
    panel = emulator.Panel(scr).start()
    tag = "-" + version
    proc, moon = run_display(src, tmp, "kiln_screen.firmware",
                             panel.path, tag=tag)
    logs = os.path.join(proc.home, "printer_data", "logs")
    try:
        ok = wait_until(lambda: scr.page == "main" and str(
            scr.values.get("main", {}).get("nozzletemp", {}).get(
                "txt", "")).startswith("215."), 30)
        check("firmware %s: the screen works (page main, the nozzle "
              "from Moonraker)" % version, ok, scr.page)
        note = read_text(os.path.join(logs, "screen-firmware.txt"))
        check("firmware %s: the note says %s, with the emulator's "
              "model" % (version, state_),
              "UI version: %s\n" % version in note and
              "state: %s\n" % state_ in note and
              "screen model: TJC4827X243_011R\n" in note and
              "display_type: elegoo\n" in note, note)
        time.sleep(1.0)  # display_connector's own warning comes late
        drawn = any("WARNING" in str(d.get("text", ""))
                    for d in scr.snapshot()["draw"])
        check("firmware %s: display_connector's warning line on the "
              "screen only for a version it doesn't know" % version,
              drawn == (state_ == "unsupported"), drawn)
        ended = stop(proc)
        out = read_text(os.path.join(
            tmp, "kiln_screen.firmware%s.log" % tag))
        kiln = [ln for ln in out.splitlines() if " - Kiln: screen " in ln]
        check("firmware %s: %s in its output" % (
            version, "a %s line" % level if level else "no Kiln line"),
            [ln.split(" - ")[1] for ln in kiln] ==
            ([level] if level else []), kiln)
        # display_connector opens its log at the first error (delay=True
        # since 2026-11): no file is the same as an empty one
        own_path = os.path.join(logs, "display_connector.log")
        own = read_text(own_path) if os.path.exists(own_path) else ""
        check("firmware %s: display_connector.log (errors only) %s" % (
            version, "has it" if level == "ERROR" else "stays quiet"),
            ("Kiln: screen" in own) == (level == "ERROR"), own)
        check("firmware %s: no traceback, SIGTERM stops it" % version,
              ended and "Traceback" not in out and
              "Service stopped" in out, out[-300:])
    finally:
        if proc.poll() is None:
            stop(proc)
        moon.close()
        panel.close()


FAST_RETRY = """# the test's: display.py, Kiln's screen retries capped at 8 s
import runpy
from src.controller import listener
listener.SCREEN_RETRY_MAX = 8
runpy.run_module("display", run_name="__main__", alter_sys=True)
"""


def test_late_screen(src, tmp):
    """No screen at first (a port that can't be set up, every baud rate
    failing at once as in QEMU),
    then the emulator: Kiln's 0003 patch backs off and logs the failure
    once, and the screen is found when it comes. The wait's cap is 8 s
    here (59 s in the service) to keep the test short."""
    stubs = os.path.join(tmp, "stubs")
    check("late screen: the stubs folder is there (after the other runs)",
          os.path.isdir(stubs), stubs)
    with open(os.path.join(stubs, "fastretry.py"), "w",
              encoding="utf-8") as f:
        f.write(FAST_RETRY)
    link = os.path.join(tmp, "late-screen-tty")
    os.symlink("/dev/null", link)  # opens, but no serial port settings
    dc = src["display-connector"]
    scr = m.Model("emulator", actions=m.Actions.load(dc), touch=True)
    panel = None
    proc, moon = run_display(src, tmp, "fastretry", link)
    out_path = os.path.join(tmp, "fastretry.log")
    own_path = os.path.join(proc.home, "printer_data", "logs",
                            "display_connector.log")
    try:
        # tries at 0, 3, 8, 17 and 26 s (waits 2, 4, 8, 8 + 1 s each)
        ok = wait_until(lambda: "(3 tries)" in read_text(out_path), 30)
        time.sleep(12)  # try 4, a quiet one
        out = read_text(out_path)
        own = read_text(own_path) if os.path.exists(own_path) else ""
        grow = [ln.split(" - ", 2)[2] for ln in out.splitlines()
                if " - Kiln: no answer from the screen" in ln]
        check("late screen: one line each time the wait grows",
              ok and grow == [
                  "Kiln: no answer from the screen (2 tries); "
                  "next try in 5 s",
                  "Kiln: no answer from the screen (3 tries); "
                  "next try in 9 s, then once a minute"], grow)
        check("late screen: the failure's traceback once in its output "
              "(4 tries)", out.count("Traceback") == 1 and
              out.count("Error in listen()") == 1 and
              out.count("No baud rate suited") == 5, out[-1500:])
        check("late screen: the per-try lines once (listen start, "
              "python-nextion's baud scan)",
              out.count("Starting listen task") == 1 and
              out.count("did not work") == 8 and
              out.count("Attempting to reconnect") == 0, out[-1500:])
        check("late screen: display_connector.log has the failure once",
              own.count("Error in listen()") == 1 and
              own.count("Traceback") == 1 and
              own.count("Failed to connect to display") == 2, own)
        panel = emulator.Panel(scr).start()
        tmp_link = link + ".new"
        os.symlink(panel.path, tmp_link)
        os.replace(tmp_link, link)
        ok = wait_until(lambda: scr.page == "main" and str(
            scr.values.get("main", {}).get("nozzletemp", {}).get(
                "txt", "")).startswith("215."), 30)
        check("late screen: found within one wait once it answers "
              "(page main, the nozzle from Moonraker)", ok, scr.page)
        out = read_text(out_path)
        check("late screen: it says so, and its lines are back",
              re.search(r"Kiln: the screen answered after [45] failed "
                        r"tries", out) is not None and
              "Listen task now monitoring connection" in out, out[-1500:])
        ended = stop(proc)
        check("late screen: one process all along, SIGTERM stops it",
              ended and "Service stopped" in read_text(out_path))
    finally:
        if proc.poll() is None:
            stop(proc)
        moon.close()
        if panel:
            panel.close()


LOG_CAP = """# the test's: display_connector's own log file, 560 KB of errors
import logging
from src.controller import common
common.setup_logging()
common.ch_log.setLevel(logging.CRITICAL)  # its output: not needed here
h = common.file_log
print(type(h).__name__, h.maxBytes, h.backupCount)
for i in range(4000):
    common.logger.error("%s %d", "x" * 100, i)
"""


def test_log_file_cap(src, tmp):
    """Kiln's 0004 patch: display_connector.log is a RotatingFileHandler
    of 256 KB with one old copy, so a repeating error can't fill /data."""
    home = os.path.join(tmp, "home-logcap")
    logs = os.path.join(home, "printer_data", "logs")
    env = dict(os.environ, HOME=home, PYTHONDONTWRITEBYTECODE="1",
               PYTHONPATH=os.pathsep.join([
                   os.path.join(tmp, "stubs"), src["python-nextion"],
                   src["python-serial"], src["python-serial-asyncio-fast"]]))
    r = subprocess.run([sys.executable, "-c", LOG_CAP],
                       cwd=src["display-connector"], env=env,
                       capture_output=True, text=True, timeout=120,
                       check=False)
    check("log file: display_connector.log is rotating, 256 KB, one old "
          "copy", r.returncode == 0 and
          r.stdout.split() == ["RotatingFileHandler", "262144", "1"],
          (r.stdout, r.stderr[-500:]))
    log = os.path.join(logs, "display_connector.log")
    sizes = [os.path.getsize(f) if os.path.exists(f) else -1
             for f in (log, log + ".1", log + ".2")]
    check("log file: 560 KB of errors leave at most 256 KB and a .1 of at "
          "most 256 KB, no .2", 0 < sizes[0] <= 262144 and
          200000 < sizes[1] <= 262144 and sizes[2] == -1, sizes)
    last = read_text(log).splitlines()[-1] if sizes[0] > 0 else ""
    check("log file: the newest line is in the current file",
          last.endswith(" 3999"), last)


def main(argv):
    test_model()
    test_emulator()
    test_mirror_hooks()
    test_firmware()
    test_tile()
    test_static()
    test_init_script()
    dl = argv[0] if argv else (os.environ.get("BR2_DL_DIR") or
                               os.path.join(REPO, "buildroot", "dl"))
    tmp = tempfile.mkdtemp(prefix="tjc-")
    try:
        src = fetch_sources(dl, tmp)
        if src:
            test_tables(src["display-connector"])
            test_display_connector(src, tmp)
            test_firmware_service(src, tmp)
            test_late_screen(src, tmp)
            test_log_file_cap(src, tmp)
    finally:
        if failed and os.environ.get("KEEP"):
            print("kept %s" % tmp)
        else:
            shutil.rmtree(tmp, ignore_errors=True)
    if failed:
        print("tjc screen: %d FAILED: %s" % (len(failed), ", ".join(failed)))
        return 1
    print("tjc screen: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
