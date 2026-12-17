import 'dart:convert';
import 'dart:typed_data';

import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:test/test.dart';

void main() {
  Uint8List key([int first = 7]) => Uint8List(32)..[0] = first;

  test('round-trips the complete companion contact record', () {
    final contact = Contact(
      publicKey: key(),
      name: 'peer',
      advType: advTypeRepeater,
      flags: 0x11,
      outPathLen: 2,
      outPath: [0xAA, 0xBB],
      lastAdvertTimestamp: 0x11223344,
      gpsLat: 40.5,
      gpsLon: -96.25,
      lastmod: 0x55667788,
    );

    final record = decodeCompanionContactRecord(contact.toCompanionFrameBody());
    expect(record, isNotNull);
    expect(record!.hasGps, isTrue);
    final decoded = record.contact;
    expect(decoded.publicKey, contact.publicKey);
    expect(decoded.name, 'peer');
    expect(decoded.advType, advTypeRepeater);
    expect(decoded.flags, 0x11);
    expect(decoded.outPathLen, 2);
    expect(decoded.outPath, [0xAA, 0xBB]);
    expect(decoded.lastAdvertTimestamp, 0x11223344);
    expect(decoded.gpsLat, closeTo(40.5, 1e-6));
    expect(decoded.gpsLon, closeTo(-96.25, 1e-6));
    expect(decoded.lastmod, 0x55667788);
  });

  test('accepts an unknown route and a missing name/GPS', () {
    final data = (BufferWriter()
          ..writeBytes(key())
          ..writeByte(advTypeChat)
          ..writeByte(0)
          ..writeByte(0xFF)
          ..writeByte(0))
        .toBytes();

    final record = decodeCompanionContactRecord(data, defaultLastmod: 42);
    expect(record, isNotNull);
    expect(record!.hasGps, isFalse);
    expect(record.contact.outPathLen, -1);
    expect(record.contact.outPath, isEmpty);
    expect(record.contact.name, '');
    expect(record.contact.lastmod, 42);
  });

  test('pads a partial name and keeps the record valid', () {
    final data = (BufferWriter()
          ..writeBytes(key())
          ..writeByte(advTypeChat)
          ..writeByte(0)
          ..writeByte(0xFF)
          ..writeBytes(List.filled(maxPathSize, 0))
          ..writeString('ab'))
        .toBytes();

    final record = decodeCompanionContactRecord(data);
    expect(record, isNotNull);
    expect(record!.contact.name, 'ab');
    expect(record.hasGps, isFalse);
  });

  test('rejects only records too short for the fixed header', () {
    expect(decodeCompanionContactRecord(Uint8List(34)), isNull);

    // The firmware guard is `len >= 36` including the command byte, so a
    // 35-byte body is a valid minimal record.
    final minimal = (BufferWriter()
          ..writeBytes(key())
          ..writeByte(advTypeChat)
          ..writeByte(0)
          ..writeByte(0xFF))
        .toBytes();
    final minimalRecord = decodeCompanionContactRecord(minimal);
    expect(minimalRecord, isNotNull);
    expect(minimalRecord!.contact.name, isEmpty);
    expect(minimalRecord.contact.outPathLen, -1);
    expect(minimalRecord.hasGps, isFalse);
  });

  test('repairs an invalid route, coordinates, and name instead of dropping',
      () {
    final badPath = Contact(
      publicKey: key(),
      name: 'peer',
    ).toCompanionFrameBody();
    badPath[34] = 0xFE;
    final pathRecord = decodeCompanionContactRecord(badPath);
    expect(pathRecord, isNotNull);
    expect(pathRecord!.contact.name, 'peer');
    expect(pathRecord.contact.outPathLen, -1);
    expect(pathRecord.contact.outPath, isEmpty);

    final badCoords = Contact(
      publicKey: key(),
      name: 'peer',
      gpsLat: 100,
      gpsLon: 0,
    ).toCompanionFrameBody();
    final coordsRecord = decodeCompanionContactRecord(badCoords);
    expect(coordsRecord, isNotNull);
    expect(coordsRecord!.hasGps, isTrue);
    expect(coordsRecord.contact.gpsLat, closeTo(100, 1e-6));
    expect(coordsRecord.contact.gpsLon, closeTo(0, 1e-6));

    final badName = Contact(
      publicKey: key(),
      name: 'peer',
      advType: advTypeRepeater,
      flags: 0x11,
    ).toCompanionFrameBody();
    badName[99] = 0xFF;
    final nameRecord = decodeCompanionContactRecord(badName);
    expect(nameRecord, isNotNull);
    expect(nameRecord!.contact.name, '\uFFFDeer');
    expect(nameRecord.contact.rawNameBytes, isNotNull);
    expect(nameRecord.contact.isFavourite, isTrue);
    // A path update writes the companion's original name bytes back.
    final rewritten = nameRecord.contact.toCompanionFrameBody();
    expect(rewritten[99], 0xFF);
    expect(rewritten[33], badName[33]);
  });

  test('decodes an emoji name cut at the 31-byte limit', () {
    final body = Contact(
      publicKey: key(),
      advType: advTypeRepeater,
      flags: 0x01,
    ).toCompanionFrameBody();
    final cut = [...utf8.encode('Mt '), 0xF0, 0x9F];
    body.setRange(99, 99 + cut.length, cut);
    final record = decodeCompanionContactRecord(body);
    expect(record, isNotNull);
    expect(record!.contact.advType, advTypeRepeater);
    expect(record.contact.isFavourite, isTrue);
    expect(record.contact.name, startsWith('Mt '));
    expect(record.contact.name, contains('\uFFFD'));
    expect(record.contact.rawNameBytes, isNotNull);
    // The original bytes survive a round trip through the contact record.
    expect(record.contact.toCompanionFrameBody().sublist(99, 99 + 31),
        body.sublist(99, 99 + 31));
  });

  test('keeps a record whose declared path bytes are missing', () {
    final body = BufferWriter()
      ..writeBytes(key())
      ..writeByte(advTypeRepeater)
      ..writeByte(0)
      ..writeByte(2) // two hops, but no path bytes follow
      ..writeByte(0x41);
    final record = decodeCompanionContactRecord(body.toBytes());
    expect(record, isNotNull);
    expect(record!.contact.outPathLen, -1);
    expect(record.contact.outPath, isEmpty);
  });

  test('repairs a name without a NUL terminator and keeps its raw bytes', () {
    final body = Contact(publicKey: key(), advType: advTypeRepeater)
        .toCompanionFrameBody();
    body.setRange(99, 131, List.filled(maxNameSize, 0x61));
    final record = decodeCompanionContactRecord(body);
    expect(record, isNotNull);
    expect(record!.contact.name, 'a' * 31);
    expect(record.contact.rawNameBytes, isNotNull);
    expect(record.contact.toCompanionFrameBody().sublist(99, 131),
        List.filled(maxNameSize, 0x61));
  });
}
