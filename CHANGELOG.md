# Changelog

All notable changes to MeshCoreRepeaterManager are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); the project uses
[SemVer](https://semver.org/).

## [Unreleased]

## [1.6.1] - 2026-12-22

later

### Fixed

- **Bluetooth scanning finds cached devices on Linux.** The app now uses `flutter_blue_plus` 2.3.17 and its Linux backend 9.0.6, which rediscovers devices BlueZ already has cached, applies the service filter to cached updates and processes later advertisements on repeat scans. The Connect step keeps its spinner and disabled Scan button for the full scan instead of resetting as soon as discovery starts.
- **Bluetooth off and permission errors match the current platform.** Linux and other non-macOS systems no longer tell the operator that Bluetooth is off on "this Mac" or point to macOS Privacy & Security settings.

## [1.6.0] - 2026-12-17

later

### Added

- **Updates over Bluetooth directly to nRF52 and ESP32 repeaters.** When a repeater advertises the fork's BLE OTA ops feature (`OTA_FEAT_BLE_OTA`), the Radio step offers **Over Bluetooth**. The companion starts the repeater's BLE update service with `start ota ble`, then this device connects directly to the repeater and sends the same verified update op stream used over WiFi, with resume and a Commit step. On ESP32 observers the BLE service starts without changing the WiFi station or MQTT slots, so the observer keeps reporting. The companion is released while a Bluetooth companion link would conflict with the direct connection and brought back before apply; apply and hash verification stay on the companion. The method is hidden on platforms without Bluetooth support.
- **WiFi and Bluetooth updates send only changed blocks.** When newer firmware advertises `OTA_FEAT_OPS_QUERY`, the app reads the running image's hashes over the WiFi ops or BLE link, plans the delta against the new image (or a verified local base when available) and compresses literal runs or stream blocks with the codecs the node reports. Older firmware keeps the full-image stream. Progress totals and logs show how much was reused and compressed; comparison cancellation and a compressed full-image fallback work on both transports.
- **Repeater search, refresh and companion favourites.** The Repeaters step now has a search box that narrows the list by name or public key, and a refresh button that reloads the companion's contacts, for example after auto-add learns a new repeater. The star now shows the companion's own favourite flag, is read-only, and lists those repeaters first; MCRM no longer keeps a local favourites list. Non-repeater contacts are no longer offered.

### Fixed

- **Bluetooth op windows no longer fail while an ESP32 repeater is writing flash.** A tiny delta can put a whole-image stream block in one window; the repeater may take tens of seconds to reconstruct and stage it before answering. OPS batches now use a longer timeout than CLI/query exchanges, so the update waits for the verified image instead of timing out and resending.
- **Companion contacts are no longer dropped or silently truncated.** A repeater whose stored name was cut in the middle of an emoji or UTF-8 character, or whose route or GPS bytes were unexpected, was left out of the Repeaters step. Names are now repaired for display while the original bytes are kept for route updates, and an invalid route or location no longer hides the contact. A contact list that arrives short is fetched once more, repeated records are merged, and a list that is still short says how many contacts are missing and offers a reload instead of silently showing a partial list. A failed refresh keeps the last good list, and overlapping refreshes share one fetch.
- **Transfer progress stays consistent with the repeater.** The progress line now uses one fixed total and no longer counts re-sends as progress, so it cannot grow from 8 KB to 9 KB or claim everything is sent while the bar is still low. When all data is out but the repeater has not confirmed it yet, the line says it is waiting for confirmation with no countdown. The bar also shows 100% and the status line stops showing transfer counts once the update moves to the next step, even if the final progress update did not reach 100%.
- **Compact repeater refusals still explain what to fix.** Newer fork firmware reports failures as compact categories (`Err - battery`, `Err - state`, `Err - range`, and so on). The app now translates those replies for OTA staging, apply, rollback, online fetch setup, and radio2 setup into the specific reason (battery gate, staging busy, invalid size or SHA-256, overlapping radio settings, and so on), while descriptive replies from older firmware are shown unchanged.

## [1.5.3] - 2026-12-15

## MeshCoreRepeaterManager 1.5.3

Patch release: an update paused by a dropped companion link now resumes coherently. The repeater can be found again if it stayed on its temporary channel, resumed transfers keep the node's own duty-cycle pacing, and the progress total shows the size of the update actually being sent. The app version is also visible on the Connect step and at the top of every update log, so a pasted log names the exact build that ran it.

### Added

- **The app version is visible for support reports.** The Connect step now shows the app version at the bottom of the screen, and every update's log starts with the app version and build commit when there is one, so a pasted log identifies the exact build that ran it.

### Fixed

- **A repeater left on its temporary channel can be reached again on resume.** When a transfer paused because the companion link dropped, the app tried to send the repeater back to its live channel once, into the dead link, and never mentioned it: the repeater stayed on the temporary channel until its window expired and looked broken. The restore now waits for the companion to return before asking, and logs plainly when the repeater did not acknowledge switching back. Checking a saved update first tunes the companion to the saved temporary preset when the repeater does not answer on the live channel (and back to the live preset when the repeater has already reverted), and when neither answers it says the repeater may still be on the temporary channel and names the time it switches back. Arming a temporary channel likewise retries on that channel when the repeater does not answer on live.
- **Resumed transfers keep the node's duty-cycle pacing.** The node's duty cycle was only read at sign-in and kept in memory, so after a reconnect or an app restart a resumed transfer paced by the companion's duty alone (for example 50% where the node allows 10%), with wider windows and stalls to match. It is now saved with the update record, restored on resume, and re-read when the session does not have it.
- **A resumed transfer shows the size of the update being sent.** The progress total fell back to the full image size on resume, so a delta showed hundreds of KB remaining at a high percentage. It now totals the saved op stream, the same basis as the bytes already sent.

### Install and compatibility

- Signed APKs install in place over 1.5.2. Check `SHA256SUMS.txt` after downloading.
- No new repeater firmware is required. The companion stays stock. Desktop bundles (Linux, macOS and Windows) are unsigned: confirm the first launch past SmartScreen/Gatekeeper.

### Added

- **The app version is visible for support reports.** The Connect step now shows `MeshCoreRepeaterManager <version>` at the bottom of the screen, and every update's log starts with the app version and build commit when there is one, so a pasted log names the exact build that ran it.

### Fixed

- **A repeater left on its temporary channel can be reached again on resume.** When a transfer paused because the companion link dropped, the app tried to send the repeater back to its live channel once, into the dead link, and never mentioned it: the repeater stayed on the temporary channel until its window expired and looked broken. The restore now waits for the companion to return before asking, and logs plainly when the repeater did not acknowledge switching back. Checking a saved update first tunes the companion to the saved temporary preset when the repeater does not answer on the live channel (and back to the live preset when the repeater has already reverted), and when neither answers it says the repeater may still be on the temporary channel and names the time it switches back. Arming a temporary channel likewise retries on that channel when the repeater does not answer on live.
- **Resumed transfers keep the node's duty-cycle pacing.** The node's airtime factor was only read at sign-in and kept in memory, so after a reconnect or an app restart a resumed transfer paced by the companion's duty alone (for example 50% where the node allows 10%), with wider windows and stalls to match. It is now saved with the update record, restored on resume, and re-read when the session does not have it.
- **A resumed transfer shows the size of the update being sent.** The progress total fell back to the full image size on resume, so a delta showed hundreds of KB remaining at a high percentage. It now totals the saved op stream, the same basis as the bytes already sent.

## [1.5.2] - 2026-12-15

## MeshCoreRepeaterManager 1.5.2

Reliability release: companion message queues can no longer bury command replies, a dropped BLE companion link is recovered in place without losing your place in the wizard, transfers settle below a stalled window instead of sawtoothing, and a sweep of recovery-path fixes (rollback reporting, back-navigation guards, pause handling, WiFi cleanup, download feedback).

### Fixed

- **Companion message backlogs no longer stall updates or scramble replies.** A companion that queued messages while no client was syncing could bury CLI replies behind them, so calls timed out and late replies were consumed by later commands. The sync pump now reads through any queued backlog (including channel-data frames), a timed-out call releases the pump immediately, and connecting or reconnecting drains the stale queue within a bounded time. Observer downloads poll less often (`ota net` every 5 seconds, falling back to `ota status`), and the post-reboot verdict is confirmed with a second status read before any retry, so one stale reply can no longer make a successful update report as failed.
- **A dropped companion link is recovered in place.** If the BLE link drops around a radio retune, the app arms the OS-level passive reconnect, waits for the companion to return, and verifies its preset before continuing. After a failed update, "Reconnect companion" on the Transfer, Verify and Connect screens reconnects and retries with your target, firmware selection and radio plan intact, instead of only offering Back and Disconnect. The old link is released before its replacement connects, so a BLE reconnect cannot tear down its own fresh connection.
- **Transfers settle below a stalled window.** After a stall, the window no longer sprints back to the policy size in consecutive clean windows only to stall there again; growth above the fast recovery zone stays gentle, and the ceiling relaxes after twelve clean windows above it.
- **Roll back reports success when the repeater answers.** The post-rollback check compared against an empty expected version and always reported failure after two minutes.
- **Back navigation is blocked during an active transfer or apply** (with a short notice), Start is disabled while an update runs, and a second concurrent update cannot be started.
- **Starting a different update from recovery with no connection returns to Connect** instead of stranding the wizard with no repeater selected.
- **Pause tapped during staging is honored**, and a manual direct-path override is now applied before comparison, ping and staging rather than only at transfer time.
- **Switching from Live mesh to a private channel seeds a preset clear of the live band**, instead of leaving the live frequency in the fields.
- **Lost status replies after a completed transfer are retried** instead of failing the update; WiFi verification polling retries transient failures and honors Pause, and a failed WiFi preflight releases the joined hotspot binding so online lookups work without restarting the app.
- **Startup cleanup leaves user imports alone**: the retired-name check now matches only actual `filter-v*` / `-filter-<hash>` GitHub releases, so a custom image with "filter" in its name is kept.
- **Saving a firmware version reports offline/busy/failure truthfully** (instead of "already saved"), shows progress on the downloading row, and blocks concurrent saves. Block-hash lookups retry lost replies and always close their subscription.

### Install and compatibility

- Signed APKs install in place over 1.5.1. Check `SHA256SUMS.txt` after downloading.
- No new repeater firmware is required. The companion stays stock. Desktop bundles (Linux, macOS and Windows) are unsigned: confirm the first launch past SmartScreen/Gatekeeper.

### Fixed

- **Roll back now reports success when the repeater answers.** The
  post-rollback check compared the node's version against an empty
  expected version, so it always waited two minutes and reported failure
  even when the rollback worked.
- **Update steps can no longer be started concurrently or left by
  accident.** System back is blocked while a transfer or apply is
  deciding (with a short notice), Start is disabled while an update is
  already running, and a second update/apply call is refused.
- **Starting a different update from recovery with no connection returns
  to Connect** instead of skipping the wizard to firmware selection,
  which left Review with no selected repeater. Review also shows a safe
  message if it is ever reached without a target.
- **Pause during the staging phase is honored** instead of being cleared
  just before the transfer started.
- **A direct path override is applied before comparison, ping and
  staging**, not only when the transfer begins, so an override can
  replace a dead saved route.
- **Switching from Live mesh to a private channel seeds a preset clear of
  the live band**, instead of leaving the live frequency in the fields
  (which ran the "private" transfer on the public channel and tripped the
  radio2 overlap check).
- **A lost `ota status` reply while checking a staged image is retried**
  until the deadline instead of failing an update whose transfer
  completed; WiFi ops verification polling likewise retries and honors
  Pause.
- **A failed WiFi preflight releases the joined hotspot binding**, so
  online lookups work again instead of failing until the app restarts.
- **Startup cleanup leaves user imports alone.** The retired-name check
  now matches the actual `filter-v*` / `-filter-<hash>` release shapes
  and only applies to GitHub entries, so a custom image named with
  "filter" is no longer deleted.
- **Saving a version reports failure/busy/offline truthfully** instead of
  saying "already saved", shows a progress indicator on the downloading
  row, and disables other saves while one download runs.
- **Block-hash metadata and lookups retry lost replies** (including
  transient device errors), and the block-hash subscription is closed even
  when a comparison fails.
- **A companion link that drops during a radio retune no longer strands
  the update.** Arming a private channel retunes the companion, and that
  could drop the BLE link (a reboot, or a reply that timed out and tore
  the link down). TCP redials by itself, but BLE never reconnected, so
  every later request failed with "BLE not connected". An unexpected drop
  now arms the OS-level passive reconnect for the same link, and the
  radio change waits for the companion to return, verifies its preset,
  and only then continues.
- Arm and compare failures are now written to the update log, not only
  shown as an on-screen error, so a copied log carries the exact failure.
- **Recovering a dropped companion link no longer costs the whole
  workflow.** A failed update now offers "Reconnect companion" on the
  Transfer screen (reconnect, then try again, staying on the screen), on
  the Verify screen while apply/verification is still deciding, and on
  the Connect card, instead of only Back and Disconnect. Disconnect
  remains the deliberate fresh start; reconnecting keeps the target,
  firmware selection and radio plan. Online-fetch and WiFi failures get
  the same in-place reconnect, and the old link is released before the
  replacement connects so a BLE reconnect cannot tear down its own fresh
  connection. Overlapping reconnect requests share one attempt.
- **A passive reconnect during a radio retune keeps the live preset
  truthful.** The companion can report the temporary private preset while
  recovering; that is no longer stored as the companion's live preset,
  and a successful restore records the live preset again so the next
  off-mesh update restores the mesh rather than the private channel.
- **A failed update publishes its failed state only after the radios are
  restored.** Retry/Reconnect could previously be tapped while cleanup
  was still running, starting a second update and stopping the first
  one's foreground service. Retry is also guarded against a double tap.
- **The transfer window settles instead of sawtoothing back to the policy
  ceiling.** After a stall the window probed gently back toward the size
  that stalled, but one clean window above that size forgot the ceiling
  entirely and sprinted back to the policy window to stall there again
  (visible in field logs as a repeating climb and halving on a fast
  direct link). The ceiling now stays: growth above the fast recovery
  zone remains one step per three clean windows, while beating the ceiling
  still releases the widened spacing floor. After twelve clean windows
  above the ceiling the link is treated as recovered: the ceiling is
  relaxed and growth proceeds at two clean windows per step instead of
  staying pinned forever (or sprinting back at one per window).
- **Updates through a companion with a queued message backlog no longer
  stall or misreport.** A companion that queued messages while no client
  was syncing (66 were found queued on a MeshChameleon virtual companion)
  buried CLI replies behind them: the sync pump stopped after a handful of
  messages and left the reply queued, so calls timed out and late replies
  were consumed by later exchanges. The pump now reads through any queued
  backlog (including channel-data frames) until the reply arrives or the
  queue empties, a timed-out CLI call releases the pump immediately, and
  connecting or an automatic reconnect drains the stale queue within a
  bounded time. An observer download polls only `ota net` every 5 seconds
  (falling back to `ota status` if `ota net` is unavailable) instead of
  two commands every 2 seconds, and stopping during the wait lands
  promptly. The post-reboot verdict is confirmed with a second status
  read before any retry, so one stale pre-reboot reply can no longer make
  a successful update report as failed or a rolled-back node look
  verified.

## [1.5.1] - 2026-12-14

later

### Fixed

- **Updates over a private channel or the second preset now work when
  the repeater is reached through relays on the live mesh.** The app
  temporarily sets the companion's route to the repeater to zero-hop
  while the radios are off the live mesh, and puts the saved route
  back afterwards.
- **Renewing the temporary channel no longer stalls the next window.** When
  a long update renewed its temporary private channel partway through, the
  next chunk was sent while the repeater was still retuning, so it had to be
  sent again and again. The app now waits for the retune to finish, as it
  already did when the channel was first armed.
- **Re-send counts now cover the whole update across pauses and resumes.**
  Pausing an update and continuing it later no longer restarts the re-send
  counts at zero for the new session, so the totals at the end of a resumed
  update cover every session of that update.
- **A downloaded update can be recovered after losing the connection.**
  If the connection is lost after the repeater downloaded and verified an
  update itself, reconnecting now offers to apply the staged image instead
  of stranding it.

### Added

- **Starting points for a private preset.** On the Radio step, the private
  preset fields can start from Fast (SF7, 125 kHz), Balanced (SF8, 125 kHz)
  or Long range (the repeater's live settings). The frequency stays as it
  was, and every field can still be changed afterwards.

### Changed

- **Transfers now also respect the target repeater's own duty-cycle
  setting.** During sign-in the app reads the repeater's airtime factor
  (`get af`) and paces transfers by the lower of the companion's duty and
  the repeater's own, so a repeater set to 10% duty is no longer paced at
  the old 50% relay cap. On a direct zero-hop channel with no repeater
  duty limit read, that arbitrary 50% cap no longer applies either. The
  channel log line now says "pacing duty" and names the repeater duty
  when it was read.

## [1.5.0] - 2026-12-12

later

### Fixed

- **A lost transfer start no longer strands the update.** If the first
  packet of a transfer is lost, the repeater stays idle and answers
  nothing. The app now sends the start again after a couple of unanswered
  checks; a repeater that is already staging ignores the repeat.
- **Stopping works during local delta planning too.** Pressing Stop while
  the app is finding or verifying the on-device copy of the repeater's
  firmware now cancels the update before anything is staged, instead of
  being ignored until the transfer started.
- **A repeatedly lost final packet no longer ends a transfer early.**
  If the last packet of an update was lost a few times in a row, the app
  could mistake the repeater for very old firmware and finish without
  it. It now retries the final packet for the full resend budget before
  drawing that conclusion.

### Added

- **Compressed transfers to nRF52 repeaters on the matching firmware.**
  Dual-slot nRF52 repeaters running the updated firmware can inflate
  compressed update data (small-window DEFLATE), so their updates run
  shorter. Repeaters on older firmware, and QSPI models, are unchanged
  and still take raw updates; nothing to choose or configure.
- **Local delta planning when the running image is on hand.** When the app
  holds the exact firmware the repeater is running (same SHA-256, from the
  firmware library or a one-time download), it plans the update on the
  device and skips the long on-air comparison against the repeater's flash.
  Anything else (offline with nothing saved, a custom build, a hash
  mismatch) falls back to the repeater comparison exactly as before. No new
  screens and no choices: the transfer log says which path ran.

## [1.4.0] - 2026-12-09

later

### Added

- **Searchable, sorted board pickers.** The dialogs that ask which image to
  install on an unrecognized repeater board, and which board a generic image
  is for, now list the boards alphabetically and carry a search bar. Typing
  narrows the list to the boards whose name contains the text, ignoring case.
- **Path hash size.** The connected card shows the companion's path hash
  size, and the repeater step warns when it is 1-byte, with a button to
  switch the companion to 3-byte. Routes learned from 1-byte floods are
  ambiguous, and repeaters that filter 1-byte paths drop every packet sent
  on them. Nothing changes unless the button is pressed.
- **Favourites.** A star on each repeater on the repeater step. Starred
  repeaters are listed first and remembered between launches.
- **Flood scope (opt-in).** A region on the sign-in step (e.g. `sco`) that
  the app scopes its own floods to. Meshes whose repeaters refuse unscoped
  floods (`region denyf *`) drop a sign-in with no saved route at the first
  hop. The scope is applied only around the app's flooded requests and the
  companion is put back to its default scope afterwards. Blank keeps today's
  behaviour.
- **Find a new route.** After a sign-in gets no answer, the sign-in step
  offers to clear the companion's saved route and sign in by flood. A
  repeater replies on the route it last learned back to this companion; when
  a relay on it has gone, every reply is lost. The flood sign-in makes it
  learn a fresh route, and the companion learns one to it. The step now also
  shows the saved route.

### Changed

- **LoRa transfers ease off under loss and speed back up when it clears.**
  The sender now watches for unanswered asks and stalled windows. When asks
  go unanswered or a window has to be re-sent, it sends smaller windows with
  wider spacing and spaces repeated asks out, so a busy mesh is not flooded.
  Clean windows grow the window back toward the radio plan. The transfer log
  notes each window change. If the final frame is lost, the sender now
  re-sends it instead of mistaking the report for completion. A clean, fast
  link is unchanged.
- **Transfers respect the companion's duty-cycle limit.** On slow presets
  the sender could offer packets faster than the companion (and any relay)
  may legally transmit, so the radio queue grew until replies timed out
  and retries snowballed — the failure mode reported on UK 10% duty-cycle
  setups through a repeater. Op spacing is now floored at the sustained
  budget rate derived from the companion's airtime factor (capped at the
  50% firmware default relays run), so queueing never builds up in the
  first place. This makes slow multi-hop transfers slower but steady
  instead of stalling out partway.
- **Transfers settle at a sustainable window instead of sawtoothing.**
  When a window stalled, the sender halved the window and then climbed
  straight back to the same size at full speed, stalling again every few
  minutes. It now remembers the size that stalled (the log line says
  `ceiling`), recovers quickly to three quarters of it, and probes upward
  one step per three clean windows, so a constrained link cruises below
  the failing size. Small windows step down by one on a stall instead of
  halving, spacing widened by a stall decays only on cleans that grow
  the window and then only down to the widened level until the window
  beats the stalled size, and slow or multi-hop transfers open at a
  small window
  instead of the ceiling.
- **Transfer logs start with the channel facts.** Each LoRa transfer now
  logs its preset, route, spacing, window, duty cycle and the node's
  running version up front, and ends with packet, re-send and failed-ask
  counts, so a pasted log can be triaged on its own.

### Fixed

- **Copied transfer logs keep their line feeds.** The log is now a single
  selectable text joined with newlines, so copying it no longer runs every
  line together (the pasted logs users share for support were unreadable
  walls of text). The log also holds up to 2000 lines instead of 300, so
  the opening lines of a long transfer are not evicted mid-run.

- **A TCP companion now reconnects after an unexpected drop.** Suspending a
  laptop, a WiFi reassociation or a companion reboot used to leave the app
  reporting the companion as disconnected until the operator reconnected by
  hand. The app now redials on its own with a growing delay between attempts,
  including after a request times out against a companion that has gone
  silent, and refreshes its companion details on the new connection, so a
  paused transfer can be resumed on the re-established link. An intentional
  disconnect still stays disconnected.
- **The Transfer step now shows as active during a fresh LoRa update.** The
  transfer phase was never set on a fresh update, so the step stayed unchecked
  while the progress bar advanced. It now appears once sending starts, as it
  already did after a pause and resume.
- **Losing contact mid-transfer now pauses instead of failing.** If the
  repeater stops answering, a window is never acknowledged, or the companion
  link drops (TCP or Bluetooth), the transfer pauses with the staged part
  kept on the repeater and the plan saved on this device. Reconnect and
  continue from the Connect screen: only the missing part is sent, and
  nothing is applied until you commit. A definite refusal by the repeater
  still fails the transfer as before.
- **The transfer log is easier to read and can be copied.** The Transfer
  screen's log now uses a larger, whole-number font size so the text renders
  crisply, and its lines can be selected and copied on every platform.
- **An update over a lossy relay no longer stops at "does not support
  comparing".** The capability check before the comparison is now tried
  three times instead of twice. Over a weak relay about one reply in three
  can be lost, so two lost answers in a row were common, and the app then
  blamed the firmware. When the repeater never answers, the error now says
  so; "does not support comparing" is kept for a repeater that answers
  without the feature.
- **The comparison survives a lossy relay.** Each block-hash exchange is now
  tried up to eight times instead of three. A comparison is dozens of
  exchanges, so over a relay that loses about one reply in three it used to
  fail with "no answer from the node" most of the way through.


## [1.3.0] - 2026-12-08

later

### Added

- **WiFi update methods on the Radio step.** An operator can now send the
  chosen image through the repeater's built-in update page instead of over
  LoRa. The app chooses between the repeater's `MeshCore-OTA` hotspot and the
  repeater's own WiFi network from read-only answers, before starting the page.
  The hotspot path also works on stock ESP32 repeaters, so a fork can be
  installed without a site visit. Joining the hotspot takes a phone off its
  own WiFi, so that path uses the Bluetooth companion; the app keeps a
  healthy link through the switch. The update page has no password, so only
  use it on a network you trust.
- **Direct download on observer repeaters.** Observer builds can fetch the
  chosen release themselves from the internet using its version and SHA-256.
  No image upload is needed; the repeater verifies the download and waits for
  the usual Commit update step. The option appears only when the repeater
  reports the feature and the selected release matches its build.
- **Honest verification for stock WiFi updates.** Stock firmware cannot report
  an image hash, so a WiFi update to a stock repeater reports a version match
  and says plainly that the hash is unavailable. Roll back is hidden for WiFi
  uploads because there is no verified spare slot.
- **Fork WiFi updates reuse the LoRa OTA pipeline.** When a fork repeater
  advertises WiFi OTA ops, the app prefers the verified LoRa op stream over
  WiFi (stage, transfer, verify, Commit) over the stock update page. The
  stock page stays as the fallback for older firmware and for stock
  repeaters, and the transfer resumes from the firmware watermark when the
  link drops. On Android the app joins the `MeshCore-OTA` hotspot through
  the system confirm dialog instead of asking for manual settings steps; on
  desktop it tries the platform network tool, and anywhere else it falls
  back to manual join.
- **Bluetooth DFU onboarding for nRF52 repeaters.** Any nRF52 repeater,
  stock or fork, can be brought onto the fork by following the same
  wizard. A node reporting an unsupported or missing `ota status` gets the
  plain image, while a seeded node installs the matching OTA build so
  LoRa OTA survives. The app requests DFU mode over the companion link and
  scans for `DfuTarg` for the transfer; where the link cannot enter DFU
  mode it asks you to hold BOOT, tap reset, and tap Retry. The transfer
  resumes from the bootloader's acknowledged offset when the link drops.
  A plain DFU has no verified spare slot, so it reports a version match
  and hides roll back. The one-time Stage0 seed stays USB only, and
  platforms without a DFU path fall back to the Nordic DFU app with a
  manual prompt.

### Fixed

- **A WiFi ops update now survives a dropped reply.** A stalled window is
  resent instead of ending the transfer, and Retry re-enters a staging of the
  same image rather than aborting it, so the transfer continues from the
  repeater's watermark. A raw timeout now shows as a normal WiFi OTA failure.
  Each POST now uses the firmware's full 2 KB batch instead of four frames, so
  the same transfer needs fewer round trips.
- **A WiFi page upload no longer fails when the repeater reboots before
  replying.** Once the image is sent, the lost reply is treated as an unknown
  outcome and the version and hash read after the reboot decide success, so a
  completed update is not reported as an error.
- **The hotspot path is chosen from the address the repeater returns.** A
  repeater with stored WiFi credentials that falls back to its `MeshCore-OTA`
  hotspot is now recognized and joined, and a `(not set)` SSID reply is no
  longer mistaken for a configured network.
- **Contact loading is visible and retryable.** The Connect and Repeater
  steps show a progress bar while the companion's contact list arrives, a
  failed fetch offers Reload contacts instead of an empty list, and a BLE
  fetch waits long enough for a large list.
- **The hotspot join waits for the nearby-devices permission.** The join now
  continues into the network dialog after the permission is granted instead
  of reporting a refusal on the first attempt; an unavailable network is
  reported as `MeshCore-OTA` not found.
- **Download on the repeater is hidden for a manually imported image.** That
  path asks the repeater to fetch a published release, so it is offered only
  for release images, not local `.bin` imports.
- **WiFi options are hidden on non-ESP32 fork repeaters.** An OTA slot alone
  is not proof of a WiFi radio; nRF52/STM32/RP2040 builds (including the
  T1000-E) no longer offer the hotspot/page path, and the stock board matcher
  excludes those environments.
- **A stock repeater offers only its WiFi page.** A stock build has no LoRa
  OTA CLI, so the Radio step no longer shows the mesh method and starts on the
  WiFi page.
- **The hotspot network is released after an update.** The app unbinds the
  local-only AP when the page or ops update finishes, so GitHub and asset
  lookups work again without restarting the app.
- **The selected firmware is highlighted consistently.** An imported image
  now shows the same check and highlight as a version row.
- **Slow narrow presets and multi-hop routes now wait long enough.** Sign-in,
  the capability check, the image comparison, and the transfer derive their
  timeouts and spacing from the radio airtime and the stored route's hop
  count instead of fixed values, and the companion's own timeout estimate is
  honoured. On presets such as EU/UK Narrow (SF8/BW62.5/CR8) at one hop,
  sign-in and transfer steps may take noticeably longer than before, but they
  no longer expire early and masquerade as missing features.

## [1.2.0] - 2026-12-05

later

### Changed

- **The verify step waits through the nRF52 watchdog rollback.** A new image
  that hangs is reset by the hardware watchdog three times, 60 seconds apart,
  before Stage0 restores the previous image. The app now polls for up to five
  minutes instead of three, so a hung image is reported as a rollback rather
  than an unknown outcome. ESP32 timing is unchanged.
- **The app now uses the fork's new firmware release names.** Versions are
  listed as `v<version>` instead of `filter-v<version>`, and release assets are
  named `<env>-v<version>.bin` without the old `-filter-<sha>` suffix. Old
  `filter` releases and assets are ignored. This does not change how updates
  are computed: the repeater still hashes its own running image to build the
  diff, so no old firmware file is needed on the device.
- **Saved firmware with old names is deleted once on first launch.** Only
  library entries whose version or file name contains the retired `filter`
  marker are removed; imported files with ordinary names and the offline
  setting are kept. A saved update is discarded only if it pointed at a
  deleted image or used an old version label. Those versions must be
  downloaded again.

### Added

- **nRF52 LoRa OTA support.** nRF52 repeaters running a `*_repeater_ota` build
  (after the one-time `-seed.zip` USB seed installed with
  `nrf52_seed_install.py`) now update like ESP32 repeaters: the same op
  stream, delta compare, staging, apply and verify. nRF52 builds
  carry no DEFLATE inflater, so the app sends them raw literals and waits
  longer after apply while Stage0 copies or swaps the image. A repeater with
  no OTA slot now says so directly instead of reporting a verification
  failure, and an image larger than the repeater's update slot is refused
  before arming.

## [1.1.1] - 2026-11-22

later

### Fixed

- **A foreground-service start timeout no longer blocks an update.** The
  plugin polls its service state every 100 ms for five seconds after
  `startService`, and on a busy device that poll can delay the service's own
  start and report a false `ServiceTimeoutException`. The app now skips that
  unreliable poll, so a transfer starts immediately; real start failures, such
  as a background start the OS refuses, are still surfaced to the Updating
  screen.

## [1.1.0] - 2026-11-21

Later

### Added

- **The temporary channel renews itself.** The repeater arms `tempradio` in
  15-minute chunks and the app renews it automatically at a transfer window
  boundary after 10 minutes, so there is no duration to set and no window to
  expire mid-update. Two failed renewals pause the transfer; continuing arms
  a fresh chunk from the saved position.
- **The radio screen shows the repeater's current settings**, including the
  radio2 preset when it is enabled. An enabled radio2 is used as-is instead of
  asking the operator to re-enter it, and the screen warns that a temporary
  channel pauses radio2 while it is active.
- **Android transfers keep the screen on and survive the Home screen.** A
  foreground notification now shows op progress, and the same guard covers
  apply and rollback. If the foreground service cannot start, the update
  refuses to begin instead of silently running without it.

- **Transfers can be paused mid-upload.** The transfer screen's Pause button
  keeps the repeater's staged bytes and the saved op stream, records the last
  known position, and returns to the Connect screen with the update ready to
  continue. Nothing is aborted or applied.
- **Interrupted updates can be resumed.** The app now saves the target image
  and the exact op stream when a transfer starts. After a crash or a rebooted
  phone, an **Unfinished update** row on the Connect screen opens a recovery
  screen: sign in again, check how much the repeater received, and continue
  from there without re-uploading it. If the upload had already finished, the
  recovery screen offers to commit it. Cancel resume discards the staged image
  and lets you pick a different firmware. The admin password is never stored.
  If the repeater itself reboots, its staged bytes are gone and the upload must
  start over, but the saved firmware image is reused.

### Changed

- **The app icon now shows a settings gear at the centre of the mesh.**
  The down arrow read as "OTA update only"; the gear reflects that the app
  manages repeaters. Every platform icon and the guide screenshots were
  regenerated from the new SVG source.
- **A consistent, plain-language interface across every screen.** Primary
  buttons are now short names with one monochrome action icon (arrow for next,
  play to start or resume, pause, stop, back), themed to match the app and
  with no descriptions appended. The Connect screen is titled "Repeater Manager", connection and
  Bluetooth failures are short and actionable, and the Connect button shows a
  spinner and "Connecting…" while it works. Radio settings no longer has a
  region-specific "Suggest settings" button: the private preset is filled in
  from the repeater's own settings and stays editable. Review shows only the
  facts known before Start. Transfer shows a determinate bar with the percent
  on the right, "X / total sent · re-sends · X min left" on one line, with no
  ops/s or packet count. An up-to-date result is a terminal 100% state, and
  the active Transfer step uses a circular progress ring. The Imported tab shows the selected
  image's size, not a guessed "full" or "remote diff" label. Dialog "Keep",
  "Cancel" and "Close" actions are proper outlined buttons. No UI text uses
  em dashes.
- **No transfer time is guessed before the comparison.** The radio and review
  screens no longer show inflated worst-case estimates, and the compare phase
  on Transfer uses only exchange counters — the main progress bar and the
  rate-based ETA cover the rest of the run.
- **The firmware comparison now runs on the channel you chose.** It is no
  longer a standalone step before Radio: after **Start update**, the Transfer
  screen arms the selected radio plan first and then compares the repeater's
  running image on that channel, so its many exchanges never go over the live
  mesh when a private channel or radio2 was chosen. The wizard is now eight
  steps; Review shows the plan and the radio choice instead of reuse numbers
  that do not exist yet. An identical image stops on Transfer before staging,
  and stopping a comparison restores the radios.
- **A lost `ota apply` is no longer reported as a bad image.** The app reads
  `ota status` after an unacknowledged apply: a still-verified staged slot
  means the command did not get through, so it retries the apply (up to three
  attempts) without transferring anything again. The saved update is kept
  until verification actually succeeds, and the verify screen offers **Try
  applying again** instead of claiming the new firmware is broken.
- **Resuming is now verified against the repeater, not just its status line.**
  Firmware with the new capability API reports a per-session id and a
  structured upload position, so the app can tell a phone restart from a
  repeater restart and reads back the staged bytes to confirm they match the
  saved image before sending the rest. It also checks the node's codec support
  before compressing and logs a best-effort link check before arming; all of
  these fall back to the existing behaviour on older firmware.
- **Updates transfer faster and Compare no longer times out on slower nodes.**
  The repeater now bulk-reads its running image during block searches instead
  of one 4-byte read per step — a 128 KB scan dropped from ~8 s to under 1 s on
  the Xiao S3. The app compares in 1 KB blocks over 32 KB windows (four times
  fewer exchanges than 256-byte blocks, at only a few percent less reuse) and
  transfers in 16-op windows with tighter pacing. On real hardware an r3→r4
  comparison fell from ~5 minutes to ~75 seconds with no loss of reliability.
- **Literal bytes are now compressed over the wire.** Consecutive new bytes are
  DEFLATE-compressed at level 9 by the app (raw stream, no gzip wrapper) and
  sent as `OP_LITERAL_Z` chunks; the node inflates them with the ESP32's ROM
  miniz straight into the staging slot. On the real r3→r4 binaries the literal
  stream shrinks to about 70% of its raw size, so a diff now sends roughly half
  of the image instead of 69%. COPY ops, seq numbering and the node's SHA-256
  gate are unchanged; a corrupt or truncated compressed stream fails staging
  with `err=9` instead of producing a wrong image.
- **Updates are now diffs against the repeater's running firmware, computed on
  the repeater.** A new **Compare** step (5 of 9) uses two read-only ops.
  `OP_BLOCK_HASH` reports the running image's size, ESP segment table and
  whole-image hash (and hashes up to four ranges per exchange). `OP_BLOCK_FIND`
  sends up to twelve 64-bit rolling fingerprints in one request; the node slides
  them once over a window of its running image and returns where each block
  occurs. Matching blocks become `OP_COPY`s from the exact offset, changed
  blocks become literals. Because matches are located by content, not by
  offset, an inserted or removed byte no longer costs the rest of the image:
  on real `filter-v1.18.0-r2/r3/r4` binaries the remote diff sends about 69% of
  an image in ~470 exchanges (256-byte blocks), versus 100% for a full image.
  You no longer need the previous firmware on your device, and an identical
  image is detected in one exchange with nothing sent. The old local
  rolling-hash matcher, delta-base matching, "Use as delta base" and the
  full-image override are gone. The new step is read-only and is a safe place
  to stop: staging still starts only from Review.
- **The wizard is nine steps** (Connect, Repeater, Sign in, Firmware, Compare,
  Radio, Review, Transfer, Verify). Firmware now continues to Compare.

### Fixed

- **Choose firmware no longer skips straight to Review.** When the radio
  settings step was introduced the firmware step kept its old "Review update"
  button; it now continues through Compare to Radio settings.
- **A renamed or generic `.bin` can be selected without a board name.** When
  the repeater did not answer the capability check, an imported image whose
  file name has no board was stuck behind a dead-end warning. The app now
  retries the handshake with a longer timeout, then offers a **Choose board**
  action. No board is guessed from a file name or a hash — the repeater's own
  reported target id is the only authority.
- **The Android app no longer dies immediately on launch.** The manifest
  resolved the launcher activity against the app's applicationId, but the
  Kotlin class was declared in a different Gradle namespace. The APK built
  and installed cleanly, then crashed with `ClassNotFoundException` before
  Flutter started. The activity now lives in the namespace the manifest
  resolves against, and a test keeps the two in sync.


- **A version can now be selected when the repeater does not answer its
  capability handshake.** When the Sign in screen shows **Board: unknown**,
  the firmware picker still listed GitHub versions but left every row
  untappable, so the downloaded image could never be chosen. Tapping a version
  now offers the images in that release to pick from explicitly (the online
  and offline views both work), and a note on the picker explains why the
  choice is manual. Auto-detection is unchanged when the node does report its
  board.

### Changed

- **The step progress bar now sits directly below the title and back arrow on
  screens with tabs.** On **Pick a repeater** and **Choose firmware** the bar
  used to appear below the Repeaters/Public key and GitHub/Imported tabs; it
  is now above them, matching every other wizard step. The guide screenshots
  for those steps were regenerated.
- **The app icon is now a connected mesh delivering a firmware update to its
  centre node**, replacing the repeater-mast-and-loop mark. Every platform
  target (Android launcher and adaptive icons, the macOS app icon and the
  Windows `.ico`) is regenerated from the new SVG source.

### Fixed

- **Resuming an update no longer fails with a staged-bytes error.** The staged
  prefix check asked the repeater to hash the whole upload in one range, but
  the firmware caps a hash range at 32 KB, so every real resume was refused.
  It now hashes in 32 KB chunks, two ranges per exchange: a four-range reply
  was too large for the companion's radio payload once its tag and public-key
  prefix were added, which showed up as "no answer from the node" on the live
  mesh. Staged queries also allow a longer reply window and more retries. An
  unavailable resume offers a real "Check again" instead of discarding the
  upload.
- **Importing a second `.bin` no longer replaces one with identical bytes.**
  Imports are identified by file name and content, so each imported file keeps
  its own row. Deleting one no longer deletes the other.
- **Bluetooth and connection failures are no longer raw technical errors** on
  the Connect screen.
- **The time left after a resume is no longer wildly optimistic.** The rate
  previously divided all ops the node reported, including the prefix uploaded
  before the pause, by the current run's elapsed time. It now measures only
  ops sent since the resume.

## [1.0.0] - 2026-11-17

1.0.0 — first signed release.

Installs are sideloaded from this release (no app store). Android APKs are signed with the project's app key so later releases install in place; desktop bundles are unsigned.

- Eight-step wizard: Connect → Repeater → Sign in → Firmware → Radio → Review → Transfer → Verify.
- Board-scoped firmware picker, version-based offline library, and imported `.bin` files.
- Three radio plans: live mesh with a DIRECT override, a temporary private preset, and the repeater's radio2.
- Delta or full-image transfer with an automatically matched base, a measured-rate ETA, and commit/verify by the running image's hash; the repeater rolls back a bad boot by itself.
- Bluetooth on Android, macOS and Linux; network (TCP/Wi-Fi) on every platform. Windows has no Bluetooth backend.
- Signed universal and per-ABI Android APKs, plus Linux, macOS and Windows desktop bundles.

### Changed

- **Bluetooth is available on macOS and Linux**, in addition to Android and
  iOS. Desktop still opens on TCP, but the Bluetooth option can be selected
  where the BLE plugin has a backend; Windows keeps TCP only because the
  plugin has no Windows implementation. The macOS build now declares the
  Bluetooth entitlement and usage description.

- **The wizard is now eight steps, finishing with a real review.** The old
  "Review update" step is now **Radio settings** — where the transfer runs,
  the suggested preset and a duration input that defaults to the recommended
  time (the "Use X min" button is gone), plus the live-mesh direct path
  override. A new **Review** step summarizes everything chosen before
  anything goes on air: the companion and how it is connected, the repeater
  and its board, the current firmware, the firmware to install, the image
  size, full-vs-delta and how much will be sent, an estimated time, and the
  radio choice. Transfer is step 7, Verify is step 8.
- **The review screen no longer offers a base picker.** The delta base is
  always matched automatically (running-image hash, then the version
  stamp); when there is no match the screen says the full image will be
  sent. The **Choose base** and **Change image** buttons are gone, along
  with the "what happens" and SHA-256 sections. On warnings, the board
  mismatch bullet is gone; the low-battery and phone-in-range bullets stay.
  A manual base override is still possible from the **Imported** tab
  (**Use as delta base** / **Clear delta base override**).
- **The firmware picker and library dropped the explanatory copy.** The
  release list lost the "Versions are treated as a unit…"/"Showing
  versions…" paragraph (the refresh icon stays), the "Showing the cached
  catalog" note is gone, and version rows no longer spell out "not
  downloaded"/"saved for offline use" — the cloud icon shows it (partial
  downloads still show a count). The **Dev builds** tab is now **Dev**.
