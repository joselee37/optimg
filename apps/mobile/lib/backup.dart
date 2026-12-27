import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:optimg_core/optimg_core.dart';

import 'optimize.dart' show settle;
import 'phone_record.dart';
import 'photos.dart';

const _maxUnexpected = 3;

enum SkipReason { unavailable, phoneFull, unreadable, contentMismatch, pcError }

class PhotoAccessMissing implements Exception {}

class SkippedPhoto {
  const SkippedPhoto(this.id, this.reason, this.error);

  final String id;
  final SkipReason reason;

  final Object error;
}

class BackupResult {
  const BackupResult({
    required this.saved,
    required this.alreadyThere,
    required this.skipped,
  });

  final int saved, alreadyThere;
  final List<SkippedPhoto> skipped;
}

class _Skip implements Exception {
  const _Skip(this.reason, this.error);

  final SkipReason reason;
  final Object error;
}

class Backup {
  Backup(this._photos, this._pc, this._record);

  final Photos _photos;
  final PcClient _pc;
  final PhoneRecord _record;

  Future<BackupResult> run({
    void Function(int done, int total)? onProgress,
    void Function(int sent, int size)? onSending,
  }) async {
    if (!await settle(_photos, _record)) throw PhotoAccessMissing();
    final copied = _record.copied();
    final waiting = {...copied.keys, ...copied.values};
    final missing = await _findMissing(waiting);
    final photos = [
      for (final photo in await _photos.list())
        if (!_record.isCurrent(photo) || missing.contains(photo.id)) photo,
    ];
    var saved = 0, alreadyThere = 0, unexpected = 0;
    final skipped = <SkippedPhoto>[];
    onProgress?.call(0, photos.length);
    for (final (i, photo) in photos.indexed) {
      void skip(SkipReason reason, Object error) =>
          skipped.add(SkippedPhoto(photo.id, reason, error));
      try {
        await _backUp(
              photo,
              keepRecord: waiting.contains(photo.id),
              onSending: onSending,
            )
            ? saved++
            : alreadyThere++;
        unexpected = 0;
      } on _Skip catch (e) {
        skip(e.reason, e.error);
      } on HashMismatch catch (e) {
        skip(SkipReason.contentMismatch, e);
      } on UnexpectedStatus catch (e) {
        if (++unexpected == _maxUnexpected) rethrow;
        skip(SkipReason.pcError, e);
      } on FileSystemException catch (e) {
        skip(SkipReason.unreadable, e);
      }
      onProgress?.call(i + 1, photos.length);
    }
    return BackupResult(
      saved: saved,
      alreadyThere: alreadyThere,
      skipped: skipped,
    );
  }

  Future<Set<String>> _findMissing(Set<String> waiting) async {
    final recorded = _record.hashesToCheck();
    final statuses = await _pc.check([
      for (final hashes in recorded.values) ...hashes,
    ]);
    final missing = {
      for (final MapEntry(key: id, value: hashes) in recorded.entries)
        if (hashes.any((hash) => statuses[hash] != FileStatus.stored)) id,
    };
    _record.examineAgain(missing.difference(waiting));
    return missing;
  }

  Future<bool> _backUp(
    PhonePhoto photo, {
    required bool keepRecord,
    void Function(int sent, int size)? onSending,
  }) async {
    final exported = <ExportedFile>[];
    try {
      final files = await _read(() => _photos.files(photo.id));
      if (files.isEmpty) {
        throw _Skip(SkipReason.unreadable, StateError('photo without files'));
      }
      for (final file in files) {
        exported.add(await _read(() => _photos.export(photo.id, file.kind)));
      }

      final statuses = await _pc.check([
        for (final file in exported) file.sha256,
      ]);
      var sent = false;
      for (final (i, file) in exported.indexed) {
        final status = statuses[file.sha256];
        if (status == null) {
          throw _Skip(SkipReason.pcError, StateError('file of unknown status'));
        }
        if (status != FileStatus.missing) continue;
        await _pc.send(
          FileInfo(
            sha256: file.sha256,
            name: _nameOnPc(files, i),
            size: file.size,
            takenAt: photo.takenAt,
          ),
          () {
            var sent = 0;
            return File(file.path).openRead().map((chunk) {
              onSending?.call(sent += chunk.length, file.size);
              return chunk;
            });
          },
        );
        statuses[file.sha256] = FileStatus.stored;
        sent = true;
      }

      if (keepRecord) return sent;
      final state = _record.stateOf(photo.id);

      final allStored = statuses.values.every((s) => s == FileStatus.stored);
      final edited =
          sent &&
          !listEquals(_record.hashesOf(photo.id), [
            for (final file in exported) file.sha256,
          ]);
      if (allStored && (state != PhotoState.optimized || edited)) {
        _record.setBackedUp(photo, exported);
      } else {
        _record.setOptimized(photo, files: allStored ? exported : const []);
      }
      return sent;
    } finally {
      for (final file in exported) {
        try {
          await File(file.path).delete();
        } on FileSystemException {}
      }
    }
  }
}

String _nameOnPc(List<PhotoFile> files, int index) {
  final PhotoFile(:kind, :name) = files[index];
  if (kind != PhotoFileKind.editedPhoto && kind != PhotoFileKind.editedVideo) {
    return name;
  }
  final stem = files.first.name.replaceFirst(RegExp(r'(?<=.)\.[^.]*$'), '');
  final extension = RegExp(r'\.[^.]*$').stringMatch(name) ?? '';
  return '$stem edited$extension';
}

Future<T> _read<T>(Future<T> Function() step) async {
  try {
    return await step();
  } catch (e) {
    final reason = switch (e) {
      PhotoUnavailable() => SkipReason.unavailable,
      PlatformException(
        code: 'NSCocoaErrorDomain 640' || 'NSPOSIXErrorDomain 28' || 'ENOSPC',
      ) =>
        SkipReason.phoneFull,
      _ => SkipReason.unreadable,
    };
    throw _Skip(reason, e);
  }
}
