import '../../core/net/s3_client.dart';

/// 云端图库连的那个桶。用户自己在 Cloudflare R2(或别家 S3 兼容存储)建桶、
/// 建 API 令牌后填进来;整份存在系统钥匙串里(见 cloud_gallery_state.dart),
/// 开源仓库和安装包里都没有任何密钥。
class CloudGalleryConfig {
  const CloudGalleryConfig({
    this.endpoint = '',
    this.bucket = '',
    this.accessKeyId = '',
    this.secretAccessKey = '',
    this.region = 'auto',
    this.prefix = kDefaultCloudPrefix,
    this.virtualHosted = false,
  });

  /// 用户填的服务地址。可以是 R2 的账户 ID、`<账户 ID>.r2.cloudflarestorage.com`,
  /// 也可以是带桶名的整段 S3 API 地址(R2 桶设置页给的就是这种)。
  final String endpoint;
  final String bucket;
  final String accessKeyId;
  final String secretAccessKey;
  final String region;

  /// 桶里的目录前缀;同一个桶可以给几套数据分开用。
  final String prefix;
  final bool virtualHosted;

  bool get complete =>
      endpointUri != null &&
      effectiveBucket.isNotEmpty &&
      accessKeyId.trim().isNotEmpty &&
      secretAccessKey.trim().isNotEmpty;

  /// 规整后的服务地址;认不出返回 null。
  Uri? get endpointUri => parseCloudEndpoint(endpoint)?.endpoint;

  /// 桶名:没单独填时取地址里带的那段。
  String get effectiveBucket {
    final b = bucket.trim();
    if (b.isNotEmpty) return b;
    return parseCloudEndpoint(endpoint)?.bucket ?? '';
  }

  /// 规整后的前缀:去掉首尾斜杠,空的给默认值。
  String get cleanPrefix {
    final p = prefix.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    return p.isEmpty ? kDefaultCloudPrefix : p;
  }

  String get cleanRegion => region.trim().isEmpty ? 'auto' : region.trim();

  /// 一个桶 + 前缀的身份。换了就是另一套数据,本机账本必须作废。
  String get fingerprint =>
      '${endpointUri ?? ''}|$effectiveBucket|$cleanPrefix';

  /// 给人看的位置:`桶/前缀`。
  String get displayName => '$effectiveBucket/$cleanPrefix';

  /// 是不是 Cloudflare R2(界面上的提示语按它换)。
  bool get isR2 =>
      endpointUri?.host.endsWith('.r2.cloudflarestorage.com') ?? false;

  S3Config? toS3() {
    final ep = endpointUri;
    if (ep == null || !complete) return null;
    return S3Config(
      endpoint: ep,
      bucket: effectiveBucket,
      accessKeyId: accessKeyId.trim(),
      secretAccessKey: secretAccessKey.trim(),
      region: cleanRegion,
      virtualHosted: virtualHosted,
    );
  }

  CloudGalleryConfig copyWith({
    String? endpoint,
    String? bucket,
    String? accessKeyId,
    String? secretAccessKey,
    String? region,
    String? prefix,
    bool? virtualHosted,
  }) => CloudGalleryConfig(
    endpoint: endpoint ?? this.endpoint,
    bucket: bucket ?? this.bucket,
    accessKeyId: accessKeyId ?? this.accessKeyId,
    secretAccessKey: secretAccessKey ?? this.secretAccessKey,
    region: region ?? this.region,
    prefix: prefix ?? this.prefix,
    virtualHosted: virtualHosted ?? this.virtualHosted,
  );

  Map<String, Object> toJson() => {
    'v': 1,
    'endpoint': endpoint.trim(),
    'bucket': bucket.trim(),
    'accessKeyId': accessKeyId.trim(),
    'secretAccessKey': secretAccessKey.trim(),
    'region': cleanRegion,
    'prefix': cleanPrefix,
    if (virtualHosted) 'virtualHosted': true,
  };

  static CloudGalleryConfig fromJson(Object? raw) {
    if (raw is! Map) return const CloudGalleryConfig();
    String s(String k, [String fallback = '']) =>
        raw[k] is String ? (raw[k] as String).trim() : fallback;
    return CloudGalleryConfig(
      endpoint: s('endpoint'),
      bucket: s('bucket'),
      accessKeyId: s('accessKeyId'),
      secretAccessKey: s('secretAccessKey'),
      region: s('region', 'auto'),
      prefix: s('prefix', kDefaultCloudPrefix),
      virtualHosted: raw['virtualHosted'] == true,
    );
  }
}

const kDefaultCloudPrefix = 'plana';

final _accountIdRe = RegExp(r'^[0-9a-f]{32}$', caseSensitive: false);

/// 认用户填的服务地址:
/// - 32 位十六进制 → R2 账户 ID,补成 `https://<ID>.r2.cloudflarestorage.com`;
/// - 没写协议的补 https;
/// - 地址里带路径的,第一段当桶名(R2 桶设置页「S3 API」那一行就是这样)。
///
/// 默认端口去掉:签名里的 Host 必须和请求实际带的一字不差。
({Uri endpoint, String? bucket})? parseCloudEndpoint(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return null;
  if (_accountIdRe.hasMatch(text)) {
    text = 'https://${text.toLowerCase()}.r2.cloudflarestorage.com';
  } else if (!text.contains('://')) {
    text = 'https://$text';
  }
  final Uri uri;
  try {
    uri = Uri.parse(text);
  } catch (_) {
    return null;
  }
  if (uri.host.isEmpty || !(uri.scheme == 'https' || uri.scheme == 'http')) {
    return null;
  }
  final defaultPort = uri.scheme == 'https' ? 443 : 80;
  final keepPort = uri.hasPort && uri.port != defaultPort;
  final endpoint = Uri(
    scheme: uri.scheme,
    host: uri.host.toLowerCase(),
    port: keepPort ? uri.port : null,
  );
  final segments = [
    for (final s in uri.pathSegments)
      if (s.isNotEmpty) s,
  ];
  return (endpoint: endpoint, bucket: segments.isEmpty ? null : segments.first);
}

/// 云端图库的本机开关(不机密,存普通设置)。
class CloudGallerySettings {
  const CloudGallerySettings({this.auto = true, this.cloudOnly = true});

  /// 出新图、回到应用时自动同步。
  final bool auto;

  /// 只留云端:原图传上去、核对无误后从本机移走,本机只留缩略图、参数和
  /// 最近看过的原图缓存。关掉 = 本机也留一份。
  final bool cloudOnly;

  CloudGallerySettings copyWith({bool? auto, bool? cloudOnly}) =>
      CloudGallerySettings(
        auto: auto ?? this.auto,
        cloudOnly: cloudOnly ?? this.cloudOnly,
      );

  factory CloudGallerySettings.fromJson(Map<String, dynamic> j) =>
      CloudGallerySettings(
        auto: j['auto'] != false,
        cloudOnly: j['cloudOnly'] != false,
      );

  Map<String, dynamic> toJson() => {'auto': auto, 'cloudOnly': cloudOnly};
}
