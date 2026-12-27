import 'package:flutter/services.dart';

enum PhotoFileKind { photo, video, editedPhoto, editedVideo, alternatePhoto }

enum LiveVideo { shrink, drop, keep }

class PhotoUnavailable implements Exception {}

class PhonePhoto {
  const PhonePhoto({
    required this.id,
    required this.modifiedAt,
    required this.takenAt,
    required this.isVideo,
    this.burstId,
  });

  final String id;
  final DateTime modifiedAt, takenAt;

  final bool isVideo;

  final String? burstId;
}

class PhotoFile {
  const PhotoFile({required this.kind, required this.name});

  final PhotoFileKind kind;
  final String name;
}

class ExportedFile {
  const ExportedFile({
    required this.path,
    required this.sha256,
    required this.size,
  });

  final String path, sha256;
  final int size;
}

class PhotoCopy {
  const PhotoCopy({
    required this.photoId,
    required this.path,
    required this.sha256,
    required this.photoModifiedAt,
    this.videoPath,
    this.videoSha256,
  });

  final String photoId, path, sha256;
  final String? videoPath, videoSha256;
  final DateTime photoModifiedAt;
}

abstract class Photos {
  Future<bool> requestFullAccess();

  Future<List<PhonePhoto>> list();

  Future<List<PhotoFile>> files(String id);

  Future<ExportedFile> export(String id, PhotoFileKind kind);

  Future<PhotoCopy?> makeCopy(PhonePhoto photo, LiveVideo liveVideo);

  Future<Map<String, String>> add(
    List<PhonePhoto> photos,
    Map<String, PhotoCopy> copies,
  );

  Future<Map<String, String>> lastAdded();

  Future<void> discardCopies();

  Future<Set<String>> existing(Iterable<String> ids);

  Future<bool> delete(List<String> ids);

  Future<int> freeBytes();
}

class ChannelPhotos implements Photos {
  static const _channel = MethodChannel('optimg/photos');

  Future<T?> _call<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (e) {
      if (e.code == 'PhotoUnavailable') throw PhotoUnavailable();
      rethrow;
    }
  }

  @override
  Future<bool> requestFullAccess() async =>
      (await _call<bool>('requestFullAccess'))!;

  @override
  Future<List<PhonePhoto>> list() async => [
    for (final map in (await _call<List<Object?>>('list'))!.cast<Map>())
      PhonePhoto(
        id: map['id'] as String,
        modifiedAt: _time(map['modifiedAt']),
        takenAt: _time(map['takenAt']),
        isVideo: map['isVideo'] as bool,
        burstId: map['burstId'] as String?,
      ),
  ];

  @override
  Future<List<PhotoFile>> files(String id) async => [
    for (final map in (await _call<List<Object?>>('files', id))!.cast<Map>())
      PhotoFile(
        kind: PhotoFileKind.values.byName(map['kind'] as String),
        name: map['name'] as String,
      ),
  ];

  @override
  Future<ExportedFile> export(String id, PhotoFileKind kind) async {
    final map = (await _call<Map>('export', {'id': id, 'kind': kind.name}))!;
    return ExportedFile(
      path: map['path'] as String,
      sha256: map['sha256'] as String,
      size: map['size'] as int,
    );
  }

  @override
  Future<PhotoCopy?> makeCopy(PhonePhoto photo, LiveVideo liveVideo) async {
    final map = await _call<Map>('makeCopy', {
      'photo': _photoMap(photo),
      'liveVideo': liveVideo.name,
    });
    if (map == null) return null;
    return PhotoCopy(
      photoId: map['photoId'] as String,
      path: map['path'] as String,
      sha256: map['sha256'] as String,
      videoPath: map['videoPath'] as String?,
      videoSha256: map['videoSha256'] as String?,
      photoModifiedAt: _time(map['photoModifiedAt']),
    );
  }

  @override
  Future<Map<String, String>> add(
    List<PhonePhoto> photos,
    Map<String, PhotoCopy> copies,
  ) async => (await _call<Map>('add', {
    'photos': photos.map(_photoMap).toList(),
    'copies': copies.map((id, copy) => MapEntry(id, _copyMap(copy))),
  }))!.cast();

  @override
  Future<Map<String, String>> lastAdded() async =>
      (await _call<Map>('lastAdded'))!.cast();

  @override
  Future<void> discardCopies() => _call<void>('discardCopies');

  @override
  Future<Set<String>> existing(Iterable<String> ids) async =>
      (await _call<List<Object?>>(
        'existing',
        ids.toList(),
      ))!.cast<String>().toSet();

  @override
  Future<bool> delete(List<String> ids) async =>
      (await _call<bool>('delete', ids))!;

  @override
  Future<int> freeBytes() async => (await _call<int>('freeBytes'))!;

  Future<String> appFolder() async => (await _call<String>('appFolder'))!;

  Future<void> openSettings() => _call<void>('openSettings');

  static Future<void> openPrivacyPolicy() =>
      _channel.invokeMethod<void>('openPrivacyPolicy');

  Future<String?> testQr() => _call<String>('testQr');

  static DateTime _time(Object? microseconds) =>
      DateTime.fromMicrosecondsSinceEpoch(microseconds! as int);

  static Map<String, Object?> _photoMap(PhonePhoto photo) => {
    'id': photo.id,
    'modifiedAt': photo.modifiedAt.microsecondsSinceEpoch,
    'takenAt': photo.takenAt.microsecondsSinceEpoch,
    'isVideo': photo.isVideo,
    'burstId': photo.burstId,
  };

  static Map<String, Object?> _copyMap(PhotoCopy copy) => {
    'photoId': copy.photoId,
    'path': copy.path,
    'sha256': copy.sha256,
    'videoPath': copy.videoPath,
    'videoSha256': copy.videoSha256,
    'photoModifiedAt': copy.photoModifiedAt.microsecondsSinceEpoch,
  };
}