- **Sign in uses one action.** The separate **Check node** button is gone:
  the bottom action signs in (always tappable, blank password allowed) and
  lands on the firmware step on success.
- **Quieter, plainer copy throughout.** Protocol terms were removed or
  renamed where they weren't needed ("Dev builds"→"Dev", the transfer step
  no longer mentions the windowed REQ stream, the integrity check is no
  longer called SHA-256 on screens, the Undo explainer section on the
  verify screen is gone, and "(ota rollback)" was dropped from the
  rollback button). The verified message now says the repeater came back
  on the new image hash instead of the version stamp. The connect screen
  lost its intro blurb and the TCP companion description was simplified;
  the public key tab lost the "manual node" sentence.

### Added

- **The signed test build covers all four platforms.** Alongside the signed
  Android APKs (universal and per-ABI, including x86_64), the test-build
  workflow now attaches Linux, macOS and Windows bundles to the workflow run
  so a candidate can be tried before a release is tagged.
- **The firmware library is now the firmware picker, usable on its own.**
  The screen reached from the main screen is the same one as step 4: the
  **GitHub** tab lists release versions one row each (with the cloud icons
  showing what is saved for offline use, and a trash icon per version), and
  the **Imported** tab holds imported `.bin` files — one row per file —
  with an import button. In the standalone view, tapping a version downloads
  all of its missing images; inside an update, tapping a version downloads
  only the image for this node's board and selects it. Deleting a version
  (all boards) or the selected image/delta base is repaired automatically.
  Downloaded versions and imported files are always separate.


