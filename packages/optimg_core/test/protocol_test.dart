import 'package:optimg_core/optimg_core.dart';
import 'package:test/test.dart';

void main() {
  final pairing = PairingInfo(
    pcId: 'a1',
    host: '192.168.0.5',
    port: 41800,
    certSha256: 'f' * 64,
    code: 'X7K2',
  );

  Map<String, dynamic> file({
    Object? sha256,
    Object? size = 1,
    Object? takenAt = '2026-12-23T10:00:00.000',
  }) => {
    'sha256': sha256 ?? 'a' * 64,
    'name': 'IMG_1.HEIC',
    'size': size,
    'takenAt': takenAt,
  };

  test('QR code round trip', () {
    expect(PairingInfo.fromQr(pairing.toQr()).toJson(), pairing.toJson());
    expect(pairing.toQr(), startsWith('optimg://pair?'));
  });

  test('rejects other QR codes', () {
    expect(
      () => PairingInfo.fromQr('https://example.com'),
      throwsFormatException,
    );
    expect(
      () => PairingInfo.fromQr(
        pairing.toQr().replaceFirst('optimg://pair', 'optimg://other'),
      ),
      throwsFormatException,
    );
  });

  test('rejects a QR code with a missing or invalid value', () {
    final uri = Uri.parse(pairing.toQr());
    String qr(String key, String? value) {
      final query = {...uri.queryParameters};
      value == null ? query.remove(key) : query[key] = value;
      return uri.replace(queryParameters: query).toString();
    }

    for (final key in uri.queryParameters.keys) {
      expect(() => PairingInfo.fromQr(qr(key, null)), throwsFormatException);
      expect(() => PairingInfo.fromQr(qr(key, '')), throwsFormatException);
    }
    for (final port in ['x', '0', '65536']) {
      expect(() => PairingInfo.fromQr(qr('port', port)), throwsFormatException);
    }
    expect(
      () => PairingInfo.fromQr(qr('certSha256', 'F' * 64)),
      throwsFormatException,
    );
  });

  test('file info round trip: the time taken travels unchanged, without a time zone', () {
    final json = file(takenAt: '2026-01-01T00:30:00.000');
    final info = FileInfo.fromJson(json);
    expect(info.takenAt, DateTime(2026, 1, 1, 0, 30));
    expect(info.toJson(), json);
  });

  test('rejects a time taken with a time zone', () {
    for (final takenAt in [
      '2026-12-23T10:00:00Z',
      '2026-12-23T10:00:00+09:00',
    ]) {
      expect(
        () => FileInfo.fromJson(file(takenAt: takenAt)),
        throwsFormatException,
      );
    }
  });

  test('rejects anything that is not a SHA-256', () {
    for (final sha256 in ['../x', 'A' * 64, 'a' * 63, 'a' * 65]) {
      expect(
        () => FileInfo.fromJson(file(sha256: sha256)),
        throwsFormatException,
      );
    }
  });

  test('rejects a negative size or a value of another type', () {
    expect(() => FileInfo.fromJson(file(size: -1)), throwsFormatException);
    expect(() => FileInfo.fromJson(file(size: '1')), throwsFormatException);
    expect(() => FileInfo.fromJson({}), throwsFormatException);
    expect(FileInfo.fromJson(file(size: 0)).size, 0);
  });

  test('paired PC round trip', () {
    final json = {
      'pcId': 'a1',
      'pcName': 'Zoë PC',
      'certSha256': 'f' * 64,
      'token': 't',
    };
    expect(PairedPc.fromJson(json).toJson(), json);
    expect(() => PairedPc.fromJson({}), throwsFormatException);
  });
}
