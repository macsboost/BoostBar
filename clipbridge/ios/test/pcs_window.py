#!/usr/bin/env python3
"""Office PC and Shop PC in a Terminal window, for trying the iPhone app by hand (CHECKLIST.md)."""
import tempfile

from pcs import two_pcs, wait

HELP = """  code            Office PC shows a pairing code and its address
  lie             show a wrong number, to see whether it is noticed
  yes / no        the numbers match, or don't
  copy <words>    copy on Office PC        shop <words>    copy on Shop PC
  paste           what each PC would paste
  quit"""


def main():
    office, shop = two_pcs(tempfile.mkdtemp(prefix="cb-hand-"))
    print("Office PC and Shop PC are on, and paired with each other. Type help for what they can do.")
    while True:
        try: line = input("> ").strip()
        except EOFError: return
        do, _, words = line.partition(" ")
        if do == "code":
            office.ui.sas = None
            print(f"  code {office.engine.start_invite()}   address 127.0.0.1:{office.lan.tcp_port}")
            if wait(lambda: office.ui.sas, 110): print(f"  number {office.ui.sas}   the same on the phone? yes or no")
        elif do == "lie" and office.ui.sas: print(f"  number {(int(office.ui.sas) + 271828) % 1000000:06}")
        elif do in ("yes", "no") and office.ui.respond: office.ui.respond(do == "yes"); print("  ok")
        elif do == "copy": office.copy_text(words)
        elif do == "shop": shop.copy_text(words)
        elif do == "paste":
            for p in (office, shop): print(f"  {p.name}: {(p.paste() or ('', 'nothing'))[1]}")
        elif do == "quit": return
        else: print(HELP)


if __name__ == "__main__":
    main()