- **A guided seven-step flow.** Connect → Repeater → Admin → Firmware →
  Review → Transfer → Verify, with the same step bar and bottom action on
  every screen. The admin login moved to its own step, and the repeater list
  and manual public key are separate tabs — a long contact list no longer
  hides the fields below it.
- **Optional admin password.** A blank login is valid: the repeater checks
  whether the companion's key is already an admin in its ACL, so no password
  is needed for a provisioned companion. `Check node` is never disabled for
  an empty password.
- **Board-matched version picker.** The node's `OP_INFO` target id is mapped
  back to its build environment, the GitHub listing shows only versions with
  an image for that board, and the app downloads that board's image for you —
  there is no board picker.
- **Stable and dev are separate tabs**, each newest-first with release dates
  (dev builds used to be a switch under one long list).
- **Version-based offline library.** Saving a version downloads every board's
  image of that release. A persistent **Go offline** switch on the firmware
  screen prevents *every* GitHub request, including the catalog, and shows
  only the saved versions.
- **Three radio plans.** Live mesh with the DIRECT path override; a temporary
  private preset on both the repeater and the companion; or the repeater's
  radio2 preset while the live mesh keeps running. Off-mesh modes are zero-hop,
  and a settings screen suggests a preset and a duration from the node's radio
  and the transfer estimate. An existing radio2 configuration is reported and
  left untouched.
