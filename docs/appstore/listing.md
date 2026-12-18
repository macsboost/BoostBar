# BoostBar — Mac App Store listing

## App information
| Field | Value |
|---|---|
| Name | **BoostBar** (fallback if taken: **BoostBar – Menu Bar Monitor**) |
| Subtitle (30 chars) | **Network, battery & disk lights** |
| Bundle ID | `com.macsboost.boostbar` |
| SKU | `BOOSTBAR-MAC-001` |
| Primary category | Utilities |
| Secondary category | Productivity |
| Price | Free |
| Age rating | 4+ (no objectionable content) |
| Copyright | © 2026 Macsboost Incorporated |
| Support URL | https://macsboost.com |
| Marketing URL | https://macsboost.com |
| Privacy Policy URL | https://macsboost.com/boostbar-privacy (publish the policy below there) |

## Promotional text (170 chars)
Live network graphs, battery watts in/out, and disk activity lights — right in your menu bar. Hover any readout for a detailed chart. May the boost be with you! ⚡

## Description
BoostBar is a tiny, fast menu bar monitor for your Mac.

NETWORK SPEED
• Live upload/download graph with KB/s or Kb/s readout
• Pick your own trace colors
• Hover for a 5-minute chart and data totals

BATTERY POWER
• See exactly how many watts are flowing into or out of your battery
• Hover for time-to-full or time-to-empty, plus a 10-minute power chart
• On Apple silicon, see what your charger is supplying and what your Mac is using

DISK ACTIVITY LIGHTS
• An LED for each drive that blinks with every read and write, like the classic hard-drive light
• Works with internal SSDs, external drives, USB flash drives and SD cards
• Choose each drive's LED color and blink length (default 35 ms)
• Hover a light to see volumes, free space and live read/write speed

KEEP AWAKE
• One click keeps your Mac from sleeping, indefinitely or for 15 minutes to 8 hours
• Optionally keep the display on too
• The googly eyes go bloodshot while your Mac is being kept awake

ALSO
• Launch at login
• Turn each readout on or off
• Lightweight native app: no Dock icon, minimal CPU

BoostBar is energydrinkware: free to use. If you like it, you can buy the developer an energy drink from the About window.

## Keywords (100 chars)
`menu bar,network,bandwidth,battery,watts,disk,activity,monitor,keep awake,caffeine,usb,stats,speed`

## What's New (first release)
First App Store release of BoostBar: network graphs, battery watts, disk activity lights, keep-awake, and hover charts.

## In-App Purchase
| Field | Value |
|---|---|
| Type | Consumable |
| Reference name | Energy Drink Tip |
| Product ID | `com.macsboost.boostbar.energydrink` |
| Price | $4.99 (Tier closest to $4.95) |
| Display name | Energy Drink ⚡ |
| Description | Buy the developer an energy drink. A tip that doesn't unlock anything, just says thanks. |
| Review screenshot | Screenshot of the About window showing the "Buy Mac an Energy Drink" button |

## App Privacy (nutrition label)
- **Data collection: Yes**
- **Identifiers ▸ Device ID**: *No*. The app uses a random ID it generates itself; answer under Usage Data.
- **Usage Data ▸ Product Interaction**: Collected · **Not linked to the user** · **Not used for tracking** · Purpose: **Analytics**
- **Diagnostics**: Not collected
- **Purchases**: handled by Apple (no data collected by the developer)

## Notes for App Review
> BoostBar is a menu bar–only app (LSUIElement); it has no Dock icon and no main window.
> Click the gauge/graph in the menu bar to open its menu.
>
> • Network, battery and disk readouts use public sysctl/IOKit registry reads. No elevated privileges and no Accessibility or Input Monitoring permission are used.
> • Disk lights: "Disk Lights…" in the menu lists drives; plug in a USB flash drive to see it appear.
> • Keep Awake uses IOPMAssertionCreateWithName.
> • Hover over any readout in the menu bar to see a detailed chart.
> • The About window ("About BoostBar…" in the menu) contains an optional consumable tip IAP (com.macsboost.boostbar.energydrink) that unlocks nothing.
> • This edition leaves out features that need access outside the App Sandbox (listed in the app under "What's Different in This Edition…" in the menu, and shown once after installation). That window has a "Get the Full Version" button that opens BoostBar's page on our website (biz-cord.com/boostbar?from=appstore) in the browser, where the free, notarized direct-download edition is offered. The app itself downloads and installs nothing.
> • Entitlements: outgoing connections (weather, the anonymous install count, the tip jar); incoming connections (a weather station's broadcasts on the local network, and an optional light-show stream for the holiday lights); user-selected files and app-scoped bookmarks (Export the Last Hour as CSV, and Settings ▸ Screen Saver ▸ Connect, below); location (local weather and the Wi-Fi network name).
> • Screen savers: the app does not install screen savers. Our four screen savers are a separate, optional, free download (a notarized disk image on our website); the user double-clicks each to install it with macOS's own prompt. Settings ▸ Screen Saver ▸ "Connect to Screen Savers…" asks the user to pick their ~/Library/Screen Savers folder in an Open panel, so the app can see the installed savers and write their options file there. Everything else in the app works without them.
> • Once per app version the app sends an anonymous install count (random app-generated ID, app version, macOS version, CPU type) to biz-cord.com. This is disclosed in the About window, can be disabled from the menu, and is declared in App Privacy.

## Screenshots (at least 1; 2880×1800, 2560×1600, 1440×900 or 1280×800)
1. Menu bar close-up with the network graph, battery watts and disk LEDs, plus the open menu
2. Network hover chart
3. Battery hover chart
4. Disk hover chart (with a USB drive)
5. Disk Lights window
6. About window

---

# Privacy Policy: BoostBar (publish at macsboost.com/boostbar-privacy)

**Effective:** November 22, 2026 · **Developer:** Macsboost Incorporated (mac@supermac.net)

BoostBar runs entirely on your Mac. Network, battery and disk statistics are read and displayed locally and are never sent anywhere.

**Install count.** Once per app version, BoostBar sends a single message to biz-cord.com containing: a random identifier generated by the app (not tied to you, your Apple ID or your hardware), the BoostBar version, the macOS version, and the processor type. It is used only to count installs and versions. It contains no name, email, location, IP-based profile, file names or usage content. You can turn it off from the BoostBar menu (**Share Anonymous Install Count**). Server logs may briefly record the connecting IP address, as with any web request; it is not linked to the install ID or used to identify you.

**Purchases.** Optional tips are processed by Apple through the App Store. We do not receive your payment details.

**No tracking, no ads, no selling of data.** BoostBar does not track you across apps or websites.

**Children.** BoostBar is not directed at children and collects no personal information.

**Contact.** mac@supermac.net
