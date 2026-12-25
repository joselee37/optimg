import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:optimg_mobile/pc_connection.dart';
import 'package:optimg_mobile/photos.dart';

class FakeItem {
  FakeItem(this.photo, this.files, {this.copyOf, this.madeFrom, String? origin})
    : origin = origin ?? photo.id;

  PhonePhoto photo;
  final Map<PhotoFileKind, String> files;

  final String origin;

  final String? copyOf;
  final Map<PhotoFileKind, String>? madeFrom;
}

int _bytes(Iterable<String> contents) =>
    contents.fold(0, (sum, content) => sum + utf8.encode(content).length);

class FakePhotos implements Photos {
  FakePhotos(this.folder);

  final Directory folder;

  final items = <FakeItem>[];

  final deleted = <FakeItem>[];

  final calls = <String>[];

  final failures = <String, Object>{};

  final names = <String, String>{};

  void Function(String call)? onCall;

  final unshrinkable = <String>{};

  final rejected = <String>{};

  final notAddable = <String>{};

  bool fullAccess = true;

  bool refusesDeletion = false;

  Completer<void>? dying;

  int free = 100 << 30;
  Map<String, String> _lastAdded = {};
  int _made = 0;

  DateTime _now() =>
      DateTime.fromMicrosecondsSinceEpoch(1798073855380054 + _made++);

  void put(
    String id,
    Map<PhotoFileKind, String> files, {
    DateTime? takenAt,
    bool isVideo = false,
    String? burstId,
  }) => items.add(
    FakeItem(
      PhonePhoto(
        id: id,
        modifiedAt: _now(),
        takenAt: takenAt ?? DateTime(2026, 12, 23, 10),
        isVideo: isVideo,
        burstId: burstId,
      ),
      {...files},
    ),
  );

  void change(String id, [Map<PhotoFileKind, String> files = const {}]) {
    final FakeItem(:photo, files: all) = item(id);
    all.addAll(files);
    item(id).photo = PhonePhoto(
      id: id,
      modifiedAt: _now(),
      takenAt: photo.takenAt,
      isVideo: photo.isVideo,
      burstId: photo.burstId,
    );
  }

  PhonePhoto photo(String id) => item(id).photo;

  FakeItem item(String id) =>
      items.where((item) => item.photo.id == id).firstOrNull ??
      (throw PhotoUnavailable());

  FakeItem? _unchanged(PhonePhoto photo) => items
      .where(
        (item) =>
            item.photo.id == photo.id &&
            item.photo.modifiedAt == photo.modifiedAt,
      )
      .firstOrNull;

  void _call(String call) {
    calls.add(call);
    onCall?.call(call);
    if (failures[call] case final error?) throw error;
  }

  void _requireFullAccess() {
    if (!fullAccess) throw PlatformException(code: 'PHPhotosErrorDomain 3311');
  }

  Directory get _copies => Directory('${folder.path}/copies');

  int _freeNow() =>
      free -
      (_copies.existsSync()
          ? _copies.listSync().cast<File>().fold(
              0,
              (sum, file) => sum + file.lengthSync(),
            )
          : 0);

  File _write(String path, String content) => File('${folder.path}/$path')
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  static String _hashOf(String content) =>
      '${sha256.convert(utf8.encode(content))}';

  @override
  Future<bool> requestFullAccess() async {
    _call('requestFullAccess');
    return fullAccess;
  }

  @override
  Future<List<PhonePhoto>> list() async {
    _call('list');
    return [for (final item in items) item.photo];
  }

  @override
  Future<List<PhotoFile>> files(String id) async {
    _call('files $id');
    return [
      for (final kind in item(id).files.keys)
        PhotoFile(
          kind: kind,
          name: switch (kind) {
            PhotoFileKind.editedPhoto => 'FullSizeRender.heic',
            PhotoFileKind.editedVideo => 'FullSizeRender.mov',
            _ => names['$id ${kind.name}'] ?? '$id ${kind.name}',
          },
        ),
    ];
  }

  @override
  Future<ExportedFile> export(String id, PhotoFileKind kind) async {
    _call('export $id ${kind.name}');
    final content = item(id).files[kind] ?? (throw PhotoUnavailable());
    final file = _write('exported/${_made++}', content);
    return ExportedFile(
      path: file.path,
      sha256: _hashOf(content),
      size: file.lengthSync(),
    );
  }

  @override
  Future<PhotoCopy?> makeCopy(PhonePhoto photo, LiveVideo liveVideo) async {
    _call('makeCopy ${photo.id}');
    final item = _unchanged(photo) ?? (throw PhotoUnavailable());
    if (photo.isVideo || unshrinkable.contains(photo.id)) return null;
    final small = 'small ${photo.id}';
    final video =
        item.files[PhotoFileKind.editedVideo] ??
        item.files[PhotoFileKind.video];
    final smallVideo = liveVideo == LiveVideo.keep ? video : '$small video';
    final hasVideo = video != null && liveVideo != LiveVideo.drop;
    return PhotoCopy(
      photoId: photo.id,
      path: _write('copies/${photo.id}', small).path,
      sha256: _hashOf(small),
      videoPath: hasVideo
          ? _write('copies/${photo.id} video', smallVideo!).path
          : null,
      videoSha256: hasVideo ? _hashOf(smallVideo!) : null,
      photoModifiedAt: photo.modifiedAt,
    );
  }

