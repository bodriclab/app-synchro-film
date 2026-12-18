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
      ' h264Mode: synchroFilm.h264Mode, src: synchroFilm.video.getAttribute("src"),'
      ' staticSkipped: synchroFilm.staticSkipped, trace: synchroFilm.trace,'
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
    'HEVC : navigateur sans HEVC → conversion H.264 par l\'hôte, image visible et synchro',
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
        final hevc = await page.eval(
          'document.createElement("video").canPlayType(\'video/mp4; codecs="hvc1.1.6.L93.B0"\')',
        );
        if (hevc != '') {
          markTestSkipped('ce Chrome décode le HEVC');
          return;
        }
        await keepCopyPreparing(page);
        await waitConnected(host);
        await Future<void>.delayed(const Duration(seconds: 2));
        await host.pause();
        await Future<void>.delayed(const Duration(seconds: 5));
        var s = await snap(page);
        expect(s['unlockShown'], isTrue, reason: '$s');
        await page.tapElement('#unlock');
        final t0 = DateTime.now();
        for (var i = 0; i < 60; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          s = await snap(page);
          if ((s['vw'] as num) > 0) break;
        }
        // ignore: avoid_print
        print(
          'HEVC→H.264 : image après ${DateTime.now().difference(t0).inMilliseconds} ms : $s',
        );
        expect(
          s['h264Mode'],
          isTrue,
          reason: 'pas de conversion demandée : $s',
        );
        expect(s['src'] as String, contains('h264=1'), reason: '$s');
        expect(s['vw'], greaterThan(0), reason: 'aucune image décodée : $s');
        expect(s['unlockShown'], isFalse, reason: '$s');
        expect(
          s['msg'] as String,
          isNot(contains('Pas d\'image')),
          reason: '$s',
        );
        expect(s['codec'], 'hevc');
        expect(
          (s['drift'] as num).abs(),
          lessThan(500),
          reason: 'position non rattrapée : $s',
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
        expect(last['vw'], greaterThan(0), reason: '$last');
      } finally {
        await page.close();
        await host.close();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'HEVC en lecture : image visible, et la copie stable (HEVC) ne remplace pas le flux H.264',
    () async {
      final film = await makeTestFilm(
        dir,
        name: 'hevc2.mkv',
        seconds: 120,
        audioCodec: 'ac3',
        videoCodec: 'libx265',
      );
      final host = await startHost(film);
      await host.seekTo(10000);
      await host.play();
      final page = await browser!.open(
        host.endpointFor('127.0.0.1').toUri().toString(),
      );
      try {
        final hevc = await page.eval(
          'document.createElement("video").canPlayType(\'video/mp4; codecs="hvc1.1.6.L93.B0"\')',
        );
        if (hevc != '') {
          markTestSkipped('ce Chrome décode le HEVC');
          return;
        }
        await waitConnected(host);
        await Future<void>.delayed(const Duration(seconds: 3));
        var s = await snap(page);
        if (s['unlockShown'] == true) await page.tapElement('#unlock');
        for (var i = 0; i < 80; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          s = await snap(page);
          if ((s['vw'] as num) > 0) break;
        }
        // ignore: avoid_print
        print('HEVC lecture : $s');
        expect(s['h264Mode'], isTrue, reason: '$s');
        expect(s['vw'], greaterThan(0), reason: '$s');
        // Laisser la copie stable se terminer puis être proposée.
        await Future<void>.delayed(const Duration(seconds: 8));
        s = await snap(page);
        final dl = await page.eval(
          'fetch("/download/status" + location.search).then(r => r.text())',
          awaitPromise: true,
        );
        // ignore: avoid_print
        print('copie stable : $dl');
        expect('$dl', contains('"ready"'), reason: 'copie stable pas prête');
        expect(
          s['staticCopy'],
          isFalse,
          reason: 'passé sur la copie HEVC : $s',
        );
        expect(s['src'] as String, contains('h264=1'), reason: '$s');
        expect(s['vw'], greaterThan(0), reason: '$s');
        expect((s['drift'] as num).abs(), lessThan(300), reason: '$s');
      } finally {
        await page.close();
        await host.close();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'H.264 : aucune conversion demandée (copie simple conservée)',
    () async {
      final film = await makeTestFilm(
        dir,
        name: 'h264b.mkv',
        seconds: 60,
        audioCodec: 'ac3',
      );
      final host = await startHost(film);
      await host.play();
      final page = await browser!.open(
        host.endpointFor('127.0.0.1').toUri().toString(),
      );
      try {
        await waitConnected(host);
        await Future<void>.delayed(const Duration(seconds: 6));
        final s = await snap(page);
        expect(s['h264Mode'], isFalse, reason: '$s');
        expect(s['src'] as String, isNot(contains('h264=1')), reason: '$s');
      } finally {
        await page.close();
        await host.close();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'Détection réactive : codec annoncé lisible mais aucune image décodée → conversion H.264',
    () async {
      final film = await makeTestFilm(
        dir,
        name: 'hevc3.mkv',
        seconds: 120,
        audioCodec: 'ac3',
        videoCodec: 'libx265',
      );
      final host = await startHost(film);
      await host.seekTo(20000);
      await host.play();
      final page = await browser!.open(
        host.endpointFor('127.0.0.1').toUri().toString(),
      );
      try {
        // Le navigateur prétend savoir lire le HEVC (canPlayType / MSE),
        // alors qu'il ne décode aucune image : cas du profil non annoncé.
        await page.addInitScript(r"""
          (() => {
            const real = HTMLMediaElement.prototype.canPlayType;
            HTMLMediaElement.prototype.canPlayType = function (t) {
              return /hv|hev/i.test(t) ? 'maybe' : real.call(this, t);
            };
            if (window.MediaSource) {
              const rs = MediaSource.isTypeSupported.bind(MediaSource);
              MediaSource.isTypeSupported = (t) => /hv|hev/i.test(t) ? true : rs(t);
            }
          })()
        """);
        await page.reload();
        await keepCopyPreparing(page);
        await waitConnected(host);
        await Future<void>.delayed(const Duration(seconds: 3));
        var s = await snap(page);
        if (s['unlockShown'] == true) await page.tapElement('#unlock');
        for (var i = 0; i < 60; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          s = await snap(page);
          if ((s['vw'] as num) > 0 && s['h264Mode'] == true) break;
        }
        // ignore: avoid_print
        print('réactif : $s');
        expect(
          (s['trace'] as List).join(' '),
          contains('h264 request aucune image'),
          reason: '$s',
        );
        expect(s['h264Mode'], isTrue, reason: '$s');
        expect(s['vw'], greaterThan(0), reason: '$s');
      } finally {
        await page.close();
        await host.close();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
