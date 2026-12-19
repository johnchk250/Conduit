import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../core/config_store.dart';
import '../core/relative_path.dart';
import '../diag.dart';
import '../net/peer_registry.dart';
import '../net/peer_session.dart';
import '../net/transport.dart';
import '../protocol/wire.dart';
import '../storage/index_db.dart';
import 'block_transfer.dart';
import 'delete_safety.dart';
import 'file_utils.dart';
import 'file_send.dart';
import 'ignore_rules.dart';
import 'index_diff.dart';
import 'manifest.dart';
import 'scanner.dart';
import 'sync_preview.dart';
import 'vault_log.dart';
import 'watcher.dart';
import 'work_scheduler.dart';
import '../transfers/transfer_receipt.dart';

/// Conservative folder-sync transfer pipeline. This changes only block request
/// scheduling; reconciliation, index state, and conflict resolution stay as-is.
const int _syncPipelineDepth = 8;

class _IndexSendResult {
  const _IndexSendResult(this.sent, this.maxSequence);
  final int sent;
  final int maxSequence;
}

/// A folder-pair invite received from a peer, surfaced to the UI for the user
/// to accept (by picking a local folder) or decline.
class FolderPairInvite {
  final String pairId;
  final String name;
  final SyncDirection direction;
  final String peerDeviceId;
  final String peerName;

  FolderPairInvite({
    required this.pairId,
    required this.name,
    required this.direction,
    required this.peerDeviceId,
    required this.peerName,
  });
}

/// One unit of work the engine reports back to the UI.
class SyncEvent {
  final DateTime time;
  final String pairId;
  final String message;
  final SyncEventLevel level;

  SyncEvent(this.time, this.pairId, this.message, this.level);

  @override
  String toString() =>
      '[${time.toIso8601String()}] ${level.name.toUpperCase()} $pairId: $message';
}

enum SyncEventLevel { info, warn, error }

class VaultRetentionResult {
  const VaultRetentionResult({
    required this.expired,
    required this.deleted,
    required this.missing,
    required this.failed,
  });

  final int expired;
  final int deleted;
  final int missing;
  final int failed;
}

class VaultDeletionResult {
  const VaultDeletionResult({
    required this.requested,
    required this.deleted,
    required this.missing,
    required this.failed,
    required this.reclaimedBytes,
  });

  final int requested;
  final int deleted;
  final int missing;
  final int failed;
  final int reclaimedBytes;
}

/// Outcome of the receive-time delete-vs-edit decision (Bug #6). See
/// [SyncEngine._applyRemoteTombstone] for the rule. The caller
/// ([SyncEngine._handleIndexFrame]) uses this to decide whether to store the
/// inbound tombstone (deleteWins / nothingToDecide) or discard it (editWins).
enum DeleteDecision {
  /// The delete's version dominates-or-equals our live version → bytes removed
  /// from disk; store the tombstone (deleted=1).
  deleteWins,

  /// Our concurrent local edit wins → bytes KEPT; do NOT store deleted=1 (a
  /// later sweep would then delete our edit). The peer's counter was merged
  /// into our live row so future dominance comparisons are accurate.
  editWins,

  /// No live prior row on disk (we never had the file) → nothing to delete;
  /// store the tombstone as-is.
  nothingToDecide,
}

/// Reason code for requesting a folder pair reconciliation (SAFE_DURABLE_IMPROVEMENT_PLAN §A1).
enum ReconcileReason {
  initialSeed,
  localChange,
  peerIndexChanged,
  peerConnected,
  replacementSession,
  manual,
  periodicSafetyNet,
}

/// Per-pair sync state surfaced to the UI.
class PairSyncState {
  final String pairId;
  bool scanning;
  bool transferring;
  double? progress; // 0..1 for current op
  String? status;
  DateTime? lastSyncedAt;

  PairSyncState({
    required this.pairId,
    this.scanning = false,
    this.transferring = false,
    this.progress,
    this.status,
    this.lastSyncedAt,
  });
}

/// The sync engine coordinates, per folder pair:
///   - watching the local folder for changes
///   - exchanging index snapshots with connected peers
///   - computing the needs-queue and applying version-vector ordering
///   - executing block-level fetch/push/delete transfers
class SyncEngine {
  SyncEngine({
    required this.fs,
    required this.config,
    required this.stateDir,
    required this.registry,
    required this.deviceId,
    this.onFolderInvite,
    this.onTransferState,
    this.onClipboardPush,
    this.onClipboardRequest,
    this.onRunCommand,
    this.onDeviceStatus,
    this.onPhoneAction,
    this.onPhoneActionResult,
    this.onLanProbe,
    this.onLanCandidates,
    this.batchListWithStat,
    this.hashFileOverride,
    this.hashFileWithBlocksOverride,
  });

  final FileSystemAccess fs;
  final ConfigStore config;

  /// App-private directory for sync metadata (Index DBs). NEVER inside the
  /// synced folder — on Android that's a SAF `content://` URI that dart:io
  /// can't touch.
  final Directory stateDir;

  /// Shared with AppState. THE single source of truth for "which session is
  /// live for peer X". Step 4: this replaces the old mutable
  /// `_connectedSessionForPeer` field, which was a second bookkeeping source
  /// that disagreed with AppState's and got overwritten by churn reconnects.
  final PeerConnectionRegistry registry;

  /// THIS device's fingerprint (e.g. "7534-8B2A"). Used to bump the correct
  /// per-device counter in [VersionVector]s written by the scanner and Index DB.
  final String deviceId;

  /// Callback to the UI layer when a folder-pair invite arrives from a peer.
  /// The UI shows an accept/decline dialog; on accept it calls
  /// [acceptFolderInvite] with the user-picked local path.
  final void Function(FolderPairInvite invite)? onFolderInvite;

  /// Notifies the host whenever the engine enters/leaves an active transfer
  /// (Roadmap Phase 0.4). The host uses this to acquire a short, renewable
  /// Android wake lock only while bytes are actually moving, so Doze is free to
  /// take over on an idle folder. Engine-safe by construction: this callback is
  /// invoked OUTSIDE the sync critical path and only flips a host-owned flag —
  /// it touches none of the V2 engine's load-bearing invariants.
  final void Function(bool transferring)? onTransferState;

  /// Notifies the host when a peer pushes its clipboard (Roadmap Phase 2).
  /// The host writes its own clipboard via Flutter `Clipboard.setData`. This is
  /// engine-safe by construction: it is invoked from a single appended branch of
  /// `_handlePeerMessage`, OUTSIDE the reconcile/needs-queue path, and touches
  /// none of the V2 load-bearing invariants. The text never enters the Index DB
  /// or the version-vector machinery.
  final void Function(String peerId, String text)? onClipboardPush;

  /// Notifies the host when a peer asks for our current clipboard. The host
  /// only fulfills this automatically on desktop, where background clipboard
  /// reads are permitted. Like [onClipboardPush], this stays outside sync state.
  final void Function(String peerId)? onClipboardRequest;

  /// Notifies the host when a peer sends a remote-control command (Roadmap
  /// Phase 4). The host validates the name against the allowlist and executes
  /// the OS action (Windows only). Engine-safe: invoked from a single appended
  /// branch of `_handlePeerMessage`, never touches the Index DB, version
  /// vectors, or the needs-queue. Silently ignored on Android.
  final void Function(String peerId, String name)? onRunCommand;

  /// Notifies the host when a peer reports its device status (Roadmap P1).
  final void Function(String peerId, Map<String, dynamic> msg)? onDeviceStatus;

  /// Notifies the host when a peer requests a phone action (Roadmap P2).
  final void Function(String peerId, String requestId, String action)?
      onPhoneAction;

  /// Notifies the host of a phone action result (Roadmap P2).
  final void Function(
          String peerId, String requestId, String action, String result)?
      onPhoneActionResult;
  final void Function(String peerId)? onLanProbe;
  final void Function(String peerId, List<String> hosts, int port)?
      onLanCandidates;

  /// Optional fast-path metadata lister (Roadmap Phase 0.6 — battery). Passed
  /// straight through to every [FolderWatcher] this engine starts and to
  /// every [IndexScanner.scan] call. On Android, [AppState] wires this to
  /// [SafFileSystemAccess.listFilesWithStat] — one ContentResolver query per
  /// directory instead of one [FileSystemAccess.stat] round trip per file.
  /// Null on every other platform, which leaves [FolderWatcher] and
  /// [IndexScanner] behaving exactly as they did before this field existed.
  final Future<List<FileEntry>> Function(String rootPath)? batchListWithStat;
  final Future<String> Function(String rootPath, String relPath)?
      hashFileOverride;
  final Future<({String sha256, List<String> blockHashes})> Function(
    String rootPath,
    String relPath,
  )? hashFileWithBlocksOverride;

  /// Ad-hoc file send / auto-receive handler (Roadmap Phase 3a). Set by
  /// [AppState] after construction. Null until initialised. The three
  /// [Msg.fileOffer] / [Msg.fileOfferBlock] / [Msg.fileOfferData] cases in
  /// [_handlePeerMessage] route to this; [onPeerSessionLost] cancels any
  /// in-flight offers for the lost peer. Never touches the Index DB or any
  /// V2 sync invariant.
  AdHocFileSend? adHocSend;
  TransferReceiptRepository? transferReceipts;

  final _watchers = <String, FolderWatcher>{}; // pairId -> watcher
  final _states = <String, PairSyncState>{};
  final _events = <SyncEvent>[];
  final _stateController = StreamController<PairSyncState>.broadcast();
  final _eventController = StreamController<SyncEvent>.broadcast();

  /// Peer+pair keys that have been accepted via folderAccept or subsequent
  /// pair-scoped traffic. Acceptance is device-scoped: a pair accepted by one
  /// peer must never authorize a session belonging to another peer.
  final _peerAcceptedPairs = <String>{};

  /// Pending invites keyed by pairId, so the UI can re-display them and so
  /// we don't surface the same invite twice.
  final _pendingInvites = <String, FolderPairInvite>{};

  /// Recently-seen message ids, for idempotent handling. A reconnect or a
  /// retry can deliver a message we already processed (e.g. a duplicate
  /// manifest or chunk re-sent because an ACK was lost). Without this guard,
  /// such duplicates double-apply side effects — worst case, a duplicate
  /// chunk deserializes a fetch that's already complete. With it, the second
  /// delivery is dropped silently and logged via [Diag].
  ///
  /// Bounded by both a hard cap (evict oldest on overflow) and a TTL sweep
  /// (entries older than [_recentTtl] are evicted opportunistically). Handshake
  /// messages (hello/welcome) bypass this — they're handled before the engine
  /// takes ownership and are inherently single-use via Completer.
  final _recent = RecentMsgIds();

  // ---- Index DB engine (REDESIGN.md Phase 2) ------------------------------
  //
  // The V2 model (REDESIGN.md §"Target architecture"): a persistent SQLite
  // Index DB per folder is the source of truth; Index/IndexUpdate frames carry
  // deltas filtered by monotonic sequence; Request/Response frames move blocks
  // with terminal-error semantics (a single Response{error} drops a file from
  // the needs-queue — no retry storm, kills flaw #2).

  /// Cached open Index DBs, keyed by pairId. One DB file per folder pair under
  /// `<stateDir>/index/<safePairId>.db`. Opened lazily by [_indexDbFor] and
  /// closed in [stopPair] / [dispose]. Surviving a reconnect is the whole
  /// point — the durable index survives across sessions.
  final _indexDbs = <String, IndexDb>{};

  /// Roadmap Phase 6.4 — per-pair vault catalogs. See vault_log.dart doc
  /// comment for why this exists instead of listing `.syncversions/`
  /// directly. Cached the same way as [_indexDbs], but holds no OS
  /// resource (just a [File] reference), so unlike [_indexDbs] there's
  /// nothing to `close()` — [stopPair] still drops the cache entry for
  /// tidiness/symmetry.
  final _vaultLogs = <String, VaultLog>{};

  static const _vaultRateWindow = Duration(seconds: 60);
  static const _maxVaultsPerWindow = 3;
  final _recentVaultTimes = <String, List<DateTime>>{};

  /// Filesystem scanner (decoupled from sync — REDESIGN.md §(4)). One shared
  /// instance; the scanner is stateless across pairs (all per-folder state lives
  /// in the Index DB it writes to).
  final _scanner = IndexScanner();

  /// Highest peer-sequence we have APPLIED, per (peer, pair). Keyed
  /// `"$peerId|$pairId"`. Drives the response to an `indexRequest`
  /// (`db.changesSince(watermark)`) AND guards `indexUpdate` dedup
  /// (`IndexDb.applyRemote` already drops stale rows, but we keep the watermark
  /// so the advertised `fromSequence` we echo is honest).
  final _peerSeq = <String, int>{};

  /// Highest local-sequence we have ADVERTISED to a peer, per (peer, pair).
  /// Keyed `"$peerId|$pairId"`. So an `IndexUpdate` only carries rows whose
  /// sequence is past what that peer has already seen — no re-sending the whole
  /// folder on every reconcile.
  final _sentSeq = <String, int>{};

  /// Live peer snapshot per pair, materialized from received Index/IndexUpdate
  /// frames. Keyed by pairId → {relPath: IndexEntry}. Drives [indexDiff] on the
  /// receiver side. In-memory only — the durable record of "what does my peer
  /// have" is also written into our own Index DB via `applyRemote`, but the diff
  /// wants a flat live map keyed by path, which is cheaper to keep here than to
  /// rebuild from a SQLite query on every reconcile.
  final _peerLive = <String, Map<String, IndexEntry>>{};
  final _completePeerSnapshots = <String>{};

  /// Mirror replica side: pairs for which a from-scratch index chain
  /// (`fromSequence == 0`) has been received on the current session. A delta
  /// that arrives without this baseline can never be a complete snapshot, so
  /// it must not authorize replica-only deletions.
  final _peerBaselineStarted = <String>{};

  /// Mirror source side: pairs whose folder has been scanned successfully in
  /// this process. Until then the Index DB may be empty or stale (fresh start,
  /// reset DB), so index replies are marked `complete: false`.
  final _scannedPairs = <String>{};

  /// Mirror source side: `"$peerId|$pairId"` keys we answered with
  /// `complete: false`. The next advertise re-sends a (possibly empty)
  /// `complete: true` frame so the replica learns the snapshot is now final.
  final _incompleteSent = <String>{};

  /// Delay before an authoritative scan that lists nothing re-lists the folder
  /// once more. Public only so tests can shorten it.
  @visibleForTesting
  Duration emptyListingRecheckDelay = const Duration(seconds: 3);
  final _peerPreviewCache = <String, Map<String, IndexEntry>>{};
  final _localGeneration = <String, int>{};
  final _peerGeneration = <String, int>{};
  final _peerUpdatedAt = <String, DateTime>{};

  /// Safety holds raised when a scan or inbound index looks like a mass
  /// disappearance. Holds keep the UI honest and prevent a suspicious empty
  /// folder from being reported as a clean/idle sync.
  final _localDeletionHolds = <String, int>{};
  final _remoteDeletionHolds = <String, int>{};

  /// Exact peer-side deletions currently withheld by the receive-side guard,
  /// parsed out of the suspicious index frame so the user can explicitly
  /// accept them from THIS device ([acceptIncomingDeletionHold]) instead of
  /// having to act on the peer.
  final _remoteDeletionHoldEntries = <String, List<IndexEntry>>{};

  /// Paths whose authoritative tombstone exists but whose bytes the
  /// reconcile-time sweep is withholding because the batch looks like a mass
  /// deletion ([_propagateRemoteDeletes]). Unlike [_localDeletionHoldPaths],
  /// these files are still on disk; accepting them removes the bytes.
  final _sweepDeletionHoldPaths = <String, Set<String>>{};

  /// Exact source-side deletions currently withheld by the scanner's mass-
  /// deletion guard. Kept separately from [_localDeletionHolds], which also
  /// represents receive-side orphan cleanup holds. Only this map is eligible
  /// for the explicit user action "Propagate deletions".
  final _localDeletionHoldPaths = <String, Set<String>>{};

  /// Durable backlog: unapproved tombstones whose bytes are already gone from
  /// disk. Derived from the Index DB at seed/scan time (not an event), so it
  /// survives restarts and always has a working resolution action.
  final _pendingApprovalPaths = <String, List<String>>{};

  /// Active block-fetch sinks, keyed by `"$pairId|$name"`. The `Msg.response`
  /// handler routes each incoming response into the sink for the file it's a
  /// reply to; [fetchFileBlockLevel]'s `sendRequest` pulls the next response
  /// out of it. Closed by [onPeerSessionLost] so a mid-fetch reconnect makes
  /// `next()` return null → `fetchFileBlockLevel` throws StateError → reconcile
  /// catch → ends.
  final _blockSinks = <String, _BlockSink>{};

  /// Serve-side request streams, keyed by `"$pairId|$name"`. The first
  /// `Msg.request` for a (pair, file) opens one and spawns a
  /// [serveFileBlockLevel] that drains it; subsequent requests for the same
  /// file flow into the SAME stream so the serve loop responds in order. Closed
  /// on session loss. Keyed per-file rather than per-pair so two concurrent
  /// fetches of different files don't interleave on one stream.
  final _serveStreams = <String, StreamController<Map<String, dynamic>>>{};

  /// Session currently driving each pair's reconcile, plus pending reconcile
  /// triggers queued while a scan was in progress.
  final _activeReconcileSessions = <String, PeerSession?>{};
  final _pendingReconcileReasons = <String, Set<ReconcileReason>>{};
  final _indexFrameQueues = <String, Future<void>>{};
  final _restoreBarriers = <String, Completer<void>>{};
  final _lastProgressEmit = <String, DateTime>{};

  Stream<PairSyncState> get stateChanges => _stateController.stream;
  Stream<SyncEvent> get events => _eventController.stream;
  List<SyncEvent> get eventLog => List.unmodifiable(_events);
  PairSyncState? stateFor(String pairId) => _states[pairId];
  List<FolderPairInvite> get pendingInvites =>
      _pendingInvites.values.toList(growable: false);

  String _idleStatus(String pairId, {String fallback = 'Idle'}) {
    final local = _localDeletionHolds[pairId] ?? 0;
    final sweep = _sweepDeletionHoldPaths[pairId]?.length ?? 0;
    final pending = _pendingApprovalPaths[pairId]?.length ?? 0;
    final remote = _remoteDeletionHolds[pairId] ?? 0;
    final mine = [local, sweep, pending].reduce((a, b) => a > b ? a : b);
    if (mine == 0 && remote == 0) return fallback;
    if (remote == 0) {
      return 'Safety hold: $mine deletion(s) blocked on this device';
    }
    if (mine == 0) {
      return 'Safety hold: $remote deletion(s) blocked from the other device';
    }
    final worst = mine > remote ? mine : remote;
    return 'Safety hold: $worst+ deletion(s) blocked on both devices';
  }

  /// Rewrite the pair's idle status after a hold map changed outside a
  /// reconcile, so the UI never displays a hold that no longer exists.
  void _refreshHoldStatus(String pairId) {
    final st = _states[pairId];
    if (st == null || _disposed || st.scanning) return;
    final status = st.status;
    final wasHold = status != null && status.startsWith('Safety hold:');
    final hasHold = (_localDeletionHolds[pairId] ?? 0) > 0 ||
        (_sweepDeletionHoldPaths[pairId]?.isNotEmpty ?? false) ||
        (_pendingApprovalPaths[pairId]?.isNotEmpty ?? false) ||
        (_remoteDeletionHolds[pairId] ?? 0) > 0;
    if (!wasHold && !hasHold) return;
    st.status =
        _idleStatus(pairId, fallback: wasHold ? 'Idle' : status ?? 'Idle');
    _stateController.add(st);
  }

  /// Number of LOCAL missing paths currently waiting for an explicit user
  /// decision. A receive-side safety hold is intentionally not exposed as an
  /// approvable source deletion here.
  int localDeletionHoldCountFor(String pairId) =>
      _localDeletionHoldPaths[pairId]?.length ?? 0;

