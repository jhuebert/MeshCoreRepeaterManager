import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../theme.dart';

/// The optional region the app scopes its own floods to. Collapsed unless a
/// region is set: most meshes relay unscoped floods and never need it.
class FloodScopeField extends StatefulWidget {
  const FloodScopeField({super.key});

  @override
  State<FloodScopeField> createState() => _FloodScopeFieldState();
}

class _FloodScopeFieldState extends State<FloodScopeField> {
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller =
        TextEditingController(text: context.read<AppState>().floodScope);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save(AppState app) async {
    final ok = await app.setFloodScope(_controller.text);
    if (!mounted) return;
    setState(() => _error =
        ok ? null : 'Letters, digits and dashes only, e.g. sco or sco-fif.');
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    return Card(
      child: ExpansionTile(
        initiallyExpanded: app.floodScope.isNotEmpty,
        shape: const Border(),
        collapsedShape: const Border(),
        leading: const Icon(Icons.travel_explore, color: OtaTheme.accent),
        title: const Text('Flood scope', style: TextStyle(fontSize: 14)),
        subtitle: Text(
          app.floodScope.isEmpty
              ? 'Off'
              : 'Floods scoped to #${app.floodScope}',
          style: const TextStyle(color: OtaTheme.textMuted, fontSize: 11),
        ),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
        children: [
          const Text(
            'If the repeaters near you refuse unscoped floods (region denyf *), '
            'a sign-in with no saved route never gets past the first hop. Set '
            'the region they carry and the app scopes its own floods to it, '
            'then puts the companion back to its default.',
            style: TextStyle(fontSize: 12, height: 1.4),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _controller,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'Region (blank = off)',
              hintText: 'sco',
              prefixText: '#',
              isDense: true,
              errorText: _error,
            ),
            onSubmitted: (_) => _save(app),
            onTapOutside: (_) => _save(app),
          ),
        ],
      ),
    );
  }
}
