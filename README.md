# MeshCoreRepeaterManager

<p align="center">
  <img src="app/assets/icon/icon.png" alt="MeshCoreRepeaterManager" width="132" height="132">
</p>

**MeshCoreRepeaterManager updates MeshCore repeater firmware over the air, from your phone
or laptop: no tower visit, no laptop at the site, and no extra traffic across
your mesh.**

A repeater on a hill, a roof or a water tower is hard to reach and easy to
put off updating. Plugging in a USB cable means a climb, a ladder or a drive.
MeshCoreRepeaterManager lets an authorised operator send a release to that repeater
through a MeshCore companion that is already on the mesh. The repeater
verifies the image, stores it in its spare firmware slot, and only boots it
when you say so. If the new firmware cannot start its radio, the repeater
flips back to the one that worked, by itself.

The app is a companion for the **[MeshCore](https://github.com/meshcore-dev/MeshCore)
repeater firmware fork**; the over-the-air feature is part of that firmware.
The companion device stays on its stock firmware.

## Download

Releases are on the
**[MeshCoreRepeaterManager releases page](https://github.com/jhuebert/MeshCoreRepeaterManager/releases)**:

| Platform | What to download | Notes |
|---|---|---|
| Android | `MeshCoreRepeaterManager-<version>-universal.apk` | Sideload it; play services are not needed. |
| Linux | `MeshCoreRepeaterManager-<version>-linux-x64.tar.gz` | Unpack and run `meshcorepeatermanager`. |
| Windows | `MeshCoreRepeaterManager-<version>-windows-x64.zip` | Unpack and run `meshcore_repeater_manager.exe`. |
| macOS | `MeshCoreRepeaterManager-<version>-macos.zip` | Unpack and open `meshcore_repeater_manager.app`. |

The desktop builds are unsigned: Windows SmartScreen and macOS Gatekeeper
will ask you to confirm the first launch. Android installs are signed with
the project's app key, so upgrading an existing install keeps your data.

## What you need

- A repeater running the **update-enabled MeshCore fork**: see
  [jhuebert/MeshCore](https://github.com/jhuebert/MeshCore). A stock repeater
  replies "this firmware does not speak the ota CLI" when you check it.
  nRF52 repeaters also need a one-time USB seed. Use the board's `-seed.zip`
  and `nrf52_seed_install.py` from the release; the
  [seed install guide](https://github.com/jhuebert/MeshCore/blob/repeater-filter/OTA.md#installing-the-seed-usb-one-time)
  covers the steps and the Linux serial port group. A UF2 drag is not the
  supported first-install path.
- A **MeshCore companion** the app can reach: by Bluetooth on Android, macOS
  or Linux, or over your network (Wi-Fi or Ethernet) on any platform. Windows
  supports network connections only.
- **Administrator access to the repeater.** Either the companion is already
  approved as an administrator on the repeater (no password needed), or you
  know its admin password.
- The firmware file you want to install. The app can download the fork's
  releases for you, or you can pick a `.bin` file: including your own build.

## Getting started

The app walks you through eight steps. You can go back at any point; nothing
is changed on the repeater until you press **Start update**, and nothing boots
until you confirm at the end. The exact comparison with the repeater's running
image happens on the Transfer screen, after you start, on the channel you chose
there: so its traffic never uses the live mesh when you picked a private one.

### 1. Connect the companion

![Connect screen](docs/images/01-connect.png)

Pick **Bluetooth** on Android, macOS or Linux, or **TCP / Wi-Fi** anywhere
(desktop opens on TCP; Windows has no Bluetooth). A phone can also reach a
companion over Wi-Fi. Tap a companion you find, or enter its `host:port`.
When the connection succeeds the app moves straight to repeater selection:
there is nothing else to press.

The **Firmware library** is available here before you connect. It is the
same screen as step 4, used for managing your files instead of picking one:
download GitHub release versions, import `.bin` files, or delete images you
no longer need.

### 2. Pick a repeater

![Pick a repeater](docs/images/02-repeater.png)

The **Repeaters** tab lists repeaters your companion knows. Use the search
box to narrow the list by repeater name or public key. Repeaters the
companion marks as favourites appear first with a star; the star is read-only
here, so manage favourites in the companion app. The refresh button reloads
the companion's contact list, for example after auto-add has learned a new
repeater. For one that is not in the list, use the **Public key** tab and
paste its 64-character key.

### 3. Sign in

![Sign in](docs/images/03-admin.png)

The app signs in as the repeater's administrator and reads its details:
firmware version, board, and whether it is running normally. **The password
is optional**: leave it blank when the companion is already approved as an
administrator. Tapping **Sign in** signs you in and takes you straight to the
firmware step.

### 4. Choose firmware

![Choose firmware](docs/images/04-firmware.png)

The **GitHub** tab lists the fork's releases as **versions**: one row per
version, newest first. **Stable** and **Dev** are separate tabs. Only versions
with a file for the repeater's board are shown, and the app picks that file
for you: there is no board picker and no per-device list to manage.

Versions are named `v<version>`, for example `v1.18.0-r4`, the same token the
repeater reports. Versions saved under the older `filter` names are removed the
first time the app starts after this update, so download them again.

- Tapping a version downloads **its file for your board** (if it is not
  already on the device) and selects it for this update.
- If the repeater did not answer its capability check (Sign in shows **Board:
  unknown**), the app cannot detect the board. All versions stay listed and
  tapping one asks you to pick the image for your board; a mismatched image
  is still refused by the repeater.
- The **cloud button** on a version saves **that whole version** (the file
  for every board) on your device for offline use. The cloud icon shows the
  state: outlined cloud = nothing saved, filled cloud = partly saved, cloud
  with a check = saved.
- A saved version shows the done cloud icon on its row, and a trash icon
  deletes the version and all of its files.
- **Imported** shows your `.bin` files: one row per file: and is where you
  add your own build.

### 5. Radio settings

![Radio settings](docs/images/06-radio.png)

First choose how the update reaches the repeater:

- **Over the mesh** sends the image on the channel you choose below. This is
  the default and needs no WiFi.
- **Over Bluetooth** connects this device directly to a repeater that
  advertises the fork's Bluetooth update service (nRF52 OTA builds and ESP32
  repeaters and observers). The companion starts the service with
  `start ota ble`, then the phone sends the same verified update over
  Bluetooth and waits for the same Commit step. New firmware is diffed and
  compressed first; older firmware receives the full image. No radio plan
  applies. If the companion is connected over Bluetooth, the app releases it
  during the transfer and reconnects it before commit; a TCP companion stays
  connected.
- **Over WiFi** uses the repeater's WiFi. The app decides from read-only
  answers whether it will be on a `MeshCore-OTA` hotspot or on the repeater's
  own WiFi network. Only one of those is offered at a time. Recent fork
  firmware sends the same verified op stream as over the mesh, with resume
  and a Commit step, and the app prefers that automatically. Newer firmware
  also runs the running-image comparison and compression before sending;
  older firmware receives the full image. Older firmware
  and stock repeaters use the built-in update page as a fallback. On Android
  the app shows one system dialog to join the hotspot instead of manual
  settings steps; on desktop it tries to join for you. The first join also
  asks for the Nearby devices permission: allow it once, then approve the
  `MeshCore-OTA` network dialog. If the network is not found, check that the
  repeater's hotspot is running and retry. Joining
  `MeshCore-OTA` takes a phone off its own WiFi, so that path needs the
  companion over Bluetooth; a TCP companion is only reachable on the network
  the phone leaves. The app keeps a healthy Bluetooth link through the
  switch. This works on ESP32
  repeaters, including stock firmware, and is a quick way to install the fork
  on a repeater you can reach over WiFi. There is no password, so use it only
  on a network you trust.
- **Download on the repeater** is offered on observer builds. The repeater
  fetches the selected release itself using its version and SHA-256, verifies
  it, and waits for the same Commit update step as a mesh transfer. No upload
  from this device is needed.
- **Over Bluetooth DFU** is offered on nRF52 repeaters. Any nRF52 repeater,
  stock or fork, can be brought onto the fork this way. A node reporting an
  unsupported or missing `ota status` gets the plain image, while a seeded
  node installs the matching OTA build so LoRa OTA survives. The app asks the
  repeater to enter DFU mode over the companion link and scans for `DfuTarg`
  for the transfer; if the link cannot enter DFU mode it asks you to hold
  BOOT, tap reset, and tap Retry. Only the Android BLE path is implemented;
  anywhere else it falls back to the Nordic DFU app with a manual prompt. A
  plain DFU reports a version match and has no roll back. The one-time
  Stage0 seed stays USB only.

A firmware transfer over the mesh uses a lot of airtime, so choose where it runs:

- **Live mesh**: use your normal channel and the saved path to the repeater.
  You can enter a different path.
- **Temporary private channel**: the repeater switches to a private channel
  for the transfer and the companion is tuned to it directly; both go back
  afterwards. The update goes straight between them, so no other node hears
  it. The repeater keeps the channel on in 15-minute chunks and renews it
  automatically while the transfer runs: there is no time limit to set. If
  radio2 is enabled, it is paused for the duration of the private channel and
  restored afterwards.
- **The repeater's second channel (radio2)**: the repeater keeps serving the
  mesh on its normal channel and carries the update on its second channel.
  The companion is tuned to it for the transfer. If radio2 was already
  enabled, the app uses the preset the repeater reports and leaves its
  settings alone.

The screen shows the repeater's current radio settings, including radio2's
preset when it is enabled. The app suggests a frequency for a new temporary or
second channel; you can change it. On Android the screen stays on during the
update, and a foreground notification keeps the transfer alive if you go to
the Home screen.

### 6. Review

![Review](docs/images/07-review.png)

The review screen shows everything you picked before anything goes on air:
the companion and how it is connected, the repeater and its board, the
firmware it runs now, the firmware you are installing, the file size, and the
channel choice. **Start update** begins the transfer: the
new firmware does not start until you confirm at the end.

The exact comparison has not run yet: it starts on the Transfer screen, on the
channel chosen above. The repeater supplies the bytes it already has.

### 7. Transfer

After you press Start, the repeater first compares its **own running firmware**
with the image you picked. It reports its image size, segment table and
whole-image hash; the app then sends short fingerprints of blocks of the new
image: up to twelve per exchange: and the repeater replies with the offsets
where each block already exists. Because matches are found by content, a code
change that shifts every later byte does not force a full upload, and you do
**not** need the old firmware on this device. Newer firmware runs the same
comparison over WiFi ops and Bluetooth too; older firmware falls back to a
full-image stream. On repeaters that advertise DEFLATE (ESP32 and nRF52 OTA
builds), new bytes are compressed before they are sent and expanded by the
repeater as they arrive. Builds that report no codec send raw literals. If
the repeater already runs exactly this image, the transfer stops here without
staging anything. You can stop the comparison at any time; nothing has been
sent.

The app puts the new firmware into the repeater's **spare** slot, sends the
changes as normal encrypted requests, and the repeater asks for anything it
missed. You can watch progress and a log, plus an **estimated time left based
on how fast the transfer is actually going**. It takes longer than the radio
speed alone suggests, because the repeater pauses to write each batch to its
storage. **Pause** is available at any time: it stops the upload but keeps the
part the repeater already received, so you can continue later from the Connect
screen without sending it again. If contact with the repeater is lost, or the
companion link drops, the transfer pauses in the same way instead of failing.
Nothing is applied until you explicitly commit.

### 8. Commit and verify

Once the transfer is complete, the repeater has already checked the file.
**Commit update** switches to the new firmware and restarts the repeater.
The app signs back in and confirms it came back on the new version.

If the new firmware cannot start its radio, the repeater switches back to the
old version by itself. Once the result is clear you can also switch back
manually with **Roll back**: the app reports that as a
rollback, never as a successful update. Until the reboot is settled the app
waits instead of guessing, so the rollback button stays unavailable.

## Resuming an interrupted update

If the app crashes or the phone reboots partway through a transfer, the
repeater keeps the part it already received. When you reopen the app, the
**Unfinished update** row on the Connect screen takes you to a recovery screen.
Enter the admin password again (it is never saved), and the app checks how far
the repeater got. On firmware with the capability API it also compares a
per-session id to prove the repeater did not restart, and reads back the bytes
already staged to confirm they match the saved image before sending more:

- **Resume upload**: only the missing part is sent. The firmware image and
  the exact op stream were saved on the phone, so there is no re-download and
  no re-comparison.
- **Apply update**: if the upload and the repeater's own check
  had completed before the app died, you can go straight to the commit step.
- **Start a different update**: cancels the resume, discards the repeater's
  staged image, and opens the firmware picker. Use this if you changed your
  mind about which version to install.
- **Start a different update** on the recovery screen does the same thing. Pausing from
  the transfer screen instead keeps what has already been uploaded.

This works while the **repeater** stays powered. If the repeater itself
reboots, its staged image is lost and the upload has to start over: but the
firmware is still on the phone, so you do not have to download it again. The
saved update is cleared once the new firmware is verified, or when you cancel.

## Going offline

The **cloud** button on the firmware screen switches the app offline. In
offline mode it never contacts GitHub: not for the release list, not for a
firmware file. The **GitHub** tab then shows only the versions saved on this
device, like a music app's downloaded list. **Imported** is available in both
modes.

The setting is remembered, so a device that goes into the field stays offline
across restarts. Switch it back on when you have a connection.

To prepare: while on Wi-Fi, open **Choose firmware → GitHub** and tap the
cloud button on the version you want. Its file for every board is saved. You no longer need to save the version
the repeater currently runs: it hashes its own firmware for the comparison. The **Firmware library** on the main
screen manages what is stored: download versions, delete ones you no longer
need, and see downloaded versions (one row per version) and imported `.bin`
files (one row per file) separately.

## The firmware library

**Firmware library** on the main screen is the same screen as step 4, outside
the update flow. Use the **GitHub** tab to download released versions (tapping
a version downloads its missing files), see saved versions in offline mode
(one row per version), and delete a version with the trash icon on its row.
Use the **Imported** tab to add your own `.bin` file (one row per file) and
delete files you no longer need. Deleting a file selected for an update just
clears that selection.

Imported files and downloaded versions are listed separately on purpose:
downloaded files come from releases (labelled with the board and version),
while an imported `.bin` is just a file you supplied. Neither is used as a
delta base: the repeater hashes its own running image during the transfer, so
a smaller update does not depend on what is stored here.

## Custom firmware

Your own builds work just like releases:

1. Build your firmware (the repeater side needs the update feature).
2. **Firmware library → Imported tab → Import a .bin**, on any platform.
3. Select it on the **Imported** tab (or a saved version on the **GitHub**
   tab, in either mode).

The app compares the file with the repeater's running firmware on the transfer
screen and sends only the parts that differ. If the repeater cannot hash its image, it
sends the whole file.

A custom file has no board name, so the app uses the board the repeater
reports. If the repeater did not answer that check, the app retries the handshake
with a longer timeout; if that fails too, it asks you to pick a board before
starting. The repeater still
refuses firmware built for another board and still checks the fingerprint, so
a wrong file cannot be installed by mistake.

![Firmware library](docs/images/09-library.png)

## Safety and limits

- **Nothing starts until you confirm.** The transfer only writes to the spare
  slot: the firmware you are running is untouched.
- **The repeater checks the file itself**, not just the app. A mismatch throws
  away the transfer.
- **Only an administrator can start**, using the same sign-in as other
  repeater settings.
- **A bad update undoes itself.** The new firmware must start its radio; if it
  cannot, the old firmware is restored.
- **A low battery pauses the transfer.** Charge or power the repeater first.
- **The wrong model is refused.** The firmware must match the repeater's
  board.
- The companion is used as shipped. Relays on the path need no custom
  firmware.
- A WiFi upload reboots the repeater as soon as the page accepts the image.
  There is no verified spare slot to commit, so Roll back is not offered for
  that method. The app verifies the running version, and a fork repeater also
  confirms the image hash. Stock firmware cannot report a hash, so its result
  is labelled as a version match only.

## Troubleshooting

| What you see | What it means |
|---|---|
| "This firmware does not speak the ota CLI" | The repeater is not running an update-enabled fork build. Flash one over USB/Wi-Fi first. |
| "This repeater has no OTA update slot" | The repeater answers `ota status` but has no spare slot to stage into. Flash an OTA-enabled fork build over USB first. nRF52 boards also need the one-time seed: run `nrf52_seed_install.py` with the board's `-seed.zip` from the release. See the [seed install guide](https://github.com/jhuebert/MeshCore/blob/repeater-filter/OTA.md#installing-the-seed-usb-one-time). |
| "login rejected" | The password is wrong and this companion is not approved as an administrator. Try the password, or approve the companion on the repeater. |
| "logged in, but not as admin" | The companion is approved only as a guest. Give it administrator rights on the repeater. |
| "No saved route" | The companion does not know a path to the repeater. Set a direct path on the radio step, or use a private channel. |
| "battery gate active" | The repeater's battery is low. Charge or power it. |
| "the node refused ... radio2" | radio2 cannot use that channel because it conflicts with the repeater's radio settings or cannot be scanned. Pick another frequency, or turn off the conflicting setting named in the error. |
| "the image did not pass verification" | The app could not match the repeater's current firmware to a file in your library (or the file is damaged). Pick the file the repeater runs, or send the whole file. |
| The transfer stalls | A lost reply, not necessarily a lost update. Wait for the retry. If contact is lost for good, the transfer pauses and keeps the part the repeater received: reconnect and continue from the Connect screen. |
| The repeater does not answer after the update | It may be switching back. Check again with the app; if it is back on the old version, the new firmware failed to start. |
| "The repeater has no WiFi update page" | The board or build does not serve the update page, or WiFi update is disabled. Use the mesh method. |
| "Join MeshCore-OTA in your device settings" | The repeater opened its hotspot. Join that network and tap Retry. To use your own network instead, go back to the Radio step and choose again. |
| "the download failed" on an observer | The repeater could not reach its download source. Check its WiFi credentials and clock, then retry. |

## Screenshots

| Firmware picker | Offline view |
|---|---|
| ![Firmware](docs/images/04-firmware.png) | ![Offline](docs/images/08-offline.png) |

| Radio settings | Review |
|---|---|
| ![Radio settings](docs/images/06-radio.png) | ![Review](docs/images/07-review.png) |

| Repeater list | Firmware library |
|---|---|
| ![Repeaters](docs/images/02-repeater.png) | ![Library](docs/images/09-library.png) |

## How it works (short version)

The app sends each step to your companion, which forwards it to the repeater
as a normal encrypted request: the same kind used to check the repeater's
status. The request follows the path you chose, or goes straight to the
repeater when it is in range, so any relays on the way need no special
firmware. The repeater collects the update in its spare slot, checks the
file's fingerprint, and waits for you to confirm. On the first start, if the
new firmware cannot use its radio, the repeater goes back to the old one.

The exact message format is documented for developers in the fork's
[`OtaUpdate.h`](https://github.com/jhuebert/MeshCore/blob/lora-ota/examples/simple_repeater/OtaUpdate.h)
and summarised in [AGENTS.md](AGENTS.md). The companion needs no changes.

## For developers

This repository holds the Flutter app and its pure-Dart packages. Build and
test from the repo root:

```sh
./scripts/check.sh                     # format, analyze, all tests
./scripts/coverage.sh                  # coverage gate
./scripts/build.sh apk --release       # Android
./scripts/build.sh linux --release     # Linux desktop
./scripts/build.sh windows --release   # Windows (run on Windows)
./scripts/build.sh macos --release     # macOS (run on macOS)
```

Two asset helpers keep the guide in sync with the app:

```sh
./scripts/screenshots.sh               # recapture the guide PNGs on a device
./scripts/screenshots.sh --check       # verify every README embed exists
./scripts/icons.sh                     # render icon.svg + all platform icons
./scripts/icons.sh --check             # verify the generated icon targets
```

See [AGENTS.md](AGENTS.md) for the layout, the wire-contract rules and the
verification discipline; [docs/releasing.md](docs/releasing.md) covers signing
and releases; [SECURITY.md](SECURITY.md) has the threat model.
