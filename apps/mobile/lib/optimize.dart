import 'dart:math';

import 'package:flutter/services.dart';
import 'package:optimg_core/optimg_core.dart';

import 'phone_record.dart';
import 'photos.dart';

const _mustStayFree = 1000000000;

const _maxUnexpected = 3;

typedef OptimizeCount = ({int photos, int videos, int bursts});

enum OptimizeStep { making, adding, checking }

sealed class OptimizeResult {
  const OptimizeResult();
}

class Replaced extends OptimizeResult {
  const Replaced({
    this.count = 0,
    this.keptAsIs = 0,
    this.notVerified = 0,
    this.failed = 0,
  });

  final int count, keptAsIs, notVerified, failed;
}

class Cancelled extends OptimizeResult {
  const Cancelled();
}

class LowSpace extends OptimizeResult {
  const LowSpace();
}

class NoAccess extends OptimizeResult {
  const NoAccess();
}

class DeletionPending extends OptimizeResult {
  const DeletionPending({
    required this.count,
    required this.keptAsIs,
    required this.notVerified,
    required this.failed,
  });

  final int count, keptAsIs, notVerified, failed;
}

Future<bool> settle(Photos photos, PhoneRecord record) async {
  if (!await photos.requestFullAccess()) return false;
  final added = await photos.lastAdded();
  if (added.isEmpty) return true;
  final now = _byId(await photos.list());
  record.setCopied({
    for (final MapEntry(key: id, value: copyId) in added.entries)
      if (now[copyId] case final copy? when record.stateOf(copyId) == null)
        id: _toExamine(copy),
  });
  return true;
}

PhonePhoto _toExamine(PhonePhoto photo) => PhonePhoto(
  id: photo.id,
  modifiedAt: DateTime.fromMicrosecondsSinceEpoch(0),
  takenAt: photo.takenAt,
  isVideo: photo.isVideo,
);

Map<String, PhonePhoto> _byId(List<PhonePhoto> photos) => {
  for (final photo in photos) photo.id: photo,
};

class _Ready {
  const _Ready(this.photo, this.copy, {required this.addAgain});

  final PhonePhoto photo;
  final PhotoCopy? copy;

  final bool addAgain;
}

class _Tally {
  int keptInPlace = 0, notVerified = 0, failed = 0;

  final addedAsIs = <String>{};

  int get keptAsIs => keptInPlace + addedAsIs.length;

  final refused = <_Ready>[];

  int unexpected = 0;
}

class Optimize {
  Optimize(this._photos, this._pc, this._record, {int batchSize = 500})
    : _batchSize = batchSize;

  final Photos _photos;
  final PcClient _pc;
  final PhoneRecord _record;
  final int _batchSize;

  Future<OptimizeCount> count() async =>
      _count(_backedUp(await _photos.list()));

  int get pendingDeletion => _record.copied().length;