  List<String> localDeletionHoldPathsFor(String pairId) {
    final paths = _localDeletionHoldPaths[pairId]?.toList(growable: false) ??
        const <String>[];
    if (paths.isEmpty) return const <String>[];
    final sorted = List<String>.of(paths)..sort();
    return List.unmodifiable(sorted);
  }

  /// Number of INCOMING deletions (peer-sent tombstones withheld by the
  /// receive-side guard plus bytes the orphan sweep is withholding) waiting
  /// for an explicit user decision on this device.
  int incomingDeletionHoldCountFor(String pairId) =>
      (_remoteDeletionHolds[pairId] ?? 0) +
      (_sweepDeletionHoldPaths[pairId]?.length ?? 0);

  /// Sorted paths behind [incomingDeletionHoldCountFor].
  List<String> incomingDeletionHoldPathsFor(String pairId) {
    final paths = <String>{
      for (final entry
          in _remoteDeletionHoldEntries[pairId] ?? const <IndexEntry>[])
        entry.relPath,
      ...?_sweepDeletionHoldPaths[pairId],
    }.toList()
      ..sort();
    return List.unmodifiable(paths);
  }

  int pendingDeletionApprovalCountFor(String pairId) =>
      _pendingApprovalPaths[pairId]?.length ?? 0;

  List<String> pendingDeletionApprovalPathsFor(String pairId) =>
      List.unmodifiable(_pendingApprovalPaths[pairId] ?? const <String>[]);

  Future<void> _refreshPendingApprovalBacklog(
    FolderPair pair, {
    Set<String>? diskPaths,
  }) async {
    final db = await _indexDbFor(pair);
    final unapproved = (await db.tombstones())
        .where((t) =>
            t.deleted &&
            !t.deletionApproved &&
            isSyncableRelativePath(t.relPath))
        .toList(growable: false);
    if (unapproved.isEmpty) {
      _pendingApprovalPaths.remove(pair.id);
      return;
    }
    final liveDisk = diskPaths ?? await _currentDiskPathSet(pair.localPath);
    final candidates = <String>[
      for (final t in unapproved)
        if (!liveDisk.contains(t.relPath)) t.relPath,
    ];
    candidates.sort();
    if (candidates.isEmpty) {
      _pendingApprovalPaths.remove(pair.id);
    } else {
      _pendingApprovalPaths[pair.id] = candidates;
    }
  }

  /// Convert the exact locally-held paths into durable, explicitly-approved
  /// tombstones. The approval bit is stored in the Index DB and rides with the
  /// tombstone on the wire, so the peer may safely accept the bulk deletion
  /// even after reconnect/restart.
  ///
  /// Paths are re-stat'ed before tombstoning: if the file reappeared since the
  /// warning was raised it is NOT deleted. New disappearances that were not in
  /// the warning snapshot are also not included; they require their own hold.
  Future<int> approveLocalDeletionHold(FolderPair pair) async {
    if (!pair.direction.sendsChanges) {
      throw StateError(
          'This folder direction cannot propagate local deletions.');
    }
    final held = _localDeletionHoldPaths[pair.id];
    final hasPendingBacklog =
        (_pendingApprovalPaths[pair.id]?.isNotEmpty ?? false);
    if ((held == null || held.isEmpty) && !hasPendingBacklog) return 0;

    final st = _states[pair.id] ??= PairSyncState(pairId: pair.id);
    if (st.scanning) {
      throw StateError('Sync is busy; try the deletion approval again.');
    }

    st.scanning = true;
    st.status = 'Approving held deletions';
    if (!_disposed) _stateController.add(st);

    var approved = 0;
    try {
      final db = await _indexDbFor(pair);
      if (held != null && held.isNotEmpty) {
        for (final relPath in List<String>.of(held)) {
          if (!isSyncableRelativePath(relPath)) continue;
          if (await fs.stat(pair.localPath, relPath) != null) continue;
          final wrote = await db.markDeletedLocal(
            relPath: relPath,
            deviceId: deviceId,
            deletionApproved: true,
          );
          if (wrote) approved++;
        }
        _localDeletionHoldPaths.remove(pair.id);
        _localDeletionHolds.remove(pair.id);
      }
      final pending = _pendingApprovalPaths[pair.id];
      if (pending != null && pending.isNotEmpty) {
        final backlogApproved = await db.approveDeletions(pending);
        if (backlogApproved > 0) {
          approved += backlogApproved;
        }
        _pendingApprovalPaths.remove(pair.id);
      }
      if (approved > 0) {
        _localGeneration[pair.id] = (_localGeneration[pair.id] ?? 0) + 1;
      }
      st.status = approved == 0
          ? 'Held deletions no longer present'
          : 'Approved $approved deletion(s)';
      log(
        pair.id,
        approved == 0
            ? 'Deletion safety hold cleared; no held paths are still missing'
            : 'User approved $approved held deletion(s) for propagation',
        SyncEventLevel.info,
      );
    } finally {
      st.scanning = false;
      if (!_disposed) _stateController.add(st);
    }
    _refreshHoldStatus(pair.id);

    final peerId = pair.peerDeviceId;
    final candidate = peerId == null ? null : registry.openSessionFor(peerId);
    final session = candidate?.isLinkReady == true ? candidate : null;
    await reconcile(pair, session);
    return approved;
  }

  /// Retroactively approve the durable backlog of unapproved tombstones
  /// (bytes already gone). The rows already exist as deletions — approving
  /// marks them trusted on the wire so peers stop re-blocking their echoes.
  Future<int> confirmPastDeletions(FolderPair pair) async {
    await _refreshPendingApprovalBacklog(pair);
    final held = _pendingApprovalPaths[pair.id];
    if (held == null || held.isEmpty) return 0;
    final st = _states[pair.id] ??= PairSyncState(pairId: pair.id);
    if (st.scanning) {
      throw StateError('Sync is busy; try confirming again.');
    }
    st.scanning = true;
    st.status = 'Confirming past deletions';
    if (!_disposed) _stateController.add(st);
    var approved = 0;
    try {
      final db = await _indexDbFor(pair);
      approved = await db.approveDeletions(held);
      _pendingApprovalPaths.remove(pair.id);
      if (approved > 0) {
        _localGeneration[pair.id] = (_localGeneration[pair.id] ?? 0) + 1;
      }
      st.status = approved == 0
          ? 'Nothing left to confirm'
          : 'Confirmed $approved deletion(s)';
      log(
        pair.id,
        approved == 0
            ? 'No past deletions left to confirm'
            : 'User confirmed $approved past deletion(s)',
        SyncEventLevel.info,
      );
    } finally {
      st.scanning = false;
      if (!_disposed) _stateController.add(st);
    }
    _refreshHoldStatus(pair.id);
    final peerId = pair.peerDeviceId;
    final candidate = peerId == null ? null : registry.openSessionFor(peerId);
    final session = candidate?.isLinkReady == true ? candidate : null;
    await reconcile(pair, session);
    return approved;
  }

  /// Explicitly accept the incoming deletions currently withheld on this
  /// device: peer tombstones stopped by the receive-side guard are persisted
  /// as approved (bytes removed, recovery copy vaulted), and bytes the orphan
  /// sweep withheld are vaulted and deleted. Files whose local version wins
  /// the version-vector duel (a concurrent edit) are kept untouched.
  Future<int> acceptIncomingDeletionHold(FolderPair pair) async {
    final heldTombstones =
        _remoteDeletionHoldEntries[pair.id] ?? const <IndexEntry>[];
    final heldBytes = _sweepDeletionHoldPaths[pair.id] ?? const <String>{};
    if (heldTombstones.isEmpty && heldBytes.isEmpty) return 0;

    final st = _states[pair.id] ??= PairSyncState(pairId: pair.id);
    if (st.scanning) {
      throw StateError('Sync is busy; try the acceptance again.');
    }

    st.scanning = true;
    st.status = 'Accepting held deletions';
    if (!_disposed) _stateController.add(st);

    var accepted = 0;
    try {
      final db = await _indexDbFor(pair);
      for (final entry in List<IndexEntry>.of(heldTombstones)) {
        if (!isSyncableRelativePath(entry.relPath)) continue;
        final outcome = await _applyRemoteTombstone(
          pair.id,
          entry,
          sourcePeerId: pair.peerDeviceId,
        );
        if (outcome.decision != DeleteDecision.deleteWins) continue;
        await db.markDeletedLocal(
          relPath: entry.relPath,
          deviceId: deviceId,
          deletionApproved: true,
          pendingDiskDelete: !outcome.diskRemoved,
          pendingDeleteSha: outcome.diskRemoved ? '' : outcome.targetSha,
        );
        if (outcome.diskRemoved) accepted++;
      }
      for (final relPath in List<String>.of(heldBytes)) {
        if (!isSyncableRelativePath(relPath)) continue;
        final stat = await fs.stat(pair.localPath, relPath);
        if (stat == null) {
          await db.clearPendingDiskDelete(relPath);
          continue;
        }
        final prior = await db.get(relPath);
        if (prior == null || !prior.deleted) continue;
        try {
          final removal = await _removeDiskFileWithVault(
            pair: pair,
            relPath: relPath,
            reason: VaultReason.peerDelete,
            sourcePeerId: pair.peerDeviceId,
            prior: prior,
          );
          if (!removal.removed) {
            log(
              pair.id,
              'Deferred accept delete for $relPath '
              '(recovery copy status: ${removal.vault.status.name})',
              SyncEventLevel.warn,
            );
            continue;
          }
          await db.clearPendingDiskDelete(relPath);
        } catch (e) {
          log(pair.id, 'Accept delete failed for $relPath: $e',
              SyncEventLevel.warn);
          continue;
        }
        accepted++;
      }
      _remoteDeletionHolds.remove(pair.id);
      _remoteDeletionHoldEntries.remove(pair.id);
      _sweepDeletionHoldPaths.remove(pair.id);
      if (accepted > 0) {
        _localGeneration[pair.id] = (_localGeneration[pair.id] ?? 0) + 1;
      }
      st.status = accepted == 0
          ? 'Nothing left to accept'
          : 'Accepted $accepted deletion(s)';
      log(
        pair.id,
        accepted == 0
            ? 'Deletion safety hold cleared; nothing was accepted'
            : 'User accepted $accepted incoming deletion(s)',
        SyncEventLevel.info,
      );
    } finally {
      st.scanning = false;
      if (!_disposed) _stateController.add(st);
    }

    final peerId = pair.peerDeviceId;
    final candidate = peerId == null ? null : registry.openSessionFor(peerId);
    final session = candidate?.isLinkReady == true ? candidate : null;
    await reconcile(pair, session);
    return accepted;
  }

  bool _disposed = false;

  // ---- Roadmap Phase 0 + Phase 1 (additive wiring) --------------------------
  //
  // The fields below are NEW state added by the reliability/battery/background
  // work. None of them flow through indexDiff / _applyRemoteTombstone /
  // upsertLocal / confirmLocalObservation / VersionVector — the three
  // load-bearing invariants (§0 of Roadmap.md / §9.2 of ARCHITECTURE.md) are
  // untouched. Everything is wiring: timers that call the existing
  // [reconcile], flags that gate the periodic tick, and callbacks that flip a
  // host-owned wake lock.

  /// Per-pair periodic reconcile safety-net timers for local filesystems.
  ///
  /// Sync is otherwise 100% event-driven (a watcher tick, a peer connect, or
  /// an inbound IndexUpdate). If a watcher tick misses an edit — possible on a
  /// rapid edit that lands with an identical size/colliding mtime, or a lost
  /// SAF tick — the drift would sit until the next reconnect, which can be
  /// hours. This map holds one long-interval safety-net Timer per pair that
  /// calls [reconcile] while a session is live, closing that hole. Relies on
  /// the existing re-entrancy guard (`if (st.scanning) return;` at the top of
  /// [reconcile]) and the no-op-invariant (idle folder burns zero sequences).
  ///
  /// Android SAF deliberately does NOT arm this second timer. Its
  /// [FolderWatcher] already owns the provider-event stream and the long
  /// fallback traversal; keeping both mechanisms caused duplicate recursive
  /// ContentResolver scans and substantial battery use attributed to the
  /// DocumentsProvider (often Files by Google).
  final _periodicTimers = <String, Timer>{};
  static const _periodicInterval = Duration(minutes: 30);

  /// True while ANY pair is actively transferring bytes. Drives the
  /// [onTransferState] callback so the host can hold a wake lock only during a
  /// real transfer (Roadmap Phase 0.4).
  int _activeTransferCount = 0;

  /// When true, the engine refuses to run a reconcile (Roadmap Phase 1 —
  /// "Pause sync"). The tray menu / Android UI flip this so the user can stop
  /// syncing without quitting the app. Idle-only: in-flight transfers are
  /// allowed to complete; the pause takes effect on the NEXT reconcile.
  bool _paused = false;
  bool get isPaused => _paused;

  /// Hourly DB backup timer (Roadmap Phase 0.5). Runs [IndexDb.backup] on every
  /// open Index DB so a corrupt main file can be recovered from `.bak`.
  Timer? _backupTimer;

  final _vaultRetentionTasks = <String, Future<VaultRetentionResult>>{};

  /// Watcher poll intervals (Roadmap Phase 0.2 + Battery-Saver Polish).
  ///
  /// Android SAF watching is event-led: ContentObserver notifications trigger
  /// reconciliation after a short quiet window, while these intervals are only
  /// fallback scans for providers that miss an event. Battery-saver mode
  /// stretches that safety net further; connection/clipboard liveness is
  /// unaffected.
  bool _batterySaverMode = false;

  static const _watcherIntervalFast = Duration(seconds: 4);
  static const _watcherIntervalSlow = Duration(seconds: 30);
  // SAF is provider-event first. A full recursive traversal is only a safety
  // net for providers that miss notifications. When the peer is offline the
  // fallback is disabled entirely: there is nothing to sync toward, and the
  // reconnect path performs an immediate full reconcile.
  static const _watcherIntervalSafOnline = Duration(hours: 4);
  static const _watcherIntervalSafOffline = Duration.zero;
  static const _watcherIntervalSafBatterySaver = Duration(hours: 8);
  static const _watcherIntervalLocalBatterySaver = Duration(hours: 4);
  // A provider save can produce a long stream of notifications. The first
  // quiet burst still syncs promptly, but subsequent bursts are grouped so a
  // camera/database workload cannot recursively traverse the whole tree every
  // few seconds.
  static const _safEventDebounce = Duration(seconds: 8);
  static const _safMinimumSignalInterval = Duration(minutes: 5);

  /// The interval to use for a peer that is currently ONLINE, accounting for
  /// battery-saver mode.
  Duration get _onlineInterval {
    if (_batterySaverMode) {
      return fs.isAndroidSAF
          ? _watcherIntervalSafBatterySaver
          : _watcherIntervalLocalBatterySaver;
    }
    return fs.isAndroidSAF ? _watcherIntervalSafOnline : _watcherIntervalFast;
  }

  /// The interval to use for a peer that is currently OFFLINE, accounting for
  /// battery-saver mode.
  Duration get _offlineInterval {
    if (fs.isAndroidSAF) return _watcherIntervalSafOffline;
    if (_batterySaverMode) return _watcherIntervalLocalBatterySaver;
    return _watcherIntervalSlow;
  }

  /// Toggle battery-saver mode at runtime (called from [AppState] when the
  /// user flips the setting). Immediately re-applies watcher intervals to all
  /// running watchers so the change takes effect without a restart.
  void setBatterySaverMode(bool enabled) {
    if (_batterySaverMode == enabled) return;
    _batterySaverMode = enabled;
    // Re-apply intervals to every running watcher.
    for (final pair in config.folderPairs) {
      final peerId = pair.peerDeviceId;
      final isOnline = peerId != null &&
          registry.openSessionFor(peerId)?.isLinkReady == true;
      _watchers[pair.id]
          ?.setInterval(isOnline ? _onlineInterval : _offlineInterval);
    }
  }

  /// Start watching a folder pair. The initial full scan starts immediately
  /// and, by default, is awaited before this returns. Pairing flows pass
  /// [awaitInitialSeed] false so the invite/accept handshake is instant while
  /// indexing continues in the background.
  Future<void> startPair(
    FolderPair pair, {
    bool awaitInitialSeed = true,
  }) async {
    if (_watchers.containsKey(pair.id)) return;
    _states[pair.id] = PairSyncState(pairId: pair.id, status: 'Idle');

    final w = FolderWatcher(
      fs: fs,
      rootPath: pair.localPath,
      debounce: fs.isAndroidSAF
          ? _safEventDebounce
          : const Duration(milliseconds: 800),
      minimumSignalInterval:
          fs.isAndroidSAF ? _safMinimumSignalInterval : Duration.zero,
      fallbackSignalsWithoutScan: fs.isAndroidSAF,
      batchListWithStat: batchListWithStat,
    );
    w.changes.listen((_) => _onLocalChange(pair));
    _watchers[pair.id] = w;
    // Phase 0.2 + Battery-Saver: start in the appropriate poll state. In
    // battery-saver mode uses an event-led watcher with a very long fallback
    // scan. In normal mode: start fast if online, slow if offline.
    final startsOffline = pair.peerDeviceId == null ||
        registry.openSessionFor(pair.peerDeviceId!)?.isLinkReady != true;
    if (fs.isAndroidSAF) {
      w.setProviderEventsEnabled(!startsOffline);
    }
    w.setInterval(startsOffline ? _offlineInterval : _onlineInterval);
    // Phase 0.1: arm the periodic reconcile safety-net only for local
    // filesystems. Android SAF already has provider events plus the watcher's
    // long fallback traversal; adding this timer would duplicate the same full
    // tree scan.
    _periodicTimers.remove(pair.id)?.cancel();
    if (!fs.isAndroidSAF) {
      _periodicTimers[pair.id] = Timer.periodic(_periodicInterval, (_) {
        _periodicTick(pair);
      });
    }

    await _enforceVaultRetentionBestEffort(pair);
    log(pair.id, 'Watching "${pair.localPath}"', SyncEventLevel.info);
    final seed = _seedPair(pair, w);
    if (awaitInitialSeed) {
      await seed;
    } else {
      // Pairing must not wait on the initial index build. Surface what is
      // happening instead of a misleading Idle; the seed reconcile overwrites
      // this with Scanning/progress as it works.
      final st = _states[pair.id];
      if (st != null && !_disposed) {
        st.status = 'Preparing index';
        _stateController.add(st);
      }
      unawaited(seed.catchError((Object error) {
        if (_disposed || _watchers[pair.id] == null) return;
        final st = _states[pair.id];
        if (st != null && !_disposed) {
          st.status = 'Index error';
          _stateController.add(st);
        }
        log(pair.id, 'Initial index failed: $error', SyncEventLevel.warn);
      }));
    }
  }

  /// Initial seed for [startPair]: one full reconcile (scan + hash + exchange)
  /// followed by watcher startup. The scanner seeds the watcher's change
  /// signature, so the watcher must only start AFTER the scan — starting it
  /// earlier would make it report the whole tree as changed and trigger
  /// redundant rescans. Errors propagate to the caller so awaited callers can
  /// roll back; fire-and-forget callers attach their own handler.
  Future<void> _seedPair(FolderPair pair, FolderWatcher w) async {
    try {
      final peerId = pair.peerDeviceId;
      final candidate = peerId == null ? null : registry.openSessionFor(peerId);
      final session = candidate?.isLinkReady == true ? candidate : null;
      // Use reconcile's per-pair guard for the initial seed as well.
      await requestReconcile(pair,
          session: session, reason: ReconcileReason.initialSeed);
      log(pair.id, 'Index seeded', SyncEventLevel.info);
    } finally {
      // The pair may have been removed while the seed was in flight.
      if (!_disposed && identical(_watchers[pair.id], w)) {
        w.start();
      }
    }
  }

