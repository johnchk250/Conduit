import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:conduit/src/core/config_store.dart';
import 'package:conduit/src/net/peer_registry.dart';
import 'package:conduit/src/net/peer_session.dart';
import 'package:conduit/src/protocol/wire.dart';
import 'package:conduit/src/storage/db_factory.dart';
import 'package:conduit/src/storage/index_db.dart';
import 'package:conduit/src/sync/engine.dart';
import 'package:conduit/src/sync/manifest.dart';
import 'package:conduit/src/sync/version_vector.dart';
import 'package:conduit/src/sync/vault_log.dart';

/// Regression tests for Bug #6: a delete on side A created a tombstone that
/// travelled to side B and landed in B's DB, but B NEVER removed the file from
/// disk. Delete-to-disk was unimplemented ("Phase 4" in the comments) and
/// stubbed with `continue`. These tests pin the four now-wired behaviors:
///
///   1. An authoritative peer tombstone (its version dominates-or-equals our
///      live row) → the file is REMOVED from our disk at receive time.
///   2. A CONCURRENT local edit (our version has a counter the delete lacks)
///      → the file is KEPT and the tombstone is not stored as authoritative
///      (edit wins over delete — the edge case a naive sweep would get wrong).
///   3. An orphan file whose DB row is already a tombstone but whose bytes are
///      still on disk → removed by the reconcile-time sweep (backlog cleanup).
///   4. The live map still drops the tombstone so a later resurrection fetch
///      can re-add it.
///
/// The engine is fully real (V2 path, FFI SQLite). Only the transport is faked
/// (a `_FakeSession` that captures sends and accepts injected frames), reusing
/// the proven harness shape from engine_v2_test.dart.
const _me = 'AAAA-1111';
const _peer = 'BBBB-2222';

