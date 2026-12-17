import '../core/relative_path.dart';
import '../storage/index_db.dart';
import 'delete_safety.dart';
import '../sync/ignore_rules.dart';
import '../sync/manifest.dart';
import 'file_utils.dart';

/// Result of one [IndexScanner.scan] pass: the entries whose rows actually
/// moved (created, modified, or tombstoned) since the last scan, plus the new
/// folder-wide max sequence. The engine sends these as IndexUpdates — anything
/// not in [changed] burned no sequence and is silently skipped on the wire.
class ScanResult {
  /// Entries whose sequence just bumped (live OR tombstone), ordered by
  /// sequence ascending so a peer consuming them updates its watermark
  /// monotonically.
  final List<IndexEntry> changed;

  /// Folder-wide max sequence after this scan. Equals
  /// `changed.last.sequence` when non-empty, else the unchanged prior max.
  final int maxSequence;

  /// Number of local deletions deliberately withheld because the scan looked
  /// like a mass disappearance (for example, a newly reinstalled peer with an
  /// empty or unreadable folder). Such a scan must never turn into a delete
  /// storm on the other device.
  final int blockedDeletionCount;

  /// Exact paths withheld by the mass-deletion safety hold. Capturing the
  /// snapshot lets the UI approve only the deletions the user actually saw,
  /// rather than blindly authorizing any additional files that disappear
  /// between the warning and the confirmation tap.
  final List<String> blockedDeletionPaths;
  final Set<String> seenDiskPaths;

  ScanResult(
    this.changed,
    this.maxSequence, {
    this.blockedDeletionCount = 0,
    this.blockedDeletionPaths = const <String>[],
    this.seenDiskPaths = const <String>{},
  });

  bool get isEmpty => changed.isEmpty;
}

/// Walks a sync folder and reconciles its on-disk contents with the per-folder
/// [IndexDb] (REDESIGN.md §(4): "Scanner decoupled from sync").
///
/// Each [scan]:
///   1. Lists every file under [rootPath] (via [FileSystemAccess]).
///   2. Reuses the durable local hash when size+mtime are unchanged; otherwise
///      hashes the file and applies the observation to [IndexDb]. Re-scans of
///      an unmodified folder therefore avoid content I/O and burn zero
///      sequences. THIS IS THE KEY INVARIANT: a no-op re-scan must not bump any
///      version, or peers would re-fetch unchanged files forever.
///   3. Any live DB path absent from disk → [IndexDb.markDeletedLocal]
///      (a tombstone row with bumped version — Phase 4 propagates the delete).
///   4. Returns the [ScanResult] = the entries that actually moved.
///
/// The size+mtime fingerprint is the same fast path used by all sync
/// directions, including authoritative mirrors. A metadata change forces a
/// fresh hash; unchanged metadata reuses the previously verified digest stored
/// in the Index DB. This keeps steady-state scans cheap while retaining a
/// durable per-file baseline across reconnects and restarts.
///
/// NOTE on deletes: a vanished file becomes a tombstone in the DB but Phase 2
/// does NOT propagate deletes to the peer — that's Phase 4 (version-vector
/// dominance decides whether the delete wins or a concurrent edit on the peer
/// does). Phase 2's scanner still RECORDS the tombstone so the data is present
/// when Phase 4 ships.
class IndexScanner {
  IndexScanner();

