import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'photos.dart';

enum PhotoState { backedUp, copied, optimized }

const _never = -1 << 63;

class PhoneRecord {
  PhoneRecord._(this._db);

  final Database _db;

  static PhoneRecord open(String path) {
    final db = sqlite3.open(path);
    try {
      db.execute('''
        CREATE TABLE IF NOT EXISTS photo(
          id TEXT PRIMARY KEY, modified_at INTEGER NOT NULL, state TEXT NOT NULL,
          new_id TEXT, hashes TEXT NOT NULL, bytes INTEGER NOT NULL)
      ''');
    } catch (_) {
      db.close();
      rethrow;
    }
    return PhoneRecord._(db);
  }

  void close() => _db.close();

  bool isCurrent(PhonePhoto p) => _db.select(
    'SELECT 1 FROM photo WHERE id = ? AND modified_at = ?',
    [p.id, p.modifiedAt.microsecondsSinceEpoch],
  ).isNotEmpty;

  PhotoState? stateOf(String id) =>
      switch (_db.select('SELECT state FROM photo WHERE id = ?', [id])) {
        [final row] => PhotoState.values.byName(row['state'] as String),
        _ => null,
      };

  List<String> hashesOf(String id) =>
      switch (_db.select('SELECT hashes FROM photo WHERE id = ?', [id])) {
        [final row] => _hashesIn(row),
        _ => const [],
      };

  void setBackedUp(PhonePhoto p, List<ExportedFile> files) =>
      _put(p, PhotoState.backedUp, files);

  void setOptimized(PhonePhoto p, {List<ExportedFile>? files}) {
    if (files != null) return _put(p, PhotoState.optimized, files);
    _db.execute(
      "INSERT INTO photo VALUES(?, ?, ?, NULL, '[]', 0) "
      'ON CONFLICT(id) DO UPDATE SET '
      'modified_at = excluded.modified_at, state = excluded.state, new_id = NULL',
      [p.id, p.modifiedAt.microsecondsSinceEpoch, PhotoState.optimized.name],
    );
  }

  void setAllOptimized(Iterable<PhonePhoto> photos) =>
      _transaction(() => photos.forEach(setOptimized));

  void setCopied(
    Map<String, PhonePhoto> copies, {
    Set<String> unchanged = const {},
  }) => _transaction(() {
    for (final MapEntry(key: id, value: copy) in copies.entries) {
      _db.execute(
        'UPDATE photo SET state = ?1, new_id = ?2 '
        'WHERE id = ?3 AND new_id IS NOT ?2 AND state <> ?4',
        [PhotoState.copied.name, copy.id, id, PhotoState.optimized.name],
      );
      if (_db.updatedRows == 0) continue;
      _put(copy, PhotoState.optimized, const []);
      if (unchanged.contains(id)) {
        _db.execute(
          'UPDATE photo SET (hashes, bytes) = '
          '(SELECT hashes, bytes FROM photo WHERE id = ?) WHERE id = ?',
          [id, copy.id],
        );
      }
    }
  });

  Map<String, String> copied() => {
    for (final row in _db.select(
      'SELECT id, new_id FROM photo WHERE state = ?',
      [PhotoState.copied.name],
    ))
      row['id'] as String: row['new_id'] as String,
  };

  void forgetAll(Iterable<String> ids) => _db.execute(
    'DELETE FROM photo WHERE id IN (SELECT value FROM json_each(?))',
    [
      jsonEncode([...ids]),
    ],
  );

  Map<String, ({List<String> hashes, int bytes})> backedUp() => {
    for (final row in _db.select(
      'SELECT id, hashes, bytes FROM photo WHERE state = ?',
      [PhotoState.backedUp.name],
    ))
      row['id'] as String: (hashes: _hashesIn(row), bytes: row['bytes'] as int),
  };

  Map<String, List<String>> hashesToCheck() => {
    for (final row in _db.select(
      'SELECT id, hashes FROM photo '
      "WHERE state IN (?, ?) AND hashes <> '[]' AND modified_at <> ?",
      [PhotoState.backedUp.name, PhotoState.optimized.name, _never],
    ))
      row['id'] as String: _hashesIn(row),
  };

  Set<String> originalHashes() => {
    for (final row in _db.select('SELECT hashes FROM photo')) ..._hashesIn(row),
  };

  void examineAgain(Iterable<String> ids) => _db.execute(
    'UPDATE photo SET modified_at = ? WHERE state IN (?, ?) '
    'AND id IN (SELECT value FROM json_each(?))',
    [
      _never,
      PhotoState.backedUp.name,
      PhotoState.optimized.name,
      jsonEncode([...ids]),
    ],
  );

  void _transaction(void Function() action) {
    _db.execute('BEGIN');
    try {
      action();
      _db.execute('COMMIT');
    } catch (_) {
      if (!_db.autocommit) _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _put(PhonePhoto p, PhotoState state, List<ExportedFile> files) =>
      _db.execute('INSERT OR REPLACE INTO photo VALUES(?, ?, ?, NULL, ?, ?)', [
        p.id,
        p.modifiedAt.microsecondsSinceEpoch,
        state.name,
        jsonEncode([for (final file in files) file.sha256]),
        files.fold<int>(0, (sum, file) => sum + file.size),
      ]);

  static List<String> _hashesIn(Row row) =>
      (jsonDecode(row['hashes'] as String) as List).cast();
}
