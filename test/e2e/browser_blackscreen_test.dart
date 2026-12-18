// Mode 4 (v0.8.1) : écran noir et bouton « Toucher pour démarrer » sans effet.
// Téléphone Android (UA mobile), lecture automatique bloquée, hôte en pause,
// remux en direct, copie stable encore en préparation.
import 'dart:convert';
import 'dart:io';

import 'package:app_synchro_film/core/media_source.dart';
import 'package:app_synchro_film/core/monotonic_clock.dart';
import 'package:app_synchro_film/modes/browser_mode.dart';
import 'package:app_synchro_film/net/session/host_session.dart';
import 'package:app_synchro_film/platform/ffmpeg_runner.dart';
import 'package:flutter_test/flutter_test.dart';

import '../player/fake_engine.dart';
import '../support/chrome.dart';
import '../support/fixtures.dart';

const androidUa =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

void main() {
  final chrome = findChrome();
  final skip = chrome == null || !hasFfmpeg ? 'Chrome ou ffmpeg absent' : null;
  late Directory dir;
  HeadlessChrome? browser;

  setUpAll(() async {
    if (skip != null) return;
    dir = await Directory.systemTemp.createTemp('blackscreen');
    browser = await HeadlessChrome.start(
      chrome!,
      userAgent: androidUa,
      requireGestureForAutoplay: true,
    );
  });

  tearDownAll(() async {
    await browser?.close();
    if (skip == null) await dir.delete(recursive: true).catchError((_) => dir);
  });

  Future<HostSession> startHost(String film) async {
    final clock = MonotonicClock();
    final host = HostSession(
      engine: FakeEngine(now: clock.nowMs, durationMs: 120000),
      mode: const BrowserMode(),
      media: MediaRef.file(film),
      preferredPort: 0,
      clock: clock,
      deviceName: 'Android',
      ffmpeg: () => ProcessFfmpegRunner(),
      loadAsset: (n) => File('web_client/$n').readAsString(),
    );
    await host.start();
    return host;
  }

  Future<Map<String, dynamic>> snap(ChromePage page) async => jsonDecode(
    await page.eval(
      'JSON.stringify({drift: synchroFilm.drift, paused: synchroFilm.video.paused,'
      ' t: synchroFilm.video.currentTime, vw: synchroFilm.video.videoWidth,'
      ' unlockHidden: document.getElementById("unlock").hidden,'
      ' unlockShown: getComputedStyle(document.getElementById("unlock")).display !== "none",'
      ' msg: document.getElementById("message").hidden ? "" : document.getElementById("message").textContent,'
      ' status: document.getElementById("status").textContent,'
      ' playing: synchroFilm.state && synchroFilm.state.playing,'
      ' codec: synchroFilm.videoCodec, staticCopy: synchroFilm.staticCopy,'
      ' ua: navigator.userAgent})',
    ) as String,
  ) as Map<String, dynamic>;

  /// La copie stable reste « en préparation » : la page reste sur le remux
  /// (installé avant le chargement de la page).
  Future<void> keepCopyPreparing(ChromePage page) async {
    await page.addInitScript(r"""
      (() => {
        const real = window.fetch.bind(window);
        window.fetch = (input, init) => {
          const u = String(input && input.url ? input.url : input);
          if (u.includes('/download/status') || u.includes('/download/prepare')) {
            return Promise.resolve(new Response(JSON.stringify({state: 'preparing', progress: 0.44}),
              {status: 200, headers: {'Content-Type': 'application/json'}}));
          }
          return real(input, init);
        };
      })()
    """);
    await page.reload();
  }

  Future<void> waitConnected(HostSession host) async {
    final sw = Stopwatch()..start();
    while (host.status.name != 'connected') {
      if (sw.elapsed.inSeconds > 15) fail('page non connectée');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  test(
    'H.264 : bouton « Toucher pour démarrer » masqué après le toucher, image à la position de l\'hôte en pause, puis lecture synchronisée',
    () async {
      final film = await makeTestFilm(
        dir,
        name: 'h264.mkv',
        seconds: 120,
        audioCodec: 'ac3',
      );
      final host = await startHost(film);
      await host.seekTo(29000);
      await host.play();
      final page = await browser!.open(
        host.endpointFor('127.0.0.1').toUri().toString(),
      );
      try {
        await keepCopyPreparing(page);
        await waitConnected(host);
        await Future<void>.delayed(const Duration(seconds: 2));
        await host.pause();
        await Future<void>.delayed(const Duration(seconds: 5));
        // Saut en pause : le flux remuxé est rechargé, la vidéo n'a plus d'image.
        await host.seekTo(45000);
        await Future<void>.delayed(const Duration(seconds: 3));
        var s = await snap(page);
        expect(s['ua'] as String, contains('Android'));
        expect(
          s['unlockShown'],
          isTrue,
          reason: 'le bouton doit être proposé : $s',
        );
        expect(s['staticCopy'], isFalse);
        expect(s['status'] as String, contains('conversion MP4'));

        await page.tapElement('#unlock');
        await Future<void>.delayed(const Duration(seconds: 6));
        s = await snap(page);
        expect(
          s['unlockShown'],
          isFalse,
          reason: 'bouton toujours affiché : $s',
        );
        expect(s['paused'], isTrue, reason: 'hôte en pause : $s');
        expect(s['vw'], greaterThan(0), reason: 'aucune image décodée : $s');
        expect(
          (s['drift'] as num).abs(),
          lessThan(500),
          reason: 'position non rattrapée : $s',
        );
        expect(
          s['msg'] as String,
          isNot(contains('Pas d\'image')),
          reason: '$s',
        );

        await host.play();
        Map<String, dynamic> last = {};
        for (var i = 0; i < 60; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          last = await snap(page);
          final d = last['drift'] as num?;
          if (last['paused'] == false && d != null && d.abs() < 150) break;
        }
        expect(last['paused'], isFalse, reason: '$last');
        expect((last['drift'] as num).abs(), lessThan(150), reason: '$last');
        expect(last['unlockShown'], isFalse);
      } finally {
        await page.close();
        await host.close();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'HEVC non décodé : message clair au lieu d\'un écran noir muet',
    () async {
      final film = await makeTestFilm(
        dir,
        name: 'hevc.mkv',
        seconds: 120,
        audioCodec: 'ac3',
        videoCodec: 'libx265',
      );
      final host = await startHost(film);
      await host.seekTo(29000);
      await host.play();
      final page = await browser!.open(
        host.endpointFor('127.0.0.1').toUri().toString(),
      );
      try {
        await keepCopyPreparing(page);
        await waitConnected(host);
        await Future<void>.delayed(const Duration(seconds: 2));
        await host.pause();
        await Future<void>.delayed(const Duration(seconds: 5));
        var s = await snap(page);
        if ((s['vw'] as num) > 0) {
          markTestSkipped('ce Chrome décode le HEVC');
          return;
        }
        expect(s['unlockShown'], isTrue, reason: '$s');
        await page.tapElement('#unlock');
        var shown = false;
        for (var i = 0; i < 40; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          s = await snap(page);
          if ((s['msg'] as String).contains('Pas d\'image')) {
            shown = true;
            break;
          }
        }
        expect(shown, isTrue, reason: 'aucun message : $s');
        expect(s['msg'] as String, contains('HEVC'));
        expect(s['unlockShown'], isFalse, reason: '$s');
        expect(s['codec'], 'hevc');
      } finally {
        await page.close();
        await host.close();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
