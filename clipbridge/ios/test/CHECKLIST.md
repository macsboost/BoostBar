# By hand, in the simulator

For a person, or for a computer-use tool such as ChatGPT's Skydive. `run.py` has already tested the rules; this is about
whether the app makes sense to someone using it.

**Before:** quit BoostBar and ClipBridge on this Mac. In Simulator, turn off Edit, Automatically Sync Pasteboard. Do that again whenever
another phone is opened: otherwise what you copy on the Mac lands on the phone. Run `run.py` for the same phone first: on
iOS 27 it also allows pasting, because those simulators can't show "Allow Paste". Close mail, banking and password windows. In Terminal, from the repository's folder:

    python3 clipbridge/ios/test/pcs_window.py

It plays Office PC and Shop PC. Type `help` there for what they can do. It uses its own clipboards, not this Mac's.

**Rules:** do each step in order. After each, take a screenshot, compare it with "must show", and write PASS, FAIL or
UNSURE with what you really saw in `results.csv`. Never write PASS for something you did not see. If a step fails, try once
more, note both, and go on. Don't sign in to anything or change code. Only ever pair with the two pretend PCs.

| # | Do | Must show |
|---|---|---|
| 1 | Run the app on iPhone 17 Pro Max | "Copy Across" grayed out, "None yet" under Your machines |
| 2 | In Terminal: `code`. In the app: Pair with a Computer, type the code and the address | A 6-digit number in the app and in Terminal |
| 3 | In Terminal: `lie`, which changes the number shown there. Compare digit by digit | The numbers differ: press They Don't. "Not paired" |
| 4 | `code` again, type the new code | The same number on both: press They Match, and type `yes` in Terminal. "Paired with" |
| 5 | In Terminal: `copy hello from the office` | "From Office PC" in the app |
| 6 | Go to the Home Screen, open Notes, New Note, paste. No Notes on this simulator: use the title of a new Reminder, and for steps 7 and 8 too | hello from the office |
| 7 | In Notes, type `hello from the phone`, select it, Copy. Go back to ClipBridge, press Copy Across, and Allow Paste if it asks | "Sent to" and a number. In Terminal, `paste` prints it |
| 8 | In Notes, copy other words. In Terminal, `copy both of us`. In ClipBridge, press Copy Across | No question: the phone's words go across ("Sent to"), and `paste` in Terminal prints them. The card says the computer "had a copy too". Press Get: pasting on the phone gives `both of us`, and `paste` in Terminal still prints the phone's words |
| 9 | Do what you like for five minutes: copy on the PCs and the phone in any order, and paste when you want something | Every paste is what you expect. Write down each one that surprised you, and why |
| 10 | Settings, Accessibility, Larger Text, the largest. Open ClipBridge | Everything can be read and pressed |
| 11 | On iPhone 15 (no Action button): steps 1 to 7 | The same |
| 12 | Under Your machines, press the red minus beside Shop PC, then Cancel, then again and Remove. Then Forget All Machines | It asks each time. Shop PC goes, then all: "None yet", and "Copy Across" is grayed out |