void main() {
  late _Harness h;

  setUp(() async {
    DbFactory.init();
    h = await _Harness.create();
  });

  tearDown(() async {
    await h.dispose();
  });

  test('authoritative peer tombstone removes the file from disk', () async {
    // We have a live file; the peer deletes it (tombstone version dominates).
    // After delivery the bytes MUST be gone from disk.
    h.aliceFs.files['doomed.txt'] = utf8.encode('bye bye');
    await h.alice.startPair(h.pair);
    // startPair seeds the row with version {me:1}; read the real row so the
    // tombstone we build genuinely dominates it (me-counter equal, peer bumped).
    final aliceRow = (await h.aliceDb.get('doomed.txt'))!;

    h.connectAlice();

    final tombstone = IndexEntry(
      relPath: 'doomed.txt',
      size: 0,
      mtime: 0,
      sha256: '',
      version: aliceRow.version.bump(_peer), // {me:1, peer:1} dominates {me:1}
      sequence: aliceRow.sequence + 1,
      deleted: true,
    );
    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': [tombstone.toJson()],
      'fromSequence': 0,
    });
    await h.pump();

    expect(h.aliceFs.files.containsKey('doomed.txt'), isFalse,
        reason: 'Bug #6: the peer tombstoned the file; it must be deleted from '
            'disk, not just recorded in the DB.');
    final row = await h.aliceDb.get('doomed.txt');
    expect(row!.deleted, isTrue);
    final history = await h.alice.vaultEntries(h.pair);
    expect(history.single.reason, VaultReason.peerDelete);
    expect(history.single.sourcePeerId, _peer);

    // Restore and index resurrection happen under one scan guard.
    final restoredBytes = h.aliceFs.files[history.single.vaultPath]!;
    final writeStarted = Completer<void>();
    final releaseWrite = Completer<void>();
    h.aliceFs.pauseNextWrite(writeStarted, releaseWrite.future);
    final restore = h.alice.restoreVaultEntry(h.pair, history.single);
    await writeStarted.future;
    final duringRestoreDelivery = h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': [tombstone.toJson()],
      'fromSequence': 0,
    });
    releaseWrite.complete();
    final restoreResult = await restore;
    await duringRestoreDelivery;
    expect(restoreResult, RestoreResult.restoredAndQueued);
    final restoredRow = (await h.aliceDb.get('doomed.txt'))!;
    expect(restoredRow.deleted, isFalse);
    expect(restoredRow.version.dominates(tombstone.version), isTrue);
    expect(restoredRow.localSha, sha256.convert(restoredBytes).toString());
    expect(h.aliceFs.files.containsKey(history.single.vaultPath), isTrue,
        reason: 'restore must keep the source recovery copy');

    // The peer may retransmit the old tombstone before it learns about the
    // resurrection. It is stale and must not delete the restored file again.
    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': [tombstone.toJson()],
      'fromSequence': 0,
    });
    await h.pump();
    expect(h.aliceFs.files['doomed.txt'], restoredBytes);
    expect((await h.aliceDb.get('doomed.txt'))!.deleted, isFalse);
  });

  test('concurrent local edit WINS over the delete (file is kept)', () async {
    // The critical edge case: our live row has a counter the tombstone lacks
    // (we edited it at the same instant the peer deleted it). The vectors are
    // CONCURRENT → our edit must win → the file stays on disk.
    h.aliceFs.files['edited.txt'] = utf8.encode('my new content');
    await h.alice.startPair(h.pair);
    // Our live row: {me:3} (we edited twice). Peer tombstone only knows {peer:2}
    // and lacks our me-counter → concurrent.
    final aliceRow = IndexEntry(
      relPath: 'edited.txt',
      size: 14,
      mtime: 0,
      sha256: sha256.convert(utf8.encode('my new content')).toString(),
      version: VersionVector({_me: 3}),
      sequence: 5,
      localSha: sha256.convert(utf8.encode('my new content')).toString(),
    );
    await h.aliceDb.applyRemote(aliceRow);

    h.connectAlice();

    final tombstone = IndexEntry(
      relPath: 'edited.txt',
      size: 0,
      mtime: 0,
      sha256: '',
      version:
          VersionVector({_peer: 2}), // no me-counter → concurrent with {me:3}
      sequence: 6,
      deleted: true,
    );
    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': [tombstone.toJson()],
      'fromSequence': 0,
    });
    await h.pump();

    expect(h.aliceFs.files.containsKey('edited.txt'), isTrue,
        reason: 'A concurrent local edit must WIN over a peer delete; the file '
            'must not be removed. A naive tombstone-sweep would wrongly delete '
            'this user edit.');
    // The peer learns of our edit on its next reconcile and resurrects the file.
  });

  test(
      'small peer delete burst is not blocked just because its frame is all deletes',
      () async {
    for (var i = 0; i < 20; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);
    final rows = [
      await h.aliceDb.get('file_0.txt'),
      await h.aliceDb.get('file_1.txt'),
    ];
    h.connectAlice();

    final tombstones = <Map<String, dynamic>>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i]!;
      tombstones.add(IndexEntry(
        relPath: row.relPath,
        size: row.size,
        mtime: row.mtime,
        sha256: row.sha256,
        version: row.version.bump(_peer),
        sequence: row.sequence + 100,
        deleted: true,
      ).toJson());
    }

    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': tombstones,
      'fromSequence': 0,
    });

    expect(h.aliceFs.files.containsKey('file_0.txt'), isFalse);
    expect(h.aliceFs.files.containsKey('file_1.txt'), isFalse);
    expect(h.aliceFs.files.containsKey('file_2.txt'), isTrue);
  });

  test('blocks a peer deletion burst at ten files and seventy percent',
      () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);
    final rows = <IndexEntry>[];
    for (var i = 0; i < 10; i++) {
      rows.add((await h.aliceDb.get('file_$i.txt'))!);
    }
    h.connectAlice();

    final tombstones = <Map<String, dynamic>>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      tombstones.add(IndexEntry(
        relPath: row.relPath,
        size: row.size,
        mtime: row.mtime,
        sha256: row.sha256,
        version: row.version.bump(_peer),
        sequence: row.sequence + 100,
        deleted: true,
      ).toJson());
    }

    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': tombstones,
      'fromSequence': 0,
    });

    for (var i = 0; i < 14; i++) {
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isTrue);
    }
    for (var i = 0; i < 10; i++) {
      expect((await h.aliceDb.get('file_$i.txt'))!.deleted, isFalse);
    }
  });

  test('explicitly-approved peer mass-delete frame is applied', () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);
    final rows = <IndexEntry>[];
    for (var i = 0; i < 10; i++) {
      rows.add((await h.aliceDb.get('file_$i.txt'))!);
    }
    h.connectAlice();

    final tombstones = <Map<String, dynamic>>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      tombstones.add(IndexEntry(
        relPath: row.relPath,
        size: row.size,
        mtime: row.mtime,
        sha256: row.sha256,
        version: row.version.bump(_peer),
        sequence: row.sequence + 100,
        deleted: true,
        deletionApproved: true,
      ).toJson());
    }

    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': tombstones,
      'fromSequence': 0,
    });

    for (var i = 0; i < 10; i++) {
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isFalse);
      expect((await h.aliceDb.get('file_$i.txt'))!.deleted, isTrue);
      expect((await h.aliceDb.get('file_$i.txt'))!.deletionApproved, isTrue);
    }
    for (var i = 10; i < 14; i++) {
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isTrue);
    }
  });

  test('blocked peer mass-delete can be accepted on the receiving device',
      () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);
    final rows = <IndexEntry>[];
    for (var i = 0; i < 14; i++) {
      rows.add((await h.aliceDb.get('file_$i.txt'))!);
    }
    h.connectAlice();

    final tombstones = <Map<String, dynamic>>[];
    for (var i = 0; i < 10; i++) {
      final row = rows[i];
      tombstones.add(IndexEntry(
        relPath: row.relPath,
        size: row.size,
        mtime: row.mtime,
        sha256: row.sha256,
        version: row.version.bump(_peer),
        sequence: row.sequence + 100,
        deleted: true,
      ).toJson());
    }

    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': tombstones,
      'fromSequence': 0,
    });
    await h.pump();

    expect(h.alice.incomingDeletionHoldCountFor(h.pair.id), 10);
    for (var i = 0; i < 10; i++) {
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isTrue);
      expect((await h.aliceDb.get('file_$i.txt'))!.deleted, isFalse);
    }

    final accepted = await h.alice.acceptIncomingDeletionHold(h.pair);
    await h.pump();

    expect(accepted, 10);
    expect(h.alice.incomingDeletionHoldCountFor(h.pair.id), 0);
    for (var i = 0; i < 10; i++) {
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isFalse);
      final row = (await h.aliceDb.get('file_$i.txt'))!;
      expect(row.deleted, isTrue);
      expect(row.deletionApproved, isTrue);
    }
    for (var i = 10; i < 14; i++) {
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isTrue);
    }
  });

  test('accepting a blocked peer mass-delete keeps concurrently edited files',
      () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);
    final rows = <IndexEntry>[];
    for (var i = 0; i < 14; i++) {
      rows.add((await h.aliceDb.get('file_$i.txt'))!);
    }

    // Local edit of file_5 AFTER the rows above were read: our live version
    // now beats the peer's tombstone for that one path.
    h.aliceFs.files['file_5.txt'] = utf8.encode('edited locally');
    await h.alice.reconcile(h.pair, null);
    h.connectAlice();

    final tombstones = <Map<String, dynamic>>[];
    for (var i = 0; i < 10; i++) {
      final row = rows[i];
      tombstones.add(IndexEntry(
        relPath: row.relPath,
        size: row.size,
        mtime: row.mtime,
        sha256: row.sha256,
        version: row.version.bump(_peer),
        sequence: row.sequence + 100,
        deleted: true,
      ).toJson());
    }

    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': tombstones,
      'fromSequence': 0,
    });
    await h.pump();
    expect(h.alice.incomingDeletionHoldCountFor(h.pair.id), 10);

    final accepted = await h.alice.acceptIncomingDeletionHold(h.pair);
    await h.pump();

    expect(accepted, 9);
    expect(h.aliceFs.files.containsKey('file_5.txt'), isTrue);
    expect((await h.aliceDb.get('file_5.txt'))!.deleted, isFalse);
    expect(h.alice.incomingDeletionHoldCountFor(h.pair.id), 0);
    for (var i = 0; i < 10; i++) {
      if (i == 5) continue;
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isFalse);
      expect((await h.aliceDb.get('file_$i.txt'))!.deleted, isTrue);
    }
  });

  test('local mass-delete hold can be explicitly approved and advertised',
      () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);

    for (var i = 0; i < 10; i++) {
      h.aliceFs.files.remove('file_$i.txt');
    }
    await h.alice.reconcile(h.pair, h.session);
    expect(h.alice.localDeletionHoldCountFor(h.pair.id), 10);
    expect((await h.aliceDb.get('file_0.txt'))!.deleted, isFalse);

    h.session.sent.clear();
    final approved = await h.alice.approveLocalDeletionHold(h.pair);
    await h.pump();

    expect(approved, 10);
    expect(h.alice.localDeletionHoldCountFor(h.pair.id), 0);
    for (var i = 0; i < 10; i++) {
      final row = (await h.aliceDb.get('file_$i.txt'))!;
      expect(row.deleted, isTrue);
      expect(row.deletionApproved, isTrue);
    }

    final advertised = h.session.sent
        .where((frame) => frame['t'] == Msg.indexUpdate)
        .expand((frame) => (frame['entries'] as List? ?? const []))
        .whereType<Map>()
        .where((entry) => entry['deleted'] == true)
        .toList(growable: false);
    expect(advertised.length, 10);
    expect(
        advertised.every((entry) => entry['deletionApproved'] == true), isTrue);
  });

  test('approved orphan tombstones are never re-blocked by retry safety',
      () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);

    for (var i = 0; i < 10; i++) {
      final row = (await h.aliceDb.get('file_$i.txt'))!;
      await h.aliceDb.applyRemote(IndexEntry(
        relPath: row.relPath,
        size: row.size,
        mtime: row.mtime,
        sha256: row.sha256,
        version: row.version.bump(_peer),
        sequence: row.sequence + 100,
        deleted: true,
        deletionApproved: true,
      ));
    }

    await h.alice.reconcile(h.pair, null);
    await h.pump();

    for (var i = 0; i < 10; i++) {
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isFalse);
    }
    for (var i = 10; i < 14; i++) {
      expect(h.aliceFs.files.containsKey('file_$i.txt'), isTrue);
    }
  });

  test(
      'orphan backlog: a tombstoned DB row whose file is still on disk is '
      'removed by the reconcile sweep', () async {
    // Reproduce the exact pre-fix state: the DB has a tombstone but disk still
    // holds the bytes (this is what every phone orphan looked like before the
    // fix). The reconcile-time sweep must clean it even with no fresh wire
    // message.
    h.aliceFs.files['orphan.txt'] = utf8.encode('leftover');
    await h.alice.startPair(h.pair);
    // Inject the tombstone row directly (as if it arrived in an earlier run
    // before the delete-to-disk code existed). Sequence must exceed the seed
    // row's (1) so applyRemote's sequence guard stores it as deleted.
    await h.aliceDb.applyRemote(IndexEntry(
      relPath: 'orphan.txt',
      size: 0,
      mtime: 0,
      sha256: '',
      version: VersionVector({_peer: 1}),
      sequence: 2,
      deleted: true,
    ));
    final injected = await h.aliceDb.get('orphan.txt');
    expect(injected!.deleted, isTrue,
        reason: 'tombstone injected for the test');
    expect(h.aliceFs.files.containsKey('orphan.txt'), isTrue); // the orphan

    // A reconcile with no peer runs the scan + sweep. The sweep sees the
    // tombstone row + file-on-disk and deletes it.
    await h.alice.reconcile(h.pair, null);
    await h.pump();

    expect(h.aliceFs.files.containsKey('orphan.txt'), isFalse,
        reason: 'Bug #6 backlog: the reconcile sweep must remove a file whose '
            'DB row is a tombstone even when no fresh wire message drove it.');
  });

  test('live map drops the tombstone so a later resurrection can re-fetch',
      () async {
    // After a tombstone lands, _peerLive must no longer offer the path (so the
    // diff doesn't treat a deleted file as something we still have), AND a
    // subsequent live advertisement for the same path re-adds it (resurrection).
    h.aliceFs.files['x.txt'] = utf8.encode('content');
    await h.alice.startPair(h.pair);
    final aliceRow = (await h.aliceDb.get('x.txt'))!; // startPair seeds {me:1}

    h.connectAlice();

    final tombstone = IndexEntry(
      relPath: 'x.txt',
      size: 0,
      mtime: 0,
      sha256: '',
      version: aliceRow.version.bump(_peer), // dominates {me:1} → deleteWins
      sequence: aliceRow.sequence + 1,
      deleted: true,
    );
    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': [tombstone.toJson()],
      'fromSequence': 0,
    });
    await h.pump();
    expect(h.alice.peerLiveFor(h.pair.id)?.containsKey('x.txt'), isFalse,
        reason: 'tombstone must drop the path from the live map');

    // Now the peer brings it back (resurrection): a live entry for the same
    // path. _handleIndexFrame must re-add it to the live map.
    final resurrected = IndexEntry(
      relPath: 'x.txt',
      size: 7,
      mtime: 0,
      sha256: sha256.convert(utf8.encode('content')).toString(),
      version: VersionVector({_me: 1, _peer: 3}),
      sequence: tombstone.sequence + 1,
      deleted: false,
    );
    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': [resurrected.toJson()],
      'fromSequence': 0,
    });
    await h.pump();
    expect(h.alice.peerLiveFor(h.pair.id)?.containsKey('x.txt'), isTrue,
        reason: 'a live advertisement for a previously-tombstoned path must '
            're-add it to the live map (resurrection path)');
  });

  test('pairing returns before the initial index build finishes', () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    // Park the scanner inside its first directory listing.
    final gate = Completer<void>();
    h.aliceFs.listGate = gate;

    // Must return while the scan is still blocked — this is what keeps the
    // folder invite/accept handshake instant for large folders.
    await h.alice.startPair(h.pair, awaitInitialSeed: false);
    expect((await h.aliceDb.get('file_0.txt')), isNull,
        reason: 'the pair must be registered and usable before any file has '
            'been indexed');

    gate.complete();
    h.aliceFs.listGate = null;
    for (var i = 0;
        i < 100 && (await h.aliceDb.get('file_0.txt')) == null;
        i++) {
      await h.pump();
    }
    final seeded = (await h.aliceDb.get('file_0.txt'))!;
    expect(seeded.deleted, isFalse,
        reason: 'the background seed must complete once unblocked');
  });

  test('own deletion echoes are excluded from remote mass-delete hold',
      () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);
    for (var i = 0; i < 10; i++) {
      h.aliceFs.files.remove('file_$i.txt');
      await h.aliceDb.markDeletedLocal(
        relPath: 'file_$i.txt',
        deviceId: _me,
        deletionApproved: false,
      );
    }
    await h.alice.reconcile(h.pair, null);
    await h.pump();
    expect(h.alice.pendingDeletionApprovalCountFor(h.pair.id), 10);

    h.connectAlice();
    final rows = <IndexEntry>[];
    for (var i = 0; i < 10; i++) {
      rows.add((await h.aliceDb.get('file_$i.txt'))!);
    }
    final echo = <Map<String, dynamic>>[];
    for (final row in rows) {
      echo.add(IndexEntry(
        relPath: row.relPath,
        size: row.size,
        mtime: row.mtime,
        sha256: row.sha256,
        version: row.version.bump(_peer),
        sequence: row.sequence + 100,
        deleted: true,
      ).toJson());
    }
    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': echo,
      'fromSequence': 0,
    });
    await h.pump();
    expect(h.alice.incomingDeletionHoldCountFor(h.pair.id), 0,
        reason:
            'echoes of our own deleted paths must not count toward the guard');
  });

  test('unapproved tombstone backlog can be confirmed durably', () async {
    for (var i = 0; i < 14; i++) {
      h.aliceFs.files['file_$i.txt'] = utf8.encode('$i');
    }
    await h.alice.startPair(h.pair);
    for (var i = 0; i < 10; i++) {
      h.aliceFs.files.remove('file_$i.txt');
      await h.aliceDb.markDeletedLocal(
        relPath: 'file_$i.txt',
        deviceId: _me,
        deletionApproved: false,
      );
    }
    await h.alice.reconcile(h.pair, null);
    await h.pump();
    expect(h.alice.pendingDeletionApprovalCountFor(h.pair.id), 10);
    h.connectAlice();
    final approved = await h.alice.confirmPastDeletions(h.pair);
    await h.pump();
    expect(approved, 10);
    expect(h.alice.pendingDeletionApprovalCountFor(h.pair.id), 0);
    for (var i = 0; i < 10; i++) {
      final row = (await h.aliceDb.get('file_$i.txt'))!;
      expect(row.deleted, isTrue);
      expect(row.deletionApproved, isTrue);
    }
    final advertised = h.session.sent
        .where((f) => f['t'] == Msg.indexUpdate)
        .expand((f) => (f['entries'] as List? ?? const []))
        .whereType<Map>()
        .where((e) => e['deleted'] == true)
        .toList(growable: false);
    expect(advertised.any((e) => e['deletionApproved'] == true), isTrue);
  });

  test(
      'mirrorToPeer: re-adding a previously deleted filename resurrects '
      'in place without moving to .syncversions', () async {
    final mirror = await _Harness.create(direction: SyncDirection.mirrorToPeer);
    addTearDown(mirror.dispose);

    final bytes = utf8.encode('medical-report-v1');
    mirror.aliceFs.files['Health/report.pdf'] = bytes;
    await mirror.alice.startPair(mirror.pair);
    expect((await mirror.aliceDb.get('Health/report.pdf'))!.deleted, isFalse);

    // User deletes or moves the file away -> local tombstone created.
    mirror.aliceFs.files.remove('Health/report.pdf');
    await mirror.alice.reconcile(mirror.pair, null);
    final tomb = (await mirror.aliceDb.get('Health/report.pdf'))!;
    expect(tomb.deleted, isTrue);
    expect(tomb.pendingDiskDelete, isFalse);

    // User puts a file with the exact same filename (and even identical bytes)
    // back into the folder.
    mirror.aliceFs.files['Health/report.pdf'] = bytes;
    mirror.aliceFs.moveToVaultCalls = 0;
    mirror.aliceFs.listFilesCalls = 0;
    await mirror.alice.reconcile(mirror.pair, null);

    expect(mirror.aliceFs.files['Health/report.pdf'], bytes);
    expect(mirror.aliceFs.moveToVaultCalls, 0);
    expect(await mirror.alice.vaultEntries(mirror.pair), isEmpty);
    expect(mirror.aliceFs.listFilesCalls, 1,
        reason: 'steady-state reconcile must not walk the tree twice');
    final resurrected = (await mirror.aliceDb.get('Health/report.pdf'))!;
    expect(resurrected.deleted, isFalse);
    expect(resurrected.version.dominates(tomb.version), isTrue);
  });

  test(
      'twoWay: re-adding a previously locally-deleted filename resurrects '
      'cleanly without moving to .syncversions', () async {
    final bytes = utf8.encode('original-file');
    h.aliceFs.files['notes/doc.txt'] = bytes;
    await h.alice.startPair(h.pair);

    h.aliceFs.files.remove('notes/doc.txt');
    await h.alice.reconcile(h.pair, null);
    final tomb = (await h.aliceDb.get('notes/doc.txt'))!;
    expect(tomb.deleted, isTrue);
    expect(tomb.pendingDiskDelete, isFalse);

    // Re-create the same filename later.
    final replacement = utf8.encode('new-file-same-name');
    h.aliceFs.files['notes/doc.txt'] = replacement;
    h.aliceFs.moveToVaultCalls = 0;
    h.aliceFs.listFilesCalls = 0;
    await h.alice.reconcile(h.pair, null);

    expect(h.aliceFs.files['notes/doc.txt'], replacement);
    expect(h.aliceFs.moveToVaultCalls, 0);
    expect(h.aliceFs.listFilesCalls, 1);
    final resurrected = (await h.aliceDb.get('notes/doc.txt'))!;
    expect(resurrected.deleted, isFalse);
    expect(resurrected.version.dominates(tomb.version), isTrue);
  });

  test(
      'twoWay: re-adding a filename after an already-completed peer delete '
      'resurrects cleanly instead of re-vaulting', () async {
    final bytes = utf8.encode('peer-deleted-then-recreated');
    h.aliceFs.files['reborn.txt'] = bytes;
    await h.alice.startPair(h.pair);
    final initial = (await h.aliceDb.get('reborn.txt'))!;
    h.connectAlice();

    final tombstone = IndexEntry(
      relPath: 'reborn.txt',
      size: 0,
      mtime: 0,
      sha256: '',
      version: initial.version.bump(_peer),
      sequence: initial.sequence + 1,
      deleted: true,
    );
    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': [tombstone.toJson()],
      'fromSequence': 0,
    });
    expect(h.aliceFs.files.containsKey('reborn.txt'), isFalse);
    final tombRow = (await h.aliceDb.get('reborn.txt'))!;
    expect(tombRow.deleted, isTrue);
    expect(tombRow.pendingDiskDelete, isFalse);
    expect(h.aliceFs.moveToVaultCalls, 1);

    // User later places a file with the same name (even identical bytes) back.
    h.aliceFs.files['reborn.txt'] = bytes;
    await h.alice.reconcile(h.pair, h.session);

    expect(h.aliceFs.files['reborn.txt'], bytes);
    expect(h.aliceFs.moveToVaultCalls, 1,
        reason: 're-created file must not be vaulted again');
    final resurrected = (await h.aliceDb.get('reborn.txt'))!;
    expect(resurrected.deleted, isFalse);
    expect(resurrected.version.dominates(tombstone.version), isTrue);
  });

  test(
      'pending peer delete does not overwrite newer local bytes written '
      'before retry sweep runs', () async {
    h.aliceFs.files['supersede.txt'] = utf8.encode('old-version');
    await h.alice.startPair(h.pair);
    final initial = (await h.aliceDb.get('supersede.txt'))!;

    // Peer tombstone landed while disk removal was deferred.
    await h.aliceDb.applyRemote(IndexEntry(
      relPath: 'supersede.txt',
      size: 0,
      mtime: 0,
      sha256: '',
      version: initial.version.bump(_peer),
      sequence: initial.sequence + 1,
      deleted: true,
    ));
    final pendingRow = (await h.aliceDb.get('supersede.txt'))!;
    expect(pendingRow.pendingDiskDelete, isTrue);

    // User replaces the file with different local content before the sweep.
    final fresh = utf8.encode('brand-new-local-content');
    h.aliceFs.files['supersede.txt'] = fresh;
    h.aliceFs.moveToVaultCalls = 0;
    await h.alice.reconcile(h.pair, null);

    expect(h.aliceFs.files['supersede.txt'], fresh);
    expect(h.aliceFs.moveToVaultCalls, 0);
    final resurrected = (await h.aliceDb.get('supersede.txt'))!;
    expect(resurrected.deleted, isFalse);
    expect(resurrected.pendingDiskDelete, isFalse);
  });

  test(
      'peer delete never permanently deletes live file when vaulting fails '
      'and retries safely once vaulting recovers', () async {
    final bytes = utf8.encode('must-not-lose-bytes');
    h.aliceFs.files['locked.txt'] = bytes;
    await h.alice.startPair(h.pair);
    final initial = (await h.aliceDb.get('locked.txt'))!;
    h.connectAlice();

    // Simulate transient vault failure (e.g. file locked / disk error).
    h.aliceFs.failMoveToVault = true;
    final tombstone = IndexEntry(
      relPath: 'locked.txt',
      size: 0,
      mtime: 0,
      sha256: '',
      version: initial.version.bump(_peer),
      sequence: initial.sequence + 1,
      deleted: true,
    );
    await h.deliverToAlice({
      't': Msg.indexUpdate,
      'pairId': h.pair.id,
      'folderId': h.pair.id,
      'entries': [tombstone.toJson()],
      'fromSequence': 0,
    });

    // Live file must remain untouched (never silently deleted without vault).
    expect(h.aliceFs.files['locked.txt'], bytes);
    final deferred = (await h.aliceDb.get('locked.txt'))!;
    expect(deferred.deleted, isTrue);
    expect(deferred.pendingDiskDelete, isTrue);

    // Once the lock clears, the next reconcile safely vaults and removes it.
    h.aliceFs.failMoveToVault = false;
    await h.alice.reconcile(h.pair, null);

    expect(h.aliceFs.files.containsKey('locked.txt'), isFalse);
    expect(h.aliceFs.moveToVaultCalls, 1);
    final completed = (await h.aliceDb.get('locked.txt'))!;
    expect(completed.deleted, isTrue);
    expect(completed.pendingDiskDelete, isFalse);
  });
}