- **Before/after image selection.** Choose the delta base explicitly (or force
  a full image), and import custom `.bin` builds on any platform. A custom
  image uses the board id the node itself reported.
- **Windows and macOS desktop builds**, alongside Linux; the release workflow
  attaches all three to the GitHub Release. TCP is a first-class transport on
  every platform, including file import/export on desktop.
- **App icon.** A repeater-and-update-loop launcher icon (generated from
  `app/assets/icon/icon.svg`) and a user-guide README with screenshots.

- **OP_INFO handshake.** The app now asks the node for its capabilities
  before arming: wire version, board target id, slot size, `max_literal`,
  and the feature bits (`supportsDelta`, `supportsApply`), plus the running
  firmware version and the running image's SHA-256 (`OtaNodeInfo`,
  `queryNodeInfo`). `UpdateFlow.stage` takes an optional `expectedTargetId`
  and refuses a definitive board mismatch before registering an arm; a node
  that does not answer is treated as unknown and proceeds as before (the
  SHA gate still protects the flash). `bench --scenario probe` prints the
  handshake too.
- **Board-mismatch fast fail.** `runUpdate` passes the selected environment's
  target id into `stage()`; a node reporting a different board id aborts
  staging with `UpdateFlowException` before any arm is registered.
- **Delta base by exact image hash.** The library now matches bases with
  `FirmwareLibrary.findBaseForSha()` against the handshake's running-image
  SHA-256 first, and only falls back to the `running=` version stamp. Two
  builds of one commit share a stamp and can still differ (the build date is
  embedded), which silently broke a delta and burned the whole transfer
  before the device's SHA gate rejected it.
