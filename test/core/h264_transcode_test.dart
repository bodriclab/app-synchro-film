// v0.8.1 : conversion de la vidéo en H.264 quand le navigateur ne décode pas
// le codec d'origine (HEVC, H.264 10 bits…).
import 'dart:io';

import 'package:app_synchro_film/core/remux.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('choix de l\'encodeur H.264', () {
    test('Android : h264_mediacodec (pas de libx264 dans la variante min)', () {
      expect(
        pickH264Encoder(
          android: true,
          windows: false,
          hasEncoder: (e) => e == 'h264_mediacodec',
        ),
        'h264_mediacodec',
      );
    });
    test('Windows : h264_mf (Media Foundation)', () {
      expect(
        pickH264Encoder(
          android: false,
          windows: true,
          hasEncoder: (e) => e == 'h264_mf' || e == 'h264_vaapi',
        ),
        'h264_mf',
      );
    });
    test('Linux : libx264 du ffmpeg système', () {
      expect(
        pickH264Encoder(
          android: false,
          windows: false,
          hasEncoder: (e) => e == 'libx264',
        ),
        'libx264',
      );
    });
    test('aucun encodeur : null (la page affiche le message)', () {
      for (final (a, w) in [(true, false), (false, true), (false, false)]) {
        expect(
          pickH264Encoder(android: a, windows: w, hasEncoder: (_) => false),
          isNull,
        );
      }
    });
  });

  group('arguments FFmpeg', () {
    String join(List<String> a) => a.join(' ');

    test('sans conversion : vidéo copiée comme avant', () {
      final a = remuxArgs('film.mkv', 0, hevc: true);
      expect(join(a), contains('-c:v copy -tag:v hvc1'));
      expect(a, isNot(contains('libx264')));
    });

    test('libx264 : H.264 Main 8 bits, réglages rapides, fragments courts', () {
      final a = remuxArgs(
        'film.mkv',
        29000,
        transcodeAudio: true,
        hevc: true,
        h264Encoder: 'libx264',
      );
      final s = join(a);
      expect(s, contains('-noaccurate_seek -ss 29'));
      expect(s, contains('-c:v libx264'));
      expect(s, isNot(contains('-c:v copy')));
      expect(s, isNot(contains('hvc1')));
      expect(s, contains('-preset veryfast'));
      expect(s, contains('-tune zerolatency'));
      expect(s, contains('-profile:v main'));
      expect(s, contains('format=yuv420p'));
      // Pas d'agrandissement : largeur plafonnée à la largeur d'origine.
      expect(s, contains("min(1920,iw)"));
      // Audio inchangé par rapport au remux habituel.
      expect(s, contains('-c:a aac'));
      expect(s, contains('frag_keyframe+empty_moov+default_base_moof'));
    });

    test('encodeurs matériels : débit fixe, pas d\'options x264', () {
      for (final e in ['h264_mediacodec', 'h264_mf']) {
        final s = join(remuxArgs('film.mkv', 0, h264Encoder: e));
        expect(s, contains('-c:v $e'));
        expect(s, contains('-b:v 4M'));
        expect(s, contains('format=yuv420p'));
        expect(s, isNot(contains('-preset')));
        expect(s, contains('-c:a copy'));
      }
    });
  });

  test('ffmpeg réel : HEVC → H.264 Main yuv420p en MP4 fragmenté', () async {
    final has = await Process.run('ffmpeg', [
      '-hide_banner',
      '-encoders',
    ]).then((r) => '${r.stdout}'.contains('libx264')).catchError((_) => false);
    if (!has) {
      markTestSkipped('libx264 absent');
      return;
    }
    final dir = await Directory.systemTemp.createTemp('h264t');
    try {
      final src = '${dir.path}/hevc.mkv';
      final mk = await Process.run('ffmpeg', [
        '-hide_banner',
        '-loglevel',
        'error',
        '-y',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=320x240:rate=25',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:sample_rate=48000',
        '-t',
        '8',
        '-c:v',
        'libx265',
        '-x265-params',
        'log-level=error',
        '-c:a',
        'ac3',
        src,
      ]);
      expect(mk.exitCode, 0, reason: '${mk.stderr}');
      final out = '${dir.path}/out.mp4';
      final args = remuxArgs(
        src,
        2000,
        transcodeAudio: true,
        hevc: true,
        h264Encoder: 'libx264',
      ).map((a) => a == '{out}' ? out : a).toList();
      final r = await Process.run('ffmpeg', [
        '-hide_banner',
        '-loglevel',
        'error',
        '-y',
        ...args,
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final p = await Process.run('ffprobe', [
        '-v',
        'error',
        '-show_entries',
        'stream=codec_name,profile,pix_fmt',
        '-of',
        'csv=p=0',
        out,
      ]);
      final lines = '${p.stdout}'.trim().split('\n');
      expect(lines.first, startsWith('h264,Main'));
      expect(lines.first, endsWith('yuv420p'));
      expect(lines, contains(startsWith('aac')));
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
