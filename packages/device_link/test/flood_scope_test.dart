import 'package:device_link/device_link.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:test/test.dart';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  test('region key is sha256("#name")[0..16], as the firmware derives it', () {
    // python3 -c "import hashlib;print(hashlib.sha256(b'#sco').hexdigest()[:32])"
    expect(_hex(floodScopeKeyFor('sco')), 'a1867ce305c1442c185226dd79ca329f');
    expect(floodScopeKeyFor('#sco'), floodScopeKeyFor('sco'));
    expect(floodScopeKeyFor('sco'), hasLength(floodScopeKeySize));
  });

  test('set-flood-scope frame carries the key, or nothing to reset', () {
    final key = floodScopeKeyFor('sco');
    expect(DeviceFrames.setFloodScope(key), [cmdSetFloodScope, 0, ...key]);
    expect(DeviceFrames.setFloodScope(null), [cmdSetFloodScope, 0]);
  });
}