- **The node's reported SHA-256 is the `.bin` hash.** It is taken over exactly
  the bytes an update wrote (length from the ESP image header, appended
  digest included) instead of over the whole erase-filled partition, so it
  is comparable with the app's own images (`ota status` reports the same
  hash).
- **RESPONSE padding is handled by CRC.** `PUSH_CODE_BINARY_RESPONSE` payloads
  arrive zero-padded to a 16-byte block; the parser now trims by trying frame
  CRCs instead of assuming the frame ends at the last non-zero byte (which
  broke reports whose CRC ends in `0x00`, and every report larger than one
  block, including `OP_INFO_REPORT`).

### Changed

- **The firmware picker lists versions, not boards.** The board dropdown is
  gone; a version row, its save state and its trash icon are the whole
  interaction. Releases with no image for the board the node reported are
  hidden. In an update, tapping a version downloads only the image this node
  needs (just-in-time, from disk when already saved); the cloud button
  downloads every board's image of the version. Offline mode shows just the
  versions saved on the device in the GitHub tab — there is no separate
  Offline tab. Imported `.bin` files are unchanged.

- **Connect auto-advances.** Tapping a BLE companion or the TCP Connect
  button lands the operator on the repeater step without a second tap; the
  connected state offers one forward action (Continue) for the
  back-navigation case. The connected screen shows only the connection
  card — the transport form is hidden while connected.
