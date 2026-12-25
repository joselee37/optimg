import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import 'protocol.dart';

class StoreMissing implements Exception {}

class HashMismatch implements Exception {}

class DiskFull implements Exception {}

Exception storageError(FileSystemException e, {required bool windows}) {
  final diskFull = windows ? const {112, 39} : const {28};
  return diskFull.contains(e.osError?.errorCode) ? DiskFull() : e;
}

class PhotoStore {
  PhotoStore._(this._root, this._db);

  final Directory _root;
  final Database _db;
  Future<void> _lastSerialized = Future.value();

  static Directory _metaOf(Directory root) => Directory('${root.path}/.optimg');

  static Future<bool> existsAt(Directory root) async {
    try {
      return await _metaOf(root).exists();
    } on FileSystemException {
      return false;
    }
  }

  static Future<PhotoStore> create(Directory root) async {
    await _metaOf(root).create(recursive: true);
    return open(root);
  }

  static Future<PhotoStore> open(Directory root) async {
    final meta = _metaOf(root);
    if (!await existsAt(root)) throw StoreMissing();
    final tmp = await Directory('${meta.path}/tmp').create();
    await for (final entry in tmp.list(followLinks: false)) {
      if (entry is! File) continue;
      try {
        await entry.delete();
      } on FileSystemException {}
    }
    final db = sqlite3.open('${meta.path}/index.db');
    try {
      db.execute('''
        CREATE TABLE IF NOT EXISTS phone(
          id TEXT PRIMARY KEY, folder TEXT NOT NULL UNIQUE);
        CREATE TABLE IF NOT EXISTS file(
          phone_id TEXT, sha256 TEXT, path TEXT NOT NULL, size INTEGER NOT NULL,
          PRIMARY KEY(phone_id, sha256));
        CREATE TABLE IF NOT EXISTS copy(
          phone_id TEXT, sha256 TEXT, PRIMARY KEY(phone_id, sha256));
      ''');
    } catch (_) {
      db.close();
      rethrow;
    }
    return PhotoStore._(root, db);
  }

  Future<void> addPhone(String phoneId, String phoneName) => _guard(
    () => _serialized(() async {
      if (_folderOf(phoneId) != null) return;
      final name = _safeName(phoneName);
      final taken = {
        ...await _namesIn(_root),
        for (final row in _db.select('SELECT folder FROM phone'))
          (row['folder'] as String).toLowerCase(),
      };
      var n = 1;
      while (taken.contains(_numbered(name, '', n).toLowerCase())) {
        n++;
      }
      _db.execute('INSERT INTO phone VALUES(?, ?)', [
        phoneId,
        _numbered(name, '', n),
      ]);
    }),
  );

  Future<Map<String, FileStatus>> check(String phoneId, List<String> hashes) =>
      _guard(() async {
        _requireFolder(phoneId);
        return {
          for (final hash in hashes)
            hash: _isCopy(phoneId, hash)
                ? FileStatus.optimizedCopy
                : await _isStored(phoneId, hash)
                ? FileStatus.stored
                : FileStatus.missing,
        };
      });

  Future<void> save(String phoneId, FileInfo info, Stream<List<int>> body) =>
      _guard(() async {
        _requireFolder(phoneId);
        if (await _isStored(phoneId, info.sha256)) return body.drain<void>();

        final tmp = File(
          '${_metaOf(_root).path}/tmp/'
          '${info.sha256}-${Random.secure().nextInt(1 << 32)}',
        );
        await tmp.create(exclusive: true);
        try {
          await _receive(info, body, tmp);
          await _setDate(tmp, info.takenAt);
          await _serialized(() => _place(phoneId, info, tmp));
        } finally {
          if (await tmp.exists()) await tmp.delete();
        }
      });

  Future<Map<String, bool>> verify(String phoneId, List<String> hashes) =>
      _guard(() async {
        _requireFolder(phoneId);
        return {
          for (final hash in hashes) hash: await _verifyOne(phoneId, hash),
        };
      });

  Future<void> registerCopies(String phoneId, List<String> hashes) =>
      _guard(() async {
        _requireFolder(phoneId);
        _db.execute(
          'INSERT OR IGNORE INTO copy SELECT ?, value FROM json_each(?)',
          [phoneId, jsonEncode(hashes)],
        );
      });

  Future<bool> canWrite() async {
    try {
      await _serialized(() async => _db.execute('PRAGMA user_version = 0'));
      return true;
    } on SqliteException {
      return false;
    }
  }

  void close() => _db.close();

  Future<void> _receive(FileInfo info, Stream<List<int>> body, File tmp) async {
    final out = await tmp.open(mode: FileMode.writeOnly);
    try {
      var size = 0;
      final digest = await sha256
          .bind(
            body.asyncMap((chunk) async {
              size += chunk.length;
              if (size > info.size) throw HashMismatch();
              await out.writeFrom(chunk);
              return chunk;
            }),
          )
          .single;
      if (size != info.size || '$digest' != info.sha256) throw HashMismatch();
      await out.flush();
    } finally {
      await out.close();
    }
  }

  Future<void> _setDate(File tmp, DateTime takenAt) async {
    try {
      await tmp.setLastModified(takenAt);
    } on FileSystemException {}
  }