// ---------------------------------------------------------------------------
// Harness: one real engine + a fake peer session (no real sockets)
// ---------------------------------------------------------------------------

class _Harness {
  _Harness._(
    this.tmp,
    this.alice,
    this.session,
    this.pair,
    this.aliceFs,
    this.aliceDb,
  );

  final Directory tmp;
  final SyncEngine alice;
  final _FakeSession session;
  final FolderPair pair;
  final FakeFs aliceFs;
  final IndexDb aliceDb;

  late DateTime _deliverDeadline;

  static Future<_Harness> create({
    SyncDirection direction = SyncDirection.twoWay,
  }) async {
    final tmp = await Directory.systemTemp.createTemp('del_prop_test_');
    final stateDir = Directory(p.join(tmp.path, 'alice', 'support'));
    await stateDir.create(recursive: true);

    final pair = FolderPair(
      id: 'pair-del',
      name: 'test',
      localPath: 'r',
      direction: direction,
      peerDeviceId: _peer,
    );

    final aliceFs = FakeFs();
    final cfgFile = File(p.join(tmp.path, 'alice', 'config.json'));
    final cfg = ConfigStore.forTest(cfgFile, {
      'folderPairs': [pair.toJson()],
      'pairedPeers': [
        PairedPeer(
                deviceId: _peer,
                name: 'Bob',
                platform: 'test',
                publicKeyB64: '')
            .toJson(),
      ],
    });

    final registry = PeerConnectionRegistry();
    final alice = SyncEngine(
      fs: aliceFs,
      config: cfg,
      stateDir: stateDir,
      registry: registry,
      deviceId: _me,
    );
    final aliceDb = await IndexDb.open(pair.id, stateDir);

    final session = _FakeSession(
        peer: PairedPeer(
      deviceId: _peer,
      name: 'Bob',
      platform: 'test',
      publicKeyB64: '',
    ));
    registry.publish(_peer, session);

    return _Harness._(tmp, alice, session, pair, aliceFs, aliceDb);
  }