- **Sign-in auto-advances.** A successful node check lands the operator on
  the firmware step by itself — no "Next" tap. The password card hides once
  signed in; the node facts stay visible and the step bar is the way back.
- **Review screen follows the wizard: one action at a time.** The
  **Choose base** button is on the left and **Change image** on the right.
  The **Work offline** switch is gone — offline mode is decided before this
  step (the firmware screen).

### Changed

- **The transfer estimate is op-round-trip based, not airtime.** The node is
  deaf while each literal op commits to flash (~1.4–1.5 s/op measured);
  the old airtime model was ~15x optimistic. The radio screens, the review
  step and the tempradio duration suggestion all use the new model, and the
  transfer screen now shows **time left at the measured rate** plus KB/s once
  a few ops have landed.

### Fixed

- **A mid-transfer transport failure no longer leaves a dead Cancel button.**
  The companion's binary-request timeout (5 s) crashed the transfer while
  the UI stayed in `transferring`; the update now unwinds to `failed` with a
  Back action. A failure *before* the transfer (a refused arm, a rejected
  radio move) now unwinds the same way instead of sitting on `staging` with a
  Cancel button that can never finish.
- **The transfer estimate now counts the ops the app actually sends.** The
  estimate divided the image by the on-air literal size (173 bytes) while a
  stock companion carries 132, so every estimate and every suggested
  `tempradio` duration was about a third short. Estimates and the duration
  suggestion are correspondingly longer.