  Future<OptimizeResult> run({
    required LiveVideo liveVideo,
    required Future<bool> Function(OptimizeCount count) confirmStart,
    required Future<bool> Function(int ready, int total) confirmPartial,
    required Future<bool> Function(int videos) confirmWithoutVideos,
    void Function(OptimizeStep step, int done, int total)? onProgress,
  }) async {
    if (!await settle(_photos, _record)) return const NoAccess();
    final tally = _Tally();
    if (pendingDeletion > 0) return _finishDeletion(tally, onProgress);

    final list = await _photos.list();
    final backedUp = _backedUp(list);
    final targets = _targets(backedUp);
    if (targets.isEmpty) return const Replaced();
    if (!await _hasSpaceToStart()) return const LowSpace();
    final total = _count(backedUp);
    if (!await confirmStart(total)) return const Cancelled();

    final (:ready, :outOfSpace) = await _make(
      targets,
      _beforeOptimized(list),
      liveVideo,
      tally,
      onProgress,
    );
    if (outOfSpace) {
      final photos = ready.where((item) => !item.photo.isVideo).length;
      if (photos == 0) return _giveUp(const LowSpace());
      if (!await confirmPartial(photos, total.photos)) {
        return _giveUp(const Cancelled());
      }
    }

    var toAdd = [
      for (final item in ready)
        if (item.addAgain) item,
    ];
    final videos = toAdd.where((item) => item.photo.isVideo).length;
    if (videos > 0 && !await _hasSpaceToAdd(toAdd)) {
      if (!await confirmWithoutVideos(videos)) {
        return _giveUp(const Cancelled());
      }
      toAdd = [
        for (final item in toAdd)
          if (!item.photo.isVideo) item,
      ];
    }

    await _registerCopies(toAdd);
    tally.keptInPlace += _keepInPlace(
      ready.toSet().difference(toAdd.toSet()),
      _byId(await _photos.list()),
    );
    for (var i = 0; i < toAdd.length; i += _batchSize) {
      final end = min(i + _batchSize, toAdd.length);
      await _add(toAdd.sublist(i, end), tally);
      onProgress?.call(OptimizeStep.adding, end, toAdd.length);
    }
    tally.failed += tally.refused.length;

    final result = await _deleteOriginals(
      tally,
      (originals) => _stored(originals, tally),
    );
    if (result is Replaced) await _photos.discardCopies();
    return result;
  }

  List<PhonePhoto> _targets(List<PhonePhoto> backedUp) => [
    for (final photo in backedUp)
      if (photo.burstId == null) photo,
  ];

  OptimizeCount _count(List<PhonePhoto> backedUp) {
    final targets = _targets(backedUp);
    final videos = targets.where((photo) => photo.isVideo).length;
    return (
      photos: targets.length - videos,
      videos: videos,
      bursts: backedUp.length - targets.length,
    );
  }

  List<PhonePhoto> _backedUp(List<PhonePhoto> list) {
    final backedUp = _record.backedUp();
    return [
      for (final photo in list)
        if (backedUp.containsKey(photo.id) && _record.isCurrent(photo)) photo,
    ];
  }

  Set<String> _beforeOptimized(List<PhonePhoto> list) {
    final last = list.lastIndexWhere(
      (photo) => _record.stateOf(photo.id) == PhotoState.optimized,
    );
    return {for (final photo in list.take(max(last, 0))) photo.id};
  }

  Future<({List<_Ready> ready, bool outOfSpace})> _make(
    List<PhonePhoto> targets,
    Set<String> beforeOptimized,
    LiveVideo liveVideo,
    _Tally tally,
    void Function(OptimizeStep step, int done, int total)? onProgress,
  ) async {
    final recorded = _record.backedUp();
    final ready = <_Ready>[];
    var addAgain = false, bytesToAdd = 0;
    for (final (i, photo) in targets.indexed) {
      onProgress?.call(OptimizeStep.making, i, targets.length);
      if (!photo.isVideo &&
          await _photos.freeBytes() - bytesToAdd < _mustStayFree) {
        return (ready: ready, outOfSpace: true);
      }

      final (:hashes, :bytes) = recorded[photo.id]!;
      switch (await _verify(hashes, tally)) {
        case null:
          continue;
        case false:
          _record.examineAgain([photo.id]);
          tally.notVerified++;
          continue;
        case true:
      }

      final PhotoCopy? copy;
      try {
        copy = photo.isVideo ? null : await _photos.makeCopy(photo, liveVideo);
      } catch (e) {
        if (_isOutOfSpace(e)) return (ready: ready, outOfSpace: true);
        tally.failed++;
        continue;
      }

      addAgain = addAgain || copy != null || beforeOptimized.contains(photo.id);
      if (addAgain && copy == null && !photo.isVideo) {
        bytesToAdd += bytes;
        if (await _photos.freeBytes() - bytesToAdd < _mustStayFree) {
          return (ready: ready, outOfSpace: true);
        }
      }
      ready.add(_Ready(photo, copy, addAgain: addAgain));
    }
    onProgress?.call(OptimizeStep.making, targets.length, targets.length);
    return (ready: ready, outOfSpace: false);
  }

