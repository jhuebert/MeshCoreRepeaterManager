import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';

/// Base error for companion exchanges.
class CompanionException implements Exception {
  CompanionException(this.message);

  final String message;

  @override
  String toString() => 'CompanionException: $message';
}

/// The device did not answer within the allotted time.
class CompanionTimeoutException extends CompanionException {
  CompanionTimeoutException(super.message);
}

/// The device rejected the request `(frame[1] = error code)`.
class CompanionDeviceError extends CompanionException {
  CompanionDeviceError(this.code) : super('device error $code');

  final int code;

  @override
  String toString() => 'CompanionDeviceError: $code';
}

/// A pushed contact message that belongs to someone other than the current
/// exchange target. The app logs these; they are not interpreted.
class UnexpectedMessage {
  const UnexpectedMessage({required this.senderPrefix, required this.text});

  final Uint8List senderPrefix;
  final String text;
}

/// Outcome of a remote login attempt.
class LoginResult {
  const LoginResult({required this.ok, required this.isAdmin});

  final bool ok;
  final bool isAdmin;
}

/// Result of a companion contacts enumeration.
class ContactsListResult {
  const ContactsListResult({required this.contacts, this.reportedTotal});

  final List<Contact> contacts;

  /// The total reported in `RESP_CODE_CONTACTS_START`, independent of any
  /// filter. Null when an older companion omitted that count.
  final int? reportedTotal;
}

/// Parsed `RESP_CODE_CONTACT_MSG_RECV(_V3)` frame.
class ContactMessage {
  const ContactMessage({
    required this.senderPrefix,
    required this.txtType,
    required this.timestamp,
    required this.text,
  });

  final Uint8List senderPrefix;
  final int txtType;
  final int timestamp;
  final String text;
}

/// Build a `CMD_SEND_LOGIN` frame.
Uint8List buildLoginFrame(Uint8List recipientPubKey, String password) {
  final w = BufferWriter();
  w.writeByte(cmdSendLogin);
  w.writeBytes(recipientPubKey);
  w.writeBytes(utf8.encode(password));
  w.writeByte(0);
  return w.toBytes();
}

/// Build a `CMD_SEND_TXT_MSG` frame carrying CLI data.
Uint8List buildCliFrame(
  Uint8List recipientPubKey,
  String command, {
  int? timestamp,
}) {
  final ts = timestamp ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final w = BufferWriter();
  w.writeByte(cmdSendTxtMsg);
  w.writeByte(txtTypeCliData);
  w.writeByte(0); // attempt 0
  w.writeUInt32Le(ts & 0x7FFFFFFF);
  w.writeBytes(recipientPubKey.sublist(0, 6));
  w.writeBytes(utf8.encode(command));
  w.writeByte(0);
  return w.toBytes();
}

/// Parse a `RESP_CODE_CONTACT_MSG_RECV` (7) or `RESP_CODE_CONTACT_MSG_RECV_V3`
/// (16) frame. Returns null for channel messages and malformed input.
ContactMessage? parseContactMessage(Uint8List frame) {
  if (frame.length < 14) return null;
  final reader = BufferReader(frame);
  final code = reader.readByte();
  if (code == respCodeContactMsgRecvV3) {
    reader.skipBytes(3); // snr + reserved
  } else if (code != respCodeContactMsgRecv) {
    return null;
  }
  final senderPrefix = reader.readBytes(6);
  reader.skipBytes(1); // path_len (0xFF when flooded)
  final txtType = reader.readByte() & 0xFF;
  final timestamp = reader.readUInt32Le();
  if (txtType == 2) {
    reader.skipBytes(4); // signed-message signature
  }
  // The text is a NUL-terminated cstring running to the end of the frame.
  var remaining = frame.length - reader.position;
  if (remaining < 0) return null;
  final textBytes = frame.sublist(reader.position);
  final nul = textBytes.indexOf(0);
  final payload = nul >= 0 ? textBytes.sublist(0, nul) : textBytes;
  return ContactMessage(
    senderPrefix: senderPrefix,
    txtType: txtType,
    timestamp: timestamp,
    text: utf8.decode(payload, allowMalformed: true),
  );
}

/// Companion-protocol client for the frames the raw-radio view does not
/// cover. Not concurrency-safe: run exchanges one at a time.
class CompanionClient {
  CompanionClient(this.link, {this.onUnexpectedMessage});

