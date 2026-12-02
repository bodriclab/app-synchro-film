import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../core/http_range.dart';
import '../core/media_source.dart';
import '../core/remux.dart';
import '../platform/ffmpeg_runner.dart';
import 'remux_spool.dart';

/// Mode 4 : remux FFmpeg à la volée en MP4 fragmenté, sans réencodage vidéo.
///
/// - `GET /remux/{id}/info?token=…&start=ms` → JSON [RemuxProbe]
///   (`offsetMs` = position du film au temps 0 du flux) ;
/// - `GET /remux/{id}.mp4?token=…&start=ms` → flux MP4 fragmenté (non
///   « seekable » : la page recharge avec un autre `start` pour un saut).
/// - le flux est toujours servi avec des requêtes `Range` (taille estimée,
///   voir [RemuxSpool]) : un seul remux par `start`, reprise au bon octet
///   après une coupure. `&safari=1` limite en plus l'audio à AAC/MP3.
///
/// Un seul remux tourne à la fois (économie CPU/batterie).
class RemuxHttpHandler {
  RemuxHttpHandler({
    required this.token,
    required this.mediaId,
    required this.media,
    required this.ffmpeg,
    Future<Directory> Function()? tempDir,
    this.durationMs,
  }) : _tempDir = tempDir ?? (() async => Directory.systemTemp);

  final String token;
  final String mediaId;
  final MediaRef media;
  final FfmpegRunner ffmpeg;
  final Future<Directory> Function() _tempDir;

  /// Durée du film (ms) si connue : la taille annoncée à Safari est alors
  /// proportionnelle à ce qui reste à lire depuis `start`, sinon le
  /// navigateur téléchargerait des centaines de Mo de bourrage après un saut.
  final int? Function()? durationMs;

  final Map<int, RemuxProbe> _probes = {};
  Future<RemuxSpool>? _spool;

  String get streamPath => '/remux/$mediaId.mp4';
  String get infoPath => '/remux/$mediaId/info';

  /// `POST /remux/{id}/stop` : la page passe en lecture locale, le remux
  /// temps réel devient inutile (la session WebSocket, elle, continue).
  String get stopPath => '/remux/$mediaId/stop';

  Future<RemuxProbe> probe(int startMs) async {
    final cached = _probes[startMs];
    if (cached != null) return cached;
    final input = await ffmpeg.inputFor(media.uri);
    final out = await ffmpeg.run(probeArgs(input, startMs));
    final p = parseFramecrc(utf8.decode(out, allowMalformed: true));
    if (_probes.length > 32) _probes.clear();
    return _probes[startMs] = p;
  }

  Future<void> call(HttpRequest req) async {
    final res = req.response;
    final path = req.uri.path;
    if (path != streamPath && path != infoPath && path != stopPath) {
      return _status(res, HttpStatus.notFound);
    }
    if (req.uri.queryParameters['token'] != token) {
      return _status(res, HttpStatus.forbidden);
    }
    if (path == stopPath) {
      if (req.method != 'POST') {
        return _status(res, HttpStatus.methodNotAllowed);
      }
      await dispose();
      return _status(res, HttpStatus.noContent);
    }
    if (req.method != 'GET' && req.method != 'HEAD') {
      return _status(res, HttpStatus.methodNotAllowed);
    }
    final start =
        int.tryParse(req.uri.queryParameters['start'] ?? '0')
            ?.clamp(0, 1 << 31) ??
        0;
    try {
      final safari = req.uri.queryParameters['safari'] == '1';
      final p = (await probe(start)).forClient(safari: safari);
      if (path == infoPath) {
        res.headers.contentType = ContentType.json;
        res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        res.write(jsonEncode(p.toJson()));
        await res.close();
        return;
      }
      // Tous les navigateurs passent par le spool à plages : une deuxième
      // requête (sondage Range, relance) ne tue plus le remux en cours, et
      // une coupure peut reprendre au bon octet. Le flux « addStream » sans
      // Range était définitivement perdu dès que le TCP se fermait — la
      // page restait figée sur la dernière image.
      return await _serveRanges(req, start, p);
    } on HttpException {
      // navigateur parti (saut, onglet fermé)
    } on SocketException {
      // idem
    } catch (e) {
      try {
        res.statusCode = HttpStatus.unsupportedMediaType;
        res.write('Remux impossible : $e');
        await res.close();
      } catch (_) {}
    }
  }