  /// One tick of the periodic reconcile safety-net (Roadmap Phase 0.1).
  ///
  /// Fires on a long safety-net cadence per pair while a session is live. It is
  /// a no-op when (a) no session exists (nothing to reconcile toward), (b) the
  /// engine is paused, or (c) a reconcile is already running (the re-entrancy
  /// guard inside [requestReconcile] also catches this). On an in-sync folder the
  /// resulting reconcile burns zero sequences, but it can still traverse the
  /// filesystem. Android SAF does not use this timer; its watcher owns the
  /// single fallback path.
  void _periodicTick(FolderPair pair) {
    if (_disposed) return;
    final peerId = pair.peerDeviceId;
    if (peerId == null) return;
    final session = registry.openSessionFor(peerId);
    if (session == null || !session.isLinkReady) return;
    if (_paused) return;
    requestReconcile(pair,
        session: session, reason: ReconcileReason.periodicSafetyNet);
  }

  Future<void> stopPair(String pairId) async {
    final w = _watchers.remove(pairId);
    await w?.stop();
    _periodicTimers.remove(pairId)?.cancel();
    final retentionTask = _vaultRetentionTasks[pairId];
    if (retentionTask != null) await retentionTask;
    // V2: close the Index DB and drop per-pair V2 bookkeeping so a re-added
    // pair reopens cleanly. Closing is best-effort — the file stays on disk
    // and survives a restart; this just releases the SQLite handle.
    final db = _indexDbs.remove(pairId);
    if (db != null) {
      try {
        await db.close();
      } catch (_) {}
    }
    _vaultLogs.remove(pairId); // no resource to close — just a File ref
    _recentVaultTimes.removeWhere((k, _) => k.startsWith('$pairId|'));
    _peerLive.remove(pairId);
    _completePeerSnapshots.remove(pairId);
    _peerBaselineStarted.remove(pairId);
    _scannedPairs.remove(pairId);
    _incompleteSent.removeWhere((k) => k.endsWith('|$pairId'));
    _peerPreviewCache.remove(pairId);
    _localGeneration.remove(pairId);
    _peerGeneration.remove(pairId);
    _peerUpdatedAt.remove(pairId);
    _localDeletionHolds.remove(pairId);
    _remoteDeletionHolds.remove(pairId);
    _remoteDeletionHoldEntries.remove(pairId);
    _sweepDeletionHoldPaths.remove(pairId);
    _localDeletionHoldPaths.remove(pairId);
    _pendingApprovalPaths.remove(pairId);
    _peerSeq.removeWhere((k, _) => k.endsWith('|$pairId'));
    _sentSeq.removeWhere((k, _) => k.endsWith('|$pairId'));
    _activeReconcileSessions.remove(pairId);
    _pendingReconcileReasons.remove(pairId);
    _indexFrameQueues.remove(pairId);
    // Drop any in-flight block fetches/serve streams for this pair.
    final blockKeys =
        _blockSinks.keys.where((k) => k.startsWith('$pairId|')).toList();
    for (final k in blockKeys) {
      _blockSinks.remove(k)?.close();
    }
    final serveKeys =
        _serveStreams.keys.where((k) => k.startsWith('$pairId|')).toList();
    for (final k in serveKeys) {
      await _serveStreams.remove(k)?.close();
    }
  }

  /// Open (or return the cached) Index DB for [pair]. Cached in [_indexDbs] so
  /// repeated calls during a reconcile don't reopen the file. Closed in
  /// [stopPair] / [dispose]. Idempotent — [IndexDb.open] itself upgrades an
  /// existing file's schema if needed.
  Future<IndexDb> _indexDbFor(FolderPair pair) async {
    return _indexDbs[pair.id] ??= await IndexDb.open(pair.id, stateDir);
  }

  /// Open (or return the cached) vault catalog for [pair]. See vault_log.dart.
  Future<VaultLog> _vaultLogFor(FolderPair pair) async {
    return _vaultLogs[pair.id] ??= await VaultLog.open(pair.id, stateDir);
  }

  /// Roadmap Phase 6.4 — list this pair's vault catalog for the
  /// version-restore UI (see vault_log.dart).
  Future<List<VaultLogEntry>> vaultEntries(FolderPair pair) async {
    final vlog = await _vaultLogFor(pair);
    return vlog.all();
  }

  Future<SyncPreviewInputs> previewInputs(FolderPair pair) async {
    final db = await _indexDbFor(pair);
    final peerId = pair.peerDeviceId;
    final session = peerId == null ? null : registry.openSessionFor(peerId);
    final connected = session?.isLinkReady == true;
    final peerEntries = _peerLive[pair.id] ?? _peerPreviewCache[pair.id];
    final tombstones = await db.tombstones();
    return SyncPreviewInputs(
      localLive: await db.localSnapshot(deviceId),
      peerLive:
          peerEntries?.values.toList(growable: false) ?? const <IndexEntry>[],
      localTombstones: tombstones
          .where((entry) => entry.version.countFor(deviceId) > 0)
          .toList(growable: false),
      localGeneration: _localGeneration[pair.id] ?? 0,
      peerGeneration: _peerGeneration[pair.id] ?? 0,
      peerUpdatedAt: _peerUpdatedAt[pair.id],
      connected: connected,
      transport: connected ? session!.transport : null,
    );
  }

  Future<void> refreshLocalIndexForPreview(FolderPair pair) async {
    final st = _states[pair.id] ??= PairSyncState(pairId: pair.id);
    if (st.scanning) {
      throw StateError('A folder scan is already in progress.');
    }
    st.scanning = true;
    st.status = 'Refreshing preview';
    if (!_disposed) _stateController.add(st);
    try {
      final db = await _indexDbFor(pair);
      final scan = await heavyWorkScheduler.runScan(() => _scanner.scan(
            fs: fs,
            db: db,
            rootPath: pair.localPath,
            deviceId: deviceId,
            batchListWithStat: batchListWithStat,
            hashFileOverride: hashFileOverride,
            ignoreGlobs: pair.ignoreGlobs,
            ignoreExtensions: pair.ignoreExtensions,
            maxFileSizeBytes: pair.maxFileSizeBytes,
            onDiskSignature: _watchers[pair.id]?.seedSignature,
          ));
      if (scan.changed.isNotEmpty) {
        _localGeneration[pair.id] = (_localGeneration[pair.id] ?? 0) + 1;
      }
    } finally {
      st.scanning = false;
      st.status = _paused ? 'Paused' : 'Idle';
      if (!_disposed) _stateController.add(st);
    }
  }

  /// Restores a retained version and resurrects its index row while holding
  /// the pair's scan guard.
  ///
  /// Without the guard, a watcher reconcile can observe the newly written
  /// bytes while the durable row is still a tombstone and delete them again.
  Future<RestoreResult> restoreVaultEntry(
    FolderPair pair,
    VaultLogEntry entry,
  ) async {
    final normalized = entry.relPath.replaceAll('\\', '/');
    if (!_isSafeRelativePath(normalized)) {
      return RestoreResult.invalidPath;
    }

    final st = _states[pair.id] ??= PairSyncState(pairId: pair.id);
    if (st.scanning) {
      // A peer-index kick or background scan may briefly hold the pair's scan
      // guard right as the user (or a caller) invokes restore; wait briefly
      // before failing.
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (st.scanning && DateTime.now().isBefore(deadline) && !_disposed) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      if (st.scanning || _disposed) return RestoreResult.failed;
    }
    final restoreBarrier = Completer<void>();
    _restoreBarriers[pair.id] = restoreBarrier;
    st.scanning = true;
    st.status = 'Restoring version';
    if (!_disposed) _stateController.add(st);

    RestoreResult? failure;
    try {
      if (await fs.stat(pair.localPath, entry.vaultPath) == null) {
        failure = RestoreResult.sourceMissing;
      } else {
        await vaultBeforeDestructiveChange(
          pair: pair,
          relPath: normalized,
          reason: VaultReason.restoreReplacement,
        );
        await _restoreFromStream(pair.localPath, entry.vaultPath, normalized);
        await markVaultEntryRestored(pair, entry.entryId);

        final db = await _indexDbFor(pair);
        final scan = await heavyWorkScheduler.runScan(() => _scanner.scan(
              fs: fs,
              db: db,
              rootPath: pair.localPath,
              deviceId: deviceId,
              batchListWithStat: batchListWithStat,
              hashFileOverride: hashFileOverride,
              ignoreGlobs: pair.ignoreGlobs,
              ignoreExtensions: pair.ignoreExtensions,
              maxFileSizeBytes: pair.maxFileSizeBytes,
              onDiskSignature: _watchers[pair.id]?.seedSignature,
            ));
        if (scan.changed.isNotEmpty) {
          _localGeneration[pair.id] = (_localGeneration[pair.id] ?? 0) + 1;
        }
        final restored = await db.get(normalized);
        if (restored == null || restored.deleted) {
          failure = RestoreResult.failed;
        }
      }
    } catch (e) {
      log(pair.id, 'Could not restore ${entry.relPath}: $e',
          SyncEventLevel.warn);
      failure = RestoreResult.failed;
    } finally {
      st.scanning = false;
      st.status = _paused ? 'Paused' : 'Idle';
      if (identical(_restoreBarriers[pair.id], restoreBarrier)) {
        _restoreBarriers.remove(pair.id);
        restoreBarrier.complete();
      }
      if (!_disposed) _stateController.add(st);
    }

    if (failure != null) return failure;

    final peerId = pair.peerDeviceId;
    final session = peerId == null ? null : registry.openSessionFor(peerId);
    final connected = session?.isLinkReady == true;
    if (connected) await reconcile(pair, session);
    if (!pair.direction.sendsChanges) {
      return RestoreResult.restoredLocalOnlyByDirection;
    }
    return connected
        ? RestoreResult.restoredAndQueued
        : RestoreResult.restoredOffline;
  }

  Future<void> _restoreFromStream(
    String rootPath,
    String sourceRelPath,
    String destinationRelPath,
  ) async {
    final temporaryRelPath = '$destinationRelPath$syncPartSuffix';
    await fs.delete(rootPath, temporaryRelPath);
    final partWriter =
        fs is StreamingPartWriter ? fs as StreamingPartWriter : null;
    var wrote = false;
    try {
      if (fs is BlockFileReader) {
        final total = (await fs.stat(rootPath, sourceRelPath))?.size ?? 0;
        var offset = 0;
        while (offset < total) {
          final want =
              (total - offset) > blockSize ? blockSize : (total - offset);
          final chunk =
              await readFileBlock(fs, rootPath, sourceRelPath, offset, want);
          if (chunk.isEmpty) break;
          if (partWriter != null) {
            await partWriter.appendPart(rootPath, temporaryRelPath, chunk);
          } else if (!wrote) {
            await fs.write(rootPath, temporaryRelPath, chunk);
          } else {
            await fs.append(rootPath, temporaryRelPath, chunk);
          }
          wrote = true;
          offset += chunk.length;
        }
      } else {
        await for (final chunk in fs.openRead(rootPath, sourceRelPath)) {
          if (partWriter != null) {
            await partWriter.appendPart(rootPath, temporaryRelPath, chunk);
          } else if (!wrote) {
            await fs.write(rootPath, temporaryRelPath, chunk);
          } else {
            await fs.append(rootPath, temporaryRelPath, chunk);
          }
          wrote = true;
        }
      }
      if (!wrote) await fs.write(rootPath, temporaryRelPath, const <int>[]);
    } finally {
      await partWriter?.closePart(rootPath, temporaryRelPath);
    }

    if (fs is TemporaryFileFinalizer) {
      await (fs as TemporaryFileFinalizer).replaceFromTemporary(
        rootPath,
        temporaryRelPath,
        destinationRelPath,
      );
    } else if (fs is LocalFileSystemAccess) {
      final destination = File(p.join(rootPath, destinationRelPath));
      await Directory(p.dirname(destination.path)).create(recursive: true);
      if (await destination.exists()) await destination.delete();
      await safeAtomicRename(
          File(p.join(rootPath, temporaryRelPath)), destination.path);
    } else {
      // Test/custom backends still stream to the destination rather than
      // retaining the restored version in one giant Dart list.
      await fs.delete(rootPath, destinationRelPath);
      var first = true;
      await for (final chunk in fs.openRead(rootPath, temporaryRelPath)) {
        if (first) {
          await fs.write(rootPath, destinationRelPath, chunk);
          first = false;
        } else {
          await fs.append(rootPath, destinationRelPath, chunk);
        }
      }
      if (first) await fs.write(rootPath, destinationRelPath, const <int>[]);
      await fs.delete(rootPath, temporaryRelPath);
    }
  }

  /// Records a vault event directly.
  Future<void> recordVaultEvent(FolderPair pair, VaultLogEntry entry) async {
    final vlog = await _vaultLogFor(pair);
    await vlog.record(entry);
    await _enforceVaultRetentionBestEffort(pair);
  }

  Future<
          ({
            VaultOutcomeStatus? skipStatus,
            VaultLogEntry? duplicate,
            String? diskSha,
          })>
      _checkVaultGuards(FolderPair pair, String relPath, int fileSize) async {
    final key = _blockKey(pair.id, relPath);
    final now = DateTime.now();
    final recent = _recentVaultTimes[key];
    if (recent != null) {
      recent.removeWhere((t) => now.difference(t) > _vaultRateWindow);
      if (recent.length >= _maxVaultsPerWindow) {
        log(
          pair.id,
          'Suppressed rapid repeated vaulting of $relPath '
          '(${recent.length} versions in ${_vaultRateWindow.inSeconds}s)',
          SyncEventLevel.warn,
        );
        return (
          skipStatus: VaultOutcomeStatus.rateLimited,
          duplicate: null,
          diskSha: null,
        );
      }
    }

    String? diskSha;
    try {
      diskSha = await (hashFileOverride?.call(pair.localPath, relPath) ??
          hashFile(fs, pair.localPath, relPath));
    } catch (_) {
      diskSha = null;
    }

    if (diskSha != null && diskSha.isNotEmpty) {
      final vlog = await _vaultLogFor(pair);
      final existing = await vlog.all();
      for (final entry in existing) {
        if (entry.relPath != relPath) continue;
        if (entry.sizeBytes != fileSize) continue;
        if (entry.originalSha256 != diskSha) continue;
        if (await fs.stat(pair.localPath, entry.vaultPath) != null) {
          return (
            skipStatus: VaultOutcomeStatus.deduplicated,
            duplicate: entry,
            diskSha: diskSha,
          );
        }
      }
    }

    return (skipStatus: null, duplicate: null, diskSha: diskSha);
  }

  void _recordVaultActivity(String pairId, String relPath) {
    final key = _blockKey(pairId, relPath);
    final now = DateTime.now();
    final list = _recentVaultTimes.putIfAbsent(key, () => <DateTime>[]);
    list.removeWhere((t) => now.difference(t) > _vaultRateWindow);
    list.add(now);
  }

  Future<VaultOutcome> vaultBeforeDestructiveChange({
    required FolderPair pair,
    required String relPath,
    required VaultReason reason,
    String? sourcePeerId,
    IndexEntry? prior,
  }) async {
    if (!_isSafeRelativePath(relPath)) {
      return const VaultOutcome(VaultOutcomeStatus.invalidPath);
    }
    try {
      final stat = await fs.stat(pair.localPath, relPath);
      if (stat == null) {
        return const VaultOutcome(VaultOutcomeStatus.absent);
      }
      final guard = await _checkVaultGuards(pair, relPath, stat.size);
      if (guard.skipStatus == VaultOutcomeStatus.rateLimited) {
        return const VaultOutcome(VaultOutcomeStatus.rateLimited);
      }
      if (guard.skipStatus == VaultOutcomeStatus.deduplicated) {
        log(
          pair.id,
          'Skipped duplicate recovery copy of $relPath (identical content already in vault)',
          SyncEventLevel.info,
        );
        return VaultOutcome(
          VaultOutcomeStatus.deduplicated,
          entry: guard.duplicate,
        );
      }
      final vaultPath = await fs.moveToVault(pair.localPath, relPath);
      _recordVaultActivity(pair.id, relPath);
      final entry = VaultLogEntry(
        relPath: relPath,
        vaultPath: vaultPath,
        timestamp: DateTime.now(),
        sizeBytes: stat.size,
        reason: reason,
        sourcePeerId: sourcePeerId,
        originalSha256: (guard.diskSha != null && guard.diskSha!.isNotEmpty)
            ? guard.diskSha
            : prior?.sha256,
        originalVersion: prior?.version,
      );
      final vlog = await _vaultLogFor(pair);
      await vlog.record(entry);
      await _enforceVaultRetentionBestEffort(pair);
      log(pair.id, 'Saved a recovery copy of $relPath', SyncEventLevel.info);
      return VaultOutcome(VaultOutcomeStatus.moved, entry: entry);
    } catch (e) {
      log(pair.id, 'Could not save a recovery copy of $relPath: $e',
          SyncEventLevel.warn);
      return const VaultOutcome(VaultOutcomeStatus.failed);
    }
  }

  Future<void> markVaultEntryRestored(
    FolderPair pair,
    String entryId,
  ) async {
    final vlog = await _vaultLogFor(pair);
    await vlog.markRestored(entryId, DateTime.now());
  }

  /// Drops one vault catalog entry (used by [AppState.restoreVersion] after
  /// a successful restore, once that vaulted copy's bytes are live again).
  Future<void> removeVaultEntry(FolderPair pair, VaultLogEntry entry) async {
    final vlog = await _vaultLogFor(pair);
    await vlog.remove(entry);
  }

  /// Moves [relPath] into `.syncversions` before removing it from disk.
  ///
  /// Only falls back to `fs.delete` when an identical verified copy already
  /// exists in `.syncversions` (`VaultOutcomeStatus.deduplicated`). If vaulting
  /// fails or is rate-limited, the live file is left intact so destructive sync
  /// actions never silently cause permanent data loss.
  Future<({bool removed, VaultOutcome vault})> _removeDiskFileWithVault({
    required FolderPair pair,
    required String relPath,
    required VaultReason reason,
    String? sourcePeerId,
    IndexEntry? prior,
  }) async {
    final vault = await vaultBeforeDestructiveChange(
      pair: pair,
      relPath: relPath,
      reason: reason,
      sourcePeerId: sourcePeerId,
      prior: prior,
    );
    switch (vault.status) {
      case VaultOutcomeStatus.moved:
      case VaultOutcomeStatus.absent:
        return (removed: true, vault: vault);
      case VaultOutcomeStatus.deduplicated:
        await fs.delete(pair.localPath, relPath);
        return (removed: true, vault: vault);
      case VaultOutcomeStatus.rateLimited:
      case VaultOutcomeStatus.failed:
      case VaultOutcomeStatus.invalidPath:
        return (removed: false, vault: vault);
    }
  }

  Future<void> _pruneEmptyVaultDirsBestEffort(FolderPair pair) async {
    final cleaner = fs;
    if (cleaner is! VaultDirectoryCleaner) return;
    try {
      await (cleaner as VaultDirectoryCleaner)
          .pruneEmptyVaultDirs(pair.localPath);
    } catch (_) {}
  }

  Future<VaultDeletionResult> deleteVaultEntries(
    FolderPair pair,
    Iterable<VaultLogEntry> requestedEntries,
  ) async {
    final activeRetention = _vaultRetentionTasks[pair.id];
    if (activeRetention != null) await activeRetention;

    final entries = requestedEntries.toList(growable: false);
    final vlog = await _vaultLogFor(pair);
    var deleted = 0;
    var missing = 0;
    var failed = 0;
    var reclaimedBytes = 0;

    for (final entry in entries) {
      if (!_isVaultPath(entry.vaultPath)) {
        failed++;
        log(pair.id, 'Manual cleanup rejected an invalid vault path',
            SyncEventLevel.warn);
        continue;
      }
      try {
        final stat = await fs.stat(pair.localPath, entry.vaultPath);
        if (stat == null) {
          missing++;
          await vlog.remove(entry);
          continue;
        }
        if (!await fs.delete(pair.localPath, entry.vaultPath)) {
          failed++;
          continue;
        }
        deleted++;
        reclaimedBytes += entry.sizeBytes;
        await vlog.remove(entry);
      } catch (e) {
        failed++;
        log(pair.id, 'Could not remove an archived version: $e',
            SyncEventLevel.warn);
      }
    }

    if (deleted > 0 || missing > 0) {
      await _pruneEmptyVaultDirsBestEffort(pair);
    }

    return VaultDeletionResult(
      requested: entries.length,
      deleted: deleted,
      missing: missing,
      failed: failed,
      reclaimedBytes: reclaimedBytes,
    );
  }

