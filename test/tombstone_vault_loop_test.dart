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
import 'package:conduit/src/sync/vault_log.dart';
import 'package:conduit/src/sync/version_vector.dart';

const _me = 'AAAA-1111';
const _peer = 'BBBB-2222';

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

void main() {
  setUpAll(DbFactory.init);

  group('tombstone vs _peerLive loop prevention', () {
    test(
        'receiveOnly: pre-existing local tombstone (higher sequence) + stale '
        'lower-sequence peer live entry heals once with zero vault/refetch loop',
        () async {
      final h = await _Harness.create(direction: SyncDirection.receiveOnly);
      addTearDown(h.dispose);

      final img1 = utf8.encode('photo-one-bytes');
      final img2 = utf8.encode('photo-two-bytes');
      final sha1 = _sha(img1);
      final sha2 = _sha(img2);
      h.bobFs.files['photo1.jpg'] = img1;
      h.bobFs.files['photo2.jpg'] = img2;

      await h.alice.startPair(h.pair);
      // Seed pre-existing local tombstones with higher local sequences (e.g.
      // left in SQLite from earlier sessions on a receiveOnly pair).
      for (var i = 0; i < 8; i++) {
        await h.aliceDb.upsertLocal(
          relPath: 'bump_$i.txt',
          size: 1,
          mtime: 1,
          sha256: _sha([i]),
          deviceId: _me,
        );
        await h.aliceDb.markDeletedLocal(relPath: 'bump_$i.txt', deviceId: _me);
      }
      await h.aliceDb.applyRemote(IndexEntry(
        relPath: 'photo1.jpg',
        size: img1.length,
        mtime: 1000,
        sha256: sha1,
        version: VersionVector({_peer: 1}),
        sequence: 1,
      ));
      await h.aliceDb.confirmLocalObservation(relPath: 'photo1.jpg', sha: sha1);
      await h.aliceDb.markDeletedLocal(relPath: 'photo1.jpg', deviceId: _me);

      await h.aliceDb.applyRemote(IndexEntry(
        relPath: 'photo2.jpg',
        size: img2.length,
        mtime: 1000,
        sha256: sha2,
        version: VersionVector({_peer: 1}),
        sequence: 2,
      ));
      await h.aliceDb.confirmLocalObservation(relPath: 'photo2.jpg', sha: sha2);
      await h.aliceDb.markDeletedLocal(relPath: 'photo2.jpg', deviceId: _me);

      final row1Before = (await h.aliceDb.get('photo1.jpg'))!;
      final row2Before = (await h.aliceDb.get('photo2.jpg'))!;
      expect(row1Before.deleted, isTrue);
      expect(row2Before.deleted, isTrue);
      expect(row1Before.sequence, greaterThan(1));
      expect(row2Before.sequence, greaterThan(2));

      h.connectAlice();
      // Peer sends live entries with lower sequences and non-dominating
      // versions ({_peer: 1} vs {_peer: 1, _me: 1}).
      await h.deliverToAlice({
        't': Msg.indexUpdate,
        'pairId': h.pair.id,
        'folderId': h.pair.id,
        'fromSequence': 0,
        'entries': [
          _liveEntry('photo1.jpg', img1, sequence: 1, version: {_peer: 1})
              .toJson(),
          _liveEntry('photo2.jpg', img2, sequence: 2, version: {_peer: 1})
              .toJson(),
        ],
      });
      await h.pumpUntil(() =>
          h.aliceFs.files.containsKey('photo1.jpg') &&
          h.aliceFs.files.containsKey('photo2.jpg') &&
          h.alice.stateFor(h.pair.id)?.scanning != true);

      expect(h.aliceFs.files['photo1.jpg'], img1);
      expect(h.aliceFs.files['photo2.jpg'], img2);
      expect((await h.aliceDb.get('photo1.jpg'))!.deleted, isFalse);
      expect((await h.aliceDb.get('photo2.jpg'))!.deleted, isFalse);
      expect((await h.aliceDb.get('photo1.jpg'))!.localSha, sha1);
      expect((await h.aliceDb.get('photo2.jpg'))!.localSha, sha2);
      expect(h.aliceFs.moveToVaultCalls, 0);
      expect(await h.alice.vaultEntries(h.pair), isEmpty);

      final initialFetches = h.session.sent
          .where((m) => m['t'] == Msg.request)
          .map((m) => m['name'])
          .toList();
      expect(initialFetches, unorderedEquals(['photo1.jpg', 'photo2.jpg']));

      // Run multiple subsequent reconciles (modeling FolderWatcher re-fires).
      h.session.sent.clear();
      for (var i = 0; i < 5; i++) {
        await h.alice.reconcile(h.pair, h.session);
      }

      expect(h.aliceFs.files['photo1.jpg'], img1);
      expect(h.aliceFs.files['photo2.jpg'], img2);
      expect(h.aliceFs.moveToVaultCalls, 0);
      expect(await h.alice.vaultEntries(h.pair), isEmpty);
      expect(
        h.session.sent.where((m) => m['t'] == Msg.request),
        isEmpty,
        reason: 'must never re-fetch after healing and confirming bytes',
      );
    });

    test(
        'receiveOnly: local deletion does not create a permanent tombstone '
        'or local deletion hold, and re-syncs cleanly once', () async {
      final h = await _Harness.create(direction: SyncDirection.receiveOnly);
      addTearDown(h.dispose);

      final entries = <Map<String, dynamic>>[];
      for (var i = 0; i < 12; i++) {
        final bytes = utf8.encode('img-$i');
        final name = 'img_$i.jpg';
        h.bobFs.files[name] = bytes;
        entries.add(
          _liveEntry(name, bytes, sequence: i + 1, version: {_peer: 1})
              .toJson(),
        );
      }
      await h.alice.startPair(h.pair);
      h.connectAlice();
      await h.deliverToAlice({
        't': Msg.indexUpdate,
        'pairId': h.pair.id,
        'folderId': h.pair.id,
        'fromSequence': 0,
        'entries': entries,
      });
      await h.pumpUntil(() =>
          h.aliceFs.files.length >= 12 &&
          h.alice.stateFor(h.pair.id)?.scanning != true);

      // Delete 10/12 files locally (>70%, >=10 threshold).
      for (var i = 0; i < 10; i++) {
        h.aliceFs.files.remove('img_$i.jpg');
      }
      h.session.sent.clear();
      await h.reconcileServing();

      expect(h.alice.localDeletionHoldCountFor(h.pair.id), 0);
      expect(h.aliceFs.moveToVaultCalls, 0);
      for (var i = 0; i < 10; i++) {
        final row = (await h.aliceDb.get('img_$i.jpg'))!;
        expect(row.deleted, isFalse);
        expect(h.aliceFs.files['img_$i.jpg'], utf8.encode('img-$i'));
      }

      // Subsequent reconciles must be complete no-ops.
      h.session.sent.clear();
      for (var i = 0; i < 4; i++) {
        await h.alice.reconcile(h.pair, h.session);
      }
      expect(h.aliceFs.moveToVaultCalls, 0);
      expect(h.session.sent.where((m) => m['t'] == Msg.request), isEmpty);
    });

    test(
        'twoWay: local tombstone (higher sequence, dominating version) + '
        'incoming stale peer live entry stays deleted with zero vault/refetch loop',
        () async {
      final h = await _Harness.create(direction: SyncDirection.twoWay);
      addTearDown(h.dispose);

      final img = utf8.encode('deleted-photo');
      final imgSha = _sha(img);
      h.bobFs.files['photo.jpg'] = img;

      await h.alice.startPair(h.pair);
      // Seed prior sequence bumps so Alice's local tombstone sequence > Bob's.
      for (var i = 0; i < 6; i++) {
        await h.aliceDb.upsertLocal(
          relPath: 'other_$i.txt',
          size: 1,
          mtime: 1,
          sha256: _sha([i]),
          deviceId: _me,
        );
      }
      await h.aliceDb.applyRemote(IndexEntry(
        relPath: 'photo.jpg',
        size: img.length,
        mtime: 1000,
        sha256: imgSha,
        version: VersionVector({_peer: 1}),
        sequence: 1,
      ));
      await h.aliceDb
          .confirmLocalObservation(relPath: 'photo.jpg', sha: imgSha);
      await h.aliceDb.markDeletedLocal(
        relPath: 'photo.jpg',
        deviceId: _me,
        deletionApproved: true,
      );
      final tombstone = (await h.aliceDb.get('photo.jpg'))!;
      expect(tombstone.deleted, isTrue);
      expect(tombstone.version, VersionVector({_peer: 1, _me: 1}));
      expect(tombstone.sequence, greaterThan(1));

      h.connectAlice();
      // Peer sends live entry with lower sequence and non-dominating version.
      await h.deliverToAlice({
        't': Msg.indexUpdate,
        'pairId': h.pair.id,
        'folderId': h.pair.id,
        'fromSequence': 0,
        'entries': [
          _liveEntry('photo.jpg', img, sequence: 1, version: {_peer: 1})
              .toJson(),
        ],
      });

      // Also test stale peer live entry with HIGHER per-device sequence.
      await h.deliverToAlice({
        't': Msg.indexUpdate,
        'pairId': h.pair.id,
        'folderId': h.pair.id,
        'fromSequence': 1,
        'entries': [
          _liveEntry('photo.jpg', img, sequence: 999, version: {_peer: 1})
              .toJson(),
        ],
      });

      for (var i = 0; i < 5; i++) {
        await h.alice.reconcile(h.pair, h.session);
      }

      expect(h.aliceFs.files.containsKey('photo.jpg'), isFalse);
      expect((await h.aliceDb.get('photo.jpg'))!.deleted, isTrue);
      expect(
        h.alice.peerLiveFor(h.pair.id)?.containsKey('photo.jpg') ?? false,
        isFalse,
      );
      expect(h.aliceFs.moveToVaultCalls, 0);
      expect(h.session.sent.where((m) => m['t'] == Msg.request), isEmpty);
      expect(
        h.session.sent
            .where((m) => m['t'] == Msg.indexUpdate)
            .expand((m) => m['entries'] as List)
            .whereType<Map>()
            .any((e) => e['path'] == 'photo.jpg' && e['deleted'] == true),
        isTrue,
        reason: 'twoWay delete propagation must still advertise tombstone',
      );
    });

    test(
        'twoWay: peer live entry already in _peerLive before local delete '
        'does not re-fetch on subsequent reconciles', () async {
      final h = await _Harness.create(direction: SyncDirection.twoWay);
      addTearDown(h.dispose);

      final img = utf8.encode('synced-then-deleted');
      h.bobFs.files['photo.jpg'] = img;
      await h.alice.startPair(h.pair);
      h.connectAlice();

      await h.deliverToAlice({
        't': Msg.indexUpdate,
        'pairId': h.pair.id,
        'folderId': h.pair.id,
        'fromSequence': 0,
        'entries': [
          _liveEntry('photo.jpg', img, sequence: 1, version: {_peer: 1})
              .toJson(),
        ],
      });
      await h.pumpUntil(() =>
          h.aliceFs.files.containsKey('photo.jpg') &&
          h.alice.stateFor(h.pair.id)?.scanning != true);

      // User deletes photo.jpg locally while _peerLive still holds it.
      h.aliceFs.files.remove('photo.jpg');
      h.session.sent.clear();
      for (var i = 0; i < 5; i++) {
        await h.alice.reconcile(h.pair, h.session);
      }

      expect(h.aliceFs.files.containsKey('photo.jpg'), isFalse);
      expect((await h.aliceDb.get('photo.jpg'))!.deleted, isTrue);
      expect(h.aliceFs.moveToVaultCalls, 0);
      expect(h.session.sent.where((m) => m['t'] == Msg.request), isEmpty);
    });

    test(
        'twoWay: concurrent local tombstone (higher sequence) + incoming live '
        'peer entry converges once without vault-and-refetch loop', () async {
      final h = await _Harness.create(direction: SyncDirection.twoWay);
      addTearDown(h.dispose);

      final img = utf8.encode('concurrent-peer-bytes');
      h.bobFs.files['concurrent.jpg'] = img;
      await h.alice.startPair(h.pair);

      for (var i = 0; i < 4; i++) {
        await h.aliceDb.upsertLocal(
          relPath: 'pad_$i.txt',
          size: 1,
          mtime: 1,
          sha256: _sha([i]),
          deviceId: _me,
        );
      }
      await h.aliceDb.upsertLocal(
        relPath: 'concurrent.jpg',
        size: 3,
        mtime: 100,
        sha256: _sha([1, 2, 3]),
        deviceId: _me,
      );
      await h.aliceDb.markDeletedLocal(
        relPath: 'concurrent.jpg',
        deviceId: _me,
        deletionApproved: true,
      );
      final localTombstone = (await h.aliceDb.get('concurrent.jpg'))!;
      expect(localTombstone.deleted, isTrue);
      expect(localTombstone.version, VersionVector({_me: 2}));
      expect(localTombstone.sequence, greaterThan(1));

      h.connectAlice();
      await h.deliverToAlice({
        't': Msg.indexUpdate,
        'pairId': h.pair.id,
        'folderId': h.pair.id,
        'fromSequence': 0,
        'entries': [
          _liveEntry('concurrent.jpg', img, sequence: 1, version: {_peer: 1})
              .toJson(),
        ],
      });
      await h.pumpUntil(() =>
          h.aliceFs.files.containsKey('concurrent.jpg') &&
          h.alice.stateFor(h.pair.id)?.scanning != true);

      expect(h.aliceFs.files['concurrent.jpg'], img);
      expect((await h.aliceDb.get('concurrent.jpg'))!.deleted, isFalse);
      expect(h.aliceFs.moveToVaultCalls, 0);

      h.session.sent.clear();
      for (var i = 0; i < 5; i++) {
        await h.alice.reconcile(h.pair, h.session);
      }

      expect(h.aliceFs.files['concurrent.jpg'], img);
      expect(h.aliceFs.moveToVaultCalls, 0);
      expect(h.session.sent.where((m) => m['t'] == Msg.request), isEmpty);
    });

    test(
        'IndexDb.confirmLocalObservation never stamps localSha onto tombstones',
        () async {
      final tmp = await Directory.systemTemp.createTemp('confirm_tomb_test_');
      addTearDown(() async {
        try {
          await tmp.delete(recursive: true);
        } catch (_) {}
      });
      final db = await IndexDb.open('pair', tmp);
      addTearDown(db.close);

      await db.markDeletedLocal(relPath: 'gone.jpg', deviceId: _me);
      await db.confirmLocalObservation(
        relPath: 'gone.jpg',
        sha: 'abc123',
        size: 10,
        mtime: 500,
      );
      final row = (await db.get('gone.jpg'))!;
      expect(row.deleted, isTrue);
      expect(row.localSha, isEmpty);
    });
  });

  group('vault loop-prevention safeguard', () {
    test('skips duplicate vaulting when identical bytes are already vaulted',
        () async {
      final h = await _Harness.create(direction: SyncDirection.twoWay);
      addTearDown(h.dispose);

      final bytes = utf8.encode('same-photo-bytes');
      h.aliceFs.files['dup.jpg'] = bytes;

      final first = await h.alice.vaultBeforeDestructiveChange(
        pair: h.pair,
        relPath: 'dup.jpg',
        reason: VaultReason.peerDelete,
        sourcePeerId: _peer,
      );
      expect(first.status, VaultOutcomeStatus.moved);
      expect(h.aliceFs.moveToVaultCalls, 1);

      // Same content reappears at the live path; vaulting again must deduplicate.
      h.aliceFs.files['dup.jpg'] = bytes;
      final second = await h.alice.vaultBeforeDestructiveChange(
        pair: h.pair,
        relPath: 'dup.jpg',
        reason: VaultReason.peerDelete,
        sourcePeerId: _peer,
      );
      expect(second.status, VaultOutcomeStatus.deduplicated);
      expect(h.aliceFs.moveToVaultCalls, 1);
      expect(await h.alice.vaultEntries(h.pair), hasLength(1));
    });

    test('rate-limits rapid repeated distinct-content vaulting of same relPath',
        () async {
      final h = await _Harness.create(direction: SyncDirection.twoWay);
      addTearDown(h.dispose);

      for (var i = 0; i < 3; i++) {
        h.aliceFs.files['churn.jpg'] = utf8.encode('variant-$i');
        final res = await h.alice.vaultBeforeDestructiveChange(
          pair: h.pair,
          relPath: 'churn.jpg',
          reason: VaultReason.peerDelete,
          sourcePeerId: _peer,
        );
        expect(res.status, VaultOutcomeStatus.moved);
      }

      h.aliceFs.files['churn.jpg'] = utf8.encode('variant-3');
      final throttled = await h.alice.vaultBeforeDestructiveChange(
        pair: h.pair,
        relPath: 'churn.jpg',
        reason: VaultReason.peerDelete,
        sourcePeerId: _peer,
      );
      expect(throttled.status, VaultOutcomeStatus.rateLimited);
      expect(h.aliceFs.moveToVaultCalls, 3);
      expect(await h.alice.vaultEntries(h.pair), hasLength(3));
    });
  });
}

