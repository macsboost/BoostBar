# ClipBridge for iPhone: the test app

The first step of ClipBridge for iPhone. iOS doesn't let an app read or write the clipboard in the background, so this
app answers one question before the rest is built: **can one hold of the Action button copy across, either way, without
leaving the app on screen?** It is not a finished app and isn't published.

Free for noncommercial use; see [NOTICE.md](NOTICE.md).

## What it does
- **Pairs** with a computer by its code and a 6-digit number both show, or by holding one number key on both.
- **Copy Across**: one press, whichever way the copy needs to go. The last copy wins, and what is on the phone's
  clipboard is taken for the last thing copied (iOS doesn't say when it was).

  | Phone's clipboard | A computer's copy under 2 minutes old | |
  |---|---|---|
  | unchanged | yes | gets it |
  | changed | no | sends the phone's |
  | changed | yes | sends the phone's. For 2 minutes the card says "Office PC had a copy too", with **Get** |
  | unchanged | no | nothing |

- **Opening the app** does the same with nothing to press, except that the group's newest copy isn't sent a second time.
- **On screen**, a computer's copy arrives by itself, unless that would wipe out something just copied on the phone.
- **Removes** a machine (the red minus beside it, or a swipe to the left), which takes it out of the group everywhere, and **forgets all** of them: the phone leaves the group, and the computers keep each other.
- **Wi-Fi first, Bluetooth as a helper**, for pairing and for text and pictures up to 4 MB. Nothing depends on Bluetooth.
- **Finds computers without Apple's multicast permission**: through Bonjour, where every ClipBridge announces itself, this app too while it is open. If that finds nothing within about 2 seconds it asks the addresses next to its own on Wi-Fi, never on cellular. If Local Network is switched off for the app, it says so.

## The actions
| Action | Who touches the clipboard |
|---|---|
| Copy Across | the app, in the background |
| Copy Across Text, Copy Across Picture | Shortcuts: Get Clipboard, the action, Copy to Clipboard |
| Send to ClipBridge | nobody: a shortcut hands it a photo, text, a link or a file. Also an action in the share sheet |
| Open and Copy Across | the app, opened for it: what is left if the others fail |

The log in the app says for each what iOS let through, and how long it took.

## The button in the Camera app
A shortcut for the Action button, made by hand once (iOS 18.2 or later). Not tried on a phone yet:
1. Get Current App.
2. If the app's Name is Camera: Get Latest Photos (1), then Send to ClipBridge.
3. Otherwise: Copy Across.

Take the photo with Camera Control or a volume button, then hold the Action button.

## The paperclip in Control Center
Needs iOS 18. Open Control Center, press + at the top left, Add a Control, ClipBridge. White: a tap copies across. Green on
white: a computer has a copy for this phone, and a tap gets it, without reading the phone's clipboard. It is lit while a tap
is being done, too.

`Control/` is the small program iOS draws it from; `Shared/Paperclip.swift` is what it and the app share. While the app
sleeps, each drawing asks the machines (at most 2.5 s) and hangs up at the first word of a copy. In the simulator iOS draws
it when it is added, after a tap and when the app says so, but not each time Control Center opens: so green can come late.
A tap always asks again. The log lines called "paperclip" say when it was drawn and how long the asking took.

## On a phone
Open `ClipBridge.xcodeproj` in Xcode 26 or later, connect the iPhone, pick it at the top, press Run. Xcode makes the
signing profile itself. The tests' remote control (`App/Drive.swift`) is only built for the simulator.

## Layout
| | |
|---|---|
| `App/` | the iPhone's own part. `Across.swift` has the rules, `Actions.swift` the actions, `Phone.swift` clipboard and links |
| `../mac/Sources/ClipBridge` | the core, shared with the Mac app and BoostBar |
| `test/run.py` | all the tests, on a Mac: read the top of the file first |
| `test/human.py` | a random person with two PCs and the phone; without `--drive` it runs anywhere, on a stand-in phone |
| `test/CHECKLIST.md` | what is done by hand, or by a computer-use tool |
| `make-project.py` | writes the Xcode project |
