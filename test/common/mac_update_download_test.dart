import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fl_clash/common/common.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the fake release host does with one request: [range] is the
/// `Range` header, empty when there is none.
typedef _Answer = Future<void> Function(HttpRequest request, String range);

void main() {
  final asset = List<int>.generate(64 * 1024, (i) => (i * 31) % 251);
  late Directory dir;
  late HttpServer server;
  late Request request;
  late List<String> ranges;
  late _Answer answer;
  String? certificate;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('mac-update-download-');
    final config = File('${dir.path}/san.cnf')
      ..writeAsStringSync('''
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=localhost
[ext]
subjectAltName=DNS:localhost,IP:127.0.0.1
basicConstraints=critical,CA:TRUE
keyUsage=critical,digitalSignature,keyCertSign
extendedKeyUsage=serverAuth
''');
    try {
      final made = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-days',
        '2',
        '-keyout',
        '${dir.path}/key.pem',
        '-out',
        '${dir.path}/cert.pem',
        '-config',
        config.path,
      ]);
      if (made.exitCode == 0) certificate = '${dir.path}/cert.pem';
    } on ProcessException {
      certificate = null;
    }
  });

  tearDownAll(() => dir.deleteSync(recursive: true));

  setUp(() async {
    if (certificate == null) {
      markTestSkipped('openssl is needed for the local HTTPS host');
      return;
    }
    server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChain(certificate!)
        ..usePrivateKey('${dir.path}/key.pem'),
    );
    ranges = [];
    server.listen((http) {
      final range = http.headers.value(HttpHeaders.rangeHeader) ?? '';
      ranges.add(range);
      unawaited(answer(http, range).catchError((_) {}));
    });
    request = Request()
      ..downloadBackoff = ((_) => const Duration(milliseconds: 10));
    request.releaseDio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () => HttpClient(
        context: SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificates(certificate!),
      ),
    );
  });

  tearDown(() async {
    if (certificate != null) await server.close(force: true);
  });

  MacUpdateAsset assetOf(List<int> bytes) => MacUpdateAsset(
    arch: 'arm64',
    name: 'Flash-1.0.0-macos-arm64.zip',
    url: Uri.parse('https://localhost:${server.port}/Flash.zip?token=t'),
    size: bytes.length,
    sha256: sha256.convert(bytes).toString(),
  );

  Future<void> full(HttpRequest http, List<int> body) async {
    http.response.contentLength = body.length;
    http.response.add(body);
    await http.response.close();
  }

  Future<void> partial(HttpRequest http, int from) async {
    http.response
      ..statusCode = HttpStatus.partialContent
      ..contentLength = asset.length - from
      ..headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $from-${asset.length - 1}/${asset.length}',
      )
      ..add(asset.sublist(from));
    await http.response.close();
  }

  /// Sends the headers for the whole asset and [count] bytes, then drops
  /// the connection.
  Future<void> cut(HttpRequest http, int count) async {
    final socket = await http.response.detachSocket(writeHeaders: false);
    socket.add([
      ...'HTTP/1.1 200 OK\r\nContent-Length: ${asset.length}\r\n\r\n'.codeUnits,
      ...asset.sublist(0, count),
    ]);
    await socket.flush();
    socket.destroy();
  }

  Future<String> download({
    int retries = 3,
    Duration idleTimeout = const Duration(seconds: 30),
    CancelToken? cancelToken,
    List<int>? bytes,
    List<int>? progress,
  }) => request.downloadMacUpdate(
    asset: assetOf(bytes ?? asset),
    directory: dir.path,
    retries: retries,
    idleTimeout: idleTimeout,
    cancelToken: cancelToken,
    onReceiveProgress: (received, _) => progress?.add(received),
  );

  test('a dropped connection resumes from the bytes it has', () async {
    var attempt = 0;
    answer = (http, range) async {
      if (attempt++ == 0) return cut(http, 20000);
      return partial(http, int.parse(range.split('=')[1].split('-')[0]));
    };
    final progress = <int>[];
    final path = await download(progress: progress);
    expect(ranges, hasLength(2));
    final offset = int.parse(
      RegExp(r'^bytes=([1-9][0-9]*)-$').firstMatch(ranges[1])![1]!,
    );
    expect(offset, lessThanOrEqualTo(20000));
    expect(File(path).readAsBytesSync(), asset);
    expect(File('$path.part').existsSync(), isFalse);
    expect(progress.last, asset.length);
    expect(progress.skipWhile((p) => p < offset).first, offset);
  });

  test('a stalled body times out and the retry resumes', () async {
    var attempt = 0;
    final stalled = Completer<void>();
    answer = (http, range) async {
      if (attempt++ == 0) {
        http.response.contentLength = asset.length;
        http.response.add(asset.sublist(0, 1000));
        await http.response.flush();
        await stalled.future;
        return;
      }
      return range.isEmpty
          ? full(http, asset)
          : partial(http, int.parse(range.split('=')[1].split('-')[0]));
    };
    final path = await download(idleTimeout: const Duration(milliseconds: 300));
    stalled.complete();
    expect(ranges, hasLength(2));
    expect(File(path).readAsBytesSync(), asset);
  });

  test('a host that ignores Range starts the file over', () async {
    var attempt = 0;
    answer = (http, range) async {
      if (attempt++ == 0) return cut(http, 5000);
      return full(http, asset);
    };
    final path = await download();
    expect(ranges.first, '');
    expect(ranges[1], startsWith('bytes='));
    expect(File(path).readAsBytesSync(), asset);
  });

  test('server errors are retried, then the last one is thrown', () async {
    answer = (http, _) async {
      http.response.statusCode = HttpStatus.serviceUnavailable;
      await http.response.close();
    };
    await expectLater(
      download(retries: 2),
      throwsA(
        isA<DioException>().having(
          (e) => e.response?.statusCode,
          'status',
          HttpStatus.serviceUnavailable,
        ),
      ),
    );
    expect(ranges, hasLength(3));
    expect(
      dir.listSync().whereType<File>().where((f) => f.path.endsWith('.part')),
      isEmpty,
    );
  });

  test('a wrong digest is not retried and leaves no file', () async {
    final tampered = [...asset]..[100] ^= 1;
    answer = (http, _) => full(http, tampered);
    await expectLater(
      download(bytes: asset),
      throwsA(isA<ReleaseNotVerifiedException>()),
    );
    expect(ranges, hasLength(1));
    expect(
      dir.listSync().whereType<File>().where((f) => f.path.contains('Flash-')),
      isEmpty,
    );
  });

  test('a not-found asset is not retried', () async {
    answer = (http, _) async {
      http.response.statusCode = HttpStatus.notFound;
      await http.response.close();
    };
    await expectLater(download(), throwsA(isA<DioException>()));
    expect(ranges, hasLength(1));
  });

  test('cancelling during the backoff stops at once', () async {
    request.downloadBackoff = (_) => const Duration(seconds: 30);
    final token = CancelToken();
    answer = (http, _) async {
      http.response.statusCode = HttpStatus.badGateway;
      await http.response.close();
      Timer(const Duration(milliseconds: 50), token.cancel);
    };
    final watch = Stopwatch()..start();
    await expectLater(
      download(cancelToken: token),
      throwsA(
        isA<DioException>().having(
          (e) => e.type,
          'type',
          DioExceptionType.cancel,
        ),
      ),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(ranges, hasLength(1));
  });

  int rangeStart(String range) => int.parse(range.split('=')[1].split('-')[0]);

  test('a partial answer from the wrong offset starts over', () async {
    var attempt = 0;
    answer = (http, range) async {
      if (attempt == 0) {
        attempt++;
        return cut(http, 20000);
      }
      if (attempt++ == 1) return partial(http, rangeStart(range) - 100);
      return range.isEmpty
          ? full(http, asset)
          : partial(http, rangeStart(range));
    };
    final path = await download();
    expect(ranges, hasLength(3));
    expect(ranges[2], '', reason: 'the bad .part was dropped');
    expect(File(path).readAsBytesSync(), asset);
  });

  test('a range the host cannot satisfy starts over', () async {
    var attempt = 0;
    answer = (http, range) async {
      if (attempt++ == 0) return cut(http, 20000);
      if (range.isNotEmpty) {
        http.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await http.response.close();
        return;
      }
      return full(http, asset);
    };
    final path = await download();
    expect(ranges, hasLength(3));
    expect(ranges[1], startsWith('bytes='));
    expect(ranges[2], '');
    expect(File(path).readAsBytesSync(), asset);
  });

  test('a body longer than the signed size is refused at once', () async {
    answer = (http, _) => full(http, [...asset, 1, 2, 3]);
    await expectLater(download(), throwsA(isA<ReleaseNotVerifiedException>()));
    expect(ranges, hasLength(1));
  });

  test('a resumed file that fails its digest is fetched once whole', () async {
    final tampered = [...asset]..[30000] ^= 1;
    var attempt = 0;
    answer = (http, range) async {
      if (attempt++ == 0) return cut(http, 20000);
      if (range.isNotEmpty) {
        final from = rangeStart(range);
        http.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = asset.length - from
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $from-${asset.length - 1}/${asset.length}',
          )
          ..add(tampered.sublist(from));
        await http.response.close();
        return;
      }
      return full(http, asset);
    };
    final retries = <int>[];
    final path = await request.downloadMacUpdate(
      asset: assetOf(asset),
      directory: dir.path,
      onRetry: retries.add,
    );
    expect(ranges, hasLength(3));
    expect(ranges.last, '');
    expect(retries, [1, 0]);
    expect(File(path).readAsBytesSync(), asset);
  });

  test(
    'a whole file that fails its digest twice is not fetched again',
    () async {
      final tampered = [...asset]..[30000] ^= 1;
      var attempt = 0;
      answer = (http, range) async {
        if (attempt++ == 0) return cut(http, 20000);
        if (range.isEmpty) return full(http, tampered);
        final from = rangeStart(range);
        http.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = asset.length - from
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $from-${asset.length - 1}/${asset.length}',
          )
          ..add(tampered.sublist(from));
        await http.response.close();
      };
      await expectLater(
        download(),
        throwsA(isA<ReleaseNotVerifiedException>()),
      );
      expect(ranges, hasLength(3));
    },
  );
}
