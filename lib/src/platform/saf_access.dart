import 'dart:async';
import 'package:flutter/services.dart';

import '../diag.dart';
import '../core/relative_path.dart';
import '../sync/manifest.dart';

const _chPick = MethodChannel('conduit/saf_pick_tree');
const _chSaf = MethodChannel('conduit/saf');

/// Android-only FileSystemAccess backed by the Storage Access Framework.
///
/// The [rootPath] passed in by a folder pair is the persisted tree URI string
/// (e.g. content://com.android.externalstorage.documents/tree/primary%3A...).
/// We resolve relative paths within it via the Kotlin SafOps handler.
class SafFileSystemAccess
    implements
        FileSystemAccess,
        FileSystemChangeSource,
        StreamingPartWriter,
        TemporaryFileFinalizer,
        BlockFileReader,
        RootAvailabilityChecker {
  const SafFileSystemAccess();

  static final _treeChanges = StreamController<String>.broadcast();
  static final _watchCounts = <String, int>{};
  static bool _changeHandlerInstalled = false;

  @override
  bool get isAndroidSAF => true;

  @override
  Future<bool> rootAvailable(String rootPath) async {
    try {
      return await _chSaf.invokeMethod<bool>(
            'rootAvailable',
            {'treeUri': rootPath},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static void _ensureChangeHandler() {
    if (_changeHandlerInstalled) return;
    _changeHandlerInstalled = true;
    _chSaf.setMethodCallHandler((call) async {
      if (call.method != 'treeChanged') return;
      final args = (call.arguments as Map?)?.cast<String, dynamic>();
      final treeUri = args?['treeUri'];
      if (treeUri is String) _treeChanges.add(treeUri);
    });
  }

  @override
  Stream<void> changesFor(String rootPath) {
    _ensureChangeHandler();
    return _treeChanges.stream.where((tree) => tree == rootPath).map((_) {});
  }

  @override
  Future<void> startWatching(String rootPath) async {
    _ensureChangeHandler();
    final count = _watchCounts[rootPath] ?? 0;
    _watchCounts[rootPath] = count + 1;
    if (count == 0) {
      await _chSaf.invokeMethod<void>('watchTree', {'treeUri': rootPath});
    }
  }

  @override
  Future<void> stopWatching(String rootPath) async {
    final count = _watchCounts[rootPath] ?? 0;
    if (count <= 1) {
      _watchCounts.remove(rootPath);
      if (count == 1) {
        await _chSaf.invokeMethod<void>('unwatchTree', {'treeUri': rootPath});
      }
      return;
    }
    _watchCounts[rootPath] = count - 1;
  }

  /// Launch the system folder picker. Returns the granted tree URI, or null
  /// if the user cancelled. The permission is persisted on the Kotlin side.
  static Future<String?> pickTree({String? initialHint}) async {
    try {
      return await _chPick.invokeMethod<String>(
        'pick',
        {if (initialHint != null) 'initialHint': initialHint},
      );
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<List<String>> listFiles(String rootPath) async {
    final res = await _chSaf.invokeMethod('listFiles', {'treeUri': rootPath});
    return (res as List)
        .cast<String>()
        .where(isSyncableRelativePath)
        .toList(growable: false);
  }

  @override
  Future<FileEntry?> stat(String rootPath, String relPath) async {
    relPath = requireSafeRelativePath(relPath);
    final res = await _chSaf.invokeMethod('stat', {
      'treeUri': rootPath,
      'relPath': relPath,
    });
    if (res == null) return null;
    final m = (res as Map).cast<String, dynamic>();
    return FileEntry(
      relPath: relPath,
      size: (m['size'] as num).toInt(),
      mtime: (m['mtime'] as num).toInt(),
      sha256: '',
    );
  }

  /// Battery fix (Roadmap Phase 0.6): every file's path+size+mtime in ONE
  /// method-channel round trip, backed by one ContentResolver query per
  /// directory on the Kotlin side (see SafOps.listFilesWithStat), instead of
  /// [listFiles] followed by one [stat] call per file. [FolderWatcher] and
  /// [IndexScanner] use this when it's supplied to them; every other caller
  /// (writes, deletes, one-off lookups) is unaffected and keeps using
  /// [listFiles]/[stat] directly.
  Future<List<FileEntry>> listFilesWithStat(String rootPath) async {
    final res =
        await _chSaf.invokeMethod('listFilesWithStat', {'treeUri': rootPath});
    final list = (res as List).cast<Map>();
    return list
        .map((raw) {
          final m = raw.cast<String, dynamic>();
          return FileEntry(
            relPath: m['path'] as String,
            size: (m['size'] as num).toInt(),
            mtime: (m['mtime'] as num).toInt(),
            sha256: '',
          );
        })
        .where((entry) => isSyncableRelativePath(entry.relPath))
        .toList();
  }

  Future<String> hashFile(String rootPath, String relPath) async {
    relPath = requireSyncableRelativePath(relPath);
    return (await _chSaf.invokeMethod<String>('hashFile', {
      'treeUri': rootPath,
      'relPath': relPath,
    }))!;
  }

  Future<({String sha256, List<String> blockHashes})> hashFileWithBlocks(
    String rootPath,
    String relPath,
  ) async {
    relPath = requireSyncableRelativePath(relPath);
    final res = await _chSaf.invokeMapMethod<String, dynamic>(
      'hashFileWithBlocks',
      {'treeUri': rootPath, 'relPath': relPath},
    );
    if (res == null) throw StateError('hashFileWithBlocks returned null');
    final blocks = (res['blocks'] as List?)?.cast<String>() ?? const <String>[];
    return (sha256: res['sha256'] as String, blockHashes: blocks);
  }

  @override
  Stream<List<int>> openRead(String rootPath, String relPath,
      [int offset = 0]) async* {
    relPath = requireSafeRelativePath(relPath);
    // SAF gives us a whole-file byte buffer; we slice as requested.
    final bytes = await _chSaf.invokeMethod('read', {
      'treeUri': rootPath,
      'relPath': relPath,
      'offset': offset,
    }) as Uint8List;
    yield bytes;
  }

  @override
  Future<Uint8List> readBlock(
    String rootPath,
    String relPath,
    int offset,
    int length,
  ) async {
    relPath = requireSafeRelativePath(relPath);
    final bytes = await _chSaf.invokeMethod<Uint8List>('readBlock', {
      'treeUri': rootPath,
      'relPath': relPath,
      'offset': offset,
      'length': length,
    });
    return bytes ?? Uint8List(0);
  }

  @override
  Future<void> write(String rootPath, String relPath, List<int> data) async {
    relPath = requireSafeRelativePath(relPath);
    await _chSaf.invokeMethod('write', {
      'treeUri': rootPath,
      'relPath': relPath,
      'data': data is Uint8List ? data : Uint8List.fromList(data),
    });
  }

  @override
  Future<void> append(String rootPath, String relPath, List<int> data) async {
    relPath = requireSafeRelativePath(relPath);
    await _chSaf.invokeMethod('append', {
      'treeUri': rootPath,
      'relPath': relPath,
      'data': data is Uint8List ? data : Uint8List.fromList(data),
    });
  }

  @override
  Future<void> appendPart(
    String rootPath,
    String partRelPath,
    List<int> data,
  ) async {
    partRelPath = requireSafeRelativePath(partRelPath);
    await _chSaf.invokeMethod('appendPart', {
      'treeUri': rootPath,
      'relPath': partRelPath,
      'data': data is Uint8List ? data : Uint8List.fromList(data),
    });
  }

  @override
  Future<void> closePart(String rootPath, String partRelPath) async {
    partRelPath = requireSafeRelativePath(partRelPath);
    await _chSaf.invokeMethod('closePart', {
      'treeUri': rootPath,
      'relPath': partRelPath,
    });
  }

  @override
  Future<void> replaceFromTemporary(
    String rootPath,
    String temporaryRelPath,
    String destinationRelPath,
  ) async {
    temporaryRelPath = requireSafeRelativePath(temporaryRelPath);
    destinationRelPath = requireSyncableRelativePath(destinationRelPath);
    await _chSaf.invokeMethod('replaceFromTemporary', {
      'treeUri': rootPath,
      'temporaryRelPath': temporaryRelPath,
      'destinationRelPath': destinationRelPath,
    });
  }

  @override
  Future<bool> delete(String rootPath, String relPath) async {
    relPath = requireSafeRelativePath(relPath);
    final res = await _chSaf.invokeMethod('delete', {
      'treeUri': rootPath,
      'relPath': relPath,
    });
    return res as bool;
  }

  @override
  Future<String> moveToVault(String rootPath, String relPath) async {
    relPath = requireSyncableRelativePath(relPath);
    final res = await _chSaf.invokeMethod<String>('moveToVault', {
      'treeUri': rootPath,
      'relPath': relPath,
    });
    if (res == null || res.isEmpty) {
      throw StateError('moveToVault: source missing for $relPath');
    }
    return res;
  }

  /// Open a received file in the system viewer (used by notification tap).
  ///
  /// [treeUri] is the SAF tree root URI (the persisted tree the user picked).
  /// [relPath] is the file's relative path within that tree (e.g. "photo.jpg").
  /// The native side resolves the document URI, determines the MIME type, and
  /// fires an [Intent.ACTION_VIEW] so the OS opens the file in the correct app.
  /// Best-effort — errors are swallowed so a failed open never crashes the app.
  static Future<void> openFile(String treeUri, String relPath) async {
    relPath = requireSyncableRelativePath(relPath);
    try {
      await _chSaf.invokeMethod<void>('openFile', {
        'treeUri': treeUri,
        'relPath': relPath,
      });
    } catch (e) {
      // Best-effort: no handler for this MIME type, or the file was deleted.
      // TEMP diagnostic logging (2026-07-14): this was a bare `catch (_) {}`,
      // which is exactly why the MIME-type bug (every file resolving to
      // application/octet-stream, so no app could open it) was invisible —
      // the native "no_handler" error was thrown and immediately discarded.
      // Logging it now so any future failure here is visible instead of silent.
      Diag.log('open_file_failed', fields: {
        'treeUri': treeUri,
        'relPath': relPath,
        'error': e.toString(),
      });
    }
  }
}

/// Platform-aware factory: returns SAF access on Android, local access elsewhere.
FileSystemAccess platformFileSystemAccess() {
  // Decided at runtime in the engine bootstrap (see app_state.dart); this
  // helper exists for symmetry.
  return const LocalFileSystemAccess();
}