  Future<void> _place(String phoneId, FileInfo info, File tmp) async {
    if (await _isStored(phoneId, info.sha256)) return;
    await _requireMeta();

    final year = '${info.takenAt.year}'.padLeft(4, '0');
    final month = '${info.takenAt.month}'.padLeft(2, '0');
    final folder = _requireFolder(phoneId);
    for (final path in [folder, '$folder/$year', '$folder/$year/$month']) {
      await Directory('${_root.path}/$path').create();
    }

    final path = await _reserve('$folder/$year/$month', info.name);
    final target = File('${_root.path}/$path');
    try {
      await tmp.rename(target.path);
    } catch (_) {
      await target.delete();
      rethrow;
    }
    _record(phoneId, info, path);
  }

  void _record(String phoneId, FileInfo info, String path) {
    _db.execute('BEGIN');
    try {
      _db
        ..execute('DELETE FROM file WHERE path = ? COLLATE NOCASE', [path])
        ..execute('INSERT OR REPLACE INTO file VALUES(?, ?, ?, ?)', [
          phoneId,
          info.sha256,
          path,
          info.size,
        ])
        ..execute('COMMIT');
    } catch (_) {
      if (!_db.autocommit) _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<String> _reserve(String folder, String name) async {
    final (stem, extension) = _split(_safeName(name));
    final taken = await _namesIn(Directory('${_root.path}/$folder'));
    for (var n = 1; ; n++) {
      final candidate = _numbered(stem, extension, n);
      if (taken.contains(candidate.toLowerCase())) continue;
      try {
        await File('${_root.path}/$folder/$candidate').create(exclusive: true);
        return '$folder/$candidate';
      } on PathExistsException {
        continue;
      }
    }
  }

  String? _folderOf(String phoneId) =>
      _db.select('SELECT folder FROM phone WHERE id = ?', [
            phoneId,
          ]).firstOrNull?['folder']
          as String?;

  String _requireFolder(String phoneId) =>
      _folderOf(phoneId) ??
      (throw ArgumentError.value(phoneId, 'phoneId', 'phone was never added'));

  bool _isCopy(String phoneId, String hash) => _db.select(
    'SELECT 1 FROM copy WHERE phone_id = ? AND sha256 = ?',
    [phoneId, hash],
  ).isNotEmpty;

  ({String path, File file, int size})? _recordOf(String phoneId, String hash) {
    final row = _db.select(
      'SELECT path, size FROM file WHERE phone_id = ? AND sha256 = ?',
      [phoneId, hash],
    ).firstOrNull;
    if (row == null) return null;
    final path = row['path'] as String;
    return (
      path: path,
      file: File('${_root.path}/$path'),
      size: row['size'] as int,
    );
  }

  Future<bool> _isStored(String phoneId, String hash) async {
    final record = _recordOf(phoneId, hash);
    if (record == null) return false;
    final stat = await record.file.stat();
    return stat.type == FileSystemEntityType.file && stat.size == record.size;
  }

  Future<bool> _verifyOne(String phoneId, String hash) async {
    final record = _recordOf(phoneId, hash);
    if (record == null) return false;
    Digest? actual;
    try {
      actual = await sha256.bind(record.file.openRead()).single;
    } on PathNotFoundException {}
    if ('$actual' == hash) return true;

    await _serialized(() async {
      if (actual == null && await record.file.exists()) return;
      await _requireMeta();
      _db.execute(
        'DELETE FROM file WHERE phone_id = ? AND sha256 = ? AND path = ?',
        [phoneId, hash, record.path],
      );
    });
    return false;
  }

  Future<void> _requireMeta() async {
    if (!await existsAt(_root)) throw StoreMissing();
  }

  Future<T> _guard<T>(Future<T> Function() action) async {
    await _requireMeta();
    try {
      final result = await action();
      await _requireMeta();
      return result;
    } on FileSystemException catch (e) {
      await _requireMeta();
      throw storageError(e, windows: Platform.isWindows);
    } on SqliteException catch (e) {
      await _requireMeta();
      if (e.resultCode == SqlError.SQLITE_FULL) throw DiskFull();
      rethrow;
    }
  }

  Future<void> _serialized(Future<void> Function() action) {
    final result = _lastSerialized.then((_) => action());
    _lastSerialized = result.catchError((_) {});
    return result;
  }
}

Future<Set<String>> _namesIn(Directory directory) => directory
    .list(followLinks: false)
    .map((entry) => entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty))
    .map((name) => name.toLowerCase())
    .toSet();

String _numbered(String stem, String extension, int n) =>
    n == 1 ? '$stem$extension' : '$stem ($n)$extension';

(String stem, String extension) _split(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 && name.length - dot <= 16
      ? (name.substring(0, dot), name.substring(dot))
      : (name, '');
}

final _forbidden = RegExp(r'[\x00-\x1f\x7f<>:"/\\|?*]');
final _reserved = RegExp(
  r'^(con|prn|aux|nul|conin\$|conout\$|(com|lpt)[0-9¹²³]) *(\.|$)',
  caseSensitive: false,
);

String _safeName(String name) {
  var (stem, extension) = _split(name.replaceAll(_forbidden, '_'));
  while (utf8.encode('$stem$extension').length > 240) {
    stem = String.fromCharCodes(stem.runes.take(stem.runes.length - 1));
  }
  final safe = '$stem$extension'.replaceFirst(RegExp(r'[. ]+$'), '');
  if (safe.isEmpty) return '_';
  return _reserved.hasMatch(safe) || safe.startsWith('._') ? '_$safe' : safe;
}
