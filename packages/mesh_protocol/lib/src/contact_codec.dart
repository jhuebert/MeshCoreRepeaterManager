import 'dart:convert';
import 'dart:typed_data';

import 'buffer.dart';
import 'constants.dart';
import 'models.dart';
import 'paths.dart';
import 'text.dart';

/// A decoded `CMD_ADD_UPDATE_CONTACT` record.
class CompanionContactRecord {
  const CompanionContactRecord({required this.contact, required this.hasGps});

  final Contact contact;

  /// Whether the record carried a GPS pair. When false, the existing location
  /// must be preserved.
  final bool hasGps;
}

/// Decode the companion contact-record body (after the command byte).
///
/// Missing trailing fields are optional: the name may be short/absent, GPS may
/// be omitted, and the last-modified timestamp falls back to [defaultLastmod].
/// A record is rejected only when it is too short to carry the fixed header.
/// Names are repaired for display instead of rejecting the contact, and an
/// invalid path byte becomes an unknown route. [Contact.rawNameBytes] keeps
/// the original name field when the repair changed it.
CompanionContactRecord? decodeCompanionContactRecord(
  Uint8List data, {
  int defaultLastmod = 0,
}) {
  if (data.length < 35) return null;
  final pubkey = Uint8List.fromList(data.sublist(0, pubKeySize));
  final advType = data[32];
  final flags = data[33];
  final pathLenByte = data[34];
  var outPathLen = -1;
  if (pathLenByte != 0xFF && PathUtils.isValidPathLen(pathLenByte)) {
    outPathLen = pathLenByte;
  }

  const pathStart = 35;
  const pathEnd = pathStart + maxPathSize;
  var path = Uint8List(0);
  if (outPathLen >= 0) {
    final pathBytes = PathUtils.getByteLength(outPathLen);
    if (data.length >= pathStart + pathBytes) {
      path = Uint8List.fromList(data.sublist(pathStart, pathStart + pathBytes));
    } else {
      outPathLen = -1;
    }
  }

  const nameStart = pathEnd;
  const nameEnd = nameStart + maxNameSize;
  Uint8List nameRaw;
  if (data.length >= nameEnd) {
    nameRaw = data.sublist(nameStart, nameEnd);
  } else if (data.length > nameStart) {
    nameRaw = Uint8List.fromList([
      ...data.sublist(nameStart),
      ...List<int>.filled(nameEnd - data.length, 0),
    ]);
  } else {
    nameRaw = Uint8List(maxNameSize);
  }
  final name = decodeContactNameBytes(nameRaw);
  final nulIndex = nameRaw.indexOf(0);
  final rawNameContent =
      nulIndex >= 0 ? nameRaw.sublist(0, nulIndex) : nameRaw.sublist(0);
  final rawNameBytes =
      bytesEqual(utf8.encode(name), rawNameContent) ? null : nameRaw;

  var lastAdvert = 0;
  var lat = 0.0;
  var lon = 0.0;
  var lastmod = defaultLastmod;
  final hasGps = data.length >= nameEnd + 12;
  if (data.length >= nameEnd + 4) {
    lastAdvert = BufferReader(data.sublist(nameEnd)).readUInt32Le();
  }
  if (hasGps) {
    final r = BufferReader(data.sublist(nameEnd + 4));
    lat = r.readInt32Le() / 1e6;
    lon = r.readInt32Le() / 1e6;
  }
  if (data.length >= nameEnd + 16) {
    lastmod = BufferReader(data.sublist(nameEnd + 12)).readUInt32Le();
  }

  return CompanionContactRecord(
    contact: Contact(
      publicKey: pubkey,
      name: name,
      advType: advType,
      flags: flags,
      outPathLen: outPathLen,
      outPath: path,
      lastAdvertTimestamp: lastAdvert,
      lastmod: lastmod,
      gpsLat: lat,
      gpsLon: lon,
      rawNameBytes: rawNameBytes,
    ),
    hasGps: hasGps,
  );
}
