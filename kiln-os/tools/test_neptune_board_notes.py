#!/usr/bin/env python3
"""Test of the Neptune 4 Max's boot notes
(buildroot/package/neptune4max-system/rootfs/usr/libexec/neptune/board-notes,
docs/neptune4max/install.md "What the printer tells you"): which notes a
boot gets from what it shows (the serial devices, klippy's state and the
mainboard MCU's version), and the files Moonraker's kiln_os reads. No
printer: klippy's answers are given, the notes folder is a temp folder.

usage: python3 tools/test_neptune_board_notes.py
"""
import importlib.machinery
import importlib.util
import json
import os
import pathlib
import sys
import tempfile

REPO = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = (REPO / "buildroot/package/neptune4max-system/rootfs/usr/libexec"
          / "neptune/board-notes")
passed = failed = 0


def check(name, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print(f"  ok   {name}")
    else:
        failed += 1
        print(f"  FAIL {name} {detail}")


def load():
    loader = importlib.machinery.SourceFileLoader("board_notes", str(SCRIPT))
    spec = importlib.util.spec_from_loader("board_notes", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def main():
    bn = load()
    ours = "v0.13.0-827-g29d4ec2d6-kiln-20261214"
    # The versions seen: Elegoo's (OpenNept4une's ElegooSD-restore.bin
    # reports this one), the printer Kiln was brought up on, Kiln's
    stock = "v0.10.0-530-g3387a9c2-dirty-20230308_184216-mkspi"
    own = "v0.13.0-827-g29d4ec2d6-dirty-20261113_111813-neptune4max"
    eddy = ["usb-Klipper_rp2040_504450611074121C-if00"]
    silent = ("mcu 'mcu': Unable to connect\nOnce the underlying issue is "
              "corrected, use the\n\"FIRMWARE_RESTART\" command")

    print("== which notes")
    check("Kiln's firmware, ready: nothing",
          bn.decide(eddy, "ready", "Printer is ready", ours, ours) == {})
    check("the bring-up printer's own Klipper build: nothing",
          bn.decide(eddy, "ready", "Printer is ready", own, ours) == {})
    n = bn.decide([], "ready", "Printer is ready", stock, ours)
    check("Elegoo's firmware answering: the microSD step, both versions",
          list(n) == ["mcu-firmware"] and stock in n["mcu-firmware"]["text"]
          and ours in n["mcu-firmware"]["text"]
          and "elegoo_k1.bin and X_4.bin" in n["mcu-firmware"]["text"]
          and "microSD" in n["mcu-firmware"]["text"], n)
    n = bn.decide([], "error", "Protocol error", stock, ours)
    check("Elegoo's firmware with klippy in an error: the same note",
          n.get("mcu-firmware", {}).get("title") == bn.MCU_STOCK["title"], n)
    check("an old Klipper without the mkspi name (v0.11): the same note",
          "mcu-firmware" in bn.decide([], "ready", "",
                                      "v0.11.0-122-ge6ef48cd", ours))
    check("a Klipper 0.12 build of somebody else: nothing",
          bn.decide([], "ready", "", "v0.12.0-45-g1234567", ours) == {})
    n = bn.decide([], "error", silent, "", ours)
    check("the mainboard doesn't answer: the microSD step, or something else",
          n.get("mcu-firmware", {}).get("title") == bn.MCU_SILENT["title"]
          and "worked with Kiln OS before" in n["mcu-firmware"]["text"],
          n)
    check("the same while klippy is still starting: nothing yet",
          bn.decide([], "", silent, "", ours) == {})
    check("another MCU that doesn't answer (the probe's): nothing",
          bn.decide([], "error", "mcu 'eddy': Unable to connect", "",
                    ours) == {})
    check("a config error: nothing",
          bn.decide(eddy, "error", "Option 'x' is not valid in section 'y'",
                    "", ours) == {})
    for dev in ("usb-Klipper_stm32f103xe_31FFD6055641363617561157-if00",
                "usb-MKS_DRIVER_BOOT_2052336B5632-if00"):
        n = bn.decide(eddy + [dev], "ready", "", ours, ours)
        check(f"a USB toolhead board ({dev[:23]}): not for this printer",
              list(n) == ["wrong-board"]
              and "ribbon cable" in n["wrong-board"]["text"]
              and "return-to-stock" in n["wrong-board"]["text"], n)
    for note in (bn.WRONG_BOARD, bn.MCU_STOCK, bn.MCU_SILENT):
        check(f"\"{note['title']}\": what Moonraker's kiln_os takes",
              0 < len(note["title"]) <= 80 and 0 < len(note["text"]) <= 1100
              and note["url"].startswith("https://")
              and "/docs/neptune4max/install.md#" in note["url"], note)
    guide = (REPO / "printer-docs/meta-neptune4max/neptune4max/install.md")
    heads = {"#" + "-".join("".join(c for c in h.lstrip("# ").lower()
                                    if c.isalnum() or c in " -").split())
             for h in guide.read_text().splitlines() if h.startswith("#")} \
        if guide.is_file() else set()
    for note in (bn.WRONG_BOARD, bn.MCU_STOCK, bn.MCU_SILENT):
        check(f"\"{note['title']}\": its link is a heading of install.md",
              "#" + note["url"].split("#", 1)[1] in heads, sorted(heads))

    print("== the files and the console")
    with tempfile.TemporaryDirectory() as td:
        bn.NOTES = os.path.join(td, "notices")
        said = []
        bn.say = said.append
        shown = bn.publish(bn.decide([], "error", silent, "", ours), {})
        f = pathlib.Path(bn.NOTES, "mcu-firmware.json")
        check("a note: its file, said once",
              json.loads(f.read_text()) == bn.MCU_SILENT and len(said) == 1
              and said[0].startswith("The mainboard doesn't answer. "), said)
        shown = bn.publish(bn.decide([], "error", silent, "", ours), shown)
        check("the same note again: not said again", len(said) == 1, said)
        shown = bn.publish(bn.decide([], "ready", "", stock, ours), shown)
        check("the board answers now, with Elegoo's firmware: the other note",
              json.loads(f.read_text())["title"] == bn.MCU_STOCK["title"]
              and len(said) == 2, said)
        shown = bn.publish(bn.decide([], "ready", "", ours, ours), shown)
        check("the cause is gone: the file too, and said so",
              not f.exists() and os.listdir(bn.NOTES) == [] and shown == {}
              and said[-1].startswith("no longer so: "), said)

    print("== installed and started")
    pkg = REPO / "buildroot/package/neptune4max-system"
    mk = (pkg / "neptune4max-system.mk").read_text()
    s98 = (pkg / "rootfs/etc/init.d/S98printer-health").read_text()
    pb = (REPO / "buildroot/board/neptune4max/post-build.sh").read_text()
    check("executable in the image, started by S98printer-health",
          "usr/libexec/neptune/board-notes" in mk
          and "setsid /usr/libexec/neptune/board-notes < /dev/null "
              "> /dev/null 2>&1 &" in s98)
    check("only the Neptune's image has kiln_os's marker",
          ': > "$TARGET/usr/lib/kiln/device/board-notes"' in pb
          and not any("device/board-notes" in p.read_text(errors="replace")
                      for d in ("ad5x", "creator5", "common")
                      for p in (REPO / "buildroot/board" / d).glob(
                          "post-build.sh")))
    print(f"\n{passed} passed, {failed} failed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