  Future<VaultRetentionResult> enforceVaultRetention(
    FolderPair pair, {
    DateTime? now,
  }) {
    final existing = _vaultRetentionTasks[pair.id];
    if (existing != null) return existing;
    late final Future<VaultRetentionResult> task;
    task = _runVaultRetention(pair, now: now).whenComplete(() {
      if (identical(_vaultRetentionTasks[pair.id], task)) {
        _vaultRetentionTasks.remove(pair.id);
      }
    });
    _vaultRetentionTasks[pair.id] = task;
    return task;
  }

  Future<VaultRetentionResult> _runVaultRetention(
    FolderPair pair, {
    DateTime? now,
  }) async {
    final vlog = await _vaultLogFor(pair);
    final entries = await vlog.allForMaintenance();
    final cutoff = (now ?? DateTime.now()).toUtc().subtract(vaultRetention);
    final survivors = <VaultLogEntry>[];
    var expired = 0;
    var deleted = 0;
    var missing = 0;
    var failed = 0;

    for (final entry in entries) {
      if (!entry.timestamp.toUtc().isBefore(cutoff)) {
        survivors.add(entry);
        continue;
      }
      expired++;
      if (!_isVaultPath(entry.vaultPath)) {
        failed++;
        survivors.add(entry);
        log(pair.id, 'Retention rejected an invalid vault path',
            SyncEventLevel.warn);
        continue;
      }
      try {
        final stat = await fs.stat(pair.localPath, entry.vaultPath);
        if (stat == null) {
          missing++;
          continue;
        }
        if (await fs.delete(pair.localPath, entry.vaultPath)) {
          deleted++;
        } else {
          failed++;
          survivors.add(entry);
        }
      } catch (e) {
        failed++;
        survivors.add(entry);
        log(pair.id, 'Could not remove an expired version: $e',
            SyncEventLevel.warn);
      }
    }
    await vlog.replaceAll(survivors);
    if (deleted > 0 || missing > 0 || survivors.isEmpty) {
      await _pruneEmptyVaultDirsBestEffort(pair);
    }
    return VaultRetentionResult(
      expired: expired,
      deleted: deleted,
      missing: missing,
      failed: failed,
    );
  }

  bool _isVaultPath(String path) {
    final normalized = path.replaceAll('\\', '/');
    if (normalized.startsWith('/') ||
        RegExp(r'^[A-Za-z]:').hasMatch(normalized)) {
      return false;
    }
    final parts = normalized.split('/');
    if (parts.isEmpty || parts.first != '.syncversions') return false;
    return !parts.any((part) => part == '..');
  }

  bool _isSafeRelativePath(String path) => isSyncableRelativePath(path);