  /// Taille annoncée à Safari pour un flux commençant à [startMs] : part
  /// restante du fichier (+10 points de marge pour un débit inégal), +10 %
  /// pour les en-têtes de fragments, place pour l'AAC (320 kb/s) quand
  /// l'audio est converti, et 16 Mo de réserve.
  int estimateSize(RemuxProbe p, {int startMs = 0}) {
    var size = media.size;
    if (size == null && !media.isContentUri) {
      try {
        size = File(media.uri).lengthSync();
      } catch (_) {}
    }
    size ??= 4 << 30;
    final dur = durationMs?.call();
    var frac = 1.0;
    int? audio;
    if (dur != null && dur > 0) {
      final rest = math.max(0, dur - startMs);
      frac = (rest / dur + 0.1).clamp(0.1, 1.0);
      audio = (rest / 1000 * 40000).ceil();
    }
    final audioRoom = p.transcodeAudio ? (audio ?? (200 << 20)) : 0;
    return (size * frac * 1.1).ceil() + audioRoom + (16 << 20);
  }

  Future<void> _spoolGate = Future<void>.value();

  /// Un seul remux à la fois ; les lectures simultanées du même [start]
  /// partagent le même fichier (pas d'annulation mutuelle).
  Future<RemuxSpool> _spoolFor(int start, RemuxProbe p) {
    final result = Completer<RemuxSpool>();
    _spoolGate = _spoolGate.then((_) async {
      try {
        result.complete(await _openSpool(start, p));
      } catch (e, st) {
        result.completeError(e, st);
      }
    });
    return result.future;
  }

  Future<RemuxSpool> _openSpool(int start, RemuxProbe p) async {
    final pending = _spool;
    if (pending != null) {
      try {
        final s = await pending;
        if (s.startMs == start && s.error == null && !s.isClosed) return s;
      } catch (_) {}
    }
    if (pending != null) {
      try {
        await (await pending).close();
      } catch (_) {}
    }
    final input = await ffmpeg.inputFor(media.uri);
    final job = await ffmpeg.start(
      remuxArgs(input, start, transcodeAudio: p.transcodeAudio, hevc: p.hevc),
    );
    final dir = await _tempDir();
    final next = RemuxSpool.begin(
      startMs: start,
      job: job,
      file: File('${dir.path}/synchro-remux-$mediaId-$start.mp4'),
      totalSize: estimateSize(p, startMs: start),
    );
    _spool = next;
    return next;
  }

  Future<void> _serveRanges(HttpRequest req, int start, RemuxProbe p) async {
    final res = req.response;
    final spool = await _spoolFor(start, p);
    final total = spool.totalSize;
    res.headers
      ..contentType = ContentType('video', 'mp4')
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.cacheControlHeader, 'no-store');
    final r = parseRange(req.headers.value(HttpHeaders.rangeHeader), total);
    late final int from, to;
    switch (r) {
      case UnsatisfiableRange():
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        res.contentLength = 0;
        await res.close();
        return;
      case PartialContent(:final range):
        res.statusCode = HttpStatus.partialContent;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          range.contentRange(total),
        );
        (from, to) = (range.start, range.end);
      case FullContent():
        (from, to) = (0, total - 1);
    }
    res.contentLength = to - from + 1;
    if (req.method == 'HEAD') {
      await res.close();
      return;
    }
    final reader = await spool.file.open();
    try {
      var pos = from;
      while (pos <= to) {
        final n = math.min(256 << 10, to - pos + 1);
        // Jamais d'octets nuls inventés : Safari/Chrome les mettent en cache
        // et le décodeur se fige (« plus de signal ») quand il les atteint.
        // Une requête vers la fin attend la fin réelle du remux, puis la
        // boîte `free` de bourrage (voir [RemuxSpool.readAt]).
        await spool.waitFor(pos);
        if (spool.isClosed) throw const HttpException('remux remplacé');
        final chunk = await spool.readAt(reader, pos, n);
        if (chunk.isEmpty) break;
        res.add(chunk);
        await res.flush();
        pos += chunk.length;
        spool.demand(pos);
      }
      await res.close();
    } finally {
      await reader.close();
    }
  }

  Future<void> _closeSpool() async {
    final s = _spool;
    _spool = null;
    if (s == null) return;
    try {
      await (await s).close();
    } catch (_) {}
  }

  Future<void> dispose() async {
    await _closeSpool();
  }

  static Future<void> _status(HttpResponse res, int code) async {
    res.statusCode = code;
    res.contentLength = 0;
    await res.close();
  }
}
