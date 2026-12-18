// v0.8.1 : /remux/...?h264=1 sert la vidéo réencodée en H.264, avec le même
// service par plages (Range) que le remux habituel.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:app_synchro_film/core/media_source.dart';
import 'package:app_synchro_film/core/monotonic_clock.dart';
import 'package:app_synchro_film/core/protocol.dart';
import 'package:app_synchro_film/core/session_endpoint.dart';
import 'package:app_synchro_film/core/session_mode.dart';
import 'package:app_synchro_film/net/peer_channel.dart';
import 'package:app_synchro_film/modes/browser_mode.dart';
import 'package:app_synchro_film/net/session/host_session.dart';
import 'package:app_synchro_film/platform/ffmpeg_runner.dart';
import 'package:flutter_test/flutter_test.dart';

import '../player/fake_engine.dart';
import '../support/fixtures.dart';

void main() {
  late Directory dir;
  late HostSession host;
  final client = HttpClient();

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('remuxh264');
  });
  tearDownAll(() => dir.delete(recursive: true));

  Future<void> start(String film) async {
    final clock = MonotonicClock();
    host = HostSession(
      engine: FakeEngine(now: clock.nowMs),
      mode: const BrowserMode(),
      media: MediaRef.file(film),
      preferredPort: 0,
      clock: clock,
      ffmpeg: () => ProcessFfmpegRunner(),
      loadAsset: (name) => File('web_client/$name').readAsString(),
    );
    await host.start();
  }

  Uri url(String path, [Map<String, String>? q]) => Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: host.port,
    path: path,
    queryParameters: q,
  );

  Future<(int, Uint8List, HttpHeaders)> get(Uri u, {String? range}) async {
    final req = await client.getUrl(u);
    if (range != null) req.headers.set('Range', range);
    final res = await req.close();
    final b = BytesBuilder();
    await for (final c in res) {
      b.add(c);
    }
    return (res.statusCode, b.takeBytes(), res.headers);
  }

  test(
    'HEVC : info annonce la conversion, h264=1 réencode, la copie reste HEVC',
    () async {
      if (!hasFfmpeg) {
        markTestSkipped('ffmpeg absent');
        return;
      }
      final film = await makeTestFilm(
        dir,
        name: 'hevc.mkv',
        seconds: 30,
        audioCodec: 'ac3',
        videoCodec: 'libx265',
      );
      await start(film);
      try {
        final id = await _mediaId(host);

        final (ci, info, _) = await get(
          url('/remux/$id/info', {'token': host.token, 'start': '5000'}),
        );
        expect(ci, 200);
        final j = jsonDecode(utf8.decode(info)) as Map<String, dynamic>;
        expect(j['videoCodec'], 'hevc');
        expect(j['h264'], isTrue);
        expect(j['h264Encoder'], 'libx264');

        Future<List<String>> codecs(Uint8List bytes, String name) async {
          final f = File('${dir.path}/$name')..writeAsBytesSync(bytes);
          final p = await Process.run('ffprobe', [
            '-v',
            'error',
            '-show_entries',
            'stream=codec_name,profile,pix_fmt',
            '-of',
            'csv=p=0',
            f.path,
          ]);
          return '${p.stdout}'.trim().split('\n');
        }

        final (cc, copy, _) = await get(
          url('/remux/$id.mp4', {'token': host.token, 'start': '5000'}),
        );
        expect(cc, 200);
        expect((await codecs(copy, 'copy.mp4')).first, startsWith('hevc'));

        final (ct, tr, ht) = await get(
          url('/remux/$id.mp4', {
            'token': host.token,
            'start': '5000',
            'h264': '1',
          }),
        );
        expect(ct, 200);
        expect(ht.contentType?.mimeType, 'video/mp4');
        final c = await codecs(tr, 'tr.mp4');
        expect(c.first, startsWith('h264,Main'));
        expect(c.first, endsWith('yuv420p'));
        expect(c, contains(startsWith('aac')));

        // Plage partielle : même service Range que le remux copié.
        final (cr, part, hr) = await get(
          url('/remux/$id.mp4', {
            'token': host.token,
            'start': '5000',
            'h264': '1',
          }),
          range: 'bytes=0-1023',
        );
        expect(cr, 206);
        expect(part.length, 1024);
        expect(hr.value('content-range'), startsWith('bytes 0-1023/'));
        expect(part.sublist(4, 8), tr.sublist(4, 8));
      } finally {
        await host.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

Future<String> _mediaId(HostSession host) async {
  final ch = await PeerChannel.connect(
    SessionEndpoint(
      host: '127.0.0.1',
      port: host.port,
      token: host.token,
      mode: SessionMode.browser,
    ).wsUri,
  );
  final first = ch.messages.firstWhere((m) => m is HelloMsg);
  ch.send(
    const HelloMsg(
      role: PeerRole.guest,
      deviceName: "test",
      mode: SessionMode.browser,
    ),
  );
  final hello = await first as HelloMsg;
  await ch.close();
  return hello.mediaPath!.split('/').last;
}
