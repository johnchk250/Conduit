import 'dart:io';
import 'dart:ui';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'typography.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../platform/saf_access.dart';
import '../protocol/wire.dart';
import 'glass.dart';
import 'version_history_screen.dart';
import 'sync_preview_screen.dart';
import 'folder_setup/folder_setup_flow.dart';
import 'transfer_history_screen.dart';

/// Fast 180 ms fade push — avoids the heavy 300 ms slide of [MaterialPageRoute]
/// on top of backdrop-blur glass surfaces.
PageRoute<T> _fadeRoute<T>(WidgetBuilder builder) => PageRouteBuilder<T>(
      pageBuilder: (ctx, _, secondary) => builder(ctx),
      transitionDuration: const Duration(milliseconds: 180),
      reverseTransitionDuration: const Duration(milliseconds: 140),
      transitionsBuilder: (_, animation, secondary, child) => FadeTransition(
        opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut),
        child: child,
      ),
    );

class SyncDirectionDropdownField extends StatelessWidget {
  const SyncDirectionDropdownField({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final SyncDirection value;
  final ValueChanged<SyncDirection> onChanged;

  @override
  Widget build(BuildContext context) {
    return DropdownButtonFormField<SyncDirection>(
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: 'Direction',
        helperText: value.isMirror
            ? 'Mirror mode removes replica-only files and undoes replica changes.'
            : null,
      ),
      items: SyncDirection.values
          .map(
            (direction) => DropdownMenuItem(
              value: direction,
              child: Text(
                direction.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          )
          .toList(),
      selectedItemBuilder: (context) => SyncDirection.values
          .map(
            (direction) => Align(
              alignment: Alignment.centerLeft,
              child: Text(
                direction.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          )
          .toList(),
      onChanged: (direction) {
        if (direction != null) onChanged(direction);
      },
    );
  }
}

/// Folder pairs list + add/invite/accept flow + per-pair detail view.
///
/// NOTE: the folder-invite listener (that shows the accept/decline dialog when
/// the peer sends a folderInvite) has been moved UP to [DashboardScreen] (the
/// always-mounted root). It used to live here, but this widget is only in the
/// tree while the Folders tab is selected, so invites arriving on any other
/// tab were silently dropped (logged, never surfaced). The dialog widget
/// itself ([_InviteDialog]) is now in dashboard_screen.dart too, for the same
/// reason — keeping the listener and the dialog in the same file makes the
/// dependency obvious.
///
/// The three flows:
///   1. Initiator: tap "Add synced folder" → pick local folder + direction +
///      name → save locally → tap "Send to peer" → engine sends folderInvite.
///   2. Peer (incoming): DashboardScreen listens to AppState.pendingInvites
///      → shows accept dialog with a folder picker → saves the pair with the
///      SHARED pairId from the invite → engine sends folderAccept.
///   3. Either side: tap a pair's "Details" to see its status, last-synced
///      timestamp, and the current file list (like any standard sync app).
class FolderPairsScreen extends StatefulWidget {
  const FolderPairsScreen({super.key});

  @override
  State<FolderPairsScreen> createState() => _FolderPairsScreenState();
}

class _FolderPairsScreenState extends State<FolderPairsScreen> {
  @override
  Widget build(BuildContext ctx) {
    final state = ctx.watch<AppState>();
    final c = GlassColors.of(ctx);
    final pairs = state.config.folderPairs;
    // Shell matches _OverviewPage's pattern (GlassPageTitle inline, no own
    // AppBar) rather than _SettingsHubPage's older AppBar co    // THINKING.md, "Design-system choice" for why.
    return Scaffold(
      backgroundColor: Colors.transparent,
      floatingActionButton: _GlassFab(
        label: 'Add synced folder',
        icon: Icons.add_rounded,
        accentColor: c.violet,
        onTap: () => runFolderSetupFlow(
          ctx,
          onCustom: () => _showPairDialog(ctx, state, null),
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
      body: SafeArea(
        child: ListView(
          // Same content padding recipe as _OverviewPage — see that file's
          // comment for the reference source (`.content{padding:26px 20px
          // 100px}`, extra bottom room for the floating GlassNavBar).
          padding: const EdgeInsets.fromLTRB(20, 22, 20, 100),
          children: [
            const GlassPageTitle('Folders'),
            GlassListTile(
              leadingIcon:
                  state.isPaused ? Icons.pause_circle_outline : Icons.sync,
              accentColor: state.isPaused ? c.amber : c.mint,
              title: 'Sync enabled',
              subtitle: state.isPaused
                  ? 'Sync is paused. Tap to resume.'
                  : 'Sync is running. Tap to pause.',
              trailing: Switch(
                value: !state.isPaused,
                onChanged: (v) {
                  if (state.isPaused) {
                    state.resumeSync();
                  } else {
                    state.pauseSync();
                  }
                },
                activeThumbColor: c.mint,
              ),
              onTap: () {
                if (state.isPaused) {
                  state.resumeSync();
                } else {
                  state.pauseSync();
                }
              },
            ),
            const SizedBox(height: 20),
            if (pairs.isEmpty)
              _emptyState(ctx, c)
            else ...[
              const GlassSectionLabel('Folder pairs'),
              for (final p in pairs)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _FolderPairCard(
                    pair: p,
                    state: state,
                    onDetails: () => Navigator.of(ctx).push(
                      _fadeRoute((_) => _PairDetailScreen(pair: p)),
                    ),
                    onSyncNow: () => _syncNow(ctx, state, p),
                    onEdit: () => _showPairDialog(ctx, state, p),
                    onRemove: () => _confirmRemove(ctx, state, p.id),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _emptyState(BuildContext ctx, GlassColors c) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 30),
      child: GlassPanel(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_copy_outlined, size: 56, color: c.textTertiary),
            const SizedBox(height: 16),
            Text(
              'No folders yet',
              style: AppTypography.manrope(
                textStyle: TextStyle(
                  color: c.textPrimary,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Tap "Add synced folder", pick a folder on this device, then '
              'send it to a paired device. The other device picks where the '
              'files should go, and syncing starts.',
              textAlign: TextAlign.center,
              style: AppTypography.inter(
                textStyle: TextStyle(color: c.textSecondary, fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _syncNow(
      BuildContext ctx, AppState state, FolderPair pair) async {
    ScaffoldMessenger.of(ctx).showSnackBar(
      SnackBar(
          content: Text('Syncing "${pair.name}"…'),
          duration: const Duration(seconds: 1)),
    );
    await state.syncFolderNow(pair);
  }

  Future<void> _confirmRemove(
      BuildContext ctx, AppState state, String id) async {
    final ok = await showDialog<bool>(
      context: ctx,
      builder: (dctx) => AlertDialog(
        title: const Text('Remove folder pair?'),
        content: const Text(
            'This stops syncing the folder. Your files stay on both devices.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx, false),
              child: const Text('Cancel')),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(dctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await state.removeFolderPair(id);
    }
  }

  Future<void> _showPairDialog(
    BuildContext ctx,
    AppState state,
    FolderPair? existing,
  ) async {
    final isAndroid = state.identity.platform == 'android';
    final availablePeers = state.pairedPeers;
    String? peerId = existing?.peerDeviceId;
    final nameCtl = TextEditingController(text: existing?.name ?? '');
    final pathCtl = TextEditingController(text: existing?.localPath ?? '');
    var direction = existing?.direction ?? SyncDirection.twoWay;

    try {
      await showDialog<void>(
        context: ctx,
        builder: (dctx) => StatefulBuilder(
          builder: (sctx, setState) => AlertDialog(
            title: Text(
                existing == null ? 'Add synced folder' : 'Edit folder pair'),
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: nameCtl,
                    decoration: const InputDecoration(
                        labelText: 'Name', hintText: 'e.g. Work Documents'),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: pathCtl,
                          readOnly: true,
                          decoration: InputDecoration(
                            labelText: isAndroid
                                ? 'Folder (SAF tree URI)'
                                : 'Folder path',
                            hintText:
                                isAndroid ? 'Tap browse to pick' : 'D:\\Sync',
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: () async {
                          String? path;
                          if (isAndroid) {
                            path = await SafFileSystemAccess.pickTree();
                          } else {
                            path = await FilePicker.platform.getDirectoryPath();
                          }
                          if (path != null) {
                            pathCtl.text = path;
                            if (nameCtl.text.isEmpty) {
                              nameCtl.text =
                                  path.split(Platform.pathSeparator).last;
                            }
                            setState(() {});
                          }
                        },
                        icon: const Icon(Icons.folder_open),
                        label: const Text('Browse'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SyncDirectionDropdownField(
                    value: direction,
                    onChanged: (value) => setState(() => direction = value),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue:
                        availablePeers.any((peer) => peer.deviceId == peerId)
                            ? peerId
                            : null,
                    decoration: const InputDecoration(
                      labelText: 'Destination device',
                      helperText:
                          'Choose the device explicitly for this folder.',
                    ),
                    items: availablePeers
                        .map(
                          (peer) => DropdownMenuItem(
                            value: peer.deviceId,
                            child: Text(peer.name),
                          ),
                        )
                        .toList(),
                    onChanged: (value) => setState(() => peerId = value),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(sctx),
                  child: const Text('Cancel')),
              if (existing != null)
                FilledButton(
                  onPressed: () async {
                    final name = nameCtl.text.trim();
                    final path = pathCtl.text.trim();
                    if (name.isEmpty || path.isEmpty || peerId == null) {
                      ScaffoldMessenger.of(ctx).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Please provide a name, folder, and destination.',
                          ),
                        ),
                      );
                      return;
                    }
                    await state.updateFolderPair(
                      existing.id,
                      FolderPairDraft(
                        name: name,
                        localPath: path,
                        direction: direction,
                        peerDeviceId: peerId!,
                        ignoreGlobs: existing.ignoreGlobs,
                        ignoreExtensions: existing.ignoreExtensions,
                        maxFileSizeBytes: existing.maxFileSizeBytes,
                      ),
                    );
                    if (sctx.mounted) Navigator.pop(sctx);
                  },
                  child: const Text('Save'),
                )
              else
                FilledButton.icon(
                  onPressed: availablePeers.isNotEmpty
                      ? () async {
                          final name = nameCtl.text.trim();
                          final path = pathCtl.text.trim();
                          if (name.isEmpty || path.isEmpty || peerId == null) {
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Please provide a name, folder, and destination.',
                                ),
                              ),
                            );
                            return;
                          }
                          final pair = await state.createFolderPair(
                            FolderPairDraft(
                              name: name,
                              localPath: path,
                              direction: direction,
                              peerDeviceId: peerId!,
                            ),
                          );
                          // Send the invite so the peer can pick its own folder.
                          state.invitePeerToFolder(pair.id);
                          if (sctx.mounted) {
                            Navigator.pop(sctx);
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              const SnackBar(
                                  content: Text(
                                      'Invite sent. Waiting for the other device.')),
                            );
                          }
                        }
                      : null,
                  icon: const Icon(Icons.send),
                  label: const Text('Send to peer'),
                ),
            ],
          ),
        ),
      );
    } finally {
      nameCtl.dispose();
      pathCtl.dispose();
    }
  }
}

/// A glassmorphic floating-action-button pill that matches the design system.
/// Uses [BackdropFilter] for the frosted-glass blur, a violet gradient fill,
/// and the same border/radius language as [GlassPanel].
class _GlassFab extends StatefulWidget {
  const _GlassFab({
    required this.label,
    required this.icon,
    required this.accentColor,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final Color accentColor;
  final VoidCallback onTap;

  @override
  State<_GlassFab> createState() => _GlassFabState();
}

class _GlassFabState extends State<_GlassFab>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 90));
    _scale = Tween<double>(begin: 1.0, end: 0.95)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeOut));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = widget.accentColor;
    final platform = Theme.of(context).platform;
    final isMobile =
        platform == TargetPlatform.android || platform == TargetPlatform.iOS;

    final container = Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(50),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            accent.withValues(alpha: isMobile ? 0.85 : 0.22),
            accent.withValues(alpha: isMobile ? 0.70 : 0.08),
          ],
        ),
        border: Border.all(
          color: accent.withValues(alpha: isMobile ? 0.95 : 0.38),
          width: 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: accent.withValues(alpha: isMobile ? 0.35 : 0.25),
            blurRadius: 20,
            spreadRadius: 2,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(widget.icon, color: Colors.white, size: 20),
          const SizedBox(width: 10),
          Text(
            widget.label,
            style: AppTypography.manrope(
              textStyle: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
              ),
            ),
          ),
        ],
      ),
    );

    Widget buttonBody = container;
    if (!isMobile) {
      buttonBody = ClipRRect(
        borderRadius: BorderRadius.circular(50),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: container,
        ),
      );
    }

    return Semantics(
      button: true,
      label: widget.label,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _ctrl.forward();
              Future.delayed(const Duration(milliseconds: 80), () {
                if (mounted) _ctrl.reverse();
              });
              widget.onTap();
              return null;
            },
          ),
        },
        child: GestureDetector(
          onTapDown: (_) => _ctrl.forward(),
          onTapUp: (_) {
            _ctrl.reverse();
            widget.onTap();
          },
          onTapCancel: () => _ctrl.reverse(),
          child: ScaleTransition(
            scale: _scale,
            child: buttonBody,
          ),
        ),
      ),
    );
  }
}

