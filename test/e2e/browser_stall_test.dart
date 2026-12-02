// Mode 4 : après une coupure du flux remuxé, la page doit se relancer
// toute seule (surveillance des gels) et se recaler.
import 'dart:convert';
import 'dart:io';

import 'package:app_synchro_film/core/media_source.dart';
import 'package:app_synchro_film/core/monotonic_clock.dart';
import 'package:app_synchro_film/modes/browser_mode.dart';
import 'package:app_synchro_film/net/session/host_session.dart';
import 'package:app_synchro_film/net/session/sync_session.dart';
import 'package:app_synchro_film/platform/ffmpeg_runner.dart';
import 'package:flutter_test/flutter_test.dart';

import '../player/fake_engine.dart';
import '../support/chrome.dart';
import '../support/fixtures.dart';

void main() {
  final chrome = findChrome();
  final skip = chrome == null || !hasFfmpeg ? 'Chrome ou ffmpeg absent' : null;
  late Directory dir;
  HeadlessChrome? browser;

  setUpAll(() async {
    if (skip != null) return;
    dir = await Directory.systemTemp.createTemp('stall');
    browser = await HeadlessChrome.start(chrome!);
  });

  tearDownAll(() async {
    await browser?.close();
    if (skip == null) await dir.delete(recursive: true).catchError((_) => dir);
  });

  test(
    'coupure du flux remuxé : la page détecte le gel et se recale',
    () async {
      final film = await makeTestFilm(
        dir,
        name: 'stall.mkv',
        seconds: 60,
        audioCodec: 'ac3',
      );
      final clock = MonotonicClock();
      final host = HostSession(
        engine: FakeEngine(now: clock.nowMs, durationMs: 60000),
        mode: const BrowserMode(),
        media: MediaRef.file(film),
        preferredPort: 0,
        clock: clock,
        ffmpeg: () => ProcessFfmpegRunner(),
        loadAsset: (n) => File('web_client/$n').readAsString(),
      );
      await host.start();
      final page = await browser!.open(
        host.endpointFor('127.0.0.1').toUri().toString(),
      );
      try {
        Future<Map<String, dynamic>> snap() async => jsonDecode(
          await page.eval(
            'JSON.stringify({drift: synchroFilm.drift, paused: synchroFilm.video.paused,'
            ' t: synchroFilm.video.currentTime, recoveries: synchroFilm.recoveries,'
            ' staticCopy: synchroFilm.staticCopy, remux: synchroFilm.useRemux,'
            ' src: synchroFilm.video.currentSrc})',
          ) as String,
        ) as Map<String, dynamic>;

        final sw = Stopwatch()..start();
        while (host.status != SessionStatus.connected) {
          if (sw.elapsed.inSeconds > 10) fail('page non connectée');
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        await host.play();

        Future<Map<String, dynamic>> untilSynced(String label) async {
          Map<String, dynamic> s = {};
          for (var i = 0; i < 160; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
            s = await snap();
            final d = s['drift'] as num?;
            if (s['paused'] == false && d != null && d.abs() < 80) return s;
          }
          fail('$label : pas synchronisé : $s');
        }

        await untilSynced('avant coupure');
        // Simule la mort du flux HTTP (coupure, mise en veille, idle timeout)
        // : la source ne fournit plus d'octets, l'image se fige.
        await page.eval(
          'synchroFilm.video.removeAttribute("src"); synchroFilm.video.load()',
        );
        await Future<void>.delayed(const Duration(milliseconds: 500));

        Map<String, dynamic> s = {};
        var sawRecover = false;
        for (var i = 0; i < 160; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          s = await snap();
          if ((s['recoveries'] as num? ?? 0) > 0) sawRecover = true;
          final d = s['drift'] as num?;
          if (sawRecover &&
              s['paused'] == false &&
              d != null &&
              d.abs() < 80 &&
              (s['t'] as num? ?? 0) > 0) {
            break;
          }
        }
        expect(sawRecover, isTrue, reason: 'aucune reprise automatique : $s');
        expect((s['drift'] as num).abs(), lessThan(80), reason: '$s');
        expect(s['paused'], isFalse);
        expect(s['src'] as String, isNot(isEmpty));
      } finally {
        await page.close();
        await host.close();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
