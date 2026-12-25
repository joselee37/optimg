import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'photo_store.dart' show DiskFull, HashMismatch;
import 'protocol.dart';

const _maxHashes = 500;
const _pieceBytes = 64 << 10;
const _defaultSilenceLimit = Duration(seconds: 30);
const _defaultVerifyLimit = Duration(minutes: 10);

class PcUnreachable implements Exception {}

class PcNotTrusted implements Exception {}

class PcStoreMissing implements Exception {}

class PairingRefused implements Exception {}

class UnexpectedStatus implements Exception {
  UnexpectedStatus(this.statusCode);

  final int statusCode;
}

class PcClient {
  PcClient({
    required PairedPc pc,
    required String host,
    required int port,
    Duration silenceLimit = _defaultSilenceLimit,
    Duration verifyLimit = _defaultVerifyLimit,
  }) : this._(
         host,
         port,
         pc.certSha256,
         token: pc.token,
         silenceLimit: silenceLimit,
         verifyLimit: verifyLimit,
       );

  PcClient._(
    this._host,
    this._port,
    String certSha256, {
    this._token,
    this._silenceLimit = _defaultSilenceLimit,
    this._verifyLimit = _defaultVerifyLimit,
  }) : _http = HttpClient(context: SecurityContext(withTrustedRoots: false)) {
    _http
      ..findProxy = null
      ..connectionTimeout = _silenceLimit
      ..badCertificateCallback = (certificate, _, _) =>
          '${sha256.convert(certificate.der)}' == certSha256 ||
          (throw PcNotTrusted());
  }

  final String _host;
  final int _port;
  final String? _token;

  final Duration _silenceLimit;

  final Duration _verifyLimit;
  final HttpClient _http;
  final _running = <Completer<String>>{};
  bool _closed = false;

  static Future<PairedPc> pair(
    PairingInfo info, {
    required String phoneId,
    required String phoneName,
  }) async {
    final client = PcClient._(info.host, info.port, info.certSha256);
    try {
      return PairedPc.fromJson(
        await client._ask('/pair', {
          'code': info.code,
          'phoneId': phoneId,
          'phoneName': phoneName,
        }),
      );
    } on UnexpectedStatus catch (e) {
      if (e.statusCode == 403) throw PairingRefused();
      rethrow;
    } finally {
      client.close();
    }
  }

  Future<Map<String, FileStatus>> check(List<String> hashes) async {
    final statuses = <String, FileStatus>{};
    for (final part in _parts(hashes)) {
      final reply = await _ask('/check', {'hashes': part});
      for (final hash in part) {
        statuses[hash] = switch (reply[hash]) {
          null => FileStatus.missing,
          final name =>
            FileStatus.values.asNameMap()[name] ??
                (throw const FormatException('unknown file status')),
        };
      }
    }
    return statuses;
  }

  Future<void> send(FileInfo info, Stream<List<int>> Function() open) async {
    try {
      await _put(info, open());
    } on HashMismatch {
      await _put(info, open());
    }
  }

  Future<Map<String, bool>> verify(List<String> hashes) async {
    final verified = <String, bool>{};
    for (final part in _parts(hashes)) {
      final reply = await _ask('/verify', {
        'hashes': part,
      }, replyLimit: _verifyLimit);
      for (final hash in part) {
        verified[hash] = switch (reply[hash]) {
          null => false,
          final bool same => same,
          _ => throw const FormatException('invalid verify reply'),
        };
      }
    }
    return verified;
  }

  Future<void> registerCopies(List<String> hashes) async {
    for (final part in _parts(hashes)) {
      await _post('/copies', {'hashes': part}, success: 204);
    }
  }

  void close() {
    _closed = true;
    _http.close(force: true);
    for (final cut in _running) {
      cut.completeError(PcUnreachable());
    }
    _running.clear();
  }

  Future<void> _put(FileInfo info, Stream<List<int>> photo) => _request(
    'PUT',
    '/files/${info.sha256}',
    photo,
    info.size,
    success: 204,
    replyLimit: _silenceLimit + Duration(seconds: 1) * (info.size / 10e6),
    headers: {
      'x-optimg-info': base64Url.encode(utf8.encode(jsonEncode(info.toJson()))),
    },
  );

  Future<Map<String, dynamic>> _ask(
    String path,
    Map<String, dynamic> json, {
    Duration? replyLimit,
  }) async => switch (jsonDecode(
    await _post(path, json, success: 200, replyLimit: replyLimit),
  )) {
    final Map<String, dynamic> reply => reply,
    _ => throw const FormatException('invalid reply'),
  };

  Future<String> _post(
    String path,
    Map<String, dynamic> json, {
    required int success,
    Duration? replyLimit,
  }) {
    final body = utf8.encode(jsonEncode(json));
    return _request(
      'POST',
      path,
      Stream.value(body),
      body.length,
      success: success,
      replyLimit: replyLimit,
    );
  }

  Future<String> _request(
    String method,
    String path,
    Stream<List<int>> content,
    int length, {
    required int success,
    Map<String, String> headers = const {},
    Duration? replyLimit,
  }) async {
    if (_closed) throw PcUnreachable();
    final body = StreamIterator(content);
    final cut = Completer<String>();
    HttpClientRequest? opened;

    Future<String> exchange() async {
      final request = await _reach(
        _http.openUrl(
          method,
          Uri(scheme: 'https', host: _host, port: _port, path: path),
        ),
      );
      opened = request;
      request.done.ignore();
      request
        ..followRedirects = false
        ..contentLength = length;
      headers.forEach(request.headers.set);
      if (_token != null) {
        request.headers.set('authorization', 'Bearer $_token');
      }

      var sent = 0;
      while (await body.moveNext()) {
        final chunk = body.current;
        sent += chunk.length;
        if (sent > length) throw HashMismatch();
        for (var i = 0; i < chunk.length; i += _pieceBytes) {
          request.add(chunk.sublist(i, min(i + _pieceBytes, chunk.length)));
          await _reach(request.flush().timeout(_silenceLimit));
        }
      }
      if (sent < length) throw HashMismatch();

      final response = await _reach(
        request.close().timeout(replyLimit ?? _silenceLimit),
      );
      if (response.statusCode != success) {
        response.drain<void>().ignore();
        throw switch (response.statusCode) {
          401 => PcNotTrusted(),
          422 => HashMismatch(),
          503 => PcStoreMissing(),
          507 => DiskFull(),
          final status => UnexpectedStatus(status),
        };
      }
      return _reach(utf8.decodeStream(response.timeout(_silenceLimit)));
    }

    _running.add(cut);
    try {
      return await Future.any([exchange(), cut.future]);
    } finally {
      _running.remove(cut);
      opened?.abort();
      body.cancel().ignore();
    }
  }
}

Future<T> _reach<T>(Future<T> step) async {
  try {
    return await step;
  } on IOException {
    throw PcUnreachable();
  } on TimeoutException {
    throw PcUnreachable();
  } on OSError {
    throw PcUnreachable();
  } on StateError {
    throw PcUnreachable();
  }
}

Iterable<List<String>> _parts(List<String> hashes) sync* {
  for (var i = 0; i < hashes.length; i += _maxHashes) {
    yield hashes.sublist(i, min(i + _maxHashes, hashes.length));
  }
}