  Future<void> _enforceVaultRetentionBestEffort(FolderPair pair) async {
    try {
      await enforceVaultRetention(pair);
    } catch (e) {
      log(pair.id, 'Version retention cleanup failed: $e', SyncEventLevel.warn);
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    for (final id in _watchers.keys.toList()) {
      await stopPair(id);
    }
    // Phase 0.1 / 0.5: cancel the periodic reconcile + backup timers.
    for (final t in _periodicTimers.values) {
      t.cancel();
    }
    _periodicTimers.clear();
    _backupTimer?.cancel();
    _backupTimer = null;
    // V2: release any block sinks / serve streams still outstanding (e.g. a
    // serve loop spawned for a peer whose pair had no local watcher, or one
    // still draining when dispose was called). stopPair covers the per-pair
    // case; this is the whole-engine sweep so nothing leaks a handle or tries
    // to session.send after the engine is gone.
    for (final sink in _blockSinks.values.toList()) {
      sink.close();
    }
    _blockSinks.clear();
    for (final ctrl in _serveStreams.values.toList()) {
      await ctrl.close();
    }
    _serveStreams.clear();
    _recentVaultTimes.clear();
    await _stateController.close();
    await _eventController.close();
  }

  void log(String pairId, String msg, SyncEventLevel level) {
    if (_disposed) return;
    final e = SyncEvent(DateTime.now(), pairId, msg, level);
    _events.insert(0, e);
    if (_events.length > 500) _events.removeRange(500, _events.length);
    _eventController.add(e);
  }

  void _setStatus(String pairId, String s) {
    final st = _states[pairId];
    if (st == null) return;
    st.status = s;
    _stateController.add(st);
  }

  void _emitProgress(PairSyncState state) {
    if (_disposed) return;
    final now = DateTime.now();
    final prior = _lastProgressEmit[state.pairId];
    if (prior != null &&
        now.difference(prior) < const Duration(milliseconds: 100)) {
      return;
    }
    _lastProgressEmit[state.pairId] = now;
    _stateController.add(state);
  }

  Future<void> _onLocalChange(FolderPair pair) async {
    log(pair.id, 'Local change detected', SyncEventLevel.info);
    final session = registry.openSessionFor(pair.peerDeviceId ?? '');
    if (session == null || !session.isLinkReady) {
      _setStatus(pair.id, 'Waiting for peer');
      return;
    }
    await requestReconcile(pair,
        session: session, reason: ReconcileReason.localChange);
  }

  /// Called by the app layer when a session becomes available.
  ///
  /// Step 2 fix: take ownership of incoming messages by setting
  /// `session.onMessage` — a synchronous reassignment. There is no
  /// "subscribe after publish" race because the codec has exactly one
  /// callback slot and we are now it. Every subsequent message flows
  /// straight into `_handlePeerMessage` with zero drop window.
  ///
  /// Start the adaptive heartbeat. Desktop detects a fully silent peer in
  /// about 45 seconds; Android uses a one-minute idle probe to reduce radio
  /// wakeups, while authenticated reconnect takeover handles Doze-delayed
  /// timers.
  void onPeerConnected(PeerSession session) {
    Diag.session('session_established',
        peer: session.peer.deviceId, session: session.generation);
    // Take ownership of this session's incoming messages.
    session.onMessage = (msg) => _handlePeerMessage(session, msg);
    session.onError = (e) {
      final currentGen = registry.generationOf(session.peer.deviceId);
      if (currentGen != null && currentGen != session.generation) {
        Diag.session('stale_session_error',
            peer: session.peer.deviceId,
            session: session.generation,
            fields: {'currentGen': currentGen, 'error': e.toString()});
        return;
      }
      log('', 'Session error (${session.peer.deviceId}): $e',
          SyncEventLevel.error);
    };
    session.onDone = () {
      final currentGen = registry.generationOf(session.peer.deviceId);
      if (currentGen != null && currentGen != session.generation) {
        Diag.session('stale_socket_done',
            peer: session.peer.deviceId,
            session: session.generation,
            fields: {'currentGen': currentGen});
        return;
      }
      // socket.done fired (clean close, crash, or network drop). The bye
      // message path handles intentional disconnects faster; this is the
      // fallback for everything else.
      log('', 'Socket closed for ${session.peer.deviceId}',
          SyncEventLevel.warn);
    };
    // Heartbeat: drop the session if the peer stops responding.
    //
    // Generation guard: a heartbeat death-notice is asynchronous (it fires
    // from an adaptive Timer after the session has stayed silent). By the
    // time it fires,
    // a NEW session for this peer may already be live (reconnect). The guard
    // compares the generation of the session that died against the registry's
    // current generation for this peer — if they differ, the dead session
    // was already superseded and we must NOT close its replacement.
    final deadGen = session.generation;
    final peerId = session.peer.deviceId;
    session.startHeartbeat(onDead: () {
      if (registry.generationOf(peerId) != deadGen) {
        Diag.session('gen_mismatch',
            peer: peerId,
            session: deadGen,
            fields: {'currentGen': registry.generationOf(peerId)});
        return; // this session was superseded — leave the new one alone
      }
      log('', 'Heartbeat timeout for $peerId — closing', SyncEventLevel.warn);
      session.close();
    });
  }

  void _onPeerLinkReady(PeerSession session) {
    log('', 'Connected to ${session.peer.name} (${session.peer.deviceId})',
        SyncEventLevel.info);

    // Reconcile only pairs assigned to this exact device. A connection from a
    // different paired device must not alter statuses or exchange indexes for
    // unrelated folder pairs.
    for (final pair in config.folderPairs) {
      if (pair.peerDeviceId != session.peer.deviceId) continue;
      requestReconcile(pair,
          session: session, reason: ReconcileReason.peerConnected);
    }
    // Phase 0.2: a peer just came online: restore the snappy watcher cadence
    // for every pair bound to it, so a real edit is caught quickly.
    _setWatcherBackoffForPeer(session.peer.deviceId, online: true);
  }

  void onPeerDisconnected(String deviceId) {
    log('', 'Peer disconnected ($deviceId)', SyncEventLevel.warn);
    for (final pair in config.folderPairs) {
      if (pair.peerDeviceId != deviceId) continue;
      _setStatus(pair.id, 'Peer offline');
    }
    // Phase 0.2: the peer went offline — stretch that peer's watchers back to
    // the slow cadence (nothing to sync toward right now). Idempotent and safe:
    // when the last peer for a pair leaves, the watcher slows; the next connect
    // speeds it up again.
    _setWatcherBackoffForPeer(deviceId, online: false);
  }

  /// Flip the watcher cadence for every pair bound to [deviceId] (Roadmap
  /// Phase 0.2 + Battery-Saver Polish). Local filesystems use 4s/30s. Android
  /// SAF uses provider events, one 4h fallback while online (8h in battery
  /// saver), and neither provider observation nor periodic traversal while
  /// offline; reconnect itself performs the catch-up scan and re-arms events.
  ///
  /// Safe against partial states: a pair whose peer matches [deviceId] but has
  /// no watcher yet is a no-op, as is a watcher whose interval is already the
  /// target (see [FolderWatcher.setInterval]).
  void _setWatcherBackoffForPeer(String deviceId, {required bool online}) {
    final target = online ? _onlineInterval : _offlineInterval;
    for (final pair in config.folderPairs) {
      if (pair.peerDeviceId != deviceId) continue;
      final watcher = _watchers[pair.id];
      if (watcher == null) continue;
      if (fs.isAndroidSAF) {
        watcher.setProviderEventsEnabled(online);
      }
      watcher.setInterval(target);
    }
  }

  // ---- Phase 1 pause/quit (background survival) ----------------------------
  //
  // Pause is an idle-only stop: in-flight transfers finish, but no NEW
  // reconcile starts while paused. Resume immediately kicks a reconcile on
  // every live pair so any drift accumulated during the pause is caught up.

  /// Pause all sync activity (Roadmap Phase 1). Future [reconcile] calls
  /// return immediately until [resumeSync] is called. Serving inbound block
  /// requests is unaffected — a paused device still honors a peer's pull.
  void pauseSync() {
    if (_paused) return;
    _paused = true;
    log('', 'Sync paused', SyncEventLevel.info);
    for (final pair in config.folderPairs) {
      _setStatus(pair.id, 'Paused');
    }
  }

  /// Resume sync activity after [pauseSync]. Kicks a reconcile on every pair
  /// with a live session so any drift accrued while paused is caught up.
  void resumeSync() {
    if (!_paused) return;
    _paused = false;
    log('', 'Sync resumed', SyncEventLevel.info);
    for (final pair in config.folderPairs) {
      final peerId = pair.peerDeviceId;
      final session = peerId == null ? null : registry.openSessionFor(peerId);
      if (session != null && session.isLinkReady) {
        requestReconcile(pair,
            session: session, reason: ReconcileReason.manual);
      } else {
        _setStatus(pair.id, 'Idle');
      }
    }
  }

  /// Cancel in-flight sync work owned by a session that's being torn down
  /// (user disconnect, socket drop, or replacement by a newer session).
  ///
  /// Closes block-fetch sinks and serve streams so in-flight transfers unwind
  /// cleanly and the replacement session can reconcile immediately.
  void onPeerSessionLost(String peerDeviceId) {
    final affectedPairs = config.folderPairs
        .where((p) => p.peerDeviceId == peerDeviceId)
        .map((p) => p.id)
        .toSet();
    if (affectedPairs.isEmpty) return;

    // Close block sinks so any in-flight fetchFileBlockLevel's `next()`
    // returns null → it throws StateError → _processNeeds' catch logs + moves
    // on → `scanning` clears via reconcile's finally.
    // Closing serve streams ends any serveFileBlockLevel we're running for the
    // peer. We also drop _peerLive so the next reconcile re-issues an
    // indexRequest against the fresh session instead of diffing against a
    // snapshot from the dead one (and _peerSeq is reset so a re-request
    // starts from 0 if we never confirmed an apply on the new session).
    final blockKeys = _blockSinks.keys
        .where((k) => affectedPairs.any((p) => k.startsWith('$p|')))
        .toList();
    for (final key in blockKeys) {
      _blockSinks.remove(key)?.close();
    }
    final serveKeys = _serveStreams.keys
        .where((k) => affectedPairs.any((p) => k.startsWith('$p|')))
        .toList();
    for (final key in serveKeys) {
      _serveStreams.remove(key)?.close();
    }
    for (final pairId in affectedPairs) {
      _peerLive.remove(pairId);
      _completePeerSnapshots.remove(pairId);
      _peerBaselineStarted.remove(pairId);
    }
    _incompleteSent.removeWhere((k) =>
        affectedPairs.any((p) => k.endsWith('|$p')) &&
        k.startsWith('$peerDeviceId|'));
    _peerSeq.removeWhere((k, _) =>
        affectedPairs.any((p) => k.endsWith('|$p')) &&
        k.startsWith('$peerDeviceId|'));
    _sentSeq.removeWhere((k, _) =>
        affectedPairs.any((p) => k.endsWith('|$p')) &&
        k.startsWith('$peerDeviceId|'));

    // Phase 3a: cancel any in-flight ad-hoc file offers for this peer.
    // AdHocFileSend.onSessionLost closes their sinks/streams so the receive
    // and serve coroutines terminate cleanly without lingering memory.
    adHocSend?.onSessionLost(peerDeviceId);

    Diag.session('session_lost',
        peer: peerDeviceId, fields: {'pairs': affectedPairs.length});
  }

  // ---- Reconciliation ----------------------------------------------------

  /// Request a reconciliation pass for [pair] with typed [reason].
  ///
  /// Coalesces redundant requests when a scan is active, but queues one
  /// follow-up pass if [reason] represents potential new state (e.g. local edit,
  /// peer index change, replacement session). Periodic safety ticks do not loop.
  Future<void> requestReconcile(
    FolderPair pair, {
    PeerSession? session,
    required ReconcileReason reason,
  }) async {
    if (_disposed) return;
    if (session != null && !_sessionOwnsPair(session, pair)) {
      Diag.log(
        'pair_session_mismatch',
        peer: session.peer.deviceId,
        pairId: pair.id,
        fields: {'expectedPeer': pair.peerDeviceId, 'reason': reason.name},
      );
      return;
    }
    final st = _states[pair.id] ??= PairSyncState(pairId: pair.id);
    if (st.scanning) {
      // If a replacement session arrived during an active reconcile, record it.
      final activeSession = _activeReconcileSessions[pair.id];
      if (session != null &&
          session.isLinkReady &&
          !identical(activeSession, session)) {
        final pending = _pendingReconcileReasons.putIfAbsent(
            pair.id, () => <ReconcileReason>{});
        pending.add(ReconcileReason.replacementSession);
        Diag.log('reconcile_queued',
            pairId: pair.id,
            fields: {'reason': ReconcileReason.replacementSession.name});
        return;
      }

      // If reason represents new state, queue one follow-up pass.
      if (reason != ReconcileReason.periodicSafetyNet) {
        final pending = _pendingReconcileReasons.putIfAbsent(
            pair.id, () => <ReconcileReason>{});
        pending.add(reason);
        Diag.log('reconcile_queued',
            pairId: pair.id, fields: {'reason': reason.name});
      }
      return;
    }

    // Phase 1 pause: don't START a new reconcile while paused.
    if (_paused) {
      st.status = 'Paused';
      if (!_disposed) _stateController.add(st);
      return;
    }

    st.scanning = true;
    _activeReconcileSessions[pair.id] = session;
    st.status = 'Scanning';
    _stateController.add(st);
    Diag.log('reconcile_started',
        pairId: pair.id, fields: {'reason': reason.name});

    try {
      await _reconcileV2(pair, session, st);
    } catch (e) {
      st.status = 'Error';
      log(pair.id, 'Sync error: $e', SyncEventLevel.error);
    } finally {
      st.scanning = false;
      st.transferring = false;
      _activeReconcileSessions.remove(pair.id);
      if (!_disposed) _stateController.add(st);

      final pendingReasons = _pendingReconcileReasons.remove(pair.id);
      if (pendingReasons != null &&
          pendingReasons.isNotEmpty &&
          !_disposed &&
          !_paused &&
          config.folderPairs.any((p) => p.id == pair.id)) {
        final peerId = pair.peerDeviceId;
        final currentSession =
            peerId == null ? null : registry.openSessionFor(peerId);
        final nextReason =
            pendingReasons.contains(ReconcileReason.replacementSession)
                ? ReconcileReason.replacementSession
                : pendingReasons.first;
        Diag.log('reconcile_drained',
            pairId: pair.id, fields: {'reason': nextReason.name});
        Future.microtask(() {
          if (!_disposed &&
              !_paused &&
              config.folderPairs.any((p) => p.id == pair.id)) {
            unawaited(requestReconcile(
              pair,
              session: currentSession,
              reason: nextReason,
            ));
          }
        });
      }
    }
  }

  /// Backward-compatible forwarder for [requestReconcile] with [ReconcileReason.manual].
  Future<void> reconcile(FolderPair pair, PeerSession? session) {
    return requestReconcile(pair,
        session: session, reason: ReconcileReason.manual);
  }

  // ---- Reconciliation (REDESIGN.md Phase 2) -----------------------------
  //
  // The V2 reconcile is transport-driven and stateless across reconnects:
  //   - The Index DB is the durable source of truth (no per-reconcile rebuild).
  //   - We ADVERTISE our delta once per reconcile (IndexUpdate past the peer's
  //     watermark) instead of exchanging full manifests every time. This kills
  //     the legacy manifest race (flaw #1) structurally.
  //   - Needs are derived by sha comparison (Phase 4 will use version vectors).
  //   - Fetches are block-level with terminal-error semantics — one
  //     Response{error} drops the file from the queue, no retry storm (flaw #2).
  //
  // No 15s manifest-timeout await, no "last synced" snapshot, no
  // generation-guarded waiters: every V2 frame either applies to the DB
  // (idempotent via sequence) or routes to a keyed sink. Reconnect = "send me
  // past my watermark", answered by the peer's stored Index DB — no rebuild.

  /// V2 reconcile. [st] is the pair's state (already `scanning = true`, set by
  /// the [reconcile] wrapper). The wrapper's finally clears `scanning`, so this
  /// method must NOT clear it itself — only set human-readable status.
  Future<void> _reconcileV2(
    FolderPair pair,
    PeerSession? session,
    PairSyncState st,
  ) async {
    final db = await _indexDbFor(pair);

    // 1. Scan local → DB. upsertLocal/markDeletedLocal are no-ops on unchanged
    //    files, so this burns no sequence on an idle folder (the key invariant
    //    that keeps a no-op reconcile from re-advertising the whole folder).
    // 1. Delete-propagation sweep (Bug #6). Runs FIRST, before the scan, so a
    //    tombstoned file still on disk is removed before the scanner can see its
    //    bytes and re-live the row. (A tombstone with localSha='' and bytes on
    //    disk would otherwise be re-resurrected by upsertLocal.) This also
    //    cleans the pre-fix backlog of orphan files whose tombstones were stored
    //    by the old Phase 2 path. Idempotent — fs.stat returns null once the file
    //    is gone, so subsequent passes are no-ops.
    await _propagateRemoteDeletes(pair);

    // A mirror replica has no local authorship. Once a complete source index
    // is available, compare the source with the real bytes on disk, overwrite
    // drift, and remove replica-only files. While offline (or while a paged
    // source index is incomplete), never guess that absent paths were deleted.
    if (pair.direction == SyncDirection.mirrorFromPeer) {
      if (session == null) {
        st.lastSyncedAt = DateTime.now();
        st.status = _idleStatus(pair.id, fallback: 'Idle (no peer)');
        _stateController.add(st);
        return;
      }
      if (!_completePeerSnapshots.contains(pair.id)) {
        final peerKey = _peerKey(session.peer.deviceId, pair.id);
        session.send({
          't': Msg.indexRequest,
          'pairId': pair.id,
          'fromSequence': _peerSeq[peerKey] ?? 0,
        });
        st.status = 'Requesting authoritative index';
        _stateController.add(st);
        return;
      }
      await _processNeeds(pair, session, db, st);
      return;
    }

    // An authoritative mirror source must never read "folder unreachable"
    // (unmounted drive, renamed/moved folder) as "every file was deleted".
    // Leave the Index DB untouched and skip the scan until the folder is back.
    if (pair.direction == SyncDirection.mirrorToPeer) {
      final checker = fs;
      if (checker is RootAvailabilityChecker &&
          !await (checker as RootAvailabilityChecker)
              .rootAvailable(pair.localPath)) {
        st.status = 'Source folder unavailable';
        st.progress = null;
        _stateController.add(st);
        log(
          pair.id,
          'Mirror source folder is unavailable; scan skipped so the replica '
          'is left untouched',
          SyncEventLevel.warn,
        );
        return;
      }
    }

    // 2. Scan local → DB. upsertLocal/markDeletedLocal are no-ops on unchanged
    //    files, so this burns no sequence on an idle folder (the key invariant
    //    that keeps a no-op reconcile from re-advertising the whole folder).
    final scan = await heavyWorkScheduler.runScan(() => _scanner.scan(
          fs: fs,
          db: db,
          rootPath: pair.localPath,
          deviceId: deviceId,
          batchListWithStat: batchListWithStat,
          hashFileOverride: hashFileOverride,
          hashFileWithBlocksOverride: hashFileWithBlocksOverride,
          ignoreGlobs: pair.ignoreGlobs,
          ignoreExtensions: pair.ignoreExtensions,
          maxFileSizeBytes: pair.maxFileSizeBytes,
          onDiskSignature: _watchers[pair.id]?.seedSignature,
          authoritative: pair.direction == SyncDirection.mirrorToPeer,
          recordTombstones: pair.direction.sendsChanges,
          emptyListingRecheckDelay: emptyListingRecheckDelay,
        ));
    _scannedPairs.add(pair.id);
    if (scan.changed.isNotEmpty) {
      _localGeneration[pair.id] = (_localGeneration[pair.id] ?? 0) + 1;
    }
    if (scan.blockedDeletionCount > 0) {
      _localDeletionHolds[pair.id] = scan.blockedDeletionCount;
      _localDeletionHoldPaths[pair.id] = scan.blockedDeletionPaths.toSet();
      log(
        pair.id,
        'Safety hold: blocked ${scan.blockedDeletionCount} suspected '
        'mass deletion(s) from this scan',
        SyncEventLevel.warn,
      );
    } else {
      _localDeletionHolds.remove(pair.id);
      _localDeletionHoldPaths.remove(pair.id);
    }
    await _refreshPendingApprovalBacklog(pair, diskPaths: scan.seenDiskPaths);

    if (session == null) {
      // No peer: the DB is now current. Needs/fetch can't run without a peer.
      st.lastSyncedAt = DateTime.now();
      st.status = _idleStatus(pair.id, fallback: 'Idle (no peer)');
      _stateController.add(st);
      log(pair.id, 'V2 scan complete (${scan.changed.length} changed), no peer',
          SyncEventLevel.info);
      return;
    }

    // 2. Advertise our delta to the peer. `_sentSeq` records the watermark
    //    we've already told THIS peer about, so this is usually a small (often
    //    empty) IndexUpdate. On the very first exchange the watermark is 0 and
    //    the peer treats it as a full Index.
    if (pair.direction.sendsChanges) {
      await _advertiseDelta(pair, session, db);
    }

    // Send-only and authoritative-mirror sources never need or apply a peer
    // index. Their local tree remains the sole source of outgoing truth.
    if (!pair.direction.receivesChanges) {
      st.lastSyncedAt = DateTime.now();
      st.status = _idleStatus(pair.id);
      st.progress = null;
      _stateController.add(st);
      return;
    }

    // 3. If we don't yet have the peer's live snapshot for this pair, ask for
    //    it. Needs can't be computed without it, and fetch can't run without
    //    needs. The peer's `indexRequest` handler replies with an `index`/
    //    `indexUpdate` frame; that handler computes needs + fetches. So this
    //    reconcile ends here — work resumes when the index arrives.
    final peerKey = _peerKey(session.peer.deviceId, pair.id);
    if (!_peerLive.containsKey(pair.id)) {
      session.send({
        't': Msg.indexRequest,
        'pairId': pair.id,
        'fromSequence': _peerSeq[peerKey] ?? 0,
      });
      st.status = 'Requesting peer index';
      _stateController.add(st);
      Diag.log('v2_index_request',
          peer: session.peer.deviceId, pairId: pair.id);
      return;
    }

    // 4. We have a peer snapshot → compute needs and fetch. This is the only
    //    step that moves bytes in this reconcile; the advertise above let the
    //    peer compute ITS needs symmetrically.
    await _processNeeds(pair, session, db, st);
  }

  /// Send an `indexUpdate` carrying every local row past the watermark we've
  /// already advertised to this peer. Updates [_sentSeq] to the new watermark
  /// (the DB's max sequence) on success. Empty deltas are still sent so the
  /// peer learns we're alive and can correlate — but a peer receiving an empty
  /// IndexUpdate just advances its watermark and does nothing else.
  Future<void> _advertiseDelta(
    FolderPair pair,
    PeerSession session,
    IndexDb db,
  ) async {
    final peerKey = _peerKey(session.peer.deviceId, pair.id);
    final isFirstAdvertise = !_sentSeq.containsKey(peerKey);
    final fromSeq = _sentSeq[peerKey] ?? 0;
    final complete = _indexComplete(pair);
    // A peer we previously answered with `complete: false` needs one more
    // frame (even an empty one) now that the index is final.
    final sendEmpty =
        isFirstAdvertise || (complete && _incompleteSent.contains(peerKey));
    // Only advertise rows WE wrote — rows from applyRemote belong to the peer
    // and re-advertising them is wasteful.
    final result = await _sendIndexDeltaFromDb(
      session,
      pair.id,
      db,
      fromSeq,
      sendEmpty: sendEmpty,
      complete: complete,
    );
    final maxSeq = result.maxSequence;
    _sentSeq[peerKey] = maxSeq;
    if (complete) _incompleteSent.remove(peerKey);
    if (result.sent == 0 && !isFirstAdvertise) return;
    Diag.log('v2_advertise',
        peer: session.peer.deviceId,
        pairId: pair.id,
        fields: {'sent': result.sent, 'fromSeq': fromSeq, 'toSeq': maxSeq});
  }

  /// An authoritative mirror source may only call its index `complete` once
  /// the folder has been scanned in this process; before that the Index DB can
  /// be empty or stale and must not be read as "the source has no files".
  bool _indexComplete(FolderPair pair) =>
      pair.direction != SyncDirection.mirrorToPeer ||
      _scannedPairs.contains(pair.id);

  Future<_IndexSendResult> _sendIndexDeltaFromDb(
    PeerSession session,
    String pairId,
    IndexDb db,
    int fromSequence, {
    required bool sendEmpty,
    required bool complete,
  }) async {
    List<IndexEntry>? pending;
    var sent = 0;
    var maxSequence = fromSequence;
    await for (final page
        in db.changesSinceLocalPages(fromSequence, deviceId)) {
      if (pending != null) {
        await _sendIndexPage(
            session, pairId, pending, fromSequence, true, complete);
        sent += pending.length;
        maxSequence = pending.last.sequence;
      }
      pending = page;
    }
    if (pending != null) {
      await _sendIndexPage(
          session, pairId, pending, fromSequence, false, complete);
      sent += pending.length;
      maxSequence = pending.last.sequence;
    } else {
      if (sendEmpty) {
        await session.sendAsync({
          't': Msg.indexUpdate,
          'pairId': pairId,
          'folderId': pairId,
          'entries': const <Map<String, dynamic>>[],
          'fromSequence': fromSequence,
          'more': false,
          'complete': complete,
        });
      }
      maxSequence = await db.maxSequence();
    }
    return _IndexSendResult(sent, maxSequence);
  }

  Future<void> _sendIndexPage(
    PeerSession session,
    String pairId,
    List<IndexEntry> entries,
    int fromSequence,
    bool more,
    bool complete,
  ) =>
      session.sendAsync({
        't': Msg.indexUpdate,
        'pairId': pairId,
        'folderId': pairId,
        'entries': entries.map((entry) => entry.toJson()).toList(),
        'fromSequence': fromSequence,
        'more': more,
        'complete': complete,
      });

  /// Compute needs from the live snapshots and fetch each one block-by-block.
  /// A [TerminalFetchError] (peer's source file vanished) drops that one file
  /// from the queue without retry — the next IndexUpdate re-adds it if the file
  /// reappears (REDESIGN.md §(5), kills flaw #2).
  Future<void> _processNeeds(
    FolderPair pair,
    PeerSession session,
    IndexDb db,
    PairSyncState st,
  ) async {
    // Use localSnapshot (not liveSnapshot) so that rows we haven't fetched yet
    // are excluded from "what WE have": a freshly-applied peer entry has
    // localSha == '' and no local counter, so localSnapshot keeps it out and
    // indexDiff correctly needs it. Once we fetch it, confirmLocalObservation
    // stamps localSha and the row enters localSnapshot — indexDiff then sees
    // mineDiskSha == peer.sha256 and skips it (Bug #8: before localSnapshot
    // also admitted localSha-confirmed rows, a fetched file stayed excluded
    // forever because a pure fetch never adds our counter, so it was re-
    // fetched every reconcile — the WAL-churn / watcher loop).
    final peerLive = (_peerLive[pair.id]?.values ?? const <IndexEntry>[])
        .where((e) => !matchesIgnoreRule(
              e.relPath,
              sizeBytes: e.size,
              globs: pair.ignoreGlobs,
              extensions: pair.ignoreExtensions,
              maxFileSizeBytes: pair.maxFileSizeBytes,
            ))
        .toList(growable: false);
    late final List<IndexEntry> localLive;
    late final List<Need> needs;
    var removedReplicaFiles = 0;
    if (pair.direction == SyncDirection.mirrorFromPeer) {
      for (final source in peerLive) {
        await db.applyMirrorSource(source);
      }
      final mirror = await _inspectMirrorReplica(pair, db, peerLive);
      removedReplicaFiles = mirror.removedReplicaFiles;
      localLive = await db.localSnapshot(deviceId);
      needs = mirror.needs;
    } else {
      localLive = await db.localSnapshot(deviceId);
      final localTombstones = await db.tombstones();
      needs = indexDiff(
        localLive: localLive,
        peerLive: peerLive,
        localTombstones: localTombstones,
      );
    }
    if (needs.isEmpty) {
      st.lastSyncedAt = DateTime.now();
      st.status = _idleStatus(pair.id);
      st.progress = null;
      _stateController.add(st);
      log(
          pair.id,
          pair.direction == SyncDirection.mirrorFromPeer
              ? 'Mirror in sync (${peerLive.length} files, '
                  '$removedReplicaFiles replica-only file(s) removed)'
              : 'V2 in sync (${localLive.length} files)',
          SyncEventLevel.info);
      return;
    }

    final deferred = session.isBandwidthConstrained
        ? needs
            .where((need) => need.peer.size > bluetoothLargeTransferLimitBytes)
            .toList(growable: false)
        : const <Need>[];
    final transferable = deferred.isEmpty
        ? needs
        : needs
            .where((need) => need.peer.size <= bluetoothLargeTransferLimitBytes)
            .toList(growable: false);
    if (transferable.isEmpty) {
      st.status = 'Bluetooth · ${deferred.length} large file(s) paused';
      st.progress = null;
      _stateController.add(st);
      log(
        pair.id,
        'Bluetooth deferred ${deferred.length} file(s) larger than 10 MiB',
        SyncEventLevel.info,
      );
      return;
    }

    st.transferring = true;
    st.progress = 0;
    _stateController.add(st);
    final transferLease = await heavyWorkScheduler.acquireTransfer();
    _beginTransfer(); // Phase 0.4: hold a wake lock only while bytes move
    var done = 0;
    var completed = 0;
    var failures = 0;
    final total = transferable.length;
    try {
      for (final need in transferable) {
        // Skip if this direction never pulls. sendOnly = push only; receiveOnly
        // = pull only; twoWay = both. (Push happens implicitly: our advertise
        // above lets the peer compute its own need for the same file.)
        if (!pair.direction.receivesChanges) break;
        try {
          if (pair.direction != SyncDirection.mirrorFromPeer) {
            final currentRow = await db.get(need.relPath);
            if (currentRow != null && currentRow.deleted) {
              final canHeal = (!pair.direction.sendsChanges &&
                      currentRow.version.countFor(deviceId) > 0) ||
                  !currentRow.version.dominatesEq(need.peer.version);
              if (!canHeal) {
                _peerLive[pair.id]?.remove(need.relPath);
                continue;
              }
              await db.applyRemote(
                need.peer,
                allowLocalTombstoneOverride: !pair.direction.sendsChanges,
                localDeviceId: deviceId,
              );
              final refreshed = await db.get(need.relPath);
              if (refreshed != null && refreshed.deleted) {
                _peerLive[pair.id]?.remove(need.relPath);
                continue;
              }
            }
          }
          log(pair.id, 'V2 fetching ${need.relPath}', SyncEventLevel.info);
          String? existingDiskSha;
          final sha = await fetchFileBlockLevel(
            fs: fs,
            rootPath: pair.localPath,
            relPath: need.relPath,
            expectedSize: need.peer.size,
            expectedSha: need.peer.sha256,
            blockHashes: need.peer.blockHashes,
            sendRequest: (req) =>
                _sendBlockRequest(session, pair.id, need.relPath, req),
            pipelineDepth:
                session.isBandwidthConstrained ? 1 : _syncPipelineDepth,
            onProgress: (recv, tot) {
              st.progress = total == 0 ? null : (done + recv / tot) / total;
              _emitProgress(st);
            },
            shouldVault: () async {
              final existingStat = await fs.stat(pair.localPath, need.relPath);
              if (existingStat == null) return false;
              final guard = await _checkVaultGuards(
                  pair, need.relPath, existingStat.size);
              existingDiskSha = guard.diskSha;
              return guard.skipStatus == null;
            },
            // Roadmap Phase 6.4 (version-restore) — best-effort, fire-and-
            // forget (same unawaited pattern already used elsewhere in this
            // file): a slow or failed catalog write must never hold up the
            // transfer this callback fires from the middle of.
            onVaulted: (vaultPath, oldSizeBytes) {
              _recordVaultActivity(pair.id, need.relPath);
              unawaited(
                _vaultLogFor(pair).then(
                  (vlog) => vlog.record(VaultLogEntry(
                    relPath: need.relPath,
                    vaultPath: vaultPath,
                    timestamp: DateTime.now(),
                    sizeBytes: oldSizeBytes,
                    reason: need.reason == NeedReason.concurrentPeerWins
                        ? VaultReason.conflictReplacement
                        : VaultReason.incomingOverwrite,
                    sourcePeerId: session.peer.deviceId,
                    originalSha256: existingDiskSha,
                  )),
                ),
              );
            },
          );
          // After a successful fetch the bytes on disk are guaranteed to hash to
          // `sha` (fetchFileBlockLevel verified the whole-file sha before
          // returning). Record that as a CONFIRMED on-disk observation: stamp
          // localSha so the next scanner pass sees disk == baseline and does NOT
          // mistake the just-fetched bytes for a local edit (which would bump a
          // spurious version and feed the re-advertise loop). This never bumps
          // the version — the authoritative sha already matches (the peer
          // advertised it and we just verified it).
          // Do not commit sync state from the transfer result alone. A previous
          // regression allowed the transfer pipeline to return successfully while
          // the final rename was still not visible on disk. That leaves:
          //   DB: synced
          //   disk: only <file>.syncpart
          //
          // Manual sync fixes this because reconciliation runs again. Background
          // sync must not create this poisoned state.
          final finalStat = await fs.stat(pair.localPath, need.relPath);
          if (finalStat == null || finalStat.size != need.peer.size) {
            throw StateError(
              'Transfer completed but final file is not visible: ${need.relPath}',
            );
          }

          await db.confirmLocalObservation(
            relPath: need.relPath,
            sha: sha,
            size: finalStat.size,
            mtime: finalStat.mtime,
            remoteEntry: need.peer,
          );
          await transferReceipts?.upsert(TransferReceipt(
            receiptId:
                'sync-in:${pair.id}:${session.peer.deviceId}:${need.relPath}:$sha',
            correlationId: '${pair.id}:${need.relPath}:$sha',
            kind: TransferKind.folderSync,
            direction: TransferDirection.incoming,
            peerId: session.peer.deviceId,
            peerNameSnapshot: session.peer.name,
            pairId: pair.id,
            displayName: need.relPath,
            sizeBytes: need.peer.size,
            startedAt: DateTime.now(),
            completedAt: DateTime.now(),
            status: TransferStatus.completed,
            confirmation: TransferConfirmation.localVerified,
            localDestinationAvailable: true,
          ));
          completed++;
        } on TerminalFetchError catch (e) {
          // Peer's source is gone (or refused). Drop the need — DO NOT retry.
          // The file will be re-added by a future IndexUpdate if it reappears.
          log(pair.id, 'V2 drop ${need.relPath}: ${e.reason}',
              SyncEventLevel.warn);
          failures++;
        } catch (e) {
          // Non-terminal error (session died mid-fetch, hash mismatch, ...).
          // Log and move on; the next reconcile (reconnect / local change)
          // retries.
          log(pair.id, 'V2 fetch ${need.relPath} failed: $e',
              SyncEventLevel.error);
          failures++;
        } finally {
          // Release the per-file block sink regardless of outcome so a retry
          // opens a fresh one (no stale responses queued from the prior
          // attempt).
          _blockSinks.remove(_blockKey(pair.id, need.relPath))?.close();
        }
        done++;
        st.progress = total == 0 ? null : done / total;
        if (!_disposed) _stateController.add(st);
      }
    } finally {
      // Phase 0.4: release the wake lock the moment no fetch is in flight, so
      // Doze is free to take over on an idle folder.
      _endTransfer();
      transferLease.release();
    }
    st.transferring = false;
    st.progress = null;
    if (failures > 0) {
      st.status = 'Error';
    } else {
      if (deferred.isEmpty) st.lastSyncedAt = DateTime.now();
      st.status = deferred.isEmpty
          ? _idleStatus(pair.id)
          : 'Bluetooth · ${deferred.length} large file(s) paused';
    }
    if (!_disposed) _stateController.add(st);
    if (failures > 0) {
      log(
        pair.id,
        'V2 sync incomplete: $completed/$total fetched, '
        '$failures failed',
        SyncEventLevel.error,
      );
    } else {
      log(
        pair.id,
        'V2 synced: $completed/$total fetched'
        '${deferred.isEmpty ? '' : ', ${deferred.length} deferred on Bluetooth'}',
        SyncEventLevel.info,
      );
    }
  }

  /// Verify an authoritative mirror replica in one metadata traversal.
  ///
  /// A confirmed local SHA plus unchanged size+mtime is a durable witness that
  /// the bytes are unchanged, so steady-state reconciles never reread every
  /// file. If metadata changed, hash that file once and refresh its local
  /// fingerprint when it still matches the source. The same traversal removes
  /// replica-only files, avoiding a second full tree walk.
  Future<({List<Need> needs, int removedReplicaFiles})> _inspectMirrorReplica(
    FolderPair pair,
    IndexDb db,
    List<IndexEntry> sourceLive,
  ) async {
    final sourceByPath = <String, IndexEntry>{
      for (final source in sourceLive) source.relPath: source,
    };
    final fingerprints = await db.localFingerprints();
    final diskEntries = await _listMirrorReplicaWithStat(pair.localPath);
    final seenSourcePaths = <String>{};
    final needs = <Need>[];
    var removedReplicaFiles = 0;

    for (final diskEntry in diskEntries) {
      final relPath = diskEntry.relPath.replaceAll('\\', '/');
      if (!isSyncableRelativePath(relPath)) continue;
      if (matchesIgnoreRule(
        relPath,
        sizeBytes: diskEntry.size,
        globs: pair.ignoreGlobs,
        extensions: pair.ignoreExtensions,
        maxFileSizeBytes: pair.maxFileSizeBytes,
      )) {
        continue;
      }

      final source = sourceByPath[relPath];
      if (source == null) {
        // Files the source explicitly deleted are removed by the tombstone
        // sweep. Here only never-indexed, replica-only files are removed, and
        // an empty source index is never treated as authority to wipe them.
        if (sourceLive.isEmpty) continue;
        final removal = await _removeDiskFileWithVault(
          pair: pair,
          relPath: relPath,
          reason: VaultReason.peerDelete,
        );
        if (!removal.removed) {
          log(
            pair.id,
            'Deferred replica-only file removal for $relPath '
            '(recovery copy status: ${removal.vault.status.name})',
            SyncEventLevel.warn,
          );
          continue;
        }
        removedReplicaFiles++;
        log(pair.id, 'Removed replica-only file $relPath', SyncEventLevel.info);
        continue;
      }

      seenSourcePaths.add(relPath);
      if (diskEntry.size != source.size) {
        needs.add(Need(source, reason: NeedReason.peerVersionNewer));
        continue;
      }

      final fingerprint = fingerprints[relPath];
      if (fingerprint != null &&
          fingerprint.size == diskEntry.size &&
          fingerprint.mtime == diskEntry.mtime) {
        if (source.sha256.isNotEmpty && fingerprint.sha == source.sha256) {
          continue;
        }
        needs.add(Need(source, reason: NeedReason.peerVersionNewer));
        continue;
      }

      final localSha = await (hashFileOverride?.call(
            pair.localPath,
            relPath,
          ) ??
          hashFile(fs, pair.localPath, relPath));
      if (source.sha256.isEmpty || localSha != source.sha256) {
        needs.add(Need(
          source,
          reason: NeedReason.equalVersionDifferentDiskBytes,
        ));
      } else {
        await db.confirmLocalObservation(
          relPath: relPath,
          sha: localSha,
          size: diskEntry.size,
          mtime: diskEntry.mtime,
        );
      }
    }

    for (final source in sourceLive) {
      if (!seenSourcePaths.contains(source.relPath)) {
        needs.add(Need(source, reason: NeedReason.missingLocally));
      }
    }

    return (needs: needs, removedReplicaFiles: removedReplicaFiles);
  }

  Future<List<FileEntry>> _listMirrorReplicaWithStat(String rootPath) async {
    if (batchListWithStat != null) {
      return batchListWithStat!(rootPath);
    }
    final entries = <FileEntry>[];
    final paths = await fs.listFiles(rootPath);
    for (final relPath in paths) {
      final stat = await fs.stat(rootPath, relPath);
      if (stat != null) entries.add(stat);
    }
    return entries;
  }

  /// Reference-counted transfer tracking for the wake lock (Roadmap Phase 0.4).
  /// Each reconcile that moves bytes calls [_beginTransfer] before its loop and
  /// [_endTransfer] in a `finally`; the host callback fires only on the 0→1 and
  /// 1→0 transitions so a wake lock is held for the whole burst, not toggled
  /// per file.
  void _beginTransfer() {
    _activeTransferCount += 1;
    if (_activeTransferCount == 1) {
      onTransferState?.call(true);
    }
  }

  void _endTransfer() {
    if (_activeTransferCount == 0) return;
    _activeTransferCount -= 1;
    if (_activeTransferCount == 0) {
      onTransferState?.call(false);
    }
  }

  /// Hourly DB backup sweep (Roadmap Phase 0.5). Backs up every open Index DB
  /// to `<path>.bak` and compacts dead tombstone payloads. Idempotent and
  /// best-effort — a failure skips that step for that DB and logs, never
  /// interrupting sync.
  Future<void> backupAllDbs() async {
    for (final entry in _indexDbs.entries.toList(growable: false)) {
      final db = entry.value;
      try {
        await db.compactTombstonePayloads();
      } catch (e) {
        log(entry.key, 'Tombstone payload compaction failed: $e',
            SyncEventLevel.warn);
      }
      try {
        await db.backup();
      } catch (_) {
        // backup() already logged; swallow to keep the sweep going.
      }
    }
    for (final pair in config.folderPairs) {
      if (_watchers.containsKey(pair.id)) {
        await _enforceVaultRetentionBestEffort(pair);
      }
    }
  }

  /// Start the six-hour DB backup timer (Roadmap Phase 0.5). Called once after
  /// the engine is wired. Safe to call repeatedly — it replaces the timer.
  void startBackupTimer() {
    _backupTimer?.cancel();
    _backupTimer = Timer.periodic(const Duration(hours: 6), (_) {
      if (_disposed) return;
      backupAllDbs();
    });
  }

  /// Send one block `request` and await the matching `response`. Routes through
  /// the per-file [_BlockSink]: the `Msg.response` handler pushes into it, this
  /// pulls the next reply out. Returns null when the sink is closed (session
  /// lost / cancelled) so [fetchFileBlockLevel] throws StateError cleanly.
  Future<Map<String, dynamic>?> _sendBlockRequest(
    PeerSession session,
    String pairId,
    String name,
    Map<String, dynamic> req,
  ) async {
    final key = _blockKey(pairId, name);
    final sink = _blockSinks.putIfAbsent(key, () => _BlockSink());
    final frame = <String, dynamic>{
      ...req,
      't': Msg.request,
      'pairId': pairId,
      'folderId': pairId,
      'name': name,
    };
    final expectedOffset = (req['offset'] as num?)?.toInt();
    final response = sink.nextFor(expectedOffset);
    session.send(frame);
    return response;
  }

  String _peerKey(String peerId, String pairId) => '$peerId|$pairId';
  String _blockKey(String pairId, String name) => '$pairId|$name';

  /// Route an inbound `Msg.request` (a block fetch) into the serve loop for
  /// this (pair, file). The FIRST request for a file opens a fresh
  /// [StreamController] and spawns a [serveFileBlockLevel] that drains it;
  /// subsequent requests for the SAME file land in the same controller so the
  /// serve loop responds in request order (block_transfer.dart reads the file
  /// once and serves every block from the cache). Keying per-file (not per
  /// pair) keeps two concurrent fetches of different files from interleaving
  /// on one stream.
  ///
  /// The serve loop ends when the controller is closed ([stopPair] /
  /// [onPeerSessionLost] / session loss). Its `whenComplete` self-unregisters
  /// the entry, so no idle reaper is needed — the stream's natural end is the
  /// lifecycle bound.
  Future<void> _routeServeRequest(
    PeerSession session,
    FolderPair pair,
    Map<String, dynamic> req,
  ) async {
    if (_disposed) return;
    final name = req['name'] as String?;
    if (name == null || !isSyncableRelativePath(name)) {
      log(pair.id, 'Rejected unsafe block request path: $name',
          SyncEventLevel.warn);
      return;
    }
    final key = _blockKey(pair.id, name);
    var ctrl = _serveStreams[key];
    if (ctrl == null || ctrl.isClosed) {
      // Publish the request stream before the metadata lookup below. Multiple
      // pipelined requests can enter this method concurrently; storing the
      // controller first makes all of them converge on the same serve loop
      // instead of creating competing controllers and losing requests while
      // stat() is pending.
      ctrl = StreamController<Map<String, dynamic>>();
      _serveStreams[key] = ctrl;
      // Enqueue before awaiting metadata. Frame decoding invokes message
      // handlers concurrently, so later pipelined requests can arrive while
      // this await is suspended.
      ctrl.add(req);
      final sourceStat = await fs.stat(pair.localPath, name);
      var servedRecorded = false;
      // Spawn the serve loop. It owns the file cache for this fetch and
      // responds to each request. `respond` echoes the V2 envelope fields the
      // peer's _BlockSink correlates on (pairId/folderId/name) so a response
      // is self-describing on the wire.
      unawaited(
        serveFileBlockLevel(
          fs: fs,
          rootPath: pair.localPath,
          relPath: name,
          requests: ctrl.stream,
          respond: (resp) async {
            await session.sendAsync({
              ...resp,
              't': Msg.response,
              'pairId': pair.id,
              'folderId': pair.id,
              'name': name,
            });
            final offset = (resp['offset'] as num?)?.toInt() ?? 0;
            final length = (resp['length'] as num?)?.toInt() ?? 0;
            if (!servedRecorded &&
                resp['error'] == null &&
                sourceStat != null &&
                offset + length >= sourceStat.size) {
              servedRecorded = true;
              unawaited(transferReceipts?.upsert(TransferReceipt(
                    receiptId:
                        'sync-out:${pair.id}:${session.peer.deviceId}:$name:${sourceStat.mtime}',
                    correlationId: '${pair.id}:$name:${sourceStat.mtime}',
                    kind: TransferKind.folderSync,
                    direction: TransferDirection.outgoing,
                    peerId: session.peer.deviceId,
                    peerNameSnapshot: session.peer.name,
                    pairId: pair.id,
                    displayName: name,
                    sizeBytes: sourceStat.size,
                    startedAt: DateTime.now(),
                    completedAt: DateTime.now(),
                    status: TransferStatus.completed,
                    confirmation: TransferConfirmation.senderServed,
                  )) ??
                  Future<void>.value());
            }
          },
        ).whenComplete(() {
          // Self-unregister on completion (normal end / error / stream close).
          final c = _serveStreams.remove(key);
          c?.close();
        }),
      );
    } else {
      ctrl.add(req);
    }
  }

  // ---- Folder-pair contract (invite/accept) -----------------------------

  /// Send a folder-pair invite to the connected peer. The peer will surface
  /// an accept/decline dialog; on accept, both sides persist a FolderPair
  /// with this SAME pairId and reconciliation can begin.
  ///
  /// Call this AFTER [addFolderPair] has persisted the pair locally — we send
  /// the pair's id/name/direction so the peer can join it.
  void sendFolderInvite(FolderPair pair) {
    final peerId = pair.peerDeviceId;
    if (peerId == null) {
      log(pair.id, 'Cannot invite: pair has no peerDeviceId',
          SyncEventLevel.warn);
      return;
    }
    final session = registry.openSessionFor(peerId);
    if (session == null || !session.isLinkReady) {
      log(pair.id, 'Cannot invite: peer $peerId not connected',
          SyncEventLevel.warn);
      return;
    }
    session.send({
      't': Msg.folderInvite,
      'pairId': pair.id,
      'name': pair.name,
      'direction': pair.direction.name,
    });
    _setStatus(pair.id, 'Invite sent, waiting for peer');
    log(pair.id, 'Sent folder invite "${pair.name}" to ${session.peer.name}',
        SyncEventLevel.info);
  }

  /// Locally accept a folder-pair invite that the UI surfaced via
  /// [onFolderInvite]. [localPath] is the folder the user picked on this
  /// device. Persists the pair (with the SHARED pairId from the invite) and
  /// notifies the peer via folderAccept so it can start reconciling.
  ///
  /// Direction is INVERTED from the initiator's point of view: if A picks
  /// "Send only" (push to B), then B must be "Receive only" (pull from A).
  /// Two-way stays two-way. Without this inversion, one-way sync was
  /// structurally impossible — both sides ended up with the same direction
  /// and neither side ever fetched.
  Future<void> acceptFolderInvite(
      FolderPairInvite invite, String localPath) async {
    _pendingInvites.remove(invite.pairId);
    final pair = FolderPair(
      id: invite.pairId, // SAME id as the initiator — this is the whole point
      name: invite.name,
      localPath: localPath,
      direction: _invertDirection(invite.direction),
      peerDeviceId: invite.peerDeviceId,
    );
    await config.upsertPair(pair);
    _peerAcceptedPairs.add(_peerKey(invite.peerDeviceId, invite.pairId));
    // Pairing must feel instant: register the pair and answer the initiator
    // right away. The initial index build runs in the background; its seed
    // reconcile resolves the live session itself, so the first exchange still
    // happens now instead of waiting for the next local change or beacon.
    await startPair(pair, awaitInitialSeed: false);
    // Tell the initiator we've joined, so it stops gating and reconciles.
    final session = registry.openSessionFor(invite.peerDeviceId);
    if (session != null && session.isLinkReady) {
      session.send({
        't': Msg.folderAccept,
        'pairId': invite.pairId,
      });
    }
    log(invite.pairId, 'Accepted folder invite "${invite.name}"',
        SyncEventLevel.info);
  }

  /// Flip a direction so the accepting peer plays the opposite role.
  ///   twoWay      -> twoWay      (symmetric)
  ///   sendOnly    -> receiveOnly (A pushes, B pulls)
  ///   receiveOnly -> sendOnly    (A pulls, B pushes)
  SyncDirection _invertDirection(SyncDirection d) => switch (d) {
        SyncDirection.twoWay => SyncDirection.twoWay,
        SyncDirection.sendOnly => SyncDirection.receiveOnly,
        SyncDirection.receiveOnly => SyncDirection.sendOnly,
        SyncDirection.mirrorToPeer => SyncDirection.mirrorFromPeer,
        SyncDirection.mirrorFromPeer => SyncDirection.mirrorToPeer,
      };

  /// Decline a pending invite (UI "Cancel" button). Just drops it locally.
  void declineFolderInvite(String pairId) {
    _pendingInvites.remove(pairId);
  }

  /// Forget a peer-accepted pair (used when the user disconnects a device or
  /// removes a pair) so reconciliation stops trying it.
  void forgetPeerAccepted(String pairId) {
    _peerAcceptedPairs.removeWhere((key) => key.endsWith('|$pairId'));
  }

  // ---- Incoming peer messages --------------------------------------------

  /// Safe pair lookup: returns null if no local pair matches (instead of the
  /// old `firstWhere(orElse: first)` which silently misrouted fetch/delete
  /// operations to an arbitrary folder when pairIds didn't match).
  FolderPair? _pairById(String pairId) {
    for (final p in config.folderPairs) {
      if (p.id == pairId) return p;
    }
    return null;
  }

  bool _sessionOwnsPair(PeerSession session, FolderPair pair) =>
      pair.peerDeviceId == session.peer.deviceId;

  Future<bool> _isMassDeleteFrame(
    FolderPair pair,
    List<dynamic> entries,
  ) async {
    // The transport page is NOT the denominator. A perfectly ordinary
    // two-file cleanup may arrive in a frame containing only two tombstones,
    // which made the old `deletes / frameEntries` heuristic call it a 100%
    // wipe. Compare unapproved deletes against the receiver's actual current
    // live index instead. Explicitly-approved tombstones are trusted user
    // intent and are excluded from the suspicious-delete count.
    final db = await _indexDbFor(pair);
    final ourDeletedPaths = (await db.tombstones())
        .where((t) => t.deleted)
        .map((t) => t.relPath)
        .toSet();
    final unapprovedDeletes = entries
        .whereType<Map>()
        .where((entry) =>
            entry['deleted'] == true &&
            entry['deletionApproved'] != true &&
            !ourDeletedPaths.contains(entry['path'] as String? ?? ''))
        .length;
    if (unapprovedDeletes < DeleteSafetyPolicy.minimumDeletionCount) {
      return false;
    }
    final existingLiveCount = (await db.livePaths()).length;
    return DeleteSafetyPolicy.shouldHold(
      deletedCount: unapprovedDeletes,
      existingCount: existingLiveCount,
    );
  }

  /// Resolve a pair only when it belongs to the session's authenticated peer.
  /// Pair IDs are routing keys, not authorization: every inbound pair-scoped
  /// frame must also satisfy this device binding.
  FolderPair? _pairForSession(PeerSession session, String? pairId) {
    if (pairId == null) return null;
    final pair = _pairById(pairId);
    if (pair == null) return null;
    if (_sessionOwnsPair(session, pair)) return pair;
    Diag.log(
      'pair_frame_wrong_peer',
      peer: session.peer.deviceId,
      pairId: pairId,
      fields: {'expectedPeer': pair.peerDeviceId},
    );
    return null;
  }

  Future<void> _handlePeerMessage(
      PeerSession session, Map<String, dynamic> msg) async {
    final type = msg['t'] as String?;
    // Generation guard: if this session has been superseded in the registry
    // (a newer session is now live for this peer), ignore the frame — UNLESS
    // it's a keyed request/reply pair that always lands on the exact session
    // that issued the request (direct TCP reply on that socket).
    final peerId = session.peer.deviceId;
    final curGen = registry.generationOf(peerId);
    final bypassesGenGuard = type == Msg.response ||
        type == Msg.index ||
        type == Msg.indexUpdate ||
        type == Msg.indexRequest ||
        type == Msg.request;
    if (!bypassesGenGuard && curGen != null && curGen != session.generation) {
      Diag.session('gen_mismatch',
          peer: peerId,
          session: session.generation,
          fields: {'currentGen': curGen, 't': type});
      return;
    }
    // ANY incoming message is proof of life — reset the heartbeat miss count.
    // This means a peer actively syncing never gets dropped; only a truly
    // silent peer eventually triggers the dead path. Authenticated reconnects
    // may supersede the old socket earlier when Android defers timers.
    session.restartHeartbeat();
    // Idempotency guard: drop a message we've already processed. Heartbeat
    // control messages (ping/pong) are excluded — they're cheap, idempotent
    // in effect (a re-delivered ping just yields another pong), and deduping
    // them would add noise without value. Everything else carries real side
    // effects and must not be applied twice.
    if (type != Msg.ping && type != Msg.pong) {
      final msgId = msg['msgId'] as String?;
      if (msgId != null && _recent.saw(msgId)) {
        Diag.log('dup_drop',
            peer: peerId,
            session: session.generation,
            msgId: msgId,
            msgType: type);
        return;
      }
    }
    switch (type) {
      case Msg.ready:
        final readyDeviceId = msg['deviceId'] as String?;
        if (readyDeviceId != null && readyDeviceId != peerId) {
          Diag.session('link_ready_wrong_peer',
              peer: peerId,
              session: session.generation,
              fields: {'deviceId': readyDeviceId});
          break;
        }
        final isAck = msg['ack'] == true;
        if (!isAck) {
          // Responder path: peer sent {ready, ack:false}. Send the ack back.
          //
          // IMPORTANT: do NOT break here. Fall through to markLinkReady below.
          //
          // Root-cause fix for the "peer shows offline" bug:
          // Both sides call _onSessionReady and BOTH immediately send
          // {ready, ack:false}. On the TCP level the responder's {ready} frame
          // is sent in the same write as welcome, so both frames arrive in one
          // _onData() batch on the initiator. FrameCodec._drain() processes
          // welcome first (completing waitForMessage), restores onMessage=null,
          // then processes the {ready} frame in the same synchronous loop —
          // with onMessage null it is silently dropped. The responder therefore
          // never receives its own ack, markLinkReady() is never called, and
          // the 10-second link-ready timer fires, sends bye, and tears the
          // connection down.
          //
          // Fix: the responder marks link-ready upon receiving the initiator's
          // {ready, ack:false} (proving mutual reachability) rather than waiting
          // for an ack to its own {ready} that may have been dropped.
          // markLinkReady() is idempotent, so if the ack does arrive later it
          // is a harmless no-op.
          try {
            session.send({'t': Msg.ready, 'deviceId': deviceId, 'ack': true});
          } catch (e) {
            Diag.session('link_ready_ack_send_failed',
                peer: peerId,
                session: session.generation,
                fields: {'error': e.toString()});
          }
          // Fall through to markLinkReady.
        }
        // Both ack:false (responder) and ack:true (initiator) paths land here.
        if (session.markLinkReady()) {
          _onPeerLinkReady(session);
        }
        break;
      case Msg.pong:
        // The peer answered our heartbeat probe. Correlate by id if present
        // (records RTT); a bare pong from an older peer just clears the slot.
        session.handlePong(msg['hb'] as String?);
        break;
      case Msg.bye:
        // The peer is disconnecting intentionally (user tapped Disconnect /
        // Quit, or is shutting down). Handle it PROMPTLY rather than waiting
        // for TCP's FIN or the heartbeat timeout, so this side's
        // connected-state flips to "disconnected" in lockstep with the peer's
        // — this is the symmetric-disconnect half of the connection-state
        // mismatch fix. Closing our socket here fires socket.done, which runs
        // AppState._onSessionReady's identity-guarded teardown (registry.drop,
        // onPeerSessionLost, onPeerDisconnected, supervisor reconnect). So we
        // reuse the EXISTING, proven teardown path and add no new state.
        //
        // The generation guard at the top of this method already bails if this
        // session was superseded, so a stray bye from an OLD socket can't tear
        // down a newer one. Engine-safe: this touches none of the V2
        // invariants — it is a connection-lifecycle concern only.
        log('', 'Peer ${session.peer.deviceId} sent bye — disconnecting',
            SyncEventLevel.info);
        Diag.session('bye_recv', peer: peerId, session: session.generation);
        await session.close();
        break;
      case Msg.ping:
        // Ping serves two purposes: (a) the peer's heartbeat probe — answer
        // with pong so it doesn't drop us; (b) a reconcile nudge when the
        // peer has a file to push (the push step sends ping for that). Both
        // are handled here.
        session.send({
          't': Msg.pong,
          if (msg['hb'] != null) 'hb': msg['hb'],
        });
        final pairId = msg['pairId'] as String?;
        if (pairId != null) {
          final pair = _pairForSession(session, pairId);
          if (pair == null) {
            session.send({'t': Msg.error, 'message': 'no such pair: $pairId'});
            break;
          }
          await reconcile(pair, session);
        }
        break;
      case Msg.folderInvite:
        // Peer is offering to sync a folder with us. Surface to the UI so the
        // user can pick a local folder and accept — we never auto-accept.
        final pairId = msg['pairId'] as String;
        final name = msg['name'] as String;
        final direction =
            SyncDirection.values.byName(msg['direction'] as String);
        final existingPair = _pairById(pairId);
        if (existingPair != null) {
          if (!_sessionOwnsPair(session, existingPair)) {
            Diag.log(
              'folder_invite_wrong_peer',
              peer: session.peer.deviceId,
              pairId: pairId,
              fields: {'expectedPeer': existingPair.peerDeviceId},
            );
            break;
          }
          // Already have this pair (e.g. re-invite after a reconnect) — just
          // mark it peer-accepted and reconcile, no UI prompt needed.
          _markPeerAccepted(pairId, session.peer.deviceId);
          reconcile(existingPair, session);
          break;
        }
        if (_pendingInvites.containsKey(pairId)) break; // already shown
        final invite = FolderPairInvite(
          pairId: pairId,
          name: name,
          direction: direction,
          peerDeviceId: session.peer.deviceId,
          peerName: session.peer.name,
        );
        _pendingInvites[pairId] = invite;
        log(pairId, 'Folder invite from ${session.peer.name}: "$name"',
            SyncEventLevel.info);
        onFolderInvite?.call(invite);
        break;
      case Msg.folderAccept:
        // Peer accepted one of our invites — ungate reconciliation for it.
        final pairId = msg['pairId'] as String;
        final pair = _pairForSession(session, pairId);
        if (pair == null) break;
        // The initiator may have advertised before the peer created the pair.
        // That index was discarded, but the send watermark was still advanced.
        // Rewind it so the first post-accept reconcile re-advertises all local
        // rows and the peer can receive the files that existed before pairing.
        _sentSeq.remove(_peerKey(session.peer.deviceId, pairId));
        _markPeerAccepted(pairId, session.peer.deviceId);
        _setStatus(pairId, 'Peer accepted');
        log(pairId, 'Peer accepted folder invite', SyncEventLevel.info);
        reconcile(pair, session);
        break;
      case Msg.error:
        log('', 'Peer error: ${msg['message']}', SyncEventLevel.warn);
        break;
      // ---- Index sync message handlers (REDESIGN.md Phase 2) ---------------
      //
      // Each lands on the exact session that issued the request (direct TCP
      // reply) and is exempt from the generation guard at the top of this method.
      case Msg.index:
      case Msg.indexUpdate:
        await _enqueueIndexFrame(session, msg);
        break;
      case Msg.indexRequest:
        await _handleIndexRequest(session, msg);
        break;
      case Msg.request:
        final pairId = msg['pairId'] as String?;
        final pair = _pairForSession(session, pairId);
        if (pair == null) {
          // Unknown pair — terminal-error so the peer drops the need instead
          // of retrying a fetch against a pair we no longer know about.
          session.send({
            't': Msg.response,
            'pairId': pairId,
            'folderId': pairId,
            'name': msg['name'],
            'error': 'no such pair: $pairId',
          });
          break;
        }
        _markPeerAccepted(pair.id, session.peer.deviceId);
        await _routeServeRequest(session, pair, msg);
        break;
      case Msg.response:
        final respPairId = msg['pairId'] as String?;
        final respName = msg['name'] as String?;
        final pair = _pairForSession(session, respPairId);
        if (pair != null && respName != null) {
          _markPeerAccepted(pair.id, session.peer.deviceId);
          final sink = _blockSinks[_blockKey(pair.id, respName)];
          if (sink != null && !sink.isClosed) {
            sink.add(msg);
          }
        }
        break;
      // ---- Clipboard sync (Roadmap Phase 2) --------------------------------
      //
      // Appended last and deliberately segregated from the V2 cases: this only
      // hands the text to the host callback, never touches the Index DB / the
      // needs-queue / any version vector. A clipboardPush carries no msgId, so
      // it bypasses the dedup guard (re-applying the current clipboard is a
      // harmless no-op). Subject to the generation guard at the top of this
      // method, so a late push from a superseded session is dropped — the fresh
      // session carries the peer's current clipboard anyway.
      case Msg.clipboardPush:
        final text = msg['text'] as String? ?? '';
        onClipboardPush?.call(session.peer.deviceId, text);
        break;
      case Msg.clipboardRequest:
        onClipboardRequest?.call(session.peer.deviceId);
        break;
      // ---- Remote command (Roadmap Phase 4) --------------------------------
      //
      // Appended last; entirely segregated from sync, clipboard, and ad-hoc
      // cases. The command name is forwarded to the host; all allowlist
      // enforcement happens there so the engine stays dependency-free.
      case Msg.runCommand:
        final name = msg['name'] as String? ?? '';
        if (name.isNotEmpty) onRunCommand?.call(session.peer.deviceId, name);
        break;
      case Msg.deviceStatus:
        onDeviceStatus?.call(session.peer.deviceId, msg);
        break;
      case Msg.phoneAction:
        final requestId = msg['requestId'] as String? ?? '';
        final action = msg['action'] as String? ?? '';
        onPhoneAction?.call(session.peer.deviceId, requestId, action);
        break;
      case Msg.phoneActionResult:
        final requestId = msg['requestId'] as String? ?? '';
        final action = msg['action'] as String? ?? '';
        final result = msg['result'] as String? ?? '';
        onPhoneActionResult?.call(
            session.peer.deviceId, requestId, action, result);
        break;
      case Msg.lanProbe:
        onLanProbe?.call(session.peer.deviceId);
        break;
      case Msg.lanCandidates:
        final hosts = (msg['hosts'] as List?)
                ?.map((host) => host.toString())
                .where((host) => host.isNotEmpty)
                .toList() ??
            const <String>[];
        final port = (msg['port'] as num?)?.toInt() ?? 0;
        if (hosts.isNotEmpty && port > 0) {
          onLanCandidates?.call(session.peer.deviceId, hosts, port);
        }
        break;
      // ---- Ad-hoc file send (Roadmap Phase 3a) -----------------------------
      //
      // Appended last, fully segregated from sync and clipboard cases. These
      // three cases route to AdHocFileSend which owns all ad-hoc transfer
      // state (separate sink maps keyed by offerId). The Index DB / indexDiff /
      // the needs-queue are NEVER consulted. Subject to the generation guard so
      // stale frames from a superseded session are dropped.
      case Msg.fileOffer:
        adHocSend?.handleFileOffer(session, msg);
        break;
      case Msg.fileOfferBlock:
        adHocSend?.handleFileOfferBlock(session, msg);
        break;
      case Msg.fileOfferData:
        adHocSend?.handleFileOfferData(session, msg);
        break;
      case Msg.fileOfferControl:
        adHocSend?.handleFileOfferControl(session, msg);
        break;
      case Msg.fileOfferReceipt:
        adHocSend?.handleFileOfferReceipt(session, msg);
        break;
    }
  }

  /// Apply an inbound `index` / `indexUpdate` frame (same shape — `index` is
  /// the full first advertisement, `index_update` is a delta; we treat them
  /// identically since [IndexDb.applyRemote] is idempotent and sequence-gated).
  ///
  /// Steps:
  ///   1. Parse each entry, applyRemote it into our Index DB.
  ///   2. Merge live entries into `_peerLive[pairId]` (the flat map the diff
  ///      reads). Tombstones are removed from the live map (resurrection /
  ///      delete propagation is Phase 4; for Phase 2 a tombstone just means
  ///      "peer no longer offers this" so we drop it from the needs source).
  ///   3. Advance `_peerSeq` to the max sequence seen (so our next
  ///      indexRequest's fromSequence is honest, and so the loop below can
  ///      detect "did we actually learn anything new?").
  ///   4. If we DID learn something new, kick a reconcile — that's where needs
  ///      get computed and fetches run. We only kick on a real advance to
  ///      avoid an infinite advertise↔kick ping-pong (both peers otherwise
  ///      re-advertise empty deltas forever in response to each other's kicks).
  Future<void> _enqueueIndexFrame(
    PeerSession session,
    Map<String, dynamic> msg,
  ) {
    final pairId = msg['pairId'] as String?;
    if (pairId == null) return Future<void>.value();
    final previous = _indexFrameQueues[pairId] ?? Future<void>.value();
    late final Future<void> next;
    next = previous
        .catchError((Object _) {})
        .then((_) => _handleIndexFrame(session, msg))
        .whenComplete(() {
      if (identical(_indexFrameQueues[pairId], next)) {
        _indexFrameQueues.remove(pairId);
      }
    });
    _indexFrameQueues[pairId] = next;
    return next;
  }

  Future<void> _handleIndexFrame(
    PeerSession session,
    Map<String, dynamic> msg,
  ) async {
    final pairId = msg['pairId'] as String?;
    if (pairId == null) return;
    final pair = _pairForSession(session, pairId);
    if (pair == null) return; // unknown or assigned to a different peer
    if (!pair.direction.receivesChanges) {
      // A send-only or authoritative-mirror source must never consume peer
      // metadata, including deletion tombstones.
      return;
    }
    final restoreBarrier = _restoreBarriers[pairId];
    if (restoreBarrier != null) await restoreBarrier.future;
    final db = await _indexDbFor(pair);
    _markPeerAccepted(pairId, session.peer.deviceId);
    final entriesRaw = msg['entries'];
    if (entriesRaw is! List) return;
    final peerKey = _peerKey(session.peer.deviceId, pairId);
    final priorSeq = _peerSeq[peerKey] ?? 0;
    var maxSeq = priorSeq;
    final wasLiveEmpty = !_peerLive.containsKey(pairId);
    // A replica may only treat absence from the source index as deletion when
    // the index is provably the whole source: it began at sequence 0 on this
    // session and the source flagged its final frame `complete`.
    if (((msg['fromSequence'] as num?)?.toInt() ?? 0) == 0) {
      _peerBaselineStarted.add(pairId);
    }
    final live = _peerLive.putIfAbsent(pairId, () => <String, IndexEntry>{});
    final massDeleteFrame = await _isMassDeleteFrame(pair, entriesRaw);
    if (massDeleteFrame) {
      final heldEntries = <IndexEntry>[];
      for (final raw in entriesRaw) {
        if (raw is! Map) continue;
        if (raw['deleted'] != true || raw['deletionApproved'] == true) continue;
        try {
          heldEntries.add(IndexEntry.fromJson(raw.cast<String, dynamic>()));
        } catch (_) {
          // Invalid entries are reported by the normal processing loop below.
        }
      }
      _remoteDeletionHolds[pairId] = heldEntries.length;
      _remoteDeletionHoldEntries[pairId] = heldEntries;
      log(
        pairId,
        'Safety hold: blocked ${heldEntries.length} suspected peer mass '
        'deletion(s)',
        SyncEventLevel.warn,
      );
      _refreshHoldStatus(pairId);
    } else if (entriesRaw.isNotEmpty) {
      final hadHold = _remoteDeletionHolds.containsKey(pairId);
      _remoteDeletionHolds.remove(pairId);
      _remoteDeletionHoldEntries.remove(pairId);
      if (hadHold) _refreshHoldStatus(pairId);
    }
    var learned = 0;
    for (final raw in entriesRaw) {
      if (raw is! Map) continue;
      late final IndexEntry entry;
      try {
        entry = IndexEntry.fromJson(raw.cast<String, dynamic>());
        if (!isSyncableRelativePath(entry.relPath) ||
            entry.size < 0 ||
            entry.sequence < 0) {
          throw const FormatException('invalid index entry');
        }
      } catch (error) {
        log(pairId, 'Dropped invalid peer index entry: $error',
            SyncEventLevel.warn);
        continue;
      }
      if (entry.deleted && massDeleteFrame && !entry.deletionApproved) {
        // Advance the peer watermark and remove the path from the peer live
        // view, but do not persist the tombstone or touch local disk. A
        // peer's empty/newly reinstalled folder is not sufficient authority
        // to delete a whole local tree.
        if (pair.direction != SyncDirection.mirrorFromPeer) {
          live.remove(entry.relPath);
        }
        if (entry.sequence > maxSeq) maxSeq = entry.sequence;
        learned++;
        continue;
      }
      // DELETE-TO-DISK (Bug #6, REDESIGN.md Phase 4): the peer tombstoned this
      // file. Phase 2 only DROPPED the tombstone from the live map (so the diff
      // stopped offering it as a need) and never removed the bytes from disk —
      // so deletes on side A stayed forever on side B's disk. We now decide
      // delete-vs-edit at receive time, BEFORE applyRemote merges the peer's
      // delete-counter into our row (after the merge the dominance test would
      // no longer be clean). See [_applyRemoteTombstone] for the full rule.
      bool? pendingDiskDelete;
      String? pendingDeleteSha;
      if (pair.direction == SyncDirection.mirrorFromPeer) {
        await db.applyMirrorSource(entry);
      } else if (entry.deleted) {
        final outcome = await _applyRemoteTombstone(
          pairId,
          entry,
          sourcePeerId: session.peer.deviceId,
        );
        if (outcome.decision == DeleteDecision.editWins) {
          // Concurrent local edit won: do NOT store deleted=1 (a later sweep
          // would then delete our edit). The counter was already merged into our
          // LIVE row by _applyRemoteTombstone; just drop the tombstone from the
          // live map and advance the watermark. The peer resurrects on its next
          // reconcile.
          live.remove(entry.relPath);
          if (entry.sequence > maxSeq) maxSeq = entry.sequence;
          learned++;
          continue;
        }
        if (outcome.decision == DeleteDecision.deleteWins) {
          pendingDiskDelete = !outcome.diskRemoved;
          pendingDeleteSha = outcome.diskRemoved ? '' : outcome.targetSha;
        } else {
          pendingDiskDelete = false;
          pendingDeleteSha = '';
        }
        // deleteWins OR nothingToDecide: store the tombstone via applyRemote.
      }
      if (pair.direction != SyncDirection.mirrorFromPeer) {
        await db.applyRemote(
          entry,
          allowLocalTombstoneOverride: !pair.direction.sendsChanges,
          localDeviceId: deviceId,
          pendingDiskDelete: pendingDiskDelete,
          pendingDeleteSha: pendingDeleteSha,
        );
      }
      if (entry.sequence > maxSeq) maxSeq = entry.sequence;
      if (entry.deleted) {
        // Peer's tombstone: drop from the live map so the diff stops offering
        // it as a need (and so a later resurrection fetch is re-added cleanly).
        live.remove(entry.relPath);
      } else {
        if (pair.direction != SyncDirection.mirrorFromPeer) {
          final currentRow = await db.get(entry.relPath);
          if (currentRow != null &&
              currentRow.deleted &&
              currentRow.version.dominatesEq(entry.version)) {
            // Keep _peerLive invariant with IndexDb: never advertise a stale
            // peer live entry against an authoritative local/peer tombstone.
            live.remove(entry.relPath);
            learned++;
            continue;
          }
        }
        live[entry.relPath] = entry;
      }
      learned++;
    }
    _peerSeq[peerKey] = maxSeq;
    if (learned > 0 || wasLiveEmpty) {
      _peerGeneration[pairId] = (_peerGeneration[pairId] ?? 0) + 1;
      _peerUpdatedAt[pairId] = DateTime.now();
      _peerPreviewCache[pairId] = Map<String, IndexEntry>.from(live);
    }
    Diag.log('v2_index_recv',
        peer: session.peer.deviceId,
        pairId: pairId,
        fields: {
          'entries': learned,
          'fromSeq': msg['fromSequence'],
          'toSeq': maxSeq,
          'first': entriesRaw.isEmpty,
        });
    var becameComplete = false;
    var rebase = false;
    if (msg['more'] != true) {
      if (pair.direction != SyncDirection.mirrorFromPeer) {
        _completePeerSnapshots.add(pairId);
      } else if (!_peerBaselineStarted.contains(pairId)) {
        // A delta arrived without a from-scratch base (for example after our
        // snapshot state was dropped). It is not the whole source: discard it
        // and ask again from sequence 0 instead of deleting "missing" files.
        _peerLive.remove(pairId);
        _peerSeq.remove(peerKey);
        rebase = true;
        Diag.log('v2_mirror_rebase',
            peer: session.peer.deviceId,
            pairId: pairId,
            fields: {'fromSeq': msg['fromSequence']});
      } else if (msg['complete'] == true) {
        becameComplete = _completePeerSnapshots.add(pairId);
      }
    }
    if (msg['more'] != true &&
        (maxSeq > priorSeq || wasLiveEmpty || becameComplete || rebase)) {
      await reconcile(pair, session);
    }
  }

  /// Answer an `indexRequest` from the peer: send every local row past the
  /// peer's watermark as an `indexUpdate`, and advance our sent-watermark for
  /// this peer. Symmetric to [_advertiseDelta] but driven by an inbound pull
  /// rather than our outbound push. Empty deltas are still sent so the peer
  /// learns we're alive and can correlate (its handler no-ops on an empty
  /// delta because `maxSeq` doesn't advance past `priorSeq`).
  Future<void> _handleIndexRequest(
    PeerSession session,
    Map<String, dynamic> msg,
  ) async {
    final pairId = msg['pairId'] as String?;
    if (pairId == null) return;
    final pair = _pairForSession(session, pairId);
    if (pair == null) return;
    _markPeerAccepted(pairId, session.peer.deviceId);
    final fromSeq = (msg['fromSequence'] as num?)?.toInt() ?? 0;
    if (!pair.direction.sendsChanges) {
      // This side is not a source for the pair, so an empty answer says
      // nothing about what the requester's folder should contain.
      session.send({
        't': Msg.indexUpdate,
        'pairId': pairId,
        'folderId': pairId,
        'entries': const <Map<String, dynamic>>[],
        'fromSequence': fromSeq,
        'more': false,
        'complete': false,
      });
      return;
    }
    final db = await _indexDbFor(pair);
    final peerKey = _peerKey(session.peer.deviceId, pairId);
    final complete = _indexComplete(pair);
    if (complete) {
      _incompleteSent.remove(peerKey);
    } else {
      _incompleteSent.add(peerKey);
    }
    // Only send rows WE wrote — the peer already has its own.
    final result = await _sendIndexDeltaFromDb(
      session,
      pairId,
      db,
      fromSeq,
      sendEmpty: true,
      complete: complete,
    );
    final maxSeq = result.maxSequence;
    _sentSeq[peerKey] = maxSeq;
    Diag.log('v2_index_reply',
        peer: session.peer.deviceId,
        pairId: pairId,
        fields: {'sent': result.sent, 'fromSeq': fromSeq, 'toSeq': maxSeq});
  }

  // ---- Delete propagation to disk (Bug #6 / REDESIGN.md Phase 4) ----------
  //
  // Two cooperating mechanisms remove a peer-tombstoned file from THIS device's
  // disk, with version-vector dominance deciding delete-vs-edit:
  //
  //   1. [_applyRemoteTombstone] runs at RECEIVE time, the instant a tombstone
  //      arrives in an index/indexUpdate. It compares the tombstone's version
  //      against our PRIOR live row (before applyRemote merges the delete's
  //      counter into it) and either deletes the disk file (delete wins) or
  //      leaves it (concurrent edit wins). This is the latency-optimal path.
  //
  //   2. [_propagateRemoteDeletes] runs at RECONCILE time (in _reconcileV2,
  //      right after the scan): for any tombstone row whose file is STILL on
  //      disk, remove it. This (a) cleans up the pre-fix backlog of orphan
  //      files the user already has, and (b) is the retry if a receive-time
  //      fs.delete threw or the file was re-created out of band. It is
  //      idempotent — fs.stat returns null once the file is gone.
  //
  // Together they guarantee: a file the peer deleted is removed from our disk,
  // UNLESS we concurrently edited it (in which case our edit resurrects it and
  // the peer's next reconcile fetches it back — the symmetric half of the same
  // dominance rule). Device-agnostic: no Platform. branches, so phone→PC and
  // PC→phone delete-to-disk work identically.

  /// Decide delete-vs-edit for one inbound tombstone [entry] and act on it.
  /// Called from [_handleIndexFrame] BEFORE the generic [IndexDb.applyRemote],
  /// while our row still holds the clean pre-delete version (after the merge
  /// our row's vector would absorb the delete's counter and the dominance test
  /// would no longer be a clean comparison).
  ///
  /// Returns the [DeleteDecision] so the caller knows how to record the row:
  ///   - [DeleteDecision.deleteWins]: delete is authoritative; bytes removed
  ///     from disk; caller should `applyRemote` the tombstone (store deleted=1).
  ///   - [DeleteDecision.editWins]: we concurrently edited; bytes KEPT; caller
  ///     must NOT store deleted=1 (it would make a later sweep delete our edit).
  ///     The caller instead merges the peer's counter into our LIVE row.
  ///   - [DeleteDecision.nothingToDecide]: no live prior row (nothing on disk);
  ///     caller stores the tombstone as-is.
  Future<({DeleteDecision decision, bool diskRemoved, String targetSha})>
      _applyRemoteTombstone(
    String pairId,
    IndexEntry entry, {
    String? sourcePeerId,
  }) async {
    if (!isSyncableRelativePath(entry.relPath)) {
      return (
        decision: DeleteDecision.nothingToDecide,
        diskRemoved: true,
        targetSha: '',
      );
    }
    final pair = _pairById(pairId);
    if (pair == null || !pair.direction.receivesChanges) {
      return (
        decision: DeleteDecision.nothingToDecide,
        diskRemoved: true,
        targetSha: '',
      );
    }
    final db = _indexDbs[pairId];
    if (db == null) {
      return (
        decision: DeleteDecision.nothingToDecide,
        diskRemoved: true,
        targetSha: '',
      );
    }

    final prior = await db.get(entry.relPath);
    // No prior row, or a prior that's itself already a tombstone: nothing on
    // disk to delete (a prior tombstone means disk was already cleared on an
    // earlier pass). Caller stores the tombstone as-is.
    if (prior == null || prior.deleted) {
      return (
        decision: DeleteDecision.nothingToDecide,
        diskRemoved: true,
        targetSha: '',
      );
    }

    // A tombstone may remove a live file only when it dominates-or-equals that
    // live version. Otherwise the live version wins: that covers both a
    // concurrent local edit and a restore that dominates a retransmitted,
    // stale tombstone. The peer's counter is merged into the live row so the
    // resurrection can converge normally.
    if (!entry.version.dominatesEq(prior.version)) {
      await db.resolveEditWinsDelete(
          relPath: entry.relPath, remoteVersion: entry.version);
      Diag.log('delete_live_version_kept',
          pairId: pairId,
          fields: {'path': entry.relPath, 'prior': '${prior.version}'});
      log(
          pairId,
          'Kept ${entry.relPath} (local live version wins over peer delete)',
          SyncEventLevel.info);
      return (
        decision: DeleteDecision.editWins,
        diskRemoved: false,
        targetSha: '',
      );
    }

    // Delete is authoritative (its version dominates-or-equals ours). Save a
    // recovery copy and remove the bytes from disk. If vaulting fails or is
    // rate-limited, keep the file intact and mark the tombstone pending so a
    // later sweep can retry safely without silent data loss.
    final targetSha = prior.localSha.isNotEmpty ? prior.localSha : prior.sha256;
    try {
      final removal = await _removeDiskFileWithVault(
        pair: pair,
        relPath: entry.relPath,
        reason: VaultReason.peerDelete,
        sourcePeerId: sourcePeerId,
        prior: prior,
      );
      if (!removal.removed) {
        log(
          pairId,
          'Deferred delete-to-disk for ${entry.relPath} '
          '(recovery copy status: ${removal.vault.status.name})',
          SyncEventLevel.warn,
        );
        return (
          decision: DeleteDecision.deleteWins,
          diskRemoved: false,
          targetSha: targetSha,
        );
      }
      Diag.log('delete_to_disk',
          peer: sourcePeerId ?? '',
          pairId: pairId,
          fields: {
            'path': entry.relPath,
            'recovery': removal.vault.status == VaultOutcomeStatus.moved,
          });
      log(
          pairId,
          'Removed ${entry.relPath} (peer deleted it)'
          '${removal.vault.status == VaultOutcomeStatus.moved ? '; recovery copy saved' : ''}',
          SyncEventLevel.info);
      return (
        decision: DeleteDecision.deleteWins,
        diskRemoved: true,
        targetSha: '',
      );
    } catch (e) {
      log(pairId, 'Delete-to-disk failed for ${entry.relPath}: $e',
          SyncEventLevel.warn);
      return (
        decision: DeleteDecision.deleteWins,
        diskRemoved: false,
        targetSha: targetSha,
      );
    }
  }

  /// Reconcile-time sweep: retry ONLY tombstones that still have an uncompleted
  /// remote disk deletion (`pendingDiskDelete == true`).
  ///
  /// Local tombstones and already-executed remote tombstones have
  /// `pendingDiskDelete == false`, so newly created/re-added files at a
  /// previously deleted filename are never yanked into `.syncversions`.
  /// Send-only and `mirrorToPeer` pairs never run this sweep at all.
  Future<Set<String>> _currentDiskPathSet(String rootPath) async {
    if (batchListWithStat != null) {
      final entries = await batchListWithStat!(rootPath);
      return {for (final e in entries) e.relPath.replaceAll('\\', '/')};
    }
    final files = await fs.listFiles(rootPath);
    return {for (final rel in files) rel.replaceAll('\\', '/')};
  }

  Future<void> _propagateRemoteDeletes(FolderPair pair) async {
    if (!pair.direction.receivesChanges) return;
    final db = _indexDbs[pair.id];
    if (db == null) return;
    final pendingRows = await db.pendingDiskDeletes();
    if (pendingRows.isEmpty) {
      if (_sweepDeletionHoldPaths.remove(pair.id) != null) {
        _refreshHoldStatus(pair.id);
      }
      return;
    }
    final pending = <IndexEntry>[];
    for (final t in pendingRows) {
      if (!isSyncableRelativePath(t.relPath)) {
        log(pair.id, 'Skipped unsafe tombstone path: ${t.relPath}',
            SyncEventLevel.warn);
        await db.clearPendingDiskDelete(t.relPath);
        continue;
      }
      final stat = await fs.stat(pair.localPath, t.relPath);
      if (stat == null) {
        await db.clearPendingDiskDelete(t.relPath);
        continue;
      }
      if (pair.direction != SyncDirection.mirrorFromPeer &&
          t.pendingDeleteSha.isNotEmpty) {
        String? diskSha;
        try {
          diskSha = await (hashFileOverride?.call(pair.localPath, t.relPath) ??
              hashFile(fs, pair.localPath, t.relPath));
        } catch (_) {
          diskSha = null;
        }
        if (diskSha != null &&
            diskSha.isNotEmpty &&
            diskSha != t.pendingDeleteSha) {
          // User replaced the file with different local content after the
          // tombstone arrived; let the scanner resurrect it instead of deleting.
          await db.clearPendingDiskDelete(t.relPath);
          log(
            pair.id,
            'Kept ${t.relPath} (new local content supersedes pending peer delete)',
            SyncEventLevel.info,
          );
          continue;
        }
      }
      pending.add(t);
    }
    if (pending.isEmpty) {
      if (_sweepDeletionHoldPaths.remove(pair.id) != null) {
        _refreshHoldStatus(pair.id);
      }
      return;
    }
    final approvedPending = pending
        .where((entry) => entry.deletionApproved)
        .toList(growable: false);
    final unapprovedPending = pending
        .where((entry) => !entry.deletionApproved)
        .toList(growable: false);
    final localPaths = await db.localLivePaths(deviceId);
    final holdUnapproved = DeleteSafetyPolicy.shouldHold(
      deletedCount: unapprovedPending.length,
      // These tombstoned files are still physically present, so include them
      // in the pre-delete population alongside rows that remain live. Approved
      // tombstones are deliberately excluded: they must never be re-blocked by
      // a later retry sweep if their first filesystem delete failed.
      existingCount: unapprovedPending.length + localPaths.length,
    );
    final hadSweepHold = _sweepDeletionHoldPaths.containsKey(pair.id);
    if (holdUnapproved) {
      _sweepDeletionHoldPaths[pair.id] =
          unapprovedPending.map((t) => t.relPath).toSet();
      log(
        pair.id,
        'Safety hold: skipped ${unapprovedPending.length} orphan mass deletion(s)',
        SyncEventLevel.warn,
      );
      if (!hadSweepHold) _refreshHoldStatus(pair.id);
    } else {
      _sweepDeletionHoldPaths.remove(pair.id);
      if (hadSweepHold) _refreshHoldStatus(pair.id);
    }
    final deletionsToApply = holdUnapproved ? approvedPending : pending;
    for (final t in deletionsToApply) {
      try {
        final removal = await _removeDiskFileWithVault(
          pair: pair,
          relPath: t.relPath,
          reason: VaultReason.peerDelete,
          prior: t,
        );
        if (!removal.removed) {
          log(
            pair.id,
            'Deferred orphan delete for ${t.relPath} '
            '(recovery copy status: ${removal.vault.status.name})',
            SyncEventLevel.warn,
          );
          continue;
        }
        await db.clearPendingDiskDelete(t.relPath);
        log(
            pair.id,
            'Removed orphan ${t.relPath} (tombstoned, was still on disk)',
            SyncEventLevel.info);
      } catch (e) {
        log(pair.id, 'Orphan delete failed for ${t.relPath}: $e',
            SyncEventLevel.warn);
      }
    }
  }

  bool isPairAcceptedByPeer(String pairId) {
    final pair = _pairById(pairId);
    final peerId = pair?.peerDeviceId;
    return peerId != null &&
        _peerAcceptedPairs.contains(_peerKey(peerId, pairId));
  }

  void _markPeerAccepted(String pairId, String peerDeviceId) {
    final pair = _pairById(pairId);
    if (pair == null || pair.peerDeviceId != peerDeviceId) return;
    if (_peerAcceptedPairs.add(_peerKey(peerDeviceId, pairId))) {
      final st = _states[pairId] ??= PairSyncState(pairId: pairId);
      if (!_disposed) _stateController.add(st);
    }
  }

  // ---- Test-only accessors ------------------------------------------------
  //
  // The V2 engine tests (REDESIGN.md Phase 2 handoff §10 #3) need to assert on
  // internal V2 state — the live peer snapshot, the sequence watermarks — that
  // has no business reason to be public. These narrow, read-only getters are
  // the escape hatch: they expose exactly what the assertions need and nothing
  // mutable. All are `@visibleForTesting`; production code never calls them.
  @visibleForTesting
  Map<String, IndexEntry>? peerLiveFor(String pairId) => _peerLive[pairId];

  @visibleForTesting
  int? peerSeqFor(String key) => _peerSeq[key];

  @visibleForTesting
  int? sentSeqFor(String key) => _sentSeq[key];

  /// Open a fresh, independent read handle to the Index DB for [pair]. The
  /// engine keeps its own handle open; SQLite (WAL) allows concurrent readers,
  /// so this is safe and lets tests query rows the engine wrote without
  /// reaching into private fields.
  @visibleForTesting
  Future<IndexDb> openIndexDbFor(FolderPair pair) =>
      IndexDb.open(pair.id, stateDir);

  /// Test-only message entry: invoke the engine's inbound handler as if a frame
  /// arrived from [session]. Exposed so tests can inject hand-built frames
  /// (e.g. a simulated peer indexUpdate) without a full two-engine loopback
  /// when a test only cares about ONE side's reaction.
  @visibleForTesting
  Future<void> handlePeerMessageForTest(
          PeerSession session, Map<String, dynamic> msg) =>
      _handlePeerMessage(session, msg);
}

/// A bounded queue of incoming `Msg.response` frames for one in-flight
/// block-level fetch. The engine's `Msg.response` handler pushes;
/// [SyncEngine._sendBlockRequest] pulls via [next]. Closing marks the fetch
/// done so any late stray responses are dropped instead of buffered forever
/// (used by [SyncEngine.onPeerSessionLost] and the fetch's finally block).
class _BlockWaiter {
  _BlockWaiter(this.expectedOffset, this.completer);

