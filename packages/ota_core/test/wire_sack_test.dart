import 'package:ota_core/ota_core.dart';
import 'package:test/test.dart';

void main() {
  test('a SACK report parses, and has() reads the held bitmap', () {
    // next_expected 10; seqs 12 and 14 held (bits 1 and 3); depth 16.
    final frame = buildOp(otaOpSackReport, body: [10, 0, 0x0A, 0, 0, 0, 16]);
    expect(frame.length, otaSackReportLen);
    final r = parseReport([...frame, 0, 0, 0])!;
    expect(r.nextExpected, 10);
    expect(r.selective, isTrue);
    expect(r.has(9), isTrue, reason: 'applied');
    expect(r.has(10), isFalse, reason: 'the gap');
    expect(r.has(11), isFalse);
    expect(r.has(12), isTrue);
    expect(r.has(14), isTrue);
    expect(r.has(27), isFalse, reason: 'beyond what is held');
  });

  test('a plain report is not selective', () {
    final r = parseReport(buildOp(otaOpReport, body: [5, 0]))!;
    expect(r.nextExpected, 5);
    expect(r.selective, isFalse);
    expect(r.has(5), isFalse);
    expect(r.has(4), isTrue);
  });

  test('OP_ASK_SACK is a bodyless frame', () {
    final f = unwrapFrame(buildAskSack())!;
    expect(f, [otaMagic0, otaMagic1, otaOpAskSack]);
  });
}
