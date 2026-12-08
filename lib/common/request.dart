import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/io.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/release_history.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' show join;

class Request {
  late final Dio dio;
  late final Dio _clashDio;

  /// Refuses an untrusted certificate even with the certificate check turned
  /// off, because what it fetches is installed, on Windows as administrator.
  @visibleForTesting
  late final Dio releaseDio;
  String? userAgent;

  ProviderReader? _read;

  void attach(ProviderReader read) {
    _read = read;
  }

  final MacUpdateManifest Function(
    List<int>, {
    required Iterable<String> publicKeys,
  })
  openMacManifest;
  final _verifiedMacIdentities = <String, String>{};
  final _macManifestCache =
      <Uri, ({String? etag, MacUpdateManifest manifest})>{};

  /// Where fetched manifests are kept by tag, so a relaunch revalidates them
  /// by ETag instead of downloading each again; none until the app sets it.
  Future<String> Function()? manifestCacheDir;

  /// The time between retries of an asset download, after attempt n.
  Duration Function(int attempt) downloadBackoff = _downloadBackoff;

  static Duration _downloadBackoff(int attempt) =>
      Duration(seconds: 2 << (attempt - 1));

  Request({this.openMacManifest = openMacUpdateManifest}) {
    dio = Dio(BaseOptions(headers: {'User-Agent': browserUa}));
    _clashDio = Dio();
    _clashDio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.findProxy = (Uri uri) {
          client.userAgent = globalState.ua;
          return _findProxy(uri);
        };
        return client;
      },
    );
    releaseDio = Dio(
      BaseOptions(
        headers: {'User-Agent': browserUa},
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 10),
      ),
    );
    releaseDio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        return HttpClient()
          ..badCertificateCallback = ((_, _, _) => false)
          ..findProxy = _findProxy;
      },
    );
  }

  String _findProxy(Uri uri) {
    final read = _read;
    if (read == null) {
      return 'DIRECT';
    }
    return FlClashHttpOverrides.findProxyForReader(read, uri);
  }

  Future<Response<T>> _download<T>(
    String url,
    ResponseType responseType, {
    Map<String, String> headers = const {},
    ValidateStatus? validateStatus,
  }) {
    final target = downloadTarget(url);
    final cancelToken = CancelToken();
    return _clashDio
        .getUri<T>(
          target.uri,
          options: Options(
            responseType: responseType,
            headers: {...target.headers, ...headers},
            validateStatus: validateStatus,
          ),
          cancelToken: cancelToken,
        )
        .timeout(
          downloadTimeoutDuration,
          onTimeout: () {
            cancelToken.cancel();
            throw DioException.receiveTimeout(
              timeout: downloadTimeoutDuration,
              requestOptions: RequestOptions(path: url),
            );
          },
        );
  }

  Future<Response<Uint8List>> getFileResponseForUrl(String url) async {
    try {
      return await _download<Uint8List>(url, ResponseType.bytes);
    } catch (e) {
      commonPrint.log(
        'getFileResponseForUrl error ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
      rethrow;
    }
  }

  /// A GET whose [headers] may carry `If-None-Match`/`If-Modified-Since`, so
  /// a 304 is an answer here rather than an error.
  Future<Response<Uint8List>> getConditionalFileResponseForUrl(
    String url, {
    Map<String, String> headers = const {},
  }) async {
    try {
      return await _download<Uint8List>(
        url,
        ResponseType.bytes,
        headers: headers,
        validateStatus: (status) =>
            status != null &&
            (status >= 200 && status < 300 || status == HttpStatus.notModified),
      );
    } catch (e) {
      commonPrint.log(
        'getConditionalFileResponseForUrl error ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
      rethrow;
    }
  }

  /// The body as text, by [decodeResponseText] like every resource update.
  Future<Response<String>> getTextResponseForUrl(String url) async {
    try {
      final response = await _download<Uint8List>(url, ResponseType.bytes);
      return Response<String>(
        data: decodeResponseText(
          response.data ?? const <int>[],
          response.headers.value(Headers.contentTypeHeader),
        ),
        headers: response.headers,
        requestOptions: response.requestOptions,
        statusCode: response.statusCode,
        statusMessage: response.statusMessage,
        isRedirect: response.isRedirect,
        redirects: response.redirects,
        extra: response.extra,
      );
    } catch (e) {
      commonPrint.log(
        'getTextResponseForUrl error ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
      rethrow;
    }
  }

  Future<UpdateCheck> checkForUpdate({
    required String version,
    required String? assetSuffix,
  }) async {
    try {
      final release = await latestRelease();
      if (release == null) return const UpdateNoRelease();
      final tag = release['tag_name'] as String;
      if (assetSuffix != null &&
          !await _hasReleaseAsset(
            release,
            tag,
            releaseAssetName(tag, assetSuffix),
          )) {
        return const UpdateNoRelease();
      }
      return compareVersions(tag.replaceAll('v', ''), version) > 0
          ? UpdateAvailable(release)
          : const UpdateUpToDate();
    } catch (error) {
      commonPrint.log(
        'checkForUpdate failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      return UpdateCheckFailed(error);
    }
  }

  Future<UpdateCheck> checkForMacUpdate({
    required int? installedBuild,
    required String? arch,
    String? installedVersion,
    bool allowBeta = false,
    String url = macUpdateManifestUrl,
    Iterable<String> publicKeys = macUpdatePublicKeys,
    int pageLimit = 5,
    String? systemVersion,
    CancelToken? cancelToken,
  }) async {
    final token = CancelToken();
    final deadline = Timer(
      const Duration(seconds: 60),
      () => token.cancel('discovery deadline'),
    );
    unawaited(cancelToken?.whenCancel.then((_) => token.cancel('cancelled')));
    try {
      if (!macUpdateKeysPinned(publicKeys)) {
        throw const MacUpdateManifestException(
          MacUpdateRejection.notConfigured,
        );
      }
      if (installedBuild == null ||
          arch == null ||
          pageLimit < 1 ||
          pageLimit > 5) {
        throw StateError('No build number or architecture to update from');
      }
      return await _discoverMacUpdates(
        installedBuild: installedBuild,
        installedVersion: installedVersion,
        arch: arch,
        allowBeta: allowBeta,
        url: url,
        publicKeys: publicKeys,
        pageLimit: pageLimit,
        token: token,
        systemVersion: systemVersion ?? Platform.operatingSystemVersion,
      );
    } catch (error) {
      return UpdateCheckFailed(error);
    } finally {
      deadline.cancel();
      token.cancel();
    }
  }

  Future<UpdateCheck> _discoverMacUpdates({
    required int installedBuild,
    required String? installedVersion,
    required String arch,
    required bool allowBeta,
    required String url,
    required Iterable<String> publicKeys,
    required int pageLimit,
    required CancelToken token,
    required String systemVersion,
  }) async {
    final span = UpdateLogSpan(
      'discover',
      fields: {
        'beta': allowBeta,
        'installed': '$installedVersion+$installedBuild',
      },
    );
    final candidates = <MacUpdateManifest>[];
    Object? failure;
    var applicable = false;
    var identityConflict = false;
    var downloaded = 0;
    var revalidated = 0;
    var skipped = 0;
    void consider(MacUpdateManifest manifest) {
      final digest = sha256.convert(manifest.envelope).toString();
      for (final key in ['tag:${manifest.tag}', 'build:${manifest.build}']) {
        final prior = _verifiedMacIdentities[key];
        if (prior != null && prior != digest) {
          identityConflict = true;
          throw const MacReleaseConflictException();
        }
      }
      for (final key in ['tag:${manifest.tag}', 'build:${manifest.build}']) {
        _verifiedMacIdentities[key] = digest;
      }
      if (manifest.assetFor(arch) == null ||
          !macSystemSupports(manifest.minimumSystemVersion, systemVersion)) {
        return;
      }
      applicable = true;
      if (manifest.channel == null) {
        if (manifest.build > installedBuild) {
          throw const FormatException(
            'Legacy manifest is not an installable candidate',
          );
        }
        return;
      }
      if (installedVersion == null) {
        throw const FormatException('Missing sealed installed version');
      }
      if (macUpdateEligible(
        manifest,
        installedBuild: installedBuild,
        installedVersion: installedVersion,
        allowBeta: allowBeta,
      )) {
        candidates.add(manifest);
      }
    }

    Future<MacUpdateManifest> fetch(
      Uri uri,
      String cacheKey,
      void Function(MacUpdateManifest) accept,
    ) async {
      final watch = Stopwatch()..start();
      final cached =
          _macManifestCache[uri] ??
          await _readCachedManifest(cacheKey, publicKeys);
      final response = await _getHttps<ResponseBody>(
        uri,
        ResponseType.stream,
        cancelToken: token,
        etag: cached?.etag,
      );
      if (response.statusCode == HttpStatus.notModified) {
        await response.data?.stream.drain<void>();
        if (cached == null) throw const FormatException('Uncached manifest');
        revalidated++;
        unawaited(
          updateLog.write(
            'manifest',
            elapsed: watch.elapsed,
            fields: {'key': cacheKey, 'status': 304},
          ),
        );
        final manifest = openMacManifest(
          cached.manifest.envelope,
          publicKeys: publicKeys,
        );
        accept(manifest);
        _macManifestCache[uri] = (etag: cached.etag, manifest: manifest);
        return manifest;
      }
      final bytes = await _boundedBody(
        response.data!,
        macUpdateManifestMaxBytes,
      );
      final manifest = openMacManifest(bytes, publicKeys: publicKeys);
      accept(manifest);
      final etag = response.headers.value('etag');
      _macManifestCache[uri] = (etag: etag, manifest: manifest);
      if (etag != null) unawaited(_writeCachedManifest(cacheKey, etag, bytes));
      downloaded++;
      unawaited(
        updateLog.write(
          'manifest',
          elapsed: watch.elapsed,
          fields: {'key': cacheKey, 'status': 200, 'bytes': bytes.length},
        ),
      );
      return manifest;
    }

    final installed = installedVersion == null
        ? null
        : ReleaseSemVer.tryParse(installedVersion);
    // An older tag can never be offered; an equal one still can, with a
    // newer build.
    bool olderThanInstalled(String tag) {
      final version = ReleaseSemVer.tryParse(
        tag.startsWith('v') ? tag.substring(1) : tag,
      );
      return installed != null &&
          version != null &&
          version.compareTo(installed) < 0;
    }

    try {
      final stable = await fetch(Uri.parse(url), 'latest', (manifest) {
        if (manifest.channel == ReleaseChannel.beta) {
          throw const FormatException('Beta at the stable endpoint');
        }
      });
      consider(stable);
    } catch (error) {
      failure = error;
    }
    if (allowBeta) {
      try {
        var complete = false;
        final seen = <String>{};
        final wanted = <String>{};
        for (var page = 1; page <= pageLimit; page++) {
          final uri = Uri.https(
            'api.github.com',
            '/repos/$macReleaseRepository/releases',
            {'per_page': '100', 'page': '$page'},
          );
          final bytes = await _boundedReleaseBytes(uri, 2 * 1024 * 1024, token);
          final rows = jsonDecode(utf8.decode(bytes));
          if (rows is! List || rows.length > 100) {
            throw const FormatException('Release page');
          }
          final locators = <(String, bool)>[];
          for (final row in rows) {
            if (row is! Map<String, dynamic>) {
              throw const FormatException('Release entry');
            }
            if (row['draft'] == true) continue;
            final tag = row['tag_name'];
            final prerelease = row['prerelease'];
            if (row['draft'] != false ||
                tag is! String ||
                !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$').hasMatch(tag) ||
                prerelease is! bool) {
              failure = const FormatException('Release locator');
              continue;
            }
            if (!seen.add(tag)) continue;
            if (olderThanInstalled(tag)) {
              skipped++;
              continue;
            }
            wanted.add(tag);
            locators.add((tag, prerelease));
          }
          await _inParallel(locators, _manifestFetchWidth, (locator) async {
            final (tag, prerelease) = locator;
            try {
              final manifest = await fetch(
                macReleaseAssetUri(tag, 'manifest.json'),
                'tag-$tag',
                (manifest) {
                  if (manifest.channel != null &&
                      (manifest.releaseTag != tag ||
                          (manifest.channel == ReleaseChannel.beta) !=
                              prerelease)) {
                    throw const FormatException(
                      'Signed release identity disagrees with locator',
                    );
                  }
                },
              );
              if (manifest.channel == null) return;
              consider(manifest);
            } catch (error) {
              failure = error;
            }
          });
          if (rows.length < 100) {
            complete = true;
            break;
          }
        }
        if (!complete) {
          failure = const FormatException('Release discovery budget exhausted');
        } else {
          unawaited(_pruneCachedManifests(wanted));
        }
      } catch (error) {
        failure = error;
      }
    }
    final counts = {
      'downloaded': downloaded,
      'revalidated': revalidated,
      'skipped': skipped,
      'candidates': candidates.length,
    };
    final error = failure;
    if (identityConflict) {
      span.fail(const MacReleaseConflictException(), counts);
      return const UpdateCheckFailed(MacReleaseConflictException());
    }
    candidates.sort((a, b) => b.build.compareTo(a.build));
    if (candidates.isNotEmpty) {
      final manifest = candidates.first;
      span.end({
        ...counts,
        'found': manifest.fullVersion,
        if (error != null) 'partial': compactError(error),
      });
      return UpdateAvailable(
        {'tag_name': manifest.tag, 'body': manifest.notes},
        manifest: manifest,
        discoveryIncomplete: error != null,
      );
    }
    if (error != null) {
      span.fail(error, counts);
      return UpdateCheckFailed(error);
    }
    span.end({...counts, 'found': applicable ? 'none' : 'no-release'});
    return applicable ? const UpdateUpToDate() : const UpdateNoRelease();
  }

  static const _manifestFetchWidth = 5;

  static Future<void> _inParallel<T>(
    List<T> items,
    int width,
    Future<void> Function(T) work,
  ) async {
    var next = 0;
    Future<void> worker() async {
      while (next < items.length) {
        await work(items[next++]);
      }
    }

    await Future.wait([
      for (var i = 0; i < width && i < items.length; i++) worker(),
    ]);
  }

  Future<File?> _cachedManifestFile(String key) async {
    final dir = manifestCacheDir;
    if (dir == null) return null;
    return File(join(await dir(), '$key.json'));
  }

  /// A stored manifest is opened, and so its signature checked, again.
  Future<({String? etag, MacUpdateManifest manifest})?> _readCachedManifest(
    String key,
    Iterable<String> publicKeys,
  ) async {
    try {
      final file = await _cachedManifestFile(key);
      if (file == null || !await file.exists()) return null;
      if (await file.length() > 2 * macUpdateManifestMaxBytes) return null;
      final entry = jsonDecode(await file.readAsString());
      if (entry case {
        'etag': final String etag,
        'envelope': final String envelope,
      }) {
        return (
          etag: etag,
          manifest: openMacManifest(
            base64.decode(envelope),
            publicKeys: publicKeys,
          ),
        );
      }
    } catch (error) {
      unawaited(
        updateLog.write(
          'manifest.cache',
          fields: {
            'key': key,
            'dropped': switch (error) {
              FileSystemException(:final osError?) =>
                'errno ${osError.errorCode}',
              _ => error.runtimeType,
            },
          },
        ),
      );
    }
    return null;
  }

  Future<void> _writeCachedManifest(
    String key,
    String etag,
    List<int> envelope,
  ) async {
    try {
      final file = await _cachedManifestFile(key);
      if (file == null) return;
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.$pid.${_cacheWrites++}.tmp');
      await temp.writeAsString(
        jsonEncode({'etag': etag, 'envelope': base64.encode(envelope)}),
        flush: true,
      );
      await temp.rename(file.path);
    } on FileSystemException {
      // Only a later launch is slower without it.
    }
  }

  var _cacheWrites = 0;

  /// Whether [manifest]'s own release still serves it byte for byte: a
  /// listing paged by an unstable order can miss a release that is there.
  Future<bool> macReleaseStillPublished(
    MacUpdateManifest manifest, {
    CancelToken? cancelToken,
  }) async {
    try {
      final bytes = await _boundedReleaseBytes(
        macReleaseAssetUri(manifest.tag, 'manifest.json'),
        macUpdateManifestMaxBytes,
        cancelToken ?? CancelToken(),
      );
      final published = _sameBytes(bytes, manifest.envelope);
      unawaited(
        updateLog.write(
          'manifest.recheck',
          fields: {'tag': manifest.tag, 'published': published},
        ),
      );
      return published;
    } catch (error) {
      if (error is DioException && CancelToken.isCancel(error)) rethrow;
      unawaited(
        updateLog.write(
          'manifest.recheck',
          fields: {'tag': manifest.tag, 'error': compactError(error)},
        ),
      );
      return false;
    }
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Keeps only the manifests of [wanted]: a tag withdrawn or now older than
  /// the installed version is not fetched again.
  Future<void> _pruneCachedManifests(Set<String> wanted) async {
    try {
      final dir = manifestCacheDir;
      if (dir == null) return;
      final directory = Directory(await dir());
      if (!await directory.exists()) return;
      await for (final entry in directory.list()) {
        final name = entry.uri.pathSegments.last;
        if (name.endsWith('.tmp')) {
          // A fresh one may be a write still under way.
          final age = DateTime.now().difference((await entry.stat()).modified);
          if (age > const Duration(minutes: 5)) await entry.delete();
          continue;
        }
        if (!name.startsWith('tag-') || !name.endsWith('.json')) continue;
        final tag = name.substring(4, name.length - 5);
        if (!wanted.contains(tag)) await entry.delete();
      }
    } on FileSystemException {
      // Left for the next complete discovery.
    }
  }

  Future<Uint8List> _boundedReleaseBytes(
    Uri uri,
    int limit,
    CancelToken token,
  ) async {
    final response = await _getHttps<ResponseBody>(
      uri,
      ResponseType.stream,
      cancelToken: token,
    );
    return _boundedBody(response.data!, limit);
  }

  Future<Uint8List> _boundedBody(ResponseBody body, int limit) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in body.stream.timeout(
      const Duration(seconds: 10),
    )) {
      if (bytes.length + chunk.length > limit) {
        throw const FormatException('Release response too large');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  /// Downloads [asset] into [directory] and keeps it only when its size and
  /// SHA-256 are the ones the signed manifest names.
  ///
  /// A stall of [idleTimeout] or a dropped connection is retried up to
  /// [retries] times, resuming by `Range` from the bytes already written.
  /// Should a resumed file fail its digest, it is fetched once more whole.
  Future<String> downloadMacUpdate({
    required MacUpdateAsset asset,
    required String directory,
    ProgressCallback? onReceiveProgress,
    CancelToken? cancelToken,
    int retries = 3,
    Duration idleTimeout = const Duration(seconds: 30),
    void Function(int attempt)? onRetry,
  }) async {
    final path = join(directory, asset.name);
    final partial = File('$path.part');
    final span = UpdateLogSpan(
      'download',
      fields: {'asset': asset.name, 'size': asset.size},
    );
    try {
      for (var whole = false; ; whole = true) {
        final resumed = await _downloadWithRetries(
          asset,
          partial,
          span: span,
          retries: retries,
          idleTimeout: idleTimeout,
          cancelToken: cancelToken,
          onReceiveProgress: onReceiveProgress,
          onRetry: onRetry,
        );
        final verify = UpdateLogSpan('verify');
        if (await partial.length() == asset.size &&
            await fileSha256(partial.path) == asset.sha256) {
          verify.end();
          break;
        }
        verify.fail(ReleaseNotVerifiedException(asset.name));
        if (!resumed || whole) throw ReleaseNotVerifiedException(asset.name);
        await partial.delete();
        onRetry?.call(0);
      }
      await partial.rename(path);
      span.end({'bytes': asset.size});
    } catch (error) {
      span.fail(error);
      await safeDeletePath(partial.path);
      await safeDeletePath(path);
      rethrow;
    }
    return path;
  }

  /// Whether any attempt appended to bytes an earlier one had written.
  Future<bool> _downloadWithRetries(
    MacUpdateAsset asset,
    File partial, {
    required UpdateLogSpan span,
    required int retries,
    required Duration idleTimeout,
    CancelToken? cancelToken,
    ProgressCallback? onReceiveProgress,
    void Function(int attempt)? onRetry,
  }) async {
    var resumed = false;
    for (var attempt = 0; ; attempt++) {
      try {
        resumed |= await _downloadAttempt(
          asset,
          partial,
          idleTimeout: idleTimeout,
          cancelToken: cancelToken,
          onReceiveProgress: onReceiveProgress,
        );
        return resumed;
      } catch (error) {
        if (attempt >= retries ||
            cancelToken?.isCancelled == true ||
            !_retryableDownloadError(error)) {
          rethrow;
        }
        final wait = downloadBackoff(attempt + 1);
        unawaited(
          updateLog.write(
            'download.retry',
            elapsed: span.elapsed,
            fields: {
              'attempt': attempt + 1,
              'wait': wait.inMilliseconds,
              'error': compactError(error),
            },
          ),
        );
        await Future.any([
          Future<void>.delayed(wait),
          if (cancelToken != null) cancelToken.whenCancel,
        ]);
        if (cancelToken?.cancelError case final cancelled?) throw cancelled;
        onRetry?.call(attempt + 1);
      }
    }
  }

  /// Whether the bytes were appended to ones already on disk.
  Future<bool> _downloadAttempt(
    MacUpdateAsset asset,
    File partial, {
    required Duration idleTimeout,
    CancelToken? cancelToken,
    ProgressCallback? onReceiveProgress,
  }) async {
    var offset = await partial.exists() ? await partial.length() : 0;
    if (offset > asset.size) {
      await partial.delete();
      offset = 0;
    }
    if (offset == asset.size && offset > 0) return true;
    final response = await _getHttps<ResponseBody>(
      asset.url,
      ResponseType.stream,
      cancelToken: cancelToken,
      range: offset > 0 ? offset : null,
      receiveTimeout: idleTimeout,
    );
    if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
      await response.data?.stream.drain<void>().catchError((_) {});
      await partial.delete();
      throw const HttpException('Range not satisfiable');
    }
    final resumed =
        offset > 0 &&
        response.statusCode == HttpStatus.partialContent &&
        _contentRange(response.headers.value(HttpHeaders.contentRangeHeader)) ==
            (offset, asset.size);
    if (response.statusCode == HttpStatus.partialContent && !resumed) {
      await response.data?.stream.drain<void>().catchError((_) {});
      await partial.delete();
      throw const HttpException('Unexpected partial content');
    }
    if (offset > 0) {
      unawaited(
        updateLog.write(
          'download.resume',
          fields: {'offset': offset, 'accepted': resumed},
        ),
      );
    }
    var received = resumed ? offset : 0;
    final file = partial.openWrite(
      mode: resumed ? FileMode.append : FileMode.write,
    );
    try {
      onReceiveProgress?.call(received, asset.size);
      await for (final chunk in response.data!.stream.timeout(idleTimeout)) {
        if (cancelToken?.cancelError case final cancelled?) throw cancelled;
        received += chunk.length;
        if (received > asset.size) {
          throw ReleaseNotVerifiedException(asset.name);
        }
        file.add(chunk);
        onReceiveProgress?.call(received, asset.size);
      }
    } finally {
      await file.close();
    }
    if (cancelToken?.cancelError case final cancelled?) throw cancelled;
    if (received != asset.size) {
      throw const HttpException('Connection closed before the full asset');
    }
    return resumed;
  }

  /// The start and the total of a `bytes start-end/total` range.
  static (int, int)? _contentRange(String? contentRange) {
    final match = RegExp(
      r'^bytes (\d+)-\d+/(\d+)$',
    ).firstMatch(contentRange?.trim() ?? '');
    if (match == null) return null;
    final start = int.tryParse(match[1]!);
    final total = int.tryParse(match[2]!);
    return start == null || total == null ? null : (start, total);
  }

  static bool _retryableDownloadError(Object error) => switch (error) {
    DioException(type: DioExceptionType.cancel) => false,
    DioException(type: DioExceptionType.badResponse, :final response) =>
      switch (response?.statusCode) {
        final status? => status >= 500 || status == 408 || status == 429,
        null => false,
      },
    DioException(type: DioExceptionType.badCertificate) => false,
    DioException(error: TlsException()) => false,
    DioException() => true,
    TimeoutException() || SocketException() || HttpException() => true,
    _ => false,
  };

  Future<Response<T>> _getHttps<T>(
    Uri uri,
    ResponseType responseType, {
    CancelToken? cancelToken,
    String? etag,
    int? range,
    Duration? receiveTimeout,
  }) async {
    var target = uri;
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      if (target.scheme != 'https' || target.host.isEmpty) {
        throw const MacUpdateManifestException(MacUpdateRejection.insecureUrl);
      }
      final response = await releaseDio.getUri<T>(
        target,
        options: Options(
          responseType: responseType,
          headers: {
            HttpHeaders.ifNoneMatchHeader: ?etag,
            if (range != null) HttpHeaders.rangeHeader: 'bytes=$range-',
          },
          receiveTimeout: receiveTimeout,
          followRedirects: false,
          validateStatus: (status) =>
              status == HttpStatus.ok ||
              (etag != null && status == HttpStatus.notModified) ||
              (range != null &&
                  (status == HttpStatus.partialContent ||
                      status == HttpStatus.requestedRangeNotSatisfiable)) ||
              _redirect(status),
        ),
        cancelToken: cancelToken,
      );
      if (!_redirect(response.statusCode)) return response;
      if (response.data case final ResponseBody body) {
        await body.stream.drain<void>();
      }
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (location == null) {
        throw const FormatException('A redirect without a location');
      }
      target = target.resolve(location);
    }
    throw const FormatException('Too many redirects');
  }

  static const _maxRedirects = 10;

  static bool _redirect(int? status) => const {
    HttpStatus.movedPermanently,
    HttpStatus.found,
    HttpStatus.seeOther,
    HttpStatus.temporaryRedirect,
    HttpStatus.permanentRedirect,
  }.contains(status);

  Future<ReleaseHistory> releaseHistory({int pageLimit = 10}) async {
    if (pageLimit < 1 || pageLimit > 10) {
      throw RangeError.range(pageLimit, 1, 10);
    }
    final releases = <PublishedRelease>[];
    var hasMore = false;
    for (var page = 1; page <= pageLimit; page++) {
      final response = await dio.get<List<dynamic>>(
        'https://api.github.com/repos/$releaseHistoryRepository/releases',
        queryParameters: {'per_page': 100, 'page': page},
        options: Options(
          responseType: ResponseType.json,
          receiveTimeout: const Duration(seconds: 20),
        ),
      );
      final rows = response.data;
      if (rows == null) throw const FormatException('Missing release history');
      for (final row in rows) {
        final release = PublishedRelease.fromJson(row as Map<String, dynamic>);
        if (release != null) releases.add(release);
      }
      hasMore =
          response.headers.value('link')?.contains('rel="next"') ??
          rows.length == 100;
      if (!hasMore) break;
    }
    return ReleaseHistory(
      releases,
      fetchedAt: DateTime.now().toUtc(),
      truncated: hasMore,
    );
  }

  /// Null when nothing is published; the page answers past the API quota.
  Future<Map<String, dynamic>?> latestRelease() async {
    try {
      final response = await dio.get<Map<String, dynamic>>(
        'https://api.github.com/repos/$updateRepository/releases/latest',
        options: Options(responseType: ResponseType.json),
      );
      return response.data!;
    } on DioException catch (error) {
      if (error.response?.statusCode == HttpStatus.notFound) return null;
      commonPrint.log(
        'latest release API failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    final response = await dio.get<void>(
      'https://github.com/$updateRepository/releases/latest',
      options: Options(followRedirects: false, validateStatus: _answered),
    );
    if (response.statusCode == HttpStatus.notFound) return null;
    final location = response.headers.value(HttpHeaders.locationHeader);
    if (location == null) {
      throw const FormatException('The release page did not redirect');
    }
    final segments = Uri.tryParse(location)?.pathSegments ?? const [];
    final tagIndex = segments.indexOf('tag') + 1;
    // With nothing published GitHub redirects to the release list instead.
    if (tagIndex == 0 || tagIndex >= segments.length) return null;
    return {'tag_name': segments[tagIndex]};
  }

  static bool _answered(int? status) =>
      status != null && (status < 400 || status == HttpStatus.notFound);

  Future<bool> _hasReleaseAsset(
    Map<String, dynamic> release,
    String tag,
    String name,
  ) async {
    final assets = release['assets'];
    if (assets is List) {
      return assets.any((asset) => asset is Map && asset['name'] == name);
    }
    final response = await dio.head<void>(
      releaseAssetUri(tag, name).toString(),
      options: Options(followRedirects: false, validateStatus: _answered),
    );
    return response.statusCode != HttpStatus.notFound;
  }

  Future<String> downloadVerifiedRelease({
    required String tag,
    required String name,
    required String directory,
    ProgressCallback? onReceiveProgress,
    CancelToken? cancelToken,
  }) async {
    final sums = await releaseDio.getUri<String>(
      releaseAssetUri(tag, updateChecksumsName(tag)),
      options: Options(responseType: ResponseType.plain),
      cancelToken: cancelToken,
    );
    final expected = releaseChecksum(sums.data ?? '', name);
    if (expected == null) {
      throw ReleaseNotVerifiedException(name);
    }
    final path = join(directory, name);
    final uri = releaseAssetUri(tag, name);
    if (app case final android?) {
      await android.downloadFile(
        uri,
        path,
        title: name,
        onReceiveProgress: onReceiveProgress ?? (_, _) {},
        cancelToken: cancelToken ?? CancelToken(),
      );
    } else {
      await releaseDio.downloadUri(
        uri,
        path,
        onReceiveProgress: onReceiveProgress,
        cancelToken: cancelToken,
      );
    }
    if (await fileSha256(path) != expected) {
      throw ReleaseNotVerifiedException(name);
    }
    return path;
  }
}

final request = Request();

/// Some subscription servers send a gzip or zlib body without saying so in
/// Content-Encoding, which is the only signal dart:io decompresses on.
Uint8List decompressUnlabeled(Uint8List bytes) {
  final codec = switch (bytes) {
    [0x1f, 0x8b, ...] => gzip,
    [0x78, final flags, ...] when (0x78 << 8 | flags) % 31 == 0 => zlib,
    _ => null,
  };
  if (codec == null) {
    return bytes;
  }
  try {
    return Uint8List.fromList(codec.decode(bytes));
  } on FormatException {
    return bytes;
  }
}

/// dart:io turns [Uri.userInfo] into Basic credentials still percent-encoded.
@visibleForTesting
({Uri uri, Map<String, Object> headers}) downloadTarget(String url) {
  final uri = url.webUri ?? Uri.parse(url);
  if (uri.userInfo.isEmpty) {
    return (uri: uri, headers: const {});
  }
  final credentials = uri.userInfo.split(':').map(_decodeUserInfo).join(':');
  return (
    uri: uri.replace(userInfo: ''),
    headers: {
      HttpHeaders.authorizationHeader:
          'Basic ${base64.encode(utf8.encode(credentials))}',
    },
  );
}

String _decodeUserInfo(String value) {
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return value;
  }
}

String? getFileNameForDisposition(String? disposition) {
  if (disposition == null) return null;
  final parseValue = HeaderValue.parse(disposition);
  final parameters = parseValue.parameters;
  final fileNamePointKey = parameters.keys.firstWhere(
    (key) => key == 'filename*',
    orElse: () => '',
  );
  if (fileNamePointKey.isNotEmpty) {
    final res = parameters[fileNamePointKey]?.split("''") ?? [];
    if (res.length >= 2) {
      return Uri.decodeComponent(res[1]);
    }
  }
  final fileNameKey = parameters.keys.firstWhere(
    (key) => key == 'filename',
    orElse: () => '',
  );
  if (fileNameKey.isEmpty) return null;
  return parameters[fileNameKey];
}

/// Downloaded text, decoded the same way wherever it is imported or updated,
/// so that the same bytes always give the same text.
///
/// Valid UTF-8 is read as UTF-8 whatever [contentType] says: servers often
/// label UTF-8 text with a default charset such as ISO-8859-1. Only bytes
/// that are not UTF-8 are decoded by the charset [contentType] names, when
/// Dart knows it (iso-8859-1/latin1, us-ascii); failing that, as UTF-8
/// where a malformed sequence becomes U+FFFD, as the downloads always were.
String decodeResponseText(List<int> bytes, String? contentType) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    // Not UTF-8: the declared charset, if any, says what it is.
  }
  final charset = contentType == null
      ? null
      : _tryParseContentType(contentType)?.charset;
  final encoding = charset == null ? null : Encoding.getByName(charset);
  if (encoding != null && encoding is! Utf8Codec) {
    try {
      return encoding.decode(bytes);
    } on FormatException {
      // Not that charset either.
    }
  }
  return utf8.decode(bytes, allowMalformed: true);
}

ContentType? _tryParseContentType(String value) {
  try {
    return ContentType.parse(value);
  } catch (_) {
    return null;
  }
}