  final RadioLink link;

  /// Called for every synced contact message that is not addressed to the
  /// current exchange (i.e. not from the current target). The app logs these.
  final void Function(UnexpectedMessage message)? onUnexpectedMessage;

  /// Whether an exchange or message-sync pump is currently using the link.
  ///
  /// Callers that want to clear a queued backlog opportunistically (on a
  /// transport reconnect) check this first so they cannot steal a reply from
  /// an exchange in flight.
  bool get busy => _exchangesInFlight > 0 || _syncInFlight;

  int _exchangesInFlight = 0;

  /// Enumerate the companion's contacts (`CMD_GET_CONTACTS`).
  ///
  /// Completes when `RESP_CODE_END_OF_CONTACTS` arrives; throws on a device
  /// error or timeout. The companion reports the unfiltered total up front. If
  /// fewer contacts arrive than that total, the list is fetched once more and
  /// the results are merged by public key. A repeated
  /// `RESP_CODE_CONTACTS_START` restarts the stream without duplicating rows.
  Future<ContactsListResult> listContacts({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    _exchangesInFlight++;
    try {
      final merged = <String, Contact>{};
      int? reportedTotal;
      for (var attempt = 0; attempt < 2; attempt++) {
        final result = await _listContactsOnce(timeout);
        if (result.reportedTotal != null) {
          reportedTotal = result.reportedTotal;
        }
        for (final contact in result.contacts) {
          merged[contact.publicKeyHex.toLowerCase()] = contact;
        }
        final total = reportedTotal;
        if (total == null || merged.length >= total) break;
      }
      return ContactsListResult(
        contacts: merged.values.toList(growable: false),
        reportedTotal: reportedTotal,
      );
    } finally {
      _exchangesInFlight--;
    }
  }

  Future<ContactsListResult> _listContactsOnce(Duration timeout) async {
    final contacts = <String, Contact>{};
    int? reportedTotal;
    final done = Completer<ContactsListResult>();
    final pushes = link.pushes;
    late StreamSubscription<Uint8List> sub;
    sub = pushes.listen((frame) {
      if (done.isCompleted || frame.isEmpty) return;
      final code = frame[0];
      if (code == respCodeContactsStart) {
        // A restarted stream starts over from the first contact.
        contacts.clear();
        if (frame.length >= 5) {
          reportedTotal =
              BufferReader(Uint8List.sublistView(frame, 1, 5)).readUInt32Le();
        }
        return;
      }
      if (code == respCodeContact && frame.length > 1) {
        final record =
            decodeCompanionContactRecord(Uint8List.sublistView(frame, 1));
        if (record != null) {
          contacts[record.contact.publicKeyHex.toLowerCase()] = record.contact;
        }
        return;
      }
      if (code == respCodeEndOfContacts) {
        done.complete(ContactsListResult(
          contacts: contacts.values.toList(growable: false),
          reportedTotal: reportedTotal,
        ));
        return;
      }
      if (code == respCodeErr) {
        done.completeError(
            CompanionDeviceError(frame.length > 1 ? frame[1] : 0));
      }
    });
    try {
      await link.sendFrame(Uint8List.fromList([cmdGetContacts]));
      return await done.future.timeout(timeout, onTimeout: () {
        throw CompanionTimeoutException('contacts list timed out');
      });
    } finally {
      await sub.cancel();
    }
  }

  /// Login to [target] as an admin (`CMD_SEND_LOGIN`).
  ///
  /// Returns whether the login succeeded and whether the node granted admin.
  /// Fails fast when the companion rejects the frame (e.g. unknown contact or
  /// a full request table), and with a timeout otherwise.
  Future<LoginResult> login(
    Contact target,
    String password, {
    Duration timeout = const Duration(seconds: 45),
  }) async {
    _exchangesInFlight++;
    final done = Completer<LoginResult>();
    final pushes = link.pushes;
    late StreamSubscription<Uint8List> sub;
    sub = pushes.listen((frame) {
      if (done.isCompleted || frame.isEmpty) return;
      final code = frame[0];
      if (code == pushCodeLoginSuccess || code == pushCodeLoginFail) {
        if (frame.length < 8) return;
        final prefix = frame.sublist(2, 8);
        if (!_prefixMatches(prefix, target)) return;
        done.complete(
          LoginResult(ok: code == pushCodeLoginSuccess, isAdmin: frame[1] == 1),
        );
        return;
      }
      if (code == respCodeErr) {
        done.completeError(
          CompanionDeviceError(frame.length > 1 ? frame[1] : 0),
        );
      }
    });
    try {
      await link.sendFrame(buildLoginFrame(target.publicKey, password));
      return await done.future.timeout(timeout, onTimeout: () {
        throw CompanionTimeoutException('repeater login timed out');
      });
    } finally {
      await sub.cancel();
      _exchangesInFlight--;
    }
  }

  /// Run [command] on [target]'s remote admin CLI and return the reply text.
  ///
  /// The reply arrives as an incoming contact message: `pushCodeMsgWaiting`
  /// tells us a message is queued, `CMD_SYNC_NEXT_MESSAGE` dequeues it.
  /// Messages from other senders are reported via [onUnexpectedMessage] and
  /// do not complete the call.
  Future<String> remoteCli(
    Contact target,
    String command, {
    Duration timeout = const Duration(seconds: 45),
  }) async {
    _exchangesInFlight++;
    final exchange = _CliExchange(target);
    _activeExchange = exchange;
    // A failure can land before the caller awaits [reply] (a sync error during
    // the send). Keep an error listener attached from creation so that early
    // failure is delivered to the caller rather than reported as an unhandled
    // asynchronous error.
    unawaited(exchange.reply.future.then<void>((_) {}, onError: (_, __) {}));
    late StreamSubscription<Uint8List> sub;
    sub = link.pushes.listen((frame) {
      if (exchange.done || frame.isEmpty) return;
      final code = frame[0];
      if (code == respCodeErr) {
        exchange.reply.completeError(
          CompanionDeviceError(frame.length > 1 ? frame[1] : 0),
        );
        return;
      }
      if (code == pushCodeMsgWaiting) {
        // A message is queued; dequeue and inspect it. If it is not the CLI
        // reply, keep waiting for the next one.
        unawaited(_syncAndCheck(exchange));
      }
    });
    try {
      await link.sendFrame(buildCliFrame(target.publicKey, command));
      return await exchange.reply.future.timeout(timeout, onTimeout: () {
        throw CompanionTimeoutException('CLI reply timed out for "$command"');
      });
    } finally {
      await sub.cancel();
      if (identical(_activeExchange, exchange)) _activeExchange = null;
      // Cancel the pump even on success/error/timeout: a timed-out exchange
      // must release it promptly so the next CLI call's MSG_WAITING can
      // start a fresh pump instead of coalescing into a dead one, and a
      // success/error must stop it from consuming the next exchange's reply.
      if (!exchange.cancelled.isCompleted) exchange.cancelled.complete();
      _exchangesInFlight--;
    }
  }

  /// Whether a message-sync pump is already running (multiple MSG_WAITING
  /// pushes coalesce while one pass is draining).
  bool _syncInFlight = false;

  /// A push arrived while the pump was finishing; check the queue again
  /// once it stops instead of losing that wake-up.
  bool _syncWake = false;

  _CliExchange? _activeExchange;

  Future<void> _syncAndCheck(_CliExchange exchange) async {
    if (exchange.done) return;
    if (_syncInFlight) {
      _syncWake = true;
      return;
    }
    _syncInFlight = true;
    try {
      // One sync call dequeues one message. Drain until the queue empties,
      // the exchange ends, or its timeout cancels the pump. There is no
      // fixed message cap: a busy companion can hold more queued messages
      // than any guessed constant, and stopping before the queue empties
      // leaves the reply buried with no new MSG_WAITING push to restart the
      // pump. The exchange's own timeout bounds the work.
      while (!exchange.done) {
        final response = await _syncNext(
          const Duration(seconds: 10),
          abort: exchange.cancelled.future,
        );
        if (exchange.done) return;
        if (response.isEmpty || response[0] == respCodeNoMoreMessages) return;
        final message = parseContactMessage(response);
        if (message == null) continue; // channel messages/data: not ours
        final txt = message.txtType & 0x3F;
        if (!_prefixMatches(message.senderPrefix, exchange.target) ||
            (txt != txtTypeCliData && txt != 0)) {
          onUnexpectedMessage?.call(UnexpectedMessage(
            senderPrefix: message.senderPrefix,
            text: message.text,
          ));
          continue;
        }
        if (!exchange.reply.isCompleted) {
          exchange.reply.complete(message.text);
        }
        return;
      }
    } catch (e) {
      // A sync failure is the exchange's failure: surface it to the caller
      // instead of leaving it to time out, and never let it escape as an
      // unhandled asynchronous error from the unawaited push handler.
      if (!exchange.done) {
        exchange.reply.completeError(
          e is CompanionException ? e : CompanionException('$e'),
        );
      }
    } finally {
      _syncInFlight = false;
      if (_syncWake) {
        _syncWake = false;
        final active = _activeExchange;
        if (active != null && !active.done) {
          unawaited(_syncAndCheck(active));
        }
      }
    }
  }

  /// Dequeue and drop every queued message. Returns how many were dropped.
  ///
  /// Intended for bring-up drains after a connect: a companion that missed
  /// replies while the app was away holds them in its offline queue, and the
  /// next `remoteCli` call would otherwise consume a stale one as if it were
  /// the answer to the command it just sent. Each sync is answered straight
  /// from the companion's local queue, so the per-message round trip is fast;
  /// the drain stops at the first empty/timeout response or when [timeout]
  /// expires, so a slow or silent companion cannot hold up the connect.
  /// Discarded contact messages are reported through [onUnexpectedMessage].
  Future<int> drainMessages({
    Duration perMessageTimeout = const Duration(seconds: 2),
    Duration timeout = const Duration(seconds: 5),
  }) async {
    _exchangesInFlight++;
    try {
      final deadline = DateTime.now().add(timeout);
      var drained = 0;
      while (true) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        final wait =
            remaining < perMessageTimeout ? remaining : perMessageTimeout;
        final response = await _syncNext(wait);
        if (response.isEmpty || response[0] == respCodeNoMoreMessages) break;
        drained++;
        final message = parseContactMessage(response);
        if (message != null) {
          onUnexpectedMessage?.call(UnexpectedMessage(
            senderPrefix: message.senderPrefix,
            text: message.text,
          ));
        }
      }
      return drained;
    } finally {
      _exchangesInFlight--;
    }
  }