  final int? expectedOffset;
  final Completer<Map<String, dynamic>?> completer;
}

class _BlockSink {
  final _queue = <Map<String, dynamic>>[];
  final _responsesByOffset = <int, List<Map<String, dynamic>>>{};
  bool _closed = false;
  final _waiters = <_BlockWaiter>[];

  bool get isClosed => _closed;

  /// Push one response. V2 responses carry their requested offset, so match
  /// them to the corresponding waiter even when the peer sends them out of
  /// order. Responses from older peers without an offset retain FIFO behavior.
  void add(Map<String, dynamic> resp) {
    if (_closed) return;
    final offset = (resp['offset'] as num?)?.toInt();
    if (offset != null) {
      final waiterIndex =
          _waiters.indexWhere((waiter) => waiter.expectedOffset == offset);
      if (waiterIndex >= 0) {
        _waiters.removeAt(waiterIndex).completer.complete(resp);
      } else {
        (_responsesByOffset[offset] ??= <Map<String, dynamic>>[]).add(resp);
      }
      return;
    }
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).completer.complete(resp);
    } else {
      _queue.add(resp);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    // Wake any stranded awaiters with null so they unwind instead of hanging.
    for (final waiter in _waiters) {
      waiter.completer.complete(null);
    }
    _waiters.clear();
  }

