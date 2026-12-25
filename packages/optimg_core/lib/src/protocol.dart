enum FileStatus { missing, stored, optimizedCopy }

final _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

bool isSha256(String text) => _sha256Pattern.hasMatch(text);

class FileInfo {
  final String sha256;
  final String name;
  final int size;

  final DateTime takenAt;

  FileInfo({
    required this.sha256,
    required this.name,
    required this.size,
    required this.takenAt,
  }) {
    if (!isSha256(sha256) || size < 0 || takenAt.isUtc) {
      throw const FormatException('invalid file info');
    }
  }

  factory FileInfo.fromJson(Map<String, dynamic> json) => switch (json) {
    {
      'sha256': final String sha256,
      'name': final String name,
      'size': final int size,
      'takenAt': final String takenAt,
    } =>
      FileInfo(
        sha256: sha256,
        name: name,
        size: size,
        takenAt: DateTime.parse(takenAt),
      ),
    _ => throw const FormatException('invalid file info'),
  };

  Map<String, dynamic> toJson() => {
    'sha256': sha256,
    'name': name,
    'size': size,
    'takenAt': takenAt.toIso8601String(),
  };
}

class PairingInfo {
  final String pcId, host, certSha256, code;
  final int port;

  PairingInfo({
    required this.pcId,
    required this.host,
    required this.port,
    required this.certSha256,
    required this.code,
  }) {
    if (pcId.isEmpty ||
        host.isEmpty ||
        code.isEmpty ||
        port < 1 ||
        port > 65535 ||
        !isSha256(certSha256)) {
      throw const FormatException('invalid pairing info');
    }
  }

  factory PairingInfo.fromJson(Map<String, dynamic> json) => switch (json) {
    {
      'pcId': final String pcId,
      'host': final String host,
      'port': final int port,
      'certSha256': final String certSha256,
      'code': final String code,
    } =>
      PairingInfo(
        pcId: pcId,
        host: host,
        port: port,
        certSha256: certSha256,
        code: code,
      ),
    _ => throw const FormatException('invalid pairing info'),
  };

  static PairingInfo fromQr(String text) {
    final uri = Uri.parse(text);
    if (uri.scheme != 'optimg' || uri.host != 'pair') {
      throw const FormatException('not a QR code from optimg');
    }
    final query = uri.queryParameters;
    return PairingInfo.fromJson({
      ...query,
      'port': int.tryParse(query['port'] ?? ''),
    });
  }

  String toQr() => Uri(
    scheme: 'optimg',
    host: 'pair',
    queryParameters: {...toJson(), 'port': '$port'},
  ).toString();

  Map<String, dynamic> toJson() => {
    'pcId': pcId,
    'host': host,
    'port': port,
    'certSha256': certSha256,
    'code': code,
  };
}

class PairedPc {
  final String pcId, pcName, certSha256, token;

  PairedPc({
    required this.pcId,
    required this.pcName,
    required this.certSha256,
    required this.token,
  });

  factory PairedPc.fromJson(Map<String, dynamic> json) => switch (json) {
    {
      'pcId': final String pcId,
      'pcName': final String pcName,
      'certSha256': final String certSha256,
      'token': final String token,
    } =>
      PairedPc(
        pcId: pcId,
        pcName: pcName,
        certSha256: certSha256,
        token: token,
      ),
    _ => throw const FormatException('invalid PC info'),
  };

  Map<String, dynamic> toJson() => {
    'pcId': pcId,
    'pcName': pcName,
    'certSha256': certSha256,
    'token': token,
  };
}