- **Progress can no longer read more than 100%.** The node advances its
  `next_expected` watermark for `OP_END` too, which is one more than the op
  count the app displays; the reported figure is clamped.
- **Rolling back no longer claims the update was verified.** The verify step
  said "Update verified — its image matches the one that was sent" after a
  rollback, which only proves the node answered admin CLI again. It now
  reports the rollback, and the rollback action is unavailable while an
  apply/verify is still deciding (it would race the in-flight reboot).
- **Changing the repeater drops the old node's delta plan.** The review step
  could show (and the transfer could use) a delta computed against the
  previous repeater's running image; the plan is now invalidated with the
  rest of the node facts, and the op stream is always rebuilt from the base
  the update will actually use.

- **An imported or downloaded image now appears immediately.** The library
  updated its in-memory list without notifying listeners, so newly imported
  files did not show until the app was restarted; the screen rebuilds
  immediately now (pinned by a widget test).

### Removed

- **The field pack.** The library screen's `.zip` import/export is gone. Move
  images between devices by importing the `.bin` files directly (one at a
  time, on any platform, including desktop) or by re-downloading the version.

### Changed

- **The OTA wire contract: ops now ride ordinary REQ/RESPONSE datagrams.**
  Each op is sent as `CMD_SEND_BINARY_REQ`
  (`[pub_key][REQ_TYPE_OTA][frame_len][op frame]`) to the companion, which
  encrypts it as an ordinary direct REQ to the node; the
  OP_REPORT comes back inside the RESPONSE as `PUSH_CODE_BINARY_RESPONSE`.
  Intermediate nodes forward them without any custom firmware. **Requires the
  matching fork firmware** — nodes running the earlier raw-custom build are
  not compatible with this app version.