  /// Await the response for [expectedOffset], or null if the sink is closed
  /// (session lost / cancelled) before one arrives.
  Future<Map<String, dynamic>?> nextFor(int? expectedOffset) async {
    if (expectedOffset != null) {
      final responses = _responsesByOffset[expectedOffset];
      if (responses != null && responses.isNotEmpty) {
        final response = responses.removeAt(0);
        if (responses.isEmpty) {
          _responsesByOffset.remove(expectedOffset);
        }
        return response;
      }
    }
    if (_queue.isNotEmpty) {
      return _queue.removeAt(0);
    }
    if (_closed) return null;
    final completer = Completer<Map<String, dynamic>?>();
    final waiter = _BlockWaiter(expectedOffset, completer);
    _waiters.add(waiter);
    // Stall backstop: if nothing arrives for this long, self-close so the
    // fetcher unwinds. onPeerSessionLost usually closes us first; this is the
    // backstop for any failure mode that doesn't.
    Future.delayed(const Duration(seconds: 45), () {
      if (!completer.isCompleted) {
        _waiters.remove(waiter);
        completer.complete(null);
      }
    });
    return completer.future;
  }

  Future<Map<String, dynamic>?> next() => nextFor(null);
}

/// A bounded, TTL-evicting set of recently-seen message ids, for idempotent
/// message handling (Priority 5 of the hardening plan).
///
/// Two eviction mechanisms, both cheap:
///   - Hard cap ([maxEntries]): when full, the oldest entry is evicted on
///     insert (LinkedHashMap preserves insertion order, so "oldest" = first).
///   - TTL sweep ([ttl]): entries older than the TTL are evicted
///     opportunistically on each [saw] call — we check the front of the map
///     and drop it if stale, repeating a bounded number of times. This avoids
///     a dedicated sweep timer while still keeping the map from holding
///     long-dead ids forever.
///
/// Both bounds are deliberately generous: the cost of an extra id in memory
/// is trivial, the cost of a false-positive dedup (dropping a genuinely new
/// message) is a silent sync stall.
class RecentMsgIds {
  static const int maxEntries = 4096;
  // Default TTL for production callers. Injectable via the constructor so the
  // TTL-sweep path is testable without real-time waits.
  static const Duration defaultTtl = Duration(seconds: 60);