  Future<bool?> _verify(List<String> hashes, _Tally tally) async {
    try {
      final verified = await _pc.verify(hashes);
      tally.unexpected = 0;
      return hashes.isNotEmpty &&
          hashes.every((hash) => verified[hash] == true);
    } on UnexpectedStatus {
      if (++tally.unexpected == _maxUnexpected) rethrow;
      tally.failed++;
      return null;
    }
  }

  Future<bool> _hasSpaceToStart() async {
    if (await _photos.freeBytes() >= _mustStayFree) return true;
    await _photos.discardCopies();
    return await _photos.freeBytes() >= _mustStayFree;
  }

  Future<bool> _hasSpaceToAdd(List<_Ready> items) async {
    final recorded = _record.backedUp();
    final bytes = [
      for (final item in items)
        if (item.copy == null) recorded[item.photo.id]!.bytes,
    ].fold(0, (sum, bytes) => sum + bytes);
    return await _photos.freeBytes() - bytes >= _mustStayFree;
  }

  Future<OptimizeResult> _giveUp(OptimizeResult result) async {
    await _photos.discardCopies();
    return result;
  }

  Future<void> _registerCopies(List<_Ready> items) {
    final originals = _record.originalHashes();
    return _pc.registerCopies([
      for (final item in items)
        for (final hash in [?item.copy?.sha256, ?item.copy?.videoSha256])
          if (!originals.contains(hash)) hash,
    ]);
  }

  int _keepInPlace(Iterable<_Ready> items, Map<String, PhonePhoto> now) {
    final unchanged = [
      for (final item in items)
        if (now[item.photo.id] case final photo? when _record.isCurrent(photo))
          photo,
    ];
    _record.setAllOptimized(unchanged);
    return unchanged.length;
  }

  Future<void> _add(List<_Ready> items, _Tally tally) async {
    final Map<String, String> added;
    try {
      added = await _photos.add(
        [for (final item in items) item.photo],
        {for (final item in items) item.photo.id: ?item.copy},
      );
    } catch (e) {
      if (_isOutOfSpace(e) || _isAccessLost(e)) rethrow;
      if (items.length == 1) {
        tally.refused.addAll(items);
        return;
      }
      final half = items.length ~/ 2;
      await _add(items.sublist(0, half), tally);
      await _add(items.sublist(half), tally);
      return;
    }

    final now = _byId(await _photos.list());
    final copies = {
      for (final MapEntry(key: id, value: copyId) in added.entries)
        id: ?now[copyId],
    };
    final unchanged = {
      for (final item in items)
        if (item.copy == null && copies.containsKey(item.photo.id))
          item.photo.id,
    };
    _record.setCopied(copies, unchanged: unchanged);
    tally
      ..addedAsIs.addAll(unchanged)
      ..failed += added.length - copies.length;
    _leaveOut(
      [
        for (final item in items)
          if (!added.containsKey(item.photo.id)) item,
      ],
      now,
      tally,
    );
    if (copies.isNotEmpty) {
      _leaveOut(tally.refused, now, tally);
      tally.refused.clear();
    }
  }

  void _leaveOut(
    List<_Ready> items,
    Map<String, PhonePhoto> now,
    _Tally tally,
  ) {
    final kept = _keepInPlace(items.where((item) => item.copy == null), now);
    tally
      ..keptInPlace += kept
      ..failed += items.length - kept;
  }

