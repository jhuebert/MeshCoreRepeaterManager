import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../theme.dart';

/// Shown while the companion floods with 1-byte path hashes: the routes it
/// learns from them are ambiguous, and repeaters that filter 1-byte paths
/// drop every packet sent on them. One tap switches the companion to 3-byte.
class PathHashBanner extends StatefulWidget {
  const PathHashBanner({super.key});

  @override
  State<PathHashBanner> createState() => _PathHashBannerState();
}

class _PathHashBannerState extends State<PathHashBanner> {
  bool _busy = false;
  String? _error;

  Future<void> _switch(AppState app) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await app.setCompanionPathHashMode(2);
    } catch (e) {
      _error = 'The companion refused: $e';
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    if (app.companionPathHashMode != 0) return const SizedBox.shrink();
    return Padding(
      // The card theme already insets cards to line up with the list.
      padding: const EdgeInsets.only(top: 4),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Row(
                children: [
                  Icon(Icons.warning_amber, color: OtaTheme.warn, size: 18),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text('Companion uses 1-byte path hashes',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                'Routes learned with 1-byte hashes are ambiguous, and '
                'repeaters that filter 1-byte paths drop everything sent on '
                'them, so sign-ins and updates get no answer. 3-byte hashes '
                'avoid both. The setting is saved on the companion. Routes '
                'already saved keep their 1-byte hashes until they are '
                'relearned.',
                style: TextStyle(
                    color: OtaTheme.textMuted, fontSize: 12, height: 1.4),
              ),
              if (_error != null) ...[
                const SizedBox(height: 6),
                Text(_error!,
                    style: const TextStyle(color: OtaTheme.warn, fontSize: 12)),
              ],
              const SizedBox(height: 10),
              OutlinedButton(
                onPressed: _busy ? null : () => _switch(app),
                child: Text(_busy ? 'Switching…' : 'Use 3-byte path hashes'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