  @override
  Future<Map<String, String>> add(
    List<PhonePhoto> photos,
    Map<String, PhotoCopy> copies,
  ) async {
    _lastAdded = {};
    _call('add ${photos.map((photo) => photo.id).join(',')}');
    if (photos.any((photo) => rejected.contains(photo.id))) {
      throw PlatformException(code: 'PHPhotosErrorDomain -1');
    }
    final ready = <String, FakeItem>{};
    var space = 0;
    for (final photo in photos) {
      final item = _unchanged(photo), copy = copies[photo.id];
      if (item == null) continue;
      if (copy == null) {
        if (photo.burstId != null || notAddable.contains(photo.id)) continue;
        space += _bytes(item.files.values);
      } else if (copy.photoId != photo.id ||
          copy.photoModifiedAt != photo.modifiedAt) {
        continue;
      }
      ready[photo.id] = FakeItem(
        PhonePhoto(
          id: 'new ${_made++}',
          modifiedAt: _now(),
          takenAt: photo.takenAt,
          isVideo: photo.isVideo,
        ),
        copy == null
            ? {...item.files}
            : {
                PhotoFileKind.photo: File(copy.path).readAsStringSync(),
                if (copy.videoPath case final path?)
                  PhotoFileKind.video: File(path).readAsStringSync(),
              },
        copyOf: photo.id,
        madeFrom: {...item.files},
        origin: item.origin,
      );
    }
    if (space > _freeNow()) {
      throw PlatformException(code: 'PHPhotosErrorDomain 3305');
    }
    items.addAll(ready.values);
    _lastAdded = ready.map((id, item) => MapEntry(id, item.photo.id));
    free -= ready.values.fold(
      0,
      (sum, item) => sum + _bytes(item.files.values),
    );
    for (final photo in photos) {
      for (final name in [photo.id, '${photo.id} video']) {
        final copy = File('${_copies.path}/$name');
        if (copy.existsSync()) copy.deleteSync();
      }
    }
    if (dying case final died?) {
      dying = null;
      died.complete();
      return Completer<Never>().future;
    }
    return {..._lastAdded};
  }

  @override
  Future<Map<String, String>> lastAdded() async {
    _call('lastAdded');
    _requireFullAccess();
    final ids = {for (final item in items) item.photo.id};
    return {
      for (final MapEntry(:key, :value) in _lastAdded.entries)
        if (ids.contains(value)) key: value,
    };
  }

  @override
  Future<void> discardCopies() async {
    _call('discardCopies');
    if (_copies.existsSync()) _copies.deleteSync(recursive: true);
  }

  @override
  Future<Set<String>> existing(Iterable<String> ids) async {
    _call('existing ${ids.join(',')}');
    _requireFullAccess();
    return {
      for (final item in items)
        if (ids.contains(item.photo.id)) item.photo.id,
    };
  }

  @override
  Future<bool> delete(List<String> ids) async {
    _call('delete ${ids.join(',')}');
    _requireFullAccess();
    final kept = {
      for (final item in items)
        if (!ids.contains(item.photo.id)) ?item.photo.burstId,
    };
    final targets = [
      for (final item in items)
        if (ids.contains(item.photo.id) && !kept.contains(item.photo.burstId))
          item,
    ];
    if (targets.isEmpty) return true;
    if (refusesDeletion) return false;
    items.removeWhere(targets.contains);
    deleted.addAll(targets);
    return true;
  }

  @override
  Future<int> freeBytes() async {
    _call('freeBytes');
    return _freeNow();
  }
}

class FakePc implements PcClient {
  final stored = <String>{};
  final copies = <String>{};

  final calls = <String>[];

  final failures = <String, Object>{};

  final waits = <String, Completer<void>>{};
  Completer<void> _closed = Completer()..future.ignore();

  bool get closed => _closed.isCompleted;

  void reopen() => _closed = Completer()..future.ignore();

  Future<void> _call(String name) async {
    calls.add(name);
    if (closed) throw PcUnreachable();
    if (waits[name] case final wait?) {
      await Future.any([wait.future, _closed.future]);
    }
    if (failures[name] case final error?) throw error;
  }

  @override
  Future<Map<String, FileStatus>> check(List<String> hashes) async {
    await _call('check');
    return {
      for (final hash in hashes)
        hash: copies.contains(hash)
            ? FileStatus.optimizedCopy
            : stored.contains(hash)
            ? FileStatus.stored
            : FileStatus.missing,
    };
  }

  @override
  Future<void> send(FileInfo info, Stream<List<int>> Function() open) async {
    await _call('send');
    stored.add(info.sha256);
  }

  @override
  Future<Map<String, bool>> verify(List<String> hashes) async {
    await _call('verify');
    return {for (final hash in hashes) hash: stored.contains(hash)};
  }

  @override
  Future<void> registerCopies(List<String> hashes) async {
    await _call('registerCopies');
    copies.addAll(hashes);
  }

  @override
  void close() {
    if (!closed) _closed.completeError(PcUnreachable());
  }
}

class FakeConnection implements PcConnection {
  FakeConnection(this.pc);

  final FakePc pc;
  PairedPc? paired;

  Object? connectFailure, pairFailure, savedFailure;

  Completer<void>? connectWait, pairWait, savedWait;

  final scanned = <String>[];

  static PairedPc pcNamed(String name) => PairedPc(
    pcId: 'id $name',
    pcName: name,
    certSha256: 'a' * 64,
    token: 'token',
  );

  @override
  Future<PairedPc?> saved() async {
    await savedWait?.future;
    if (savedFailure case final error?) throw error;
    return paired;
  }

  @override
  Future<void> pair(String qrText) async {
    scanned.add(qrText);
    await pairWait?.future;
    if (pairFailure case final error?) throw error;
    paired = pcNamed(qrText);
  }

  @override
  Future<PcClient> connect() async {
    await connectWait?.future;
    if (connectFailure case final error?) throw error;
    return pc..reopen();
  }
}