  Future<OptimizeResult> _finishDeletion(
    _Tally tally,
    void Function(OptimizeStep step, int done, int total)? onProgress,
  ) async {
    final result = await _deleteOriginals(tally, (originals) async {
      final verified = <String>[];
      for (final (i, id) in originals.indexed) {
        onProgress?.call(OptimizeStep.checking, i, originals.length);
        switch (await _verify(_record.hashesOf(id), tally)) {
          case true:
            verified.add(id);
          case false:
            tally.notVerified++;
          case null:
        }
      }
      onProgress?.call(
        OptimizeStep.checking,
        originals.length,
        originals.length,
      );
      return _stored(verified, tally);
    });
    if (result is Replaced &&
        _targets(_backedUp(await _photos.list())).isEmpty) {
      await _photos.discardCopies();
    }
    return result;
  }

  Future<Set<String>> _stored(List<String> originals, _Tally tally) async {
    final hashesOf = {for (final id in originals) id: _record.hashesOf(id)};
    final statuses = await _pc.check([
      for (final hashes in hashesOf.values) ...hashes,
    ]);
    final stored = {
      for (final MapEntry(key: id, value: hashes) in hashesOf.entries)
        if (hashes.isNotEmpty &&
            hashes.every((hash) => statuses[hash] == FileStatus.stored))
          id,
    };
    tally.notVerified += originals.length - stored.length;
    return stored;
  }

  Future<OptimizeResult> _deleteOriginals(
    _Tally tally,
    Future<Set<String>> Function(List<String> originals) onPc,
  ) async {
    final copied = _record.copied();
    var count = 0;
    if (copied.isNotEmpty) {
      final (:originals, :copies) = await _chooseDeletions(copied, tally, onPc);
      final ids = [...originals, ...copies.values];
      if (ids.isNotEmpty) {
        if (!await _photos.delete(ids)) {
          return DeletionPending(
            count: pendingDeletion,
            keptAsIs: tally.keptAsIs,
            notVerified: tally.notVerified,
            failed: tally.failed,
          );
        }
        final left = await _photos.existing(ids);
        final gone = [
          for (final id in originals)
            if (!left.contains(id)) id,
        ];
        count = gone.length;
        _record.forgetAll([
          ...gone,
          for (final MapEntry(key: id, value: copyId) in copies.entries)
            if (!left.contains(copyId)) id,
        ]);
      }
    }
    return Replaced(
      count: count,
      keptAsIs: tally.keptAsIs,
      notVerified: tally.notVerified,
      failed: tally.failed,
    );
  }

  Future<({List<String> originals, Map<String, String> copies})>
  _chooseDeletions(
    Map<String, String> copied,
    _Tally tally,
    Future<Set<String>> Function(List<String> originals) onPc,
  ) async {
    final before = _byId(await _photos.list());
    final asked = {
      for (final id in copied.keys)
        if (_isUnchanged(before[id])) id,
    };
    final confirmed = await onPc([...asked]);
    final now = _byId(await _photos.list());

    final originals = <String>[], copies = <String, String>{};
    final settled = <String>[];
    for (final MapEntry(key: id, value: copyId) in copied.entries) {
      final original = now[id], copy = now[copyId];
      if (original == null) {
        settled.add(id);
      } else if (copy != null &&
          _isUnchanged(original) &&
          confirmed.contains(id)) {
        originals.add(id);
      } else {
        tally.addedAsIs.remove(id);
        if (!asked.contains(id) || confirmed.contains(id)) tally.failed++;
        if (_isUnchanged(copy)) {
          copies[id] = copyId;
        } else {
          settled.add(id);
        }
      }
    }
    _record.forgetAll(settled);
    return (originals: originals, copies: copies);
  }

  bool _isUnchanged(PhonePhoto? photo) =>
      photo != null && _record.isCurrent(photo);
}

bool _isOutOfSpace(Object e) =>
    e is PlatformException &&
    const {
      'PHPhotosErrorDomain 3305',
      'NSCocoaErrorDomain 640',
      'NSPOSIXErrorDomain 28',
    }.contains(e.code);

bool _isAccessLost(Object e) =>
    e is PlatformException && e.code == 'PHPhotosErrorDomain 3311';