  /// Send one `CMD_SYNC_NEXT_MESSAGE` and capture its response frame from the
  /// pushes stream. Returns a zero-length frame on timeout, or promptly when
  /// [abort] completes.
  Future<Uint8List> _syncNext(
    Duration timeout, {
    Future<void>? abort,
  }) {
    final response = Completer<Uint8List>();
    late StreamSubscription<Uint8List> syncSub;
    syncSub = link.pushes.listen((frame) {
      if (frame.isEmpty) return;
      final code = frame[0];
      if (code == respCodeContactMsgRecv ||
          code == respCodeContactMsgRecvV3 ||
          code == respCodeChannelMsgRecv ||
          code == respCodeChannelMsgRecvV3 ||
          code == respCodeChannelDataRecv ||
          code == respCodeNoMoreMessages) {
        if (!response.isCompleted) {
          response.complete(Uint8List.fromList(frame));
        }
      }
    });
    Future<Uint8List> waitResponse() {
      final result = abort == null
          ? response.future
          : Future.any<Uint8List>([
              response.future,
              abort.then((_) => Uint8List(0)),
            ]);
      return result.timeout(
        timeout,
        onTimeout: () => Uint8List(0),
      );
    }

    return link
        .sendFrame(Uint8List.fromList([cmdSyncNextMessage]))
        .then((_) => waitResponse())
        .whenComplete(syncSub.cancel);
  }

  static bool _prefixMatches(List<int> prefix, Contact target) {
    if (prefix.length != 6 || target.publicKey.length < 6) return false;
    for (int i = 0; i < 6; i++) {
      if (prefix[i] != target.publicKey[i]) return false;
    }
    return true;
  }
}

/// State of one in-flight [CompanionClient.remoteCli] exchange.
class _CliExchange {
  _CliExchange(this.target);

  final Contact target;
  final Completer<String> reply = Completer<String>();
  final Completer<void> cancelled = Completer<void>();

  bool get done => reply.isCompleted || cancelled.isCompleted;
}
