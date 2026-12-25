import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:basic_utils/basic_utils.dart'
    show CryptoUtils, RSAPrivateKey, RSAPublicKey, X509Utils;
import 'package:crypto/crypto.dart';

typedef PairedPhone = ({String id, String name, Digest tokenHash});

class ServerIdentity {
  ServerIdentity._(
    this._file, {
    required this.pcId,
    required this._certificate,
    required this._privateKey,
    required this._phones,
  }) : certSha256 =
           '${sha256.convert(CryptoUtils.getBytesFromPEMString(_certificate))}',
       securityContext = SecurityContext()
         ..useCertificateChainBytes(utf8.encode(_certificate))
         ..usePrivateKeyBytes(utf8.encode(_privateKey));

  final File _file;
  final String pcId, certSha256;
  final String _certificate, _privateKey;
  final SecurityContext securityContext;
  Map<String, PairedPhone> _phones;

  static Future<ServerIdentity> load(Directory configDir) async {
    final file = File('${configDir.path}/server.json');
    final String text;
    try {
      text = await file.readAsString();
    } on PathNotFoundException {
      final (certificate, privateKey) = await Isolate.run(_newCertificate);
      return ServerIdentity._(
        file,
        pcId: randomText(16),
        certificate: certificate,
        privateKey: privateKey,
        phones: {},
      ).._write({});
    }
    try {
      return _parse(file, text);
    } catch (_) {
      throw FormatException('damaged file: ${file.path}');
    }
  }

  Iterable<PairedPhone> get phones => _phones.values;

  String addPhone(String id, String name) {
    final token = randomText(32);
    final phones = {
      ..._phones,
      id: (id: id, name: name, tokenHash: _hashOf(token)),
    };
    _write(phones);
    _phones = phones;
    return token;
  }

  PairedPhone? phoneOf(String token) {
    final hash = _hashOf(token);
    return phones.where((phone) => phone.tokenHash == hash).firstOrNull;
  }

  static ServerIdentity _parse(File file, String text) =>
      switch (jsonDecode(text)) {
        {
          'pcId': final String pcId,
          'certificate': final String certificate,
          'privateKey': final String privateKey,
          'phones': final List<dynamic> phones,
        } =>
          ServerIdentity._(
            file,
            pcId: pcId,
            certificate: certificate,
            privateKey: privateKey,
            phones: {
              for (final {
                    'id': String id,
                    'name': String name,
                    'tokenSha256': String hash,
                  }
                  in phones)
                id: (id: id, name: name, tokenHash: Digest(base64Decode(hash))),
            },
          ),
        _ => throw const FormatException(),
      };

  void _write(Map<String, PairedPhone> phones) {
    final tmp = File('${_file.path}.tmp')..createSync(recursive: true);
    if (!Platform.isWindows &&
        Process.runSync('chmod', ['600', tmp.path]).exitCode != 0) {
      throw FileSystemException('could not change the permissions', tmp.path);
    }
    tmp
      ..writeAsStringSync(
        jsonEncode({
          'pcId': pcId,
          'certificate': _certificate,
          'privateKey': _privateKey,
          'phones': [
            for (final phone in phones.values)
              {
                'id': phone.id,
                'name': phone.name,
                'tokenSha256': base64Encode(phone.tokenHash.bytes),
              },
          ],
        }),
        flush: true,
      )
      ..renameSync(_file.path);
  }
}

String randomText(int bytes) {
  final random = Random.secure();
  return base64UrlEncode([for (var i = 0; i < bytes; i++) random.nextInt(256)])
      .replaceAll('=', '');
}

Digest _hashOf(String text) => sha256.convert(utf8.encode(text));

(String certificate, String privateKey) _newCertificate() {
  final pair = CryptoUtils.generateRSAKeyPair();
  final privateKey = pair.privateKey as RSAPrivateKey;
  final request = X509Utils.generateRsaCsrPem(
    {'CN': 'optimg'},
    privateKey,
    pair.publicKey as RSAPublicKey,
  );
  const twentyYears = 20 * 365 + 5;
  return (
    X509Utils.generateSelfSignedCertificate(privateKey, request, twentyYears),
    CryptoUtils.encodeRSAPrivateKeyToPem(privateKey),
  );
}
