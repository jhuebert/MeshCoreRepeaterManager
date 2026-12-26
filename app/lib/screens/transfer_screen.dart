import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'package:ota_core/ota_core.dart' show TransferProgress;

import '../app_state.dart';
import '../services/foreground.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/wizard.dart';
import 'resume_screen.dart';
import 'verify_screen.dart';

/// Step 8: the transfer itself. The node re-verifies the image when the
/// stream ends. Nothing boots until the operator commits.
class TransferScreen extends StatefulWidget {
  /// A resumed transfer keeps the staged bytes when cancelled; a fresh one
  /// discards them.
  const TransferScreen({super.key, this.resuming = false});

  final bool resuming;

  @override
  State<TransferScreen> createState() => _TransferScreenState();
}

class _TransferScreenState extends State<TransferScreen> {
  final _logController = ScrollController();
  bool _started = false;
  String? _error;
  bool _paused = false;
  bool _stopped = false;
  bool _reconnecting = false;
  bool _retrying = false;
  int? _lastNotifiedOps;
  late final AppState _app;

  @override
  void initState() {
    super.initState();
    // Keep the ancestor reference before disposal makes ancestor lookup
    // unsafe (the listener must be removed in dispose()).
    _app = context.read<AppState>();
    _app.addListener(_onAppChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  void _onAppChanged() {
    if (!mounted) return;
    if (!_app.linkDown &&
        _error != null &&
        _error!.startsWith('Could not reconnect')) {
      setState(() => _error = null);
    }
    final ops = _app.progress?.opsApplied;
    if (ops == null || ops == _lastNotifiedOps) return;
    _lastNotifiedOps = ops;
    final total = _app.progress?.opsTotal;
    unawaited(TransferForegroundService.update(
      total == null ? '$ops ops applied' : '$ops of $total ops applied',
    ));
  }

  @override
  void dispose() {
    _app.removeListener(_onAppChanged);
    _logController.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    if (_started) return;
    _started = true;
    final app = context.read<AppState>();
    final nodeName = app.target?.name ?? 'node';
    try {
      await TransferForegroundService.setScreenOn(true);
      await TransferForegroundService.start('Preparing update for $nodeName');
    } catch (e) {
      // The foreground service is what keeps a minutes-long transfer alive
      // when the operator goes Home. Continuing without it risks a dead
      // update, so refuse to start rather than fail silently later.
      await TransferForegroundService.setScreenOn(false);
      if (mounted) {
        setState(() =>
            _error = 'The update could not keep running in the background: $e');
      }
      return;
    }
    try {
      if (widget.resuming) {
        await app.resumeTransfer();
      } else {
        await app.runUpdate(version: app.selectedVersion ?? 'unknown');
      }
    } on UpdateComparisonCancelledException catch (_) {
      if (mounted) setState(() => _stopped = true);
    } on UpdatePausedException catch (_) {
      if (mounted) setState(() => _paused = true);
    } catch (e) {
      if (mounted) {
        setState(() => _error = '$e');
      }
    } finally {
      await TransferForegroundService.setScreenOn(false);
      await TransferForegroundService.stop();
    }
  }

  /// Reconnect the companion in place, then retry on this screen. The
  /// reconnect adopts a fresh link without disposing AppState, so the
  /// target, firmware selection and radio plan all survive: the operator
  /// never has to walk back to Connect (where reconnecting through
  /// Disconnect discards the whole workflow) to recover from a dropped
  /// companion link.
  Future<void> _reconnectAndRetry() async {
    if (_reconnecting || _retrying) return;
    setState(() {
      _reconnecting = true;
      _error = null;
    });
    try {
      await _app.reconnect();
    } catch (_) {
      if (mounted) {
        setState(() {
          _reconnecting = false;
          _error = 'Could not reconnect to the companion. Check it is '
              'powered and nearby, then try again.';
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() => _reconnecting = false);
    await _retry();
  }

  /// Reconnect only, without re-running a finished BLE transfer. Used when
  /// the image is already verified and ready to commit on the companion.
  Future<void> _reconnectForCommit() async {
    if (_reconnecting) return;
    setState(() {
      _reconnecting = true;
      _error = null;
    });
    try {
      await _app.reconnect();
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Could not reconnect to the companion. Check '
            'it is powered and nearby, then try again.');
      }
    } finally {
      if (mounted) setState(() => _reconnecting = false);
    }
  }

  /// Re-run the whole preparation after a stopped or failed comparison.
  /// runUpdate restored the radios on the way out, so this arms afresh.
  Future<void> _retry() async {
    if (!mounted || _retrying) return;
    _retrying = true;
    try {
      setState(() {
        _started = false;
        _stopped = false;
        _error = null;
      });
      await _start();
    } finally {
      _retrying = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final progress = app.progress;
    final phase = app.updatePhase;
    final target = app.target;
    final method = app.otaMethod;
    final net = app.onlineNetStatus;
    // Once the transfer has moved on, the bar is done even if the last
    // progress snapshot never caught up to 100%.
    final completed = phase == UpdatePhase.upToDate ||
        phase == UpdatePhase.readyToApply ||
        phase == UpdatePhase.applying ||
        phase == UpdatePhase.verifying ||
        phase == UpdatePhase.done;
    final fraction = completed
        ? 1.0
        : method == OtaMethod.ble
            ? app.bleOtaProgress
            : method == OtaMethod.wifi
                ? app.wifiProgress
                : method == OtaMethod.dfu
                    ? app.dfuProgress
                    : method == OtaMethod.onlineFetch &&
                            net != null &&
                            net.size > 0
                        ? (net.received / net.size).clamp(0.0, 1.0)
                        : (progress?.fraction ?? 0.0);
    // A resume has no fresh comparison, so its total comes from the saved
    // op stream (counted on the same basis as the sent prefix). Falling
    // back to the image length there showed a resumed delta against the
    // full image size. BLE/WiFi report the planned wire stream total on the
    // same byte-weighted basis as their progress fraction.
    final totalBytes = app.opsTransferTotalBytes ??
        app.remoteDiff?.literalBytes ??
        app.resumeLiteralBytes ??
        app.selectedImage?.length ??
        progress?.literalBytesSent ??
        0;

    // Auto-scroll the log.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_logController.hasClients) {
        _logController.jumpTo(_logController.position.maxScrollExtent);
      }
    });

    final running = phase == UpdatePhase.comparing ||
        phase == UpdatePhase.staging ||
        phase == UpdatePhase.transferring ||
        phase == UpdatePhase.probing ||
        app.updateRunning;
    return PopScope(
      canPop: !running,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content:
                  Text('Update in progress. Pause or stop it before leaving.')),
        );
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Updating')),
        body: ListView(
          padding: const EdgeInsets.only(bottom: 24),
          children: [
            const WizardBar(step: 7, label: 'Transfer'),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              child: Text(
                target == null
                    ? 'Updating…'
                    : 'Updating ${target.name.isNotEmpty ? target.name : 'the node'} to '
                        '${app.selectedVersion ?? '?'}',
                style:
                    const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
              ),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: LinearProgressIndicator(
                            value: fraction,
                            minHeight: 10,
                            backgroundColor: OtaTheme.surfaceHigh,
                            valueColor: const AlwaysStoppedAnimation<Color>(
                                OtaTheme.accent),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 42,
                        child: Text(
                          '${(fraction * 100).round()}%',
                          textAlign: TextAlign.right,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _statusText(app, phase, fraction, progress, totalBytes),
                    style: const TextStyle(
                        color: OtaTheme.textMuted, fontSize: 12),
                  ),
                ],
              ),
            ),
            if (phase == UpdatePhase.comparing ||
                (app.compareProgress != null && app.remoteDiff == null)) ...[
              const SectionHeader('Comparing'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          app.compareProgress == null
                              ? 'Asking the repeater about its running image on '
                                  'the channel you chose…'
                              : '${app.compareProgress!.queries} exchanges · '
                                  '${_fmtBytes(app.compareProgress!.bytesReused)} '
                                  'reused so far',
                          style: const TextStyle(
                              color: OtaTheme.textMuted,
                              fontSize: 12,
                              height: 1.4),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
            const SectionHeader('Steps'),
            ..._steps(app, phase, fraction),
            if (_stopped) ...[
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: const [
                      Text('Comparison stopped',
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w700)),
                      SizedBox(height: 8),
                      Text(
                        'Nothing was staged, and the radios were put back. '
                        'You can compare again from here.',
                        style: TextStyle(
                            color: OtaTheme.textMuted,
                            fontSize: 12,
                            height: 1.5),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            if (phase == UpdatePhase.upToDate) ...[
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: const [
                      Text('Already up to date',
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.w700)),
                      SizedBox(height: 8),
                      Text(
                        'This repeater already runs exactly this image. Nothing '
                        'was staged or changed.',
                        style: TextStyle(
                            color: OtaTheme.textMuted,
                            fontSize: 12,
                            height: 1.5),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            if (_paused) ...[
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: const [
                          Icon(Icons.pause_circle_outline,
                              color: OtaTheme.accent),
                          SizedBox(width: 10),
                          Text('Update paused',
                              style: TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.w700)),
                        ],
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'The repeater kept the part it already received, and '
                        'the firmware is still on this device. Nothing was '
                        'applied. Continue any time from the Connect screen. '
                        'Only the missing part will be sent.',
                        style: TextStyle(
                            color: OtaTheme.textMuted,
                            fontSize: 12,
                            height: 1.5),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            if (_error != null) ErrorBanner(_error!),
            if (phase == UpdatePhase.failed && method == OtaMethod.lora)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                child: OutlinedButton.icon(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(backIcon),
                  label: const Text('Back'),
                ),
              ),
            if (app.dfuNeedsButton && method == OtaMethod.dfu) ...[
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: const [
                          Icon(Icons.bluetooth_searching, color: OtaTheme.warn),
                          SizedBox(width: 10),
                          Text('DFU mode needed',
                              style: TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.w700)),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Hold BOOT, tap reset, then tap Retry. The app scans for '
                        'DfuTarg and transfers the image.',
                        style: TextStyle(
                            color: OtaTheme.textMuted,
                            fontSize: 12,
                            height: 1.5),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SectionHeader('Log'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Container(
                height: 180,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF0B0F18),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: OtaTheme.surfaceHigh),
                ),
                // One SelectableText joined with newlines: a SelectionArea over
                // per-line Text widgets copies the lines back to back with no
                // line feeds. The log is capped at 2000 lines, so a single
                // text is still cheap to lay out. The whole-number font size
                // keeps the text crisply rendered.
                child: Scrollbar(
                  controller: _logController,
                  child: SingleChildScrollView(
                    controller: _logController,
                    child: SelectableText(
                      app.log.join('\n'),
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                        color: Color(0xFF9FE8B5),
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: _buildFooter(context, app, phase),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _steps(AppState app, UpdatePhase phase, double fraction) {
    Widget row(String label, UpdatePhase doneAt,
            {UpdatePhase? activeAt, double? value}) =>
        _stepRow(
          label: label,
          state: _stepDone(doneAt, phase)
              ? _StepState.ok
              : (activeAt != null && phase == activeAt)
                  ? _StepState.active
                  : _StepState.pending,
          value: value,
        );
    if (app.otaMethod == OtaMethod.ble) {
      final compare = app.nodeInfo?.supportsOpsQuery == true;
      return [
        if (compare)
          row('Compare with repeater', UpdatePhase.comparing,
              activeAt: UpdatePhase.comparing),
        row('Start Bluetooth update', UpdatePhase.staging,
            activeAt: UpdatePhase.staging),
        row('Transfer over Bluetooth', UpdatePhase.readyToApply,
            activeAt: UpdatePhase.transferring,
            value: phase == UpdatePhase.transferring ? fraction : null),
        row('Verify the image', UpdatePhase.readyToApply),
        row('Commit update', UpdatePhase.done,
            activeAt: UpdatePhase.readyToApply),
      ];
    }
    if (app.otaMethod == OtaMethod.wifi) {
      if (app.wifiOpsSupported) {
        final compare = app.nodeInfo?.supportsOpsQuery == true;
        return [
          if (compare)
            row('Compare with repeater', UpdatePhase.comparing,
                activeAt: UpdatePhase.comparing),
          row('Open update connection', UpdatePhase.staging,
              activeAt: UpdatePhase.staging),
          row('Transfer over WiFi', UpdatePhase.readyToApply,
              activeAt: UpdatePhase.transferring,
              value: phase == UpdatePhase.transferring ? fraction : null),
          row('Verify the image', UpdatePhase.readyToApply),
          row('Commit update', UpdatePhase.done,
              activeAt: UpdatePhase.readyToApply),
        ];
      }
      return [
        row('Open update page', UpdatePhase.staging,
            activeAt: UpdatePhase.staging),
        row('Upload over WiFi', UpdatePhase.verifying,
            activeAt: UpdatePhase.transferring,
            value: phase == UpdatePhase.transferring ? fraction : null),
        row('Confirm the new firmware', UpdatePhase.done,
            activeAt: UpdatePhase.verifying),
      ];
    }
    if (app.otaMethod == OtaMethod.onlineFetch) {
      return [
        row('Prepare download', UpdatePhase.staging,
            activeAt: UpdatePhase.staging),
        row('Download on repeater', UpdatePhase.readyToApply,
            activeAt: UpdatePhase.transferring,
            value: phase == UpdatePhase.transferring ? fraction : null),
        row('Verify the image', UpdatePhase.readyToApply),
        row('Commit update', UpdatePhase.done,
            activeAt: UpdatePhase.readyToApply),
      ];
    }
    if (app.otaMethod == OtaMethod.dfu) {
      return [
        row('Enter DFU mode', UpdatePhase.staging,
            activeAt: UpdatePhase.staging),
        row('Transfer over Bluetooth', UpdatePhase.verifying,
            activeAt: UpdatePhase.transferring,
            value: phase == UpdatePhase.transferring ? fraction : null),
        row('Confirm the new firmware', UpdatePhase.done,
            activeAt: UpdatePhase.verifying),
      ];
    }
    return [
      row('Compare with repeater', UpdatePhase.comparing,
          activeAt: UpdatePhase.comparing),
      row('Stage image', UpdatePhase.staging, activeAt: UpdatePhase.staging),
      row('Transfer', UpdatePhase.readyToApply,
          activeAt: UpdatePhase.transferring,
          value: phase == UpdatePhase.transferring ? fraction : null),
      row('Verify the image', UpdatePhase.readyToApply),
      row('Commit update', UpdatePhase.done,
          activeAt: UpdatePhase.readyToApply),
    ];
  }

  String _statusText(AppState app, UpdatePhase phase, double fraction,
      TransferProgress? progress, int totalBytes) {
    if (phase == UpdatePhase.upToDate) {
      return 'Already up to date. Nothing was staged.';
    }
    if (phase == UpdatePhase.comparing) {
      return 'Comparing the running image with the repeater…';
    }
    if (app.otaMethod == OtaMethod.ble) {
      if (phase == UpdatePhase.readyToApply) {
        return app.linkDown
            ? 'Verified. Reconnect the companion to commit the update.'
            : 'Verified. Commit the update when ready.';
      }
      if (phase == UpdatePhase.transferring) {
        final total =
            totalBytes > 0 ? totalBytes : (app.selectedImage?.length ?? 0);
        return '${(fraction * 100).round()}% sent · '
            '${formatBytes((total * fraction).round())} of ${formatBytes(total)}';
      }
      if (app.bleOtaProblem != null) return app.bleOtaProblem!;
      return 'Getting ready…';
    }
    if (app.otaMethod == OtaMethod.wifi) {
      if (app.wifiPreflight) {
        return app.wifiProblem ?? 'Connect to the update page, then retry.';
      }
      if (app.wifiOpsSupported && phase == UpdatePhase.readyToApply) {
        return 'Verified. Commit the update when ready.';
      }
      if (phase == UpdatePhase.verifying) {
        return 'Waiting for the repeater to come back…';
      }
      if (phase == UpdatePhase.transferring) {
        final total =
            totalBytes > 0 ? totalBytes : (app.selectedImage?.length ?? 0);
        return '${(fraction * 100).round()}% uploaded · '
            '${formatBytes((total * fraction).round())} of ${formatBytes(total)}';
      }
      return 'Getting ready…';
    }
    if (app.otaMethod == OtaMethod.onlineFetch) {
      final net = app.onlineNetStatus;
      if (net != null) {
        return '${net.phase.name}: ${formatBytes(net.received)} of '
            '${formatBytes(net.size)}';
      }
      return 'Preparing the download on the repeater…';
    }
    if (app.otaMethod == OtaMethod.dfu) {
      if (app.dfuNeedsButton) {
        return app.dfuProblem ?? 'Put the repeater in DFU mode, then retry.';
      }
      if (app.dfuPreflight) {
        return app.dfuProblem ?? 'DFU is not ready, then retry.';
      }
      if (phase == UpdatePhase.verifying) {
        return 'Waiting for the repeater to come back…';
      }
      if (phase == UpdatePhase.transferring) {
        final size = app.selectedImage?.length ?? 0;
        return '${(fraction * 100).round()}% sent · '
            '${formatBytes((size * fraction).round())} of ${formatBytes(size)}';
      }
      return 'Getting ready…';
    }
    if (phase == UpdatePhase.readyToApply) {
      return 'Transfer complete. Commit the update when ready.';
    }
    if (phase == UpdatePhase.applying ||
        phase == UpdatePhase.verifying ||
        phase == UpdatePhase.done) {
      return 'Transfer complete.';
    }
    if (progress == null) return 'Getting ready…';
    final total = progress.literalBytesTotal ?? totalBytes;
    final sent = progress.uniqueLiteralBytesSent ?? progress.literalBytesSent;
    final shownSent = total > 0 && sent > total ? total : sent;
    final allSent =
        progress.opsSent != null && progress.opsSent! >= progress.opsTotal;
    final allApplied = progress.opsApplied != null &&
        progress.opsApplied! >= progress.opsTotal;
    if (allSent && !allApplied) {
      // Everything is on the radio already; a countdown here would contradict
      // the waiting state and is based on an older applied watermark anyway.
      return 'All sent · waiting for repeater to confirm · '
          '${progress.retries} re-sends';
    }
    final suffix = '${progress.retries} re-sends'
        '${_etaSuffix(progress)}';
    return '${formatBytes(shownSent)} / '
        '${formatBytes(total > 0 ? total : shownSent)} sent · $suffix';
  }

  Widget _buildFooter(BuildContext context, AppState app, UpdatePhase phase) {
    if (_paused) {
      return FilledButton.icon(
        onPressed: () => Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const ResumeScreen()),
          (route) => route.isFirst,
        ),
        icon: const Icon(playIcon),
        label: const Text('Continue update'),
      );
    }
    if (_stopped || app.compareError != null) {
      return FilledButton.icon(
        onPressed: _retry,
        icon: const Icon(playIcon),
        label: const Text('Compare again'),
      );
    }
    if (phase == UpdatePhase.failed && app.linkDown) {
      return FilledButton.icon(
        onPressed: _reconnecting || _retrying ? null : _reconnectAndRetry,
        icon: _reconnecting
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Color(0xFF1A1203),
                ),
              )
            : const Icon(reconnectIcon),
        label: Text(_reconnecting ? 'Reconnecting…' : 'Reconnect companion'),
      );
    }
    if (phase == UpdatePhase.failed) {
      return FilledButton.icon(
        onPressed: _retrying ? null : _retry,
        icon: const Icon(playIcon),
        label: Text(app.otaMethod == OtaMethod.lora ? 'Try again' : 'Retry'),
      );
    }
    if (phase == UpdatePhase.readyToApply && app.linkDown) {
      return FilledButton.icon(
        onPressed: _reconnecting ? null : _reconnectForCommit,
        icon: _reconnecting
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Color(0xFF1A1203),
                ),
              )
            : const Icon(reconnectIcon),
        label: Text(_reconnecting ? 'Reconnecting…' : 'Reconnect companion'),
      );
    }
    if (app.otaMethod != OtaMethod.lora && _error != null) {
      if (app.linkDown) {
        return FilledButton.icon(
          onPressed: _reconnecting || _retrying ? null : _reconnectAndRetry,
          icon: _reconnecting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Color(0xFF1A1203),
                  ),
                )
              : const Icon(reconnectIcon),
          label: Text(_reconnecting ? 'Reconnecting…' : 'Reconnect companion'),
        );
      }
      return FilledButton.icon(
        onPressed: _retrying ? null : _retry,
        icon: const Icon(playIcon),
        label: const Text('Retry'),
      );
    }
    switch (phase) {
      case UpdatePhase.comparing:
        return OutlinedButton.icon(
          onPressed: app.stopComparison,
          icon: const Icon(stopIcon),
          label: const Text('Stop'),
        );
      case UpdatePhase.upToDate:
        return FilledButton.icon(
          onPressed: () => Navigator.of(context).pop(),
          icon: const Icon(backIcon),
          label: const Text('Back'),
        );
      case UpdatePhase.transferring:
      case UpdatePhase.staging:
      case UpdatePhase.probing:
        return OutlinedButton.icon(
          onPressed: () => context.read<AppState>().requestCancel(),
          icon: const Icon(pauseIcon),
          label: const Text('Pause'),
        );
      case UpdatePhase.readyToApply:
        return FilledButton.icon(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const VerifyScreen()),
          ),
          icon: const Icon(playIcon),
          label: const Text('Commit update'),
        );
      case UpdatePhase.done:
        return FilledButton.icon(
          onPressed: () => Navigator.of(context).pushAndRemoveUntil(
            MaterialPageRoute(builder: (_) => const VerifyScreen()),
            (route) => route.isFirst,
          ),
          icon: const Icon(nextIcon),
          label: const Text('See verification'),
        );
      default:
        return const SizedBox.shrink();
    }
  }

  Widget _stepRow({
    required String label,
    required _StepState state,
    double? value,
  }) {
    final color = switch (state) {
      _StepState.pending => OtaTheme.textMuted,
      _StepState.active => OtaTheme.accent,
      _StepState.ok => OtaTheme.ok,
    };
    final indicator = switch (state) {
      _StepState.pending => const Icon(Icons.radio_button_unchecked, size: 18),
      _StepState.active => SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            value: value,
            strokeWidth: 2.5,
            color: OtaTheme.accent,
            backgroundColor: OtaTheme.surfaceHigh,
          ),
        ),
      _StepState.ok => const Icon(Icons.check_circle, size: 18),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
      child: Row(
        children: [
          SizedBox(width: 18, height: 18, child: indicator),
          const SizedBox(width: 10),
          Expanded(
            child: Text(label, style: TextStyle(color: color, fontSize: 13)),
          ),
        ],
      ),
    );
  }

  /// A step is done once the flow has moved past it. `failed` and `upToDate`
  /// sit after the normal steps in the enum but must not mark them all done.
  static bool _stepDone(UpdatePhase marker, UpdatePhase phase) {
    if (phase == UpdatePhase.upToDate) return marker == UpdatePhase.comparing;
    if (phase == UpdatePhase.failed || phase == UpdatePhase.idle) return false;
    return phase.index >= marker.index;
  }

  static String _fmtBytes(int value) => value >= 1024 * 1024
      ? '${(value / (1024 * 1024)).toStringAsFixed(2)} MB'
      : '${(value / 1024).toStringAsFixed(0)} KB';

  /// One short suffix on the same line as the sent and re-send counts.
  static String _etaSuffix(TransferProgress progress) {
    // On a resume the node's watermark includes work done before this run,
    // while elapsed starts at zero. Only ops applied since the resume may be
    // used to measure the rate, or the ETA assumes that prefix was instant.
    final applied = progress.opsThisRun ?? progress.opsApplied;
    if (applied == null || applied < 4 || progress.elapsed.inSeconds < 5) {
      return ' · Measuring time left…';
    }
    final rate = applied / progress.elapsed.inSeconds;
    final remainingOps = (progress.opsTotal - (progress.opsApplied ?? applied))
        .clamp(0, progress.opsTotal);
    final remaining = Duration(seconds: (remainingOps / rate).ceil());
    return ' · ${_etaText(remaining)} left';
  }

  static String _etaText(Duration d) {
    if (d.inMinutes < 2) return '${d.inSeconds}s';
    if (d.inHours < 1) return '${d.inMinutes} min';
    return '${d.inHours}h ${d.inMinutes.remainder(60)}m';
  }
}

enum _StepState { pending, active, ok }