- `OP_ASK` carries no body; the report rides the standard REQ reply routing.
  The transfer engine requires a `contact` (binary requests are addressed to
  the companion's saved record for it).
- Literal chunk size for stock companions is 132 bytes (the frame limit less
  the binary-request envelope and the `frame_len` byte).
- `parseBinaryResponse` is now shared between transfer/resume code and the
  new handshake; the two `PUSH_CODE_BINARY_RESPONSE` layouts seen in the
  field (old tag-first, current pubkey-then-tag) both parse.
- The bench's `--path` flag now pushes the path into the companion's contact
  record (like `change_path`), since binary requests carry no per-packet path.
  The app's DIRECT-path override does the same when an update starts.
- `bench/bin/probe.dart`, `probe2.dart`, `slot_probe.dart`,
  `reboot-during-stage.dart` updated to the binary-request transport.

### Added

- Initial pre-bench release. BLE (NUS) and TCP transports to a stock companion.
- `RadioLink.sendBinaryRequest` and `setContactPath` (TCP/BLE/fake): binary
  requests with contact-path override (binary framing and the companion's
  `CMD_ADD_UPDATE_CONTACT` record write).
- Linux desktop build (testing target): the full OTA flow over TCP against a
  WiFi/Ethernet companion or simulator; BLE stays mobile-only (library
  browse/delete/import work everywhere), no foreground service on desktop.
- Repeater picker: companion contacts (repeater-filtered, manual pubkey
  entry), admin login, `ota status` probe.
- Firmware sources: fork GitHub releases (stable + dev track) with optional
  SHA256SUMS verification; offline library of downloaded versions.
- Delta updates by default (rolling-hash matcher, full-position index);
  full-image fallback; airtime estimate at the companion's radio config.
- Windowed op-stream transfer with OP_ASK/OP_REPORT recovery; cancel =
  `ota abort` (safe).
- `ota apply` commit step, post-reboot re-login and `version` verification,
  and one-button `ota rollback`.
- CI (analyze/test/coverage/APKs) and signed release pipeline
  (see `docs/releasing.md`).