  final Duration ttl;
  final _seen = <String, DateTime>{};

  RecentMsgIds({this.ttl = defaultTtl});

  /// Returns true if [msgId] was already recorded (i.e. this is a duplicate),
  /// false if it's new (and now recorded). A null [msgId] is never a dup —
  /// callers use that path for messages that predate msgId stamping.
  bool saw(String msgId) {
    final now = DateTime.now();
    // Opportunistic TTL sweep from the front — LinkedHashMap is insertion-
    // ordered, so stale entries cluster at the head. Bound the work so a
    // pathological burst can't make one [saw] call expensive.
    //
    // CRITICAL: collect the stale keys out-of-band and remove them ONLY after
    // the iterator has closed. Mutating `_seen` (via remove) while iterating
    // it throws ConcurrentModificationError — which used to fire on every
    // inbound manifest/folder_invite/chunk as soon as any single entry aged
    // past the TTL, crashing `_handlePeerMessage` before the manifest handler
    // could complete the peer's waiter and producing a deterministic 15s
    // "manifest exchange timed out". (Regression test: recent_msg_ids_test.)
    final staleKeys = <String>[];
    var swept = 0;
    for (final entry in _seen.entries) {
      if (swept >= 64) break;
      if (now.difference(entry.value) > ttl) {
        staleKeys.add(entry.key);
        swept++;
      } else {
        break; // oldest remaining is still fresh → so are all later ones
      }
    }
    for (final key in staleKeys) {
      _seen.remove(key);
    }
    if (_seen.containsKey(msgId)) return true;
    if (_seen.length >= maxEntries) {
      _seen.remove(_seen.keys.first);
    }
    _seen[msgId] = now;
    return false;
  }
}