/// One folder pair's row on the Folders tab: a [GlassListTile] header (tap
/// to expand/collapse) plus, when expanded, a second [GlassPanel] directly
/// beneath it holding progress/last-synced info and the Details/Sync-now/
/// Edit/Remove actions. See THINKING.md ("Folder pairs: the one real
/// judgment call this pass") for why this shape was chosen over collapsing
/// straight into [_PairDetailScreen] on tap.
class _FolderPairCard extends StatefulWidget {
  const _FolderPairCard({
    required this.pair,
    required this.state,
    required this.onDetails,
    required this.onSyncNow,
    required this.onEdit,
    required this.onRemove,
  });

  final FolderPair pair;
  final AppState state;
  final VoidCallback onDetails;
  final VoidCallback onSyncNow;
  final VoidCallback onEdit;
  final VoidCallback onRemove;

  @override
  State<_FolderPairCard> createState() => _FolderPairCardState();
}

class _FolderPairCardState extends State<_FolderPairCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final c = GlassColors.of(context);
    final p = widget.pair;
    final st = widget.state.stateFor(p.id);
    final status = st?.status ?? 'Idle';
    final deletionHoldPaths = widget.state.localDeletionHoldPathsFor(p.id);
    final deletionHoldCount = deletionHoldPaths.length;
    final incomingHoldPaths = widget.state.incomingDeletionHoldPathsFor(p.id);
    final incomingHoldCount = incomingHoldPaths.length;
    final pendingPaths = widget.state.pendingDeletionApprovalPathsFor(p.id);
    final pendingCount = pendingPaths.length;

    // Same status -> dot-color/live mapping _OverviewPage uses for its own
    // folder-pair rows — kept identical rather than reinventing a second
    // status vocabulary for this screen (see THINKING.md).
    final Color dotColor;
    final bool live;
    if (status == 'Error') {
      dotColor = c.danger;
      live = false;
    } else if (status == 'Paused' || status.startsWith('Safety hold:')) {
      dotColor = c.amber;
      live = false;
    } else if (status.startsWith('Idle') || status == 'Peer offline') {
      dotColor = c.textTertiary;
      live = false;
    } else {
      dotColor = c.mint;
      live = true;
    }

    final pendingInvite =
        p.peerDeviceId != null && (st?.status?.contains('Waiting') ?? false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GlassListTile(
          leadingIcon: Icons.folder,
          accentColor: c.violet,
          title: p.name,
          subtitle: '${p.direction.label} · $status',
          subtitleDotColor: dotColor,
          subtitleLive: live,
          trailing: AnimatedRotation(
            turns: _expanded ? 0.5 : 0,
            duration: const Duration(milliseconds: 180),
            child: Icon(Icons.expand_more, color: c.textTertiary),
          ),
          onTap: () => setState(() => _expanded = !_expanded),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: GlassPanel(
              // blur:false — same perf rule as GlassListTile: this panel
              // multiplies per expanded pair, so it skips the real
              // BackdropFilter (see glass.dart's `blur` param doc).
              blur: false,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    p.localPath,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.jetBrainsMono(
                      textStyle: TextStyle(
                        color: c.textSecondary,
                        fontSize: 11,
                      ),
                    ),
                  ),
                  if (st != null) ...[
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: LinearProgressIndicator(
                              value: st.progress,
                              minHeight: 4,
                              color: c.violet,
                              backgroundColor: c.violet.withValues(alpha: 0.15),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Text(
                          status,
                          style: AppTypography.inter(
                            textStyle: TextStyle(
                              color: c.textSecondary,
                              fontSize: 11.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (st.lastSyncedAt != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Last synced: ${_fmtDateTime(st.lastSyncedAt!)}',
                        style: AppTypography.inter(
                          textStyle: TextStyle(
                            color: c.textTertiary,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                  ],
                  if (pendingInvite) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Icon(Icons.hourglass_top, size: 15, color: c.amber),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Invite sent — waiting for the other device to '
                            'accept.',
                            style: AppTypography.inter(
                              textStyle: TextStyle(
                                color: c.textSecondary,
                                fontSize: 11.5,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (deletionHoldCount > 0) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: c.amber.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: c.amber.withValues(alpha: 0.24),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(Icons.health_and_safety_outlined,
                                  size: 17, color: c.amber),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Safety hold: $deletionHoldCount local '
                                  'deletion(s) were not propagated.',
                                  style: AppTypography.inter(
                                    textStyle: TextStyle(
                                      color: c.textSecondary,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (p.direction.sendsChanges) ...[
                            const SizedBox(height: 10),
                            SizedBox(
                              width: double.infinity,
                              child: GlassButton(
                                icon: Icons.delete_forever_outlined,
                                label: 'Propagate deletions',
                                accentColor: c.danger,
                                style: GlassButtonStyle.outline,
                                compact: true,
                                onTap: () => _confirmPropagateDeletions(
                                  context,
                                  deletionHoldPaths,
                                ),
                              ),
                            ),
                          ] else ...[
                            const SizedBox(height: 6),
                            Text(
                              'This direction does not send local deletions '
                              'to the peer.',
                              style: AppTypography.inter(
                                textStyle: TextStyle(
                                  color: c.textTertiary,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                  if (incomingHoldCount > 0) ...[
                    SizedBox(height: deletionHoldCount > 0 ? 10 : 12),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: c.amber.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: c.amber.withValues(alpha: 0.24),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(Icons.health_and_safety_outlined,
                                  size: 17, color: c.amber),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Safety hold: $incomingHoldCount incoming '
                                  'deletion(s) were blocked. Your copies were '
                                  'kept.',
                                  style: AppTypography.inter(
                                    textStyle: TextStyle(
                                      color: c.textSecondary,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            width: double.infinity,
                            child: GlassButton(
                              icon: Icons.delete_forever_outlined,
                              label: 'Accept deletions',
                              accentColor: c.danger,
                              style: GlassButtonStyle.outline,
                              compact: true,
                              onTap: () => _confirmAcceptIncomingDeletions(
                                context,
                                incomingHoldPaths,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (pendingCount > 0) ...[
                    SizedBox(
                        height: (deletionHoldCount > 0 || incomingHoldCount > 0)
                            ? 10
                            : 12),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: c.amber.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: c.amber.withValues(alpha: 0.24),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(Icons.health_and_safety_outlined,
                                  size: 17, color: c.amber),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Safety hold: $pendingCount earlier '
                                  'deletion(s) not yet confirmed for sync.',
                                  style: AppTypography.inter(
                                    textStyle: TextStyle(
                                      color: c.textSecondary,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            width: double.infinity,
                            child: GlassButton(
                              icon: Icons.verified_outlined,
                              label: 'Confirm deletions',
                              accentColor: c.amber,
                              style: GlassButtonStyle.outline,
                              compact: true,
                              onTap: () => _confirmPastDeletions(
                                context,
                                pendingPaths,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: GlassButton(
                          icon: Icons.list_alt,
                          label: 'Details',
                          accentColor: c.violet,
                          compact: true,
                          onTap: widget.onDetails,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: GlassButton(
                          icon: Icons.sync,
                          label: 'Sync now',
                          accentColor: c.teal,
                          compact: true,
                          onTap: widget.onSyncNow,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: GlassButton(
                          icon: Icons.edit_outlined,
                          label: 'Edit',
                          accentColor: c.textSecondary,
                          style: GlassButtonStyle.outline,
                          compact: true,
                          onTap: widget.onEdit,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: GlassButton(
                          icon: Icons.delete_outline,
                          label: 'Remove',
                          accentColor: c.danger,
                          style: GlassButtonStyle.outline,
                          compact: true,
                          onTap: widget.onRemove,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _confirmPropagateDeletions(
    BuildContext context,
    List<String> heldPaths,
  ) async {
    final deletionCount = heldPaths.length;
    final previewPaths = heldPaths.take(6).map((path) => '• $path').join('\n');
    final remaining = deletionCount - (deletionCount < 6 ? deletionCount : 6);
    final preview =
        remaining > 0 ? '$previewPaths\n• …and $remaining more' : previewPaths;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: Text('Propagate $deletionCount deletions?'),
        content: Text(
          'Conduit blocked these deletions because many files disappeared at '
          'once. Continue only if you intentionally deleted them. The matching '
          'files on the peer device will be deleted during sync.\n\n$preview',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx, false),
            child: const Text('Keep blocked'),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(dctx, true),
            child: const Text('Propagate deletions'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted) return;

    try {
      final count = await widget.state.propagateHeldDeletions(widget.pair);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            count == 0
                ? 'No held deletions were still missing.'
                : 'Approved $count deletion(s) for sync.',
          ),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not approve deletions: $e')),
      );
    }
  }

  Future<void> _confirmAcceptIncomingDeletions(
    BuildContext context,
    List<String> heldPaths,
  ) async {
    final deletionCount = heldPaths.length;
    final previewPaths = heldPaths.take(6).map((path) => '• $path').join('\n');
    final remaining = deletionCount - (deletionCount < 6 ? deletionCount : 6);
    final preview =
        remaining > 0 ? '$previewPaths\n• …and $remaining more' : previewPaths;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: Text('Accept $deletionCount deletions?'),
        content: Text(
          'The other device deleted these files, but Conduit blocked the bulk '
          'deletion because it looked accidental. Your copies are untouched. '
          'Accepting moves them to the recovery vault and deletes them here. '
          'Files you edited since will be kept.\n\n$preview',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx, false),
            child: const Text('Keep my copies'),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(dctx, true),
            child: const Text('Accept deletions'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted) return;

    try {
      final count = await widget.state.acceptIncomingDeletions(widget.pair);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            count == 0
                ? 'Nothing was left to accept.'
                : 'Accepted $count deletion(s).',
          ),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not accept deletions: $e')),
      );
    }
  }

  Future<void> _confirmPastDeletions(
    BuildContext context,
    List<String> heldPaths,
  ) async {
    final deletionCount = heldPaths.length;
    final previewPaths = heldPaths.take(6).map((path) => '• $path').join('\n');
    final remaining = deletionCount - (deletionCount < 6 ? deletionCount : 6);
    final preview =
        remaining > 0 ? '$previewPaths\n• …and $remaining more' : previewPaths;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: Text('Confirm $deletionCount deletions?'),
        content: Text(
          'These files were already deleted here. Confirming marks them as '
          'intentional so the other device will apply them even in a large '
          'batch. A recovery copy is kept in the version history.\n\n$preview',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx, false),
            child: const Text('Keep pending'),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(dctx, true),
            child: const Text('Confirm deletions'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted) return;

    try {
      final count = await widget.state.confirmPastDeletions(widget.pair);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            count == 0
                ? 'Nothing was left to confirm.'
                : 'Confirmed $count deletion(s) for sync.',
          ),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not confirm deletions: $e')),
      );
    }
  }
}

String _fmtDateTime(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

/// Per-folder detail screen: status, last-synced timestamp, direction, and
/// the current file list under the pair's local root.
class _PairDetailScreen extends StatefulWidget {
  const _PairDetailScreen({required this.pair});
  final FolderPair pair;

  @override
  State<_PairDetailScreen> createState() => _PairDetailScreenState();
}

class _PairDetailScreenState extends State<_PairDetailScreen> {
  List<String>? _files;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadFiles();
  }

  Future<void> _loadFiles() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final state = context.read<AppState>();
      final files = await state.fs.listFiles(widget.pair.localPath);
      files.sort();
      if (!mounted) return;
      setState(() {
        _files = files;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext ctx) {
    final state = context.watch<AppState>();
    final st = state.stateFor(widget.pair.id);
    // Re-derive from live config (not the immutable widget.pair) so the
    // ignore-rules summary below reflects a save immediately, instead of
    // only after this screen is reopened. Falls back to widget.pair if the
    // pair was removed while this screen is open.
    final currentPair = state.config.folderPairs
            .cast<FolderPair?>()
            .firstWhere((p) => p?.id == widget.pair.id, orElse: () => null) ??
        widget.pair;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.pair.name),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _loadFiles,
            tooltip: 'Refresh file list',
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  _kv('Direction', currentPair.direction.label),
                  _kv('Local folder',
                      _friendlyLocalPath(currentPair.localPath)),
                  _kv('Status', st?.status ?? 'Idle'),
                  _kv(
                    'Last synced',
                    st?.lastSyncedAt != null
                        ? _fmtDateTime(st!.lastSyncedAt!)
                        : 'Never',
                  ),
                  if (currentPair.peerDeviceId != null)
                    _kv('Paired with', currentPair.peerDeviceId!),
                  if (currentPair.ignoreGlobs.isNotEmpty ||
                      currentPair.ignoreExtensions.isNotEmpty ||
                      currentPair.maxFileSizeBytes != null)
                    _kv('Ignore rules', _ignoreRulesSummary(currentPair)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              final oneColumn = constraints.maxWidth < 330 ||
                  MediaQuery.textScalerOf(context).scale(1) > 1.3;
              final width = oneColumn
                  ? constraints.maxWidth
                  : (constraints.maxWidth - 12) / 2;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  _detailAction(
                    width: width,
                    onPressed: () => Navigator.push(
                      ctx,
                      _fadeRoute((_) => SyncPreviewScreen(pair: currentPair)),
                    ),
                    icon: Icons.preview_outlined,
                    label: 'Preview',
                  ),
                  _detailAction(
                    width: width,
                    onPressed: () =>
                        _showIgnoreRulesDialog(ctx, state, currentPair),
                    icon: Icons.rule_folder_outlined,
                    label: 'Ignore rules',
                  ),
                  _detailAction(
                    width: width,
                    onPressed: () => Navigator.push(
                      ctx,
                      _fadeRoute(
                          (_) => VersionHistoryScreen(pair: currentPair)),
                    ),
                    icon: Icons.history,
                    label: 'Version history',
                  ),
                  _detailAction(
                    width: width,
                    onPressed: () => Navigator.push(
                      ctx,
                      _fadeRoute(
                        (_) => TransferHistoryScreen(pairId: currentPair.id),
                      ),
                    ),
                    icon: Icons.receipt_long_outlined,
                    label: 'Transfer history',
                  ),
                ],
              );
            },
          ),
          const SizedBox(height: 24),
          Row(
            children: [
              Text('Files (${_files?.length ?? 0})',
                  style: Theme.of(ctx).textTheme.titleMedium),
              const Spacer(),
              if (_loading)
                const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ),
          const SizedBox(height: 8),
          if (_error != null)
            Card(
              color: Theme.of(ctx).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(_error!,
                    style:
                        const TextStyle(fontFamily: 'monospace', fontSize: 12)),
              ),
            )
          else if (_files == null || _files!.isEmpty)
            const Card(
              child: ListTile(
                leading: Icon(Icons.folder_off_outlined),
                title: Text('No files'),
                subtitle: Text('The folder is empty or could not be read.'),
              ),
            )
          else
            Card(
              child: SizedBox(
                height: 420,
                child: ListView.separated(
                  itemCount: _files!.length,
                  separatorBuilder: (_, __) =>
                      const Divider(height: 1, indent: 56),
                  itemBuilder: (_, i) {
                    final rel = _files![i];
                    return ListTile(
                      dense: true,
                      leading: const Icon(Icons.insert_drive_file_outlined,
                          size: 20),
                      title: Text(rel,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13)),
                    );
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _kv(String k, String v) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final value = SelectableText(v);
          if (constraints.maxWidth < 360) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(k, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 3),
                value,
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 112,
                child: Text(k,
                    style: const TextStyle(fontWeight: FontWeight.w600)),
              ),
              Expanded(child: value),
            ],
          );
        },
      ),
    );
  }

  Widget _detailAction({
    required double width,
    required VoidCallback onPressed,
    required IconData icon,
    required String label,
  }) {
    return SizedBox(
      width: width,
      height: 52,
      child: OutlinedButton.icon(
        onPressed: onPressed,
        icon: Icon(icon),
        label: Text(label, textAlign: TextAlign.center),
      ),
    );
  }

  String _friendlyLocalPath(String path) {
    if (!path.startsWith('content://')) return path;
    final decoded = Uri.decodeComponent(path);
    final treeIndex = decoded.indexOf('/tree/');
    if (treeIndex < 0) return 'Android folder';
    final documentId = decoded.substring(treeIndex + 6);
    if (documentId == 'primary:') return 'Internal storage';
    if (documentId.startsWith('primary:')) {
      return 'Internal storage / ${documentId.substring(8)}';
    }
    return documentId.replaceAll(':', ' / ');
  }

  String _ignoreRulesSummary(FolderPair pair) {
    final parts = <String>[];
    if (pair.ignoreGlobs.isNotEmpty) {
      parts.add('${pair.ignoreGlobs.length} pattern'
          '${pair.ignoreGlobs.length == 1 ? '' : 's'}');
    }
    if (pair.ignoreExtensions.isNotEmpty) {
      parts.add('${pair.ignoreExtensions.length} extension'
          '${pair.ignoreExtensions.length == 1 ? '' : 's'}');
    }
    if (pair.maxFileSizeBytes != null) {
      parts.add('max ${_fmtBytes(pair.maxFileSizeBytes!)}');
    }
    return parts.join(', ');
  }

  String _fmtBytes(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  /// Roadmap Phase 6.2 — ignore rules editor. Purely local per pair (see
  /// wire.dart doc comment on why this isn't peer-negotiated). Saving calls
  /// [AppState.updateIgnoreRules], which restarts this pair's watcher so
  /// the new rules take effect immediately rather than after an app
  /// restart.
  Future<void> _showIgnoreRulesDialog(
    BuildContext ctx,
    AppState state,
    FolderPair pair,
  ) async {
    final globsCtl = TextEditingController(text: pair.ignoreGlobs.join('\n'));
    final extCtl =
        TextEditingController(text: pair.ignoreExtensions.join('\n'));
    final sizeCtl = TextEditingController(
      text: pair.maxFileSizeBytes != null
          ? (pair.maxFileSizeBytes! / (1024 * 1024)).toStringAsFixed(0)
          : '',
    );

    try {
      await showDialog<void>(
        context: ctx,
        builder: (dctx) => AlertDialog(
          title: const Text('Ignore rules'),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Matching files are never synced. Files already synced when '
                  'a rule is added keep their last-synced copy on both '
                  'devices — they are frozen in place, not deleted.',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: globsCtl,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: 'Glob patterns (one per line)',
                    hintText: 'node_modules/**\n*.tmp',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: extCtl,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Extensions (one per line)',
                    hintText: '.tmp\n.log',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: sizeCtl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Max file size in MB (blank = no limit)',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                final globs = globsCtl.text
                    .split('\n')
                    .map((s) => s.trim())
                    .where((s) => s.isNotEmpty)
                    .toList();
                final exts = extCtl.text
                    .split('\n')
                    .map((s) => s.trim())
                    .where((s) => s.isNotEmpty)
                    .toList();
                final sizeText = sizeCtl.text.trim();
                int? maxBytes;
                if (sizeText.isNotEmpty) {
                  final mb = double.tryParse(sizeText);
                  if (mb == null || mb <= 0) {
                    ScaffoldMessenger.of(ctx).showSnackBar(
                      const SnackBar(
                          content: Text('Max file size must be a positive '
                              'number, or left blank.')),
                    );
                    return;
                  }
                  maxBytes = (mb * 1024 * 1024).round();
                }
                await state.updateIgnoreRules(
                  pair.id,
                  ignoreGlobs: globs,
                  ignoreExtensions: exts,
                  maxFileSizeBytes: maxBytes,
                );
                if (dctx.mounted) Navigator.pop(dctx);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      );
    } finally {
      globsCtl.dispose();
      extCtl.dispose();
      sizeCtl.dispose();
    }
  }
}