IndexEntry _liveEntry(
  String path,
  List<int> bytes, {
  required int sequence,
  required Map<String, int> version,
}) =>
    IndexEntry(
      relPath: path,
      size: bytes.length,
      mtime: 1000,
      sha256: _sha(bytes),
      version: VersionVector(version),
      sequence: sequence,
      deleted: false,
      blockHashes: [_sha(bytes)],
    );

class _Harness {
  _Harness._(
    this.tmp,
    this.alice,
    this.session,
    this.pair,
    this.aliceFs,
    this.bobFs,
    this.aliceDb,
  );

  final Directory tmp;
  final SyncEngine alice;
  final _FakeSession session;
  final FolderPair pair;
  final _FakeFs aliceFs;
  final _FakeFs bobFs;
  final IndexDb aliceDb;

  static Future<_Harness> create({required SyncDirection direction}) async {
    final tmp = await Directory.systemTemp.createTemp('tombstone_loop_test_');
    final stateDir = Directory(p.join(tmp.path, 'alice', 'support'));
    await stateDir.create(recursive: true);

    final pair = FolderPair(
      id: 'pair-loop',
      name: 'Photos',
      localPath: 'r',
      direction: direction,
      peerDeviceId: _peer,
    );

    final aliceFs = _FakeFs();
    final bobFs = _FakeFs();
    final cfgFile = File(p.join(tmp.path, 'alice', 'config.json'));
    final cfg = ConfigStore.forTest(cfgFile, {
      'folderPairs': [pair.toJson()],
      'pairedPeers': [
        PairedPeer(
          deviceId: _peer,
          name: 'Phone',
          platform: 'android',
          publicKeyB64: '',
        ).toJson(),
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
        name: 'Phone',
        platform: 'android',
        publicKeyB64: '',
      ),
    );
    registry.publish(_peer, session);

    return _Harness._(tmp, alice, session, pair, aliceFs, bobFs, aliceDb);
  }

  void connectAlice() => alice.onPeerConnected(session);

  Future<void> deliverToAlice(Map<String, dynamic> frame) =>
      _runServing(() => alice.handlePeerMessageForTest(session, frame));

  Future<void> reconcileServing() =>
      _runServing(() => alice.reconcile(pair, session));

  Future<void> _runServing(Future<void> Function() action) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    var actionDone = false;
    final pending = action();
    pending.whenComplete(() => actionDone = true);
    final served = <String>{};
    String reqKey(Map<String, dynamic> r) => '${r['name']}@${r['offset']}';
    while (true) {
      final req = session.sent.cast<Map<String, dynamic>>().firstWhere(
            (m) => m['t'] == Msg.request && !served.contains(reqKey(m)),
            orElse: () => const <String, dynamic>{},
          );
      if (req.isNotEmpty) {
        served.add(reqKey(req));
        final name = req['name'] as String;
        final offset = (req['offset'] as num).toInt();
        final want = (req['size'] as num).toInt();
        final bytes = bobFs.files[name];
        if (bytes == null) {
          await alice.handlePeerMessageForTest(session, {
            't': Msg.response,
            'pairId': pair.id,
            'folderId': pair.id,
            'name': name,
            'error': 'no such file',
          });
        } else {
          final slice = bytes.sublist(offset, offset + want);
          await alice.handlePeerMessageForTest(session, {
            't': Msg.response,
            'pairId': pair.id,
            'folderId': pair.id,
            'name': name,
            'offset': offset,
            'length': slice.length,
            'sha256': _sha(slice),
            'data': base64.encode(slice),
          });
        }
        await pump(Duration.zero);
        continue;
      }
      await pump();
      final stillScanning = alice.stateFor(pair.id)?.scanning ?? false;
      if (actionDone && !stillScanning) break;
      if (DateTime.now().isAfter(deadline)) break;
    }
    try {
      await pending.timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> pump([Duration d = const Duration(milliseconds: 10)]) =>
      Future<void>.delayed(d);

  Future<void> pumpUntil(bool Function() pred) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (!pred()) {
      if (DateTime.now().isAfter(deadline)) break;
      await pump();
    }
  }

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
  bool _linkReady = true;

  @override
  set onMessage(void Function(Map<String, dynamic> msg) handler) {}
  @override
  set onError(void Function(Object error) handler) {}
  @override
  set onDone(void Function() handler) {}
  @override
  bool get isClosed => false;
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

class _FakeFs implements FileSystemAccess {
  final Map<String, List<int>> files = {};
  int _vaultSeq = 0;
  int moveToVaultCalls = 0;

  @override
  bool get isAndroidSAF => false;

  @override
  Future<List<String>> listFiles(String rootPath) async =>
      files.keys.where((k) => !k.startsWith('.syncversions/')).toList();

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
    files[relPath] = List<int>.of(data);
  }

  @override
  Future<void> append(String rootPath, String relPath, List<int> data) async {
    files[relPath] = [...?files[relPath], ...data];
  }

  @override
  Future<bool> delete(String rootPath, String relPath) async =>
      files.remove(relPath) != null;

  @override
  Future<String> moveToVault(String rootPath, String relPath) async {
    moveToVaultCalls++;
    final data = files.remove(relPath);
    if (data == null) throw StateError('source missing');
    final vaultPath = '.syncversions/$relPath.${_vaultSeq++}';
    files[vaultPath] = data;
    return vaultPath;
  }
}