  /// One scan pass. See class docs for the algorithm and invariants.
  ///
  /// [deviceId] is THIS device's id — only our own counter moves on a local
  /// change (see [VersionVector.bump]).
  ///
  /// [batchListWithStat] is an optional fast-path lister (Roadmap Phase 0.6 —
  /// battery). When supplied it replaces [FileSystemAccess.listFiles] +
  /// one [FileSystemAccess.stat] call per file with a single batched
  /// metadata fetch — on Android this is [SafFileSystemAccess.listFilesWithStat],
  /// which costs one ContentResolver query per directory instead of several
  /// per file. When null (every non-Android caller, and any existing test),
  /// behaviour is byte-for-byte identical to before this parameter existed.
  /// Hashing is independent of the listing backend and only runs when the
  /// durable size+mtime fingerprint no longer matches.
  /// [ignoreGlobs], [ignoreExtensions], and [maxFileSizeBytes] are Roadmap
  /// Phase 6.2 (ignore rules) — all optional and default to
  /// empty/null/no-op, so every pre-Phase-6 caller (and every existing
  /// test) behaves byte-for-byte as before. A path matching a rule is
  /// skipped before it's ever hashed or upserted — same "never-indexed"
  /// shape as `.syncstate`/`.syncversions` — but is still added to
  /// [seenPaths] so it's FROZEN rather than tombstoned: an
  /// already-synced file that starts matching a rule keeps its last-synced
  /// state and stops receiving further local-edit propagation, but is never
  /// deleted or delete-propagated to the peer. (Confirmed with the user
  /// 2026-07-11 — the alternative, treating a new ignore rule like a
  /// delete, is a different feature.)
  Future<ScanResult> scan({
    required FileSystemAccess fs,
    required IndexDb db,
    required String rootPath,
    required String deviceId,
    Future<List<FileEntry>> Function(String rootPath)? batchListWithStat,
    Future<String> Function(String rootPath, String relPath)? hashFileOverride,
    Future<({String sha256, List<String> blockHashes})> Function(
      String rootPath,
      String relPath,
    )? hashFileWithBlocksOverride,
    List<String> ignoreGlobs = const [],
    List<String> ignoreExtensions = const [],
    int? maxFileSizeBytes,
    void Function(int signature)? onDiskSignature,
    bool authoritative = false,
    bool recordTombstones = true,
    Duration emptyListingRecheckDelay = const Duration(seconds: 3),
  }) async {
    final observations = <LocalFileObservation>[];
    final seenPaths = <String>{};
    final fingerprints = await db.localFingerprints();

    var diskEntries = await _listWithStat(fs, rootPath, batchListWithStat);
    if (authoritative &&
        diskEntries.isEmpty &&
        (await db.localLivePaths(deviceId)).isNotEmpty) {
      // An authoritative source propagates deletions without asking anyone, so
      // a listing that suddenly returns nothing for a folder we had indexed is
      // verified once more before it can become a delete-everything tombstone
      // batch. A transient glitch recovers on the second listing; a folder the
      // user really emptied is still empty and propagates normally.
      await Future<void>.delayed(emptyListingRecheckDelay);
      diskEntries = await _listWithStat(fs, rootPath, batchListWithStat);
    }
    var signatureCount = 0;
    var signatureSize = 0;
    var signatureNewest = 0;
    for (final fileEntry in diskEntries) {
      if (isIgnoredSyncPath(fileEntry.relPath)) continue;
      final rel = fileEntry.relPath;
      if (!isSyncableRelativePath(rel)) {
        seenPaths.add(rel);
        continue;
      }
      // Skip our own metadata artefacts. The legacy LocalFileSystemAccess
      // already filters .syncstate/.syncversions at list time; we add the V2
      // partial-download suffix here so a crashed block transfer never appears
      // as a "new file" in the index.
      if (_isInternalArtefact(rel)) continue;
      signatureCount++;
      signatureSize += fileEntry.size;
      if (fileEntry.mtime > signatureNewest) {
        signatureNewest = fileEntry.mtime;
      }

      // Phase 6.2 — ignore rules. Freeze (not tombstone): still mark the
      // path seen so the tombstone sweep below leaves it alone, but skip
      // hashing/upserting so it never enters the Index DB, never gets a
      // version vector bump, and further local edits stop propagating.
      if (matchesIgnoreRule(
        rel,
        sizeBytes: fileEntry.size,
        globs: ignoreGlobs,
        extensions: ignoreExtensions,
        maxFileSizeBytes: maxFileSizeBytes,
      )) {
        seenPaths.add(rel);
        continue;
      }

      seenPaths.add(rel);

      final fingerprint = fingerprints[rel];
      final String sha;
      var blockHashes = const <String>[];
      if (fingerprint != null &&
          fingerprint.size == fileEntry.size &&
          fingerprint.mtime == fileEntry.mtime) {
        sha = fingerprint.sha;
      } else if (hashFileWithBlocksOverride != null) {
        final hashed = await hashFileWithBlocksOverride(rootPath, rel);
        sha = hashed.sha256;
        blockHashes = hashed.blockHashes;
      } else if (hashFileOverride != null) {
        sha = await hashFileOverride(rootPath, rel);
      } else if (fileEntry.size > (1 << 20)) {
        final hashed = await hashFileWithBlocks(fs, rootPath, rel);
        sha = hashed.sha256;
        blockHashes = hashed.blockHashes;
      } else {
        sha = await hashFile(fs, rootPath, rel);
      }

      observations.add(LocalFileObservation(
        relPath: rel,
        size: fileEntry.size,
        mtime: fileEntry.mtime,
        sha256: sha,
        blockHashes: blockHashes,
      ));
    }

    // Tombstone detection: any LOCAL path that was live before this scan but
    // wasn't seen on disk this pass has been deleted locally. We use
    // localLivePaths (not livePaths) because applyRemote stores peer entries in
    // the same table — a peer's file we haven't fetched yet is NOT a local
    // delete, and tombstoning it would create a delete-storm.
    onDiskSignature
        ?.call(signatureCount * 1000003 + signatureSize + signatureNewest);
    final localPaths = await db.localLivePaths(deviceId);
    final missingLocalPaths = localPaths
        .where((path) => !seenPaths.contains(path))
        .toList(growable: false);
    // An authoritative mirror source deliberately propagates its complete
    // state, including large deletion batches. This flag affects delete
    // authority only; unchanged files still use the same durable size+mtime
    // fingerprint fast path as two-way and ordinary one-way sync.
    final blockMassDeletion = !authoritative &&
        recordTombstones &&
        DeleteSafetyPolicy.shouldHold(
          deletedCount: missingLocalPaths.length,
          existingCount: localPaths.length,
        );
    // Preserve all existing local paths in the seen set while the safety hold
    // is active. Present files are still scanned and local edits still enter
    // the index; only the destructive tombstone pass is withheld.
    final effectiveSeenPaths =
        blockMassDeletion ? <String>{...seenPaths, ...localPaths} : seenPaths;
    final changed = await db.applyLocalScan(
      observations: observations,
      seenPaths: effectiveSeenPaths,
      deviceId: deviceId,
      authoritative: authoritative,
      recordTombstones: recordTombstones,
    );
    final maxSeq =
        changed.isEmpty ? await db.maxSequence() : changed.last.sequence;
    return ScanResult(
      changed,
      maxSeq,
      blockedDeletionCount: blockMassDeletion ? missingLocalPaths.length : 0,
      blockedDeletionPaths:
          blockMassDeletion ? List.unmodifiable(missingLocalPaths) : const [],
      seenDiskPaths: Set.unmodifiable(seenPaths),
    );
  }