  void connectAlice() => alice.onPeerConnected(session);

  Future<void> deliverToAlice(Map<String, dynamic> frame) async {
    _deliverDeadline = DateTime.now().add(const Duration(seconds: 8));
    var handlerDone = false;
    final pending = alice.handlePeerMessageForTest(session, frame);
    pending.whenComplete(() => handlerDone = true);
    // A tombstone delivery may kick a reconcile that holds `scanning`; pump
    // until the handler settles and the pair goes idle.
    while (true) {
      await pump();
      final stillScanning = alice.stateFor(pair.id)?.scanning ?? false;
      if (handlerDone && !stillScanning) break;
      if (DateTime.now().isAfter(_deliverDeadline)) break;
    }
    try {
      await pending.timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> pump([Duration d = const Duration(milliseconds: 20)]) =>
      Future<void>.delayed(d);

  Future<void> dispose() async {
    await aliceDb.close();
    await alice.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  }
}

class _FakeSession implements PeerSession {
  _FakeSession({required this.peer});
  @override
  final PairedPeer peer;
  @override
  final int generation = 1;
  final List<Map<String, dynamic>> sent = [];

  @override
  set onMessage(void Function(Map<String, dynamic> msg) handler) {}
  @override
  set onError(void Function(Object error) handler) {}
  @override
  set onDone(void Function() handler) {}

  @override
  bool get isClosed => false;

  bool _linkReady = true;

  @override
  bool get hasReceivedLinkReady => _linkReady;

  @override
  bool get isLinkReady => _linkReady && !isClosed;

  @override
  void Function()? onLinkReady;

  @override
  bool markLinkReady() {
    if (_linkReady) return false;
    _linkReady = true;
    onLinkReady?.call();
    return true;
  }

  @override
  void send(Map<String, dynamic> msg) {
    msg['msgId'] ??= 'test-${sent.length}';
    sent.add(msg);
  }

  Future<void> sendAsync(Map<String, dynamic> msg) async => send(msg);

  @override
  void startHeartbeat({required void Function() onDead}) {}
  @override
  void restartHeartbeat() {}
  @override
  void handlePong(String? hbId) {}
  @override
  void stopHeartbeat() {}
  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// In-memory FileSystemAccess (same minimal surface as the engine V2 test FakeFs).
class FakeFs implements FileSystemAccess {
  FakeFs([Map<String, List<int>>? initial]) {
    if (initial != null) files.addAll(initial);
  }
  final Map<String, List<int>> files = {};
  int _vaultSequence = 0;
  int moveToVaultCalls = 0;
  int listFilesCalls = 0;
  bool failMoveToVault = false;
  Completer<void>? _nextWriteStarted;
  Future<void>? _nextWriteRelease;

  void pauseNextWrite(
    Completer<void> started,
    Future<void> release,
  ) {
    _nextWriteStarted = started;
    _nextWriteRelease = release;
  }

  /// When set, every [listFiles] call parks until completed — used to hold
  /// the scanner mid-traversal deterministically.
  Completer<void>? listGate;

  @override
  bool get isAndroidSAF => false;

  @override
  Future<List<String>> listFiles(String rootPath) async {
    listFilesCalls++;
    final gate = listGate;
    if (gate != null) await gate.future;
    return files.keys
        .where((k) => !k.startsWith('.syncversions/'))
        .toList(growable: false);
  }

  @override
  Future<FileEntry?> stat(String rootPath, String relPath) async {
    final data = files[relPath];
    if (data == null) return null;
    return FileEntry(relPath: relPath, size: data.length, mtime: 1, sha256: '');
  }

  @override
  Stream<List<int>> openRead(String rootPath, String relPath,
      [int offset = 0]) async* {
    final data = files[relPath];
    if (data == null) return;
    yield data.sublist(offset);
  }

  @override
  Future<void> write(String rootPath, String relPath, List<int> data) async {
    final started = _nextWriteStarted;
    final release = _nextWriteRelease;
    _nextWriteStarted = null;
    _nextWriteRelease = null;
    started?.complete();
    if (release != null) await release;
    files[relPath] = List<int>.of(data);
  }

  @override
  Future<void> append(String rootPath, String relPath, List<int> data) async =>
      files[relPath] = [...?files[relPath], ...data];

  @override
  Future<bool> delete(String rootPath, String relPath) async =>
      files.remove(relPath) != null;

  @override
  Future<String> moveToVault(String rootPath, String relPath) async {
    if (failMoveToVault) {
      throw const FileSystemException('simulated vault lock');
    }
    moveToVaultCalls++;
    final data = files.remove(relPath);
    if (data == null) throw StateError('source missing');
    final vaultPath = '.syncversions/$relPath.${_vaultSequence++}';
    files[vaultPath] = data;
    return vaultPath;
  }
}
