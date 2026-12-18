import 'package:material_ui/material_ui.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../theme.dart';
import '../widgets/path_hash_banner.dart';
import '../widgets/wizard.dart';
import 'login_screen.dart';

/// Step 2: choose the node to update. The admin login is deliberately a
/// separate step — with a long contact list the password field sat below the
/// fold, and the key can be (and the pubkey tab makes it easy to) chosen
/// without one.
class TargetScreen extends StatefulWidget {
  const TargetScreen({super.key});

  @override
  State<TargetScreen> createState() => _TargetScreenState();
}

class _TargetScreenState extends State<TargetScreen> {
  String _search = '';
  String _manualKey = '';
  final _searchController = TextEditingController();
  final _manualController = TextEditingController();

  @override
  void dispose() {
    _searchController.dispose();
    _manualController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final selected = app.target;

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Pick a repeater'),
          bottom: const WizardTabBar(
            step: 2,
            label: 'Pick the repeater',
            tabs: [
              Tab(text: 'Repeaters'),
              Tab(text: 'Public key'),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _buildRepeaterTab(app, selected),
            _buildManualTab(app),
          ],
        ),
        bottomNavigationBar: WizardFooter(
          label: 'Sign in',
          onPressed: selected == null
              ? null
              : () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const LoginScreen()),
                  ),
          hint: selected == null
              ? 'Choose a repeater above, or enter its public key.'
              : null,
        ),
      ),
    );
  }

  Widget _buildRepeaterTab(AppState app, Contact? selected) {
    final repeaters =
        app.contacts.where((c) => c.advType == advTypeRepeater).toList();
    final query = _search.trim().toLowerCase();
    final matches = query.isEmpty
        ? repeaters
        : repeaters.where((c) {
            return c.name.toLowerCase().contains(query) ||
                c.publicKeyHex.toLowerCase().contains(query);
          }).toList();
    final visible = app.favouritesFirst(matches);
    final missing = app.contactsMissingCount;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const PathHashBanner(),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('repeater-search'),
                  controller: _searchController,
                  decoration: InputDecoration(
                    labelText: 'Search repeaters',
                    prefixIcon: const Icon(Icons.search),
                    isDense: true,
                    suffixIcon: _search.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear search',
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _search = '');
                            },
                          ),
                  ),
                  autocorrect: false,
                  enableSuggestions: false,
                  onChanged: (value) => setState(() => _search = value),
                ),
              ),
              IconButton(
                key: const Key('repeater-refresh'),
                tooltip: 'Reload contacts',
                onPressed:
                    app.contactsLoading ? null : () => app.refreshContacts(),
                icon: app.contactsLoading
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 16),
            children: [
              if (app.contactsLoading)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LinearProgressIndicator(minHeight: 2),
                      SizedBox(height: 8),
                      Text(
                        'Loading contacts from the companion…',
                        style: TextStyle(
                            color: OtaTheme.textMuted,
                            fontSize: 12,
                            height: 1.4),
                      ),
                    ],
                  ),
                ),
              if (!app.contactsLoading && app.contactsError != null)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        app.contactsError!,
                        style: const TextStyle(
                            color: OtaTheme.textMuted,
                            fontSize: 12,
                            height: 1.4),
                      ),
                      TextButton.icon(
                        onPressed: () => app.refreshContacts(),
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('Reload contacts'),
                      ),
                    ],
                  ),
                ),
              if (!app.contactsLoading &&
                  app.contactsError == null &&
                  missing > 0)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'The companion reported ${app.contactsReportedTotal} '
                        'contacts, but ${app.contacts.length} arrived.',
                        style: const TextStyle(
                            color: OtaTheme.warn, fontSize: 12, height: 1.4),
                      ),
                      TextButton.icon(
                        onPressed: () => app.refreshContacts(),
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('Reload contacts'),
                      ),
                    ],
                  ),
                ),
              if (!app.contactsLoading &&
                  app.contactsError == null &&
                  missing == 0 &&
                  repeaters.isEmpty)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'No repeater contacts on this companion yet. Advertise '
                        'from the repeater (or wait for its periodic advert), or '
                        'use the Public key tab.',
                        style: TextStyle(
                            color: OtaTheme.textMuted,
                            fontSize: 12,
                            height: 1.4),
                      ),
                      TextButton.icon(
                        onPressed: () => app.refreshContacts(),
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('Reload contacts'),
                      ),
                    ],
                  ),
                ),
              if (!app.contactsLoading &&
                  repeaters.isNotEmpty &&
                  visible.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Text(
                    'No repeaters match "$_search".',
                    style: const TextStyle(
                        color: OtaTheme.textMuted, fontSize: 12, height: 1.4),
                  ),
                ),
              ...visible.map((c) => _repeaterCard(app, selected, c)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _repeaterCard(AppState app, Contact? selected, Contact c) {
    final favourite = app.isFavourite(c);
    final current = _sameKey(selected, c);
    final trailing = <Widget>[
      if (favourite)
        const Icon(
          Icons.star,
          color: OtaTheme.accent,
          semanticLabel: 'Favourite on the companion',
        ),
      if (favourite && current) const SizedBox(width: 6),
      if (current)
        const Icon(Icons.radio_button_checked, color: OtaTheme.accent),
    ];
    return Card(
      color: current ? OtaTheme.surfaceHigh : null,
      child: ListTile(
        leading: const Icon(Icons.cell_tower, color: OtaTheme.accent),
        title: Text(c.name.isNotEmpty ? c.name : '(unnamed)'),
        subtitle: Text(
          _pathLabel(c),
          style: const TextStyle(color: OtaTheme.textMuted, fontSize: 11),
        ),
        trailing: trailing.isEmpty
            ? null
            : Row(mainAxisSize: MainAxisSize.min, children: trailing),
        onTap: () => app.selectTarget(c),
      ),
    );
  }

  Widget _buildManualTab(AppState app) {
    final selected = app.target;
    final valid = RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(_manualKey);
    return ListView(
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 14, 16, 0),
          child: Text(
            'Paste the repeater\'s public key (64 hex characters) for a node '
            'this companion does not know.',
            style: TextStyle(
                color: OtaTheme.textMuted, fontSize: 12, height: 1.45),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 14, 12, 0),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _manualController,
                    decoration: const InputDecoration(
                      labelText: 'Public key (64 hex chars)',
                      isDense: true,
                    ),
                    autocorrect: false,
                    enableSuggestions: false,
                    onChanged: (value) => setState(() {
                      _manualKey =
                          value.trim().toLowerCase().replaceAll(' ', '');
                    }),
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton(
                    onPressed: !valid
                        ? null
                        : () {
                            app.addManualTarget(_manualKey,
                                name: 'manual node');
                            FocusScope.of(context).unfocus();
                          },
                    child: const Text('Use this node'),
                  ),
                  if (selected != null && !valid) ...[
                    const SizedBox(height: 12),
                    Text(
                      'Selected: '
                      '${selected.name.isNotEmpty ? selected.name : '(unnamed)'}',
                      style: const TextStyle(
                          color: OtaTheme.textMuted, fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  static bool _sameKey(Contact? a, Contact b) {
    if (a == null || a.publicKey.length != b.publicKey.length) return false;
    for (var i = 0; i < a.publicKey.length; i++) {
      if (a.publicKey[i] != b.publicKey[i]) return false;
    }
    return true;
  }

  String _pathLabel(Contact c) {
    if (!c.hasDirectRoute) return 'no saved route';
    final hops = c.outPathLen & 0x3F;
    if (hops == 0) return 'direct';
    return 'direct, $hops hop(s)';
  }
}