  /// Lists every file under [rootPath] with its size+mtime. Uses
  /// [batchListWithStat] when supplied (one batched call); otherwise falls
  /// back to the original [FileSystemAccess.listFiles] + per-file
  /// [FileSystemAccess.stat] loop, unchanged from before Roadmap Phase 0.6. A
  /// file that races away between list and stat is silently skipped in the
  /// fallback path, matching prior behaviour; the batched path is a single
  /// atomic-enough directory read so this race window doesn't apply there.
  static Future<List<FileEntry>> _listWithStat(
    FileSystemAccess fs,
    String rootPath,
    Future<List<FileEntry>> Function(String rootPath)? batchListWithStat,
  ) async {
    if (batchListWithStat != null) {
      return batchListWithStat(rootPath);
    }
    final out = <FileEntry>[];
    final diskFiles = await fs.listFiles(rootPath);
    for (final rel in diskFiles) {
      if (isIgnoredSyncPath(rel)) continue;
      final stat = await fs.stat(rootPath, rel);
      if (stat == null) continue; // raced away between list and stat
      out.add(stat);
    }
    return out;
  }

  /// True for paths the sync engine itself creates and must never index.
  /// `.syncpart` is the V2 block-transfer partial-download suffix; the others
  /// are pre-existing metadata dirs already filtered by LocalFileSystemAccess
  /// but defended here too so a SAF backend (which may not filter) is safe.
  static bool _isInternalArtefact(String rel) {
    final norm = rel.replaceAll('\\', '/');
    if (norm.startsWith('.syncstate/')) return true;
    if (norm.startsWith('.syncversions/')) return true;
    // V2 partial download: <name>.<ext>.syncpart at any depth.
    if (norm.endsWith('.syncpart')) return true;
    return false;
  }
}
