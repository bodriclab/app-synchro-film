// App Synchro Film — page web du mode 4 (aucune dépendance, 100 % hors-ligne).
// Même protocole que l'app : hello / ping / pong / state / cmd sur WebSocket,
// horloge NTP (médiane de 8), correction douce via playbackRate.
'use strict';
(function () {
  const DEADBAND = 40, SEEK = 1000, RATE = 0.02, RELEASE = 15, COOLDOWN = 1500;
  const token = new URLSearchParams(location.search).get('token') || '';
  const $ = (id) => document.getElementById(id);
  const video = $('video');
  const now = () => performance.now();

  // Safari (macOS) et tout navigateur iOS/iPadOS (moteur WebKit imposé) :
  // MKV illisible, HEVC seulement étiqueté hvc1, audio AAC/MP3, Range exigé.
  // On force donc le remux, en demandant au serveur le mode « safari ».
  function isSafariLike(ua, platform, maxTouchPoints) {
    const u = (ua || '').toLowerCase(), p = (platform || '').toLowerCase();
    const iOS = /iphone|ipad|ipod/.test(p) || /iphone|ipad|ipod/.test(u);
    const iPadOS = p === 'macintel' && maxTouchPoints > 1;
    const macSafari = u.includes('macintosh') && u.includes('safari') &&
      !/chrome|chromium|crios|fxios|edg|opr|opera|samsungbrowser|firefox/.test(u);
    return iOS || iPadOS || macSafari;
  }
  const SAFARI = isSafariLike(navigator.userAgent, navigator.platform, navigator.maxTouchPoints);
  const remuxQ = SAFARI ? '&safari=1' : '';

  // ---------- Horloge partagée (hôte = local + offset) ----------
  const clock = SFClock.create(); // clock.js (commun aux modes 4 et 5)
  const hostNow = clock.hostNow;
  const addSample = clock.add;

  // ---------- État ----------
  let ws = null, state = null, hello = null, durationMs = null;
  let useRemux = false, remuxOffset = 0, remuxLoadedAt = -1e9, loading = false;
  let remuxInfo = null, videoCodec = null;
  // Copie locale du film choisie par l'invité (Object URL) : lecture sans
  // streaming, synchro WebSocket/NTP inchangée.
  let localUrl = null, localFile = null, staticCopy = false;
  // seekLead : avance apprise pour compenser le temps qu'un saut met à
  // s'appliquer pendant la lecture (décodage, mise en mémoire tampon).
  const corr = { correcting: false, lastSeekAt: -1e9, drift: null,
    seekLead: 0, startLead: 0, holdUntil: 0, measure: false, fastSeeks: 0, kind: '', armedAt: 0, flowingAt: -1 };
  // Un écart n'est mesuré qu'une fois l'image réellement repartie.
  function arm(kind) { corr.measure = true; corr.kind = kind; corr.armedAt = now(); corr.flowingAt = -1; }
  let seeking = false;

  const positionAt = (st, t) => SFClock.positionAt(st, t, durationMs);
  const expected = () => (state ? positionAt(state, hostNow()) : 0);
  const localPos = () => video.currentTime * 1000 + (useRemux ? remuxOffset : 0);
  const mediaId = () => (hello && hello.media ? hello.media.split('/').pop() : '');
  const q = (extra) => '?token=' + encodeURIComponent(token) + (extra || '');

  function send(msg) {
    if (ws && ws.readyState === 1) ws.send(JSON.stringify(msg));
  }
  const cmd = (action, position) =>
    send(position === undefined ? { type: 'cmd', action } : { type: 'cmd', action, position: Math.round(position) });

  // ---------- Messages / erreurs ----------
  let msgTimer = null;
  function showMessage(text, ms) {
    const m = $('message');
    m.textContent = text;
    m.hidden = false;
    clearTimeout(msgTimer);
    if (ms) msgTimer = setTimeout(() => { m.hidden = true; }, ms);
  }

  // ---------- WebSocket ----------
  let pingTimer = null;
  function ping() {
    clearTimeout(pingTimer);
    send({ type: 'ping', t0: now() });
    pingTimer = setTimeout(ping, clock.samples.length < 8 ? 150 : 10000);
  }
  function connect() {
    ws = new WebSocket('ws://' + location.host + '/ws' + q());
    ws.onopen = () => {
      send({ type: 'hello', v: 1, role: 'guest', name: 'Navigateur', mode: 'browser' });
      ping();
    };
    ws.onmessage = (ev) => {
      const t3 = now();
      let m;
      try { m = JSON.parse(ev.data); } catch (e) { return; }
      switch (m.type) {
        case 'pong': addSample(m.t0, m.t1, m.t2, t3); break;
        case 'hello': onHello(m); break;
        case 'state':
          if (!state || m.state.seq >= state.seq) state = m.state;
          correct();
          break;
        case 'subs': subs = m; applySubs(); break;
        case 'error': showMessage('Hôte : ' + (m.message || m.code)); break;
      }
    };
    ws.onclose = () => {
      clearTimeout(pingTimer);
      $('status').textContent = 'Déconnecté — nouvelle tentative…';
      if (!video.paused) video.pause();
      setTimeout(connect, 2000);
    };
  }

  function onHello(m) {
    const first = !hello;
    hello = m;
    if (m.duration) durationMs = m.duration;
    if (m.mediaName) document.title = m.mediaName + ' — App Synchro Film';
    if (!first) {
      // Reconnexion WebSocket : le flux vidéo a pu être coupé pendant l'interruption.
      if (state && state.playing) setTimeout(() => stallWatch(), 300);
      return;
    }
    // Copie du film sur cet appareil (Wi-Fi local, reprise par Range).
    const dl = $('download');
    if (dl && m.media) {
      dl.href = m.media + q('&download=1');
      dl.setAttribute('download', m.mediaName || '');
      dl.hidden = false;
    }
    const ios = $('iosCopy');
    ios.href = '/download' + q();
    ios.hidden = false;
    if (!localUrl) startStream();
    watchStaticCopy();
  }

  // ---------- Source : stream HTTP (direct ou remux) ou fichier local ----------
  function resetCorrection() {
    corr.correcting = false; corr.measure = false; corr.fastSeeks = 0;
    corr.holdUntil = 0; corr.seekLead = 0; corr.startLead = 0; corr.lastSeekAt = -1e9;
    video.playbackRate = 1;
  }
  function startStream() {
    if (localUrl || staticCopy) return;
    useRemux = !!hello.remux || SAFARI;
    if (useRemux) loadRemux(expected());
    else {
      video.src = hello.media + q();
      // MP4 lu directement : connaître le codec pour détecter tôt un codec
      // que ce navigateur ne décode pas (ex. HEVC dans Chrome).
      probeCodecInfo();
    }
  }

  async function probeCodecInfo() {
    if (remuxInfo) return;
    try {
      const r = await fetch('/remux/' + mediaId() + '/info' + q('&start=0' + remuxQ));
      if (!r.ok) return;
      const info = await r.json();
      if (!remuxInfo) remuxInfo = info;
      videoCodec = info.videoCodec || videoCodec;
      if (proactiveCodecCheck()) requestH264('codec ' + codecLabel());
    } catch (e) {}
  }
  function clearSource() {
    video.pause();
    video.removeAttribute('src');
    video.load(); // coupe la requête HTTP en cours
  }
  function revokeLocal() {
    if (localUrl) URL.revokeObjectURL(localUrl);
    localUrl = null;
    localFile = null;
  }

  function useLocalFile(file) {
    if (!file) return;
    const wasRemux = useRemux && !localUrl;
    clearSource();
    // Le remux temps réel de l'hôte devient inutile (le WebSocket reste ouvert).
    if (wasRemux && hello) {
      fetch('/remux/' + mediaId() + '/stop' + q(), { method: 'POST' }).catch(() => {});
    }
    revokeLocal();
    localFile = file;
    localUrl = URL.createObjectURL(file);
    useRemux = false;
    remuxOffset = 0;
    resetCorrection();
    log('local ' + file.name + ' ' + file.size);
    video.src = localUrl;
    if (subs) applySubs();
    $('backStream').hidden = false;
    $('message').hidden = true;
    const hostSize = hello && hello.mediaSize;
    if (hostSize && file.size !== hostSize && !/_ios\.mp4$/i.test(file.name)) {
      showMessage('Attention : ce fichier n\'a pas la même taille que le film de l\'hôte '
        + '(autre version ?). La synchro continue, vérifiez qu\'il s\'agit du même film.', 8000);
    }
    // Choix du fichier = geste utilisateur : on tente de démarrer tout de suite.
    if (state && state.playing) {
      video.play().then(() => { $('unlock').hidden = true; unlockWanted = false; })
        .catch(() => { $('unlock').hidden = false; unlockWanted = true; });
    }
  }

  function backToStream() {
    if (!localUrl) return;
    clearSource();
    revokeLocal();
    resetCorrection();
    $('backStream').hidden = true;
    $('message').hidden = true;
    log('stream');
    if (hello) startStream();
    if (subs) applySubs();
  }

  function showLocalError() {
    const m = $('message');
    m.textContent = 'Ce navigateur ne sait pas lire ce fichier (format ou codec non pris en charge). ';
    const actions = document.createElement('div');
    actions.className = 'actions';
    const dl = document.createElement('button');
    dl.textContent = '📱 Télécharger la copie compatible';
    dl.onclick = () => { m.hidden = true; $('iosCopy').click(); };
    const back = document.createElement('button');
    back.textContent = '↩ Revenir au stream';
    back.onclick = backToStream;
    actions.append(dl, back);
    m.appendChild(actions);
    clearTimeout(msgTimer);
    m.hidden = false;
  }

  // ---------- Copie compatible iOS préparée par l'hôte (/download) ----------
  let iosPoll = null;
  function showIos(st) {
    const el = $('iosState'), a = $('iosCopy');
    if (st.name) a.setAttribute('download', st.name);
    clearTimeout(iosPoll);
    if (st.state === 'preparing') {
      el.textContent = 'L\'hôte prépare la copie…'
        + (typeof st.progress === 'number' ? ' ' + Math.round(st.progress * 100) + ' %' : '');
      iosPoll = setTimeout(() => iosRequest('status'), 1000);
    } else if (st.state === 'ready') {
      el.textContent = st.native ? 'Film déjà compatible : téléchargement direct.' : 'Copie prête.';
      a.classList.add('ready');
      a.dataset.ready = '1';
    } else if (st.state === 'error') {
      el.textContent = 'Préparation impossible : ' + (st.error || 'erreur');
    }
    el.hidden = st.state === 'idle';
  }
  async function iosRequest(kind, thenDownload) {
    try {
      const r = await fetch('/download/' + kind + q(), kind === 'prepare' ? { method: 'POST' } : {});
      const st = await r.json();
      const wasReady = $('iosCopy').dataset.ready === '1';
      showIos(st);
      if (st.state === 'ready' && !wasReady && thenDownload) $('iosCopy').click();
      else if (st.state === 'ready' && !wasReady && !localUrl && !staticCopy) showMessage('Copie compatible iOS prête : touchez « Télécharger copie compatible iOS ».', 6000);
    } catch (e) {
      const el = $('iosState');
      el.textContent = 'Hôte injoignable.';
      el.hidden = false;
    }
  }
  $('iosCopy').addEventListener('click', (e) => {
    if ($('iosCopy').dataset.ready === '1') return; // le lien télécharge
    e.preventDefault();
    iosRequest('prepare', true);
  });
  // Dès que la copie MP4 stable de l'hôte est prête, on quitte le remux
  // en direct (une coupure y laissait la page figée) pour un fichier
  // seekable avec reprise Range.
  function watchStaticCopy() {
    if (staticCopy || localUrl) return;
    // Laisser le remux de lecture démarrer avant de lancer la copie complète
    // (un seul FFmpeg lourd à la fois sur un téléphone).
    setTimeout(() => { if (!staticCopy && !localUrl) iosRequest('prepare'); }, 4000);
    const poll = async () => {
      if (staticCopy || localUrl) return;
      try {
        const r = await fetch('/download/status' + q());
        const st = await r.json();
        showIos(st);
        if (st.state === 'ready') {
          // La copie statique garde le codec d'origine : si ce navigateur ne
          // le décode pas, y passer ramènerait l'écran noir. On reste alors
          // sur le flux converti en H.264.
          if (h264Mode || originalUndecodable) { staticSkipped = true; log('static skipped (h264)'); return; }
          switchToStatic();
          return;
        }
        if (st.state === 'error') return;
      } catch (e) {}
      iosPoll = setTimeout(poll, 1500);
    };
    poll();
  }

  function switchToStatic() {
    if (staticCopy || localUrl || !hello) return;
    // La copie statique garde le codec d'origine : ne jamais y passer si ce
    // navigateur ne le décode pas (l'écran noir reviendrait).
    if (h264Mode || originalUndecodable) { staticSkipped = true; log('static skipped (h264)'); return; }
    staticCopy = true;
    const t = expected();
    if (useRemux && hello) {
      fetch('/remux/' + mediaId() + '/stop' + q(), { method: 'POST' }).catch(() => {});
    }
    useRemux = false;
    remuxOffset = 0;
    resetCorrection();
    clearSource();
    log('static /download');
    video.src = '/download' + q();
    const go = () => {
      video.removeEventListener('loadedmetadata', go);
      if (t > 0) video.currentTime = t / 1000;
      if (state && state.playing) {
        video.play().then(() => { $('unlock').hidden = true; unlockWanted = false; })
          .catch(() => { $('unlock').hidden = false; unlockWanted = true; });
      }
    };
    video.addEventListener('loadedmetadata', go);
    showMessage('Copie stable prête : lecture sans conversion en direct.', 4000);
    if (subs) applySubs();
  }

  $('pickLocal').onclick = () => $('localFile').click();
  $('localFile').addEventListener('change', (e) => {
    const f = e.target.files && e.target.files[0];
    e.target.value = '';
    useLocalFile(f);
  });
  $('backStream').onclick = backToStream;

  // ---------- Sous-titres choisis par l'hôte : WebVTT dans <track> ----------
  // En flux réemballé, le temps 0 de la vidéo = remuxOffset dans le film :
  // l'hôte décale les minutages (shift) à chaque rechargement.
  const BITMAP_SUBS = ['hdmv_pgs_subtitle', 'pgssub', 'dvd_subtitle', 'dvdsub', 'dvb_subtitle', 'dvbsub', 'xsub'];
  let subs = null;
  function applySubs() {
    video.querySelectorAll('track').forEach((t) => { t.track.mode = 'disabled'; t.remove(); });
    if (!subs || !subs.selection || subs.selection.kind === 'off') return;
    const sel = subs.selection;
    if (sel.codec && BITMAP_SUBS.indexOf(sel.codec) >= 0) {
      showMessage('Sous-titres image (PGS/VobSub) non pris en charge par le navigateur.', 6000);
      return;
    }
    const t = document.createElement('track');
    t.kind = 'subtitles';
    t.label = sel.title || sel.name || 'Sous-titres';
    t.default = true;
    const shift = useRemux ? -remuxOffset : 0;
    t.src = '/subs/track.vtt' + q('&rev=' + subs.rev + '&shift=' + Math.round(shift));
    t.addEventListener('load', () => { t.track.mode = 'showing'; });
    t.addEventListener('error', () => showMessage('Sous-titres indisponibles.', 5000));
    video.appendChild(t);
    t.track.mode = 'showing';
  }

  // ---------- Remux (MKV…) : flux MP4 fragmenté non « seekable » ----------
  async function loadRemux(posMs) {
    loading = true;
    log('reload ' + Math.round(posMs));
    let start = Math.max(0, Math.round(posMs));
    try {
      // Le flux démarre à l'image clé qui précède `start`. Pendant la lecture,
      // on cherche une image clé un peu en avance sur l'hôte : la page attend
      // alors, image figée, que l'hôte l'atteigne (pas de saut dans le flux,
      // qui le relancerait).
      let info = null;
      for (let i = 0; i < 6; i++) {
        const r = await fetch('/remux/' + mediaId() + '/info' + q('&start=' + start + remuxQ));
        if (!r.ok) throw new Error(await r.text());
        const next = await r.json();
        if (info && next.offsetMs <= info.offsetMs) break; // fin du film
        info = next;
        if (!state || !state.playing || info.offsetMs >= expected() + 1200) break;
        start += 2000;
      }
      const shiftChanged = remuxOffset !== info.offsetMs;
      remuxOffset = info.offsetMs;
      remuxInfo = info;
      videoCodec = info.videoCodec || videoCodec;
      if (!h264Mode && !staticCopy) {
        // Détection proactive : si le codec n'est pas lisible, ce chargement
        // demande directement le flux converti (pas de second chargement).
        proactiveCodecCheck();
        if (h264Mode) showMessage('Conversion de la vidéo en H.264…', 8000);
      }
      if (subs && shiftChanged) applySubs();
      video.src = '/remux/' + mediaId() + '.mp4' + q('&start=' + start + remuxQ + h264Q());
      remuxLoadedAt = now();
      corr.lastSeekAt = now();
      corr.correcting = false;
    } catch (e) {
      showMessage('Conversion impossible : ' + e.message);
    } finally {
      loading = false;
    }
  }

  function isBuffered(t) {
    const b = video.buffered;
    for (let i = 0; i < b.length; i++) if (t >= b.start(i) && t <= b.end(i)) return true;
    return false;
  }

  // Rapide en lecture directe. En flux réemballé, un saut force le décodage
  // depuis l'image clé précédente (GOP entier) : on laisse le débit corriger.
  function canFastSeek(ms) { return !useRemux && canSeekLocally(ms); }

  function canSeekLocally(ms) {
    if (!useRemux) return true;
    const t = (ms + corr.seekLead - remuxOffset) / 1000;
    return t >= 0 && isBuffered(t) && isBuffered(Math.max(0, (ms - remuxOffset) / 1000));
  }

  const trace = [];
  function log(m) { trace.push(Math.round(now()) + ' ' + m); if (trace.length > 60) trace.shift(); }

  function seekTo(ms) {
    log('seek ' + Math.round(ms) + ' t=' + video.currentTime.toFixed(2) + ' lead=' + Math.round(corr.seekLead) + ' local=' + canSeekLocally(ms));
    corr.lastSeekAt = now();
    corr.correcting = false;
    video.playbackRate = 1;
    const playing = !!(state && state.playing);
    corr.measure = false;
    if (canSeekLocally(ms)) {
      // Saut direct dans le média : on vise un peu plus loin pour compenser
      // le temps de reprise, appris lors des sauts précédents.
      const target = ms + (playing ? corr.seekLead : 0);
      if (playing) arm('seek');
      video.currentTime = (useRemux ? target - remuxOffset : target) / 1000;
      return;
    }
    const t = (ms - remuxOffset) / 1000;
    // Flux en cours de chargement : on attend qu'il arrive plutôt que de relancer.
    if (t >= 0 && t < 30 && now() - remuxLoadedAt < 6000) return;
    loadRemux(ms + 1500);
  }

  video.addEventListener('error', () => {
    if (localUrl) { showLocalError(); return; }
    if (!video.getAttribute('src')) return; // source retirée volontairement
    if (!useRemux && !staticCopy) {
      useRemux = true;
      showMessage('Format non lu directement : conversion à la volée…', 4000);
      loadRemux(expected());
    } else if (video.error && video.error.code === 4) {
      if (!h264Mode && requestH264('refusé')) return;
      showUndecodable('le flux a été refusé');
    } else if (recoveries >= 5) {
      showUndecodable('le flux ne peut pas être lu');
    } else {
      recoverStall('error');
    }
  });
  ['playing', 'seeked'].forEach((ev) => video.addEventListener(ev, () => {
    if (!video.paused) corr.flowingAt = now();
  }));
  video.addEventListener('loadedmetadata', () => {
    if (!durationMs && isFinite(video.duration)) durationMs = video.duration * 1000;
  });

  // ---------- Correction douce ----------
  function setRate(r) { if (Math.abs(video.playbackRate - r) > 1e-6) video.playbackRate = r; }

  function correct() {
    if (!state || clock.samples.length < 3 || !video.src || loading) return;
    const exp = expected();
    const drift = localPos() - exp;
    corr.drift = drift;
    if (state.playing && video.paused) {
      // En avance : on attend, en démarrant un peu tôt (délai de démarrage appris).
      if (corr.holdUntil) return; // pause exacte en cours (voir plus bas)
      if (drift > Math.max(DEADBAND, corr.startLead) && drift < 10000) return;
      if ((drift < -DEADBAND || drift >= 10000) && now() - corr.lastSeekAt > COOLDOWN) seekTo(exp);
      // Le démarrage prend du temps : on mesurera l'écart une fois lancé.
      arm('start');
      corr.lastSeekAt = now();
      video.play().then(() => { $('unlock').hidden = true; unlockWanted = false; })
        .catch(() => { $('unlock').hidden = false; unlockWanted = true; });
      return;
    }
    if (!state.playing && !video.paused && !frameProbeBusy) video.pause();
    if (!state.playing && video.paused && frameProbeWanted) showFrameIfPaused();
    if (video.readyState < 2 || video.seeking) return;
    if (now() - corr.lastSeekAt < COOLDOWN) return;
    const abs = Math.abs(drift);
    if (!state.playing) {
      corr.correcting = false;
      setRate(1);
      // Flux réemballé à l'arrêt : pas de rechargement pour un petit écart.
      if (abs >= DEADBAND && (!useRemux || canSeekLocally(exp) || abs > 10000)) seekTo(exp);
      return;
    }
    if (corr.measure && (corr.flowingAt < corr.armedAt || now() - corr.flowingAt < 400)) {
      if (now() - corr.armedAt < 8000) return; // on attend que l'image reparte
      corr.measure = false;
    }
    if (corr.measure) {
      // Premier écart mesuré après un saut : on apprend le délai du saut et,
      // s'il reste un écart net, on refait un saut (3 fois max) plutôt que
      // d'attendre de longues secondes de correction à ±2 %.
      corr.measure = false;
      log('measure ' + corr.kind + ' drift=' + Math.round(drift));
      const learn = (v) => Math.min(1500, Math.max(0, v - drift * 0.9));
      if (corr.kind === 'seek') corr.seekLead = learn(corr.seekLead);
      else corr.startLead = learn(corr.startLead);
      if (abs > 120 && abs <= SEEK && corr.fastSeeks < 3) {
        if (canFastSeek(exp)) { corr.fastSeeks++; seekTo(exp); return; }
        if (useRemux && drift > 0) {
          // Flux réemballé en avance (démarrage plus rapide que prévu) : une
          // courte pause exacte plutôt que 40 s de correction à -2 %.
          corr.fastSeeks++;
          log('hold ' + Math.round(drift));
          corr.holdUntil = now() + drift;
          video.pause();
          setTimeout(() => {
            corr.holdUntil = 0;
            if (!state || !state.playing) return;
            arm('start');
            corr.lastSeekAt = now();
            video.play().catch(() => { $('unlock').hidden = false; unlockWanted = true; });
          }, drift);
          return;
        }
      }
      corr.fastSeeks = 0;
    }
    if (abs > SEEK) { seekTo(exp); return; }
    if (corr.correcting) {
      if (abs <= RELEASE) { corr.correcting = false; setRate(1); }
      else setRate(drift > 0 ? 1 - RATE : 1 + RATE);
    } else if (abs >= DEADBAND) {
      corr.correcting = true;
      setRate(drift > 0 ? 1 - RATE : 1 + RATE);
    }
  }

  // ---------- Interface ----------
  const fmt = (ms) => {
    const s = Math.max(0, Math.floor(ms / 1000));
    const h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60, ss = s % 60;
    const two = (n) => String(n).padStart(2, '0');
    return h ? h + ':' + two(m) + ':' + two(ss) : two(m) + ':' + two(ss);
  };
  function render() {
    const connected = ws && ws.readyState === 1 && hello;
    const pos = state ? expected() : 0;
    $('play').textContent = state && state.playing ? '❚❚' : '▶';
    $('time').textContent = fmt(pos);
    $('duration').textContent = durationMs ? fmt(durationMs) : '--:--';
    if (!seeking && durationMs) $('seek').value = Math.round((pos / durationMs) * 1000);
    if (connected) {
      const parts = ['Connecté à ' + (hello.name || 'l\'hôte')];
      if (corr.drift !== null) parts.push('écart ' + Math.round(corr.drift) + ' ms');
      if (corr.correcting) parts.push('correction ' + Math.round(video.playbackRate * 100) + ' %');
      if (clock.rtt !== null) parts.push('RTT ' + Math.round(clock.rtt) + ' ms');
      if (localUrl) parts.push('fichier local');
      else if (staticCopy) parts.push('copie stable');
      else if (useRemux) parts.push('conversion MP4');
      $('status').textContent = parts.join(' · ');
    }
  }

  $('play').onclick = () => {
    if (!state) return;
    video.play().catch(() => {}); // geste utilisateur : débloque le son
    cmd(state.playing ? 'pause' : 'play');
  };
  $('back').onclick = () => cmd('seek', Math.max(0, expected() - 10000));
  $('fwd').onclick = () => cmd('seek', expected() + 10000);
  $('seek').addEventListener('input', () => { seeking = true; });
  $('seek').addEventListener('change', (e) => {
    seeking = false;
    if (durationMs) cmd('seek', (e.target.value / 1000) * durationMs);
  });
  // Le bouton ne servait qu'à autoriser la lecture (politique autoplay) :
  // si l'hôte était en pause, la page remettait aussitôt la vidéo en pause et,
  // si le flux était rechargé (position en retard), play() était interrompu :
  // le bouton restait affiché et rien ne semblait se passer. Désormais le
  // toucher débloque la lecture pour de bon (voir unlockPlayback).
  $('unlock').onclick = () => unlockPlayback();
  $('full').onclick = () => {
    const el = $('stage');
    if (document.fullscreenElement) document.exitFullscreen();
    else if (el.requestFullscreen) el.requestFullscreen();
    else if (video.webkitEnterFullscreen) video.webkitEnterFullscreen();
  };

  // Exposé pour les tests automatisés (Chrome headless).
  window.synchroFilm = { clock, corr, trace, get state() { return state; }, get drift() { return corr.drift; },
    get safari() { return SAFARI; }, get subs() { return subs; },
    subtitleCues() {
      const t = video.querySelector('track');
      if (!t || !t.track.cues) return null;
      return Array.from(t.track.cues).map((c) => ({ start: c.startTime, end: c.endTime, text: c.text, mode: t.track.mode }));
    }, get useRemux() { return useRemux; }, get remuxOffset() { return remuxOffset; },
    get local() { return localFile ? { name: localFile.name, size: localFile.size } : null; },
    get staticCopy() { return staticCopy; }, get h264Mode() { return h264Mode; }, get staticSkipped() { return staticSkipped; }, get originalUndecodable() { return originalUndecodable; }, get recoveries() { return recoveries; }, get videoCodec() { return videoCodec; }, get undecodable() { return undecodableShown; }, get userUnlocked() { return userUnlocked; }, get frameProbes() { return frameProbes; }, get frameProbeBusy() { return frameProbeBusy; },
    recoverStall, useLocalFile, backToStream, video, cmd };


  // ---------- v0.8.1 : conversion en H.264 si le navigateur ne décode pas ----------
  // h264Mode : la page demande à l'hôte le flux réencodé en H.264 8 bits.
  let h264Mode = false, staticSkipped = false, originalUndecodable = false, h264Failed = false;
  const h264Q = () => (h264Mode ? '&h264=1' : '');

  // Types MIME à tester pour le codec annoncé par l'hôte. Le profil exact
  // n'est pas connu (le sondage de l'hôte ne le donne pas) : on teste les
  // profils usuels, et la détection réactive (aucune image décodée) couvre
  // les cas particuliers comme H.264 High 10 bits.
  function mimeCandidates(codec) {
    const c = (codec || '').toLowerCase();
    if (c === 'hevc' || c === 'h265') return ['video/mp4; codecs="hvc1.1.6.L93.B0"', 'video/mp4; codecs="hev1.1.6.L93.B0"'];
    if (c === 'h264') return ['video/mp4; codecs="avc1.640028"', 'video/mp4; codecs="avc1.4D401E"'];
    if (c === 'vp9') return ['video/webm; codecs="vp9"', 'video/mp4; codecs="vp09.00.10.08"'];
    if (c === 'av1') return ['video/mp4; codecs="av01.0.04M.08"'];
    if (c === 'vp8') return ['video/webm; codecs="vp8"'];
    if (c === 'mpeg4') return ['video/mp4; codecs="mp4v.20.9"'];
    return [];
  }
  // true = sait lire, false = ne sait pas, null = inconnu.
  function browserCanDecode(codec) {
    const mimes = mimeCandidates(codec);
    if (!mimes.length) return null;
    let answered = false;
    for (const m of mimes) {
      const a = (video.canPlayType && video.canPlayType(m)) || '';
      let b = '';
      try { if (window.MediaSource && MediaSource.isTypeSupported) b = MediaSource.isTypeSupported(m) ? 'yes' : ''; } catch (e) {}
      if (a === 'probably' || a === 'maybe' || b === 'yes') return true;
      if (a === '') answered = true;
    }
    return answered ? false : null;
  }
  function hostCanTranscode() {
    // Ancien hôte sans conversion : champ absent.
    return !!(remuxInfo && remuxInfo.h264) && !h264Failed;
  }
  // Renvoie true si le mode H.264 vient d'être activé.
  function proactiveCodecCheck() {
    if (h264Mode || localUrl || staticCopy || !remuxInfo) return false;
    const can = browserCanDecode(remuxInfo.videoCodec);
    if (can !== false) return false;
    originalUndecodable = true;
    log('codec ' + remuxInfo.videoCodec + ' not supported');
    if (!hostCanTranscode()) {
      if (remuxInfo.h264 === false) showUndecodable('l\'hôte ne peut pas convertir en H.264');
      return false;
    }
    h264Mode = true;
    return true;
  }
  // Demande le flux converti en H.264 à partir de la position actuelle.
  function requestH264(reason) {
    if (h264Mode || localUrl) return false;
    if (!hostCanTranscode()) {
      if (remuxInfo && remuxInfo.h264 === false) {
        originalUndecodable = true;
        showUndecodable('l\'hôte ne peut pas convertir en H.264');
        return true;
      }
      return false;
    }
    originalUndecodable = true;
    h264Mode = true;
    undecodableSince = 0;
    log('h264 request ' + (reason || ''));
    showMessage('Conversion de la vidéo en H.264…', 8000);
    const t = Math.max(0, expected());
    staticCopy = false; // quitter la copie statique (codec d'origine) le cas échéant
    useRemux = true;
    clearSource();
    loadRemux(t).then(() => {
      if (state && state.playing) {
        video.play().then(() => { $('unlock').hidden = true; unlockWanted = false; })
          .catch(() => { $('unlock').hidden = false; unlockWanted = true; });
      } else if (userUnlocked) {
        showFrameIfPaused();
      }
    });
    return true;
  }

  // ---------- v0.8.1 : bouton « Toucher pour démarrer » et vidéo non décodée ----------
  // userUnlocked : l'utilisateur a touché la page (lecture autorisée ensuite).
  // unlockWanted : la lecture automatique a été refusée, le bouton est proposé.
  let userUnlocked = false, unlockWanted = false, frameProbeWanted = false;
  const unlockBtn = $('unlock');

  function unlockPlayback() {
    userUnlocked = true;
    unlockWanted = false;
    frameProbeWanted = true;
    frameProbeTries = 0;
    log('unlock');
    // Appel dans le geste lui-même : c'est ce qui autorise la lecture.
    const p = video.play();
    if (p && p.catch) p.catch((e) => log('unlock play ' + (e && e.name)));
    // Hôte en pause : la vidéo sera remise en pause par la synchro, mais
    // l'image doit apparaître (et la position rattraper celle de l'hôte).
    setTimeout(() => { unlockBtn.hidden = true; correct(); showFrameIfPaused(); checkUndecodable(); }, 50);
    setTimeout(() => { correct(); showFrameIfPaused(); }, 1200);
  }

  // Hôte en pause et vidéo en pause : certains navigateurs (mobiles) ne
  // décodent pas l'image d'une vidéo jamais lue ou rechargée. Une lecture
  // très brève, autorisée par le toucher précédent, fait apparaître l'image.
  let frameProbeBusy = false, frameProbeGen = 0, frameProbes = 0, frameProbeTries = 0;
  function showFrameIfPaused() {
    if (!frameProbeWanted || frameProbeBusy || !state || state.playing) return;
    if (frameProbeTries >= 3) { frameProbeWanted = false; return; }
    if (!video.paused || !video.getAttribute('src') || loading) return;
    if (video.readyState < 2) { video.addEventListener('loadeddata', showFrameIfPaused, { once: true }); return; }
    if (video.videoWidth === 0 && video.readyState >= 2 && undecodableShown) { frameProbeWanted = false; return; }
    frameProbeBusy = true;
    frameProbes++;
    frameProbeTries++;
    const gen = ++frameProbeGen;
    const src = video.getAttribute('src');
    let p;
    try { p = video.play(); } catch (e) { frameProbeBusy = false; return; }
    const done = () => {
      if (gen !== frameProbeGen) return;
      frameProbeBusy = false;
      if (state && !state.playing && !video.paused) video.pause();
      // Une image est décodée : inutile de recommencer, sauf rechargement.
      if (video.videoWidth > 0) frameProbeWanted = false;
      checkUndecodable();
    };
    // Filet : si play() ne répond jamais (flux bloqué), on libère la sonde.
    setTimeout(() => { if (gen === frameProbeGen && frameProbeBusy) { frameProbeBusy = false; if (state && !state.playing && !video.paused) video.pause(); } }, 2500);
    if (p && p.then) p.then(() => setTimeout(done, 150), (e) => {
      if (gen !== frameProbeGen) return;
      frameProbeBusy = false;
      log('frame probe ' + (e && e.name));
      // Interrompu par un rechargement du flux : on réessaiera quand il sera prêt.
      if (e && e.name === 'AbortError') video.addEventListener('loadeddata', showFrameIfPaused, { once: true });
    });
    else setTimeout(done, 150);
  }
  video.addEventListener('emptied', () => { if (userUnlocked) { frameProbeWanted = true; frameProbeTries = 0; } });

  // Vidéo non décodée (HEVC/H.265, H.264 10 bits…) : le son avance, l'image
  // reste noire et aucune erreur n'est signalée par le navigateur.
  let undecodableShown = false, undecodableSince = 0;
  function codecLabel() {
    const c = (videoCodec || '').toLowerCase();
    if (c === 'hevc' || c === 'h265') return 'HEVC/H.265';
    if (c === 'h264') return 'H.264';
    return c ? c.toUpperCase() : '';
  }
  function showUndecodable(reason) {
    if (undecodableShown || localUrl) return;
    undecodableShown = true;
    const codec = codecLabel();
    showMessage('Pas d\'image : ce navigateur ne décode pas la vidéo de ce film'
      + (codec ? ' (codec ' + codec + ')' : '') + '. Le son et la synchronisation '
      + 'continuent, mais l\'image reste noire. Essayez un navigateur ou un appareil '
      + 'qui lit ce codec (Chrome, Edge ou Safari récents), l\'app (mode 1 ou 2), '
      + 'ou un film en H.264 8 bits.' + (reason ? ' [' + reason + ']' : ''));
    log('undecodable ' + (reason || ''));
  }
  function checkUndecodable() {
    if (undecodableShown || localUrl || !video.getAttribute('src') || loading) return;
    if (video.readyState < 1) return;
    // Piste vidéo présente mais aucune image décodée : videoWidth reste 0.
    const noPicture = video.videoWidth === 0;
    if (!noPicture) { undecodableSince = 0; return; }
    // Laisser le temps au flux d'arriver ; en pause, seulement après un toucher
    // (avant, le navigateur peut ne pas avoir encore décodé d'image).
    if (video.paused && !userUnlocked) return;
    if (!undecodableSince) { undecodableSince = now(); return; }
    if (now() - undecodableSince < 2500) return;
    const tracks = video.videoTracks;
    if (tracks && tracks.length === 0 && video.readyState >= 2 && !videoCodec) return;
    if (!h264Mode && requestH264('aucune image')) return;
    showUndecodable(h264Mode ? 'conversion H.264 sans image' : '');
  }
  video.addEventListener('loadedmetadata', () => { undecodableSince = 0; setTimeout(checkUndecodable, 1500); });
  video.addEventListener('resize', () => { if (video.videoWidth > 0) undecodableSince = 0; });

  // Surveillance des gels : si l'hôte lit mais l'image n'avance plus
  // (flux remuxé coupé, onglet réveillé, TCP fermé), on relance le flux
  // au lieu de rester bloqué sur la dernière image (« plus de signal »).
  let lastMediaT = 0, lastMediaAt = now(), lastRecoverAt = -1e9, recoveries = 0, everPlayed = false;
  function recoverStall(reason) {
    if (localUrl) return;
    if (now() - lastRecoverAt < 4000 || loading) return;
    lastRecoverAt = now();
    recoveries++;
    log('stall ' + reason + ' t=' + (video.currentTime || 0).toFixed(2));
    showMessage('Flux interrompu, reconnexion…', 4000);
    lastMediaAt = now();
    if (staticCopy) {
      const t = expected();
      const src = '/download' + q() + '&r=' + recoveries;
      video.src = src;
      const go = () => {
        video.removeEventListener('loadedmetadata', go);
        if (t > 0) video.currentTime = t / 1000;
        if (state && state.playing) video.play().catch(() => {});
      };
      video.addEventListener('loadedmetadata', go);
      return;
    }
    if (hello) {
      if (staticCopy && h264Mode) { staticCopy = false; useRemux = true; }
      loadRemux(expected());
    }
  }
  function stallWatch() {
    if (!hello || !state || loading || corr.holdUntil || localUrl) return;
    if (document.hidden) { lastMediaAt = now(); return; }
    // Le remux met souvent 2–6 s à produire la première image : ce n'est pas un gel.
    const t = video.currentTime || 0;
    const moving = Math.abs(t - lastMediaT) > 0.04 && !video.paused;
    if (moving) { lastMediaT = t; lastMediaAt = now(); everPlayed = true; return; }
    if (!state.playing) { lastMediaAt = now(); return; }
    if (video.seeking || ($('unlock') && !$('unlock').hidden)) { lastMediaAt = now(); return; }
    // En avance sur l'hôte : on est censés attendre (pas un gel).
    if (corr.drift != null && corr.drift > 200) { lastMediaAt = now(); return; }
    // Tant que l'image n'a jamais avancé, c'est un démarrage, pas un gel.
    if (!everPlayed) { lastMediaAt = now(); return; }
    if (now() - lastMediaAt > 2500) recoverStall('frozen ' + Math.round(now() - lastMediaAt) + 'ms');
  }
  // Démarrage jamais abouti alors que l'hôte lit et que la lecture est
  // autorisée : le flux est relancé (la surveillance des gels l'ignorait).
  let neverStartedAt = 0;
  function startWatch() {
    checkUndecodable();
    if (!hello || !state || loading || localUrl || document.hidden) { neverStartedAt = 0; return; }
    if (!state.playing || everPlayed || !video.paused || unlockWanted || !video.getAttribute('src')) { neverStartedAt = 0; return; }
    if (!neverStartedAt) { neverStartedAt = now(); return; }
    if (now() - neverStartedAt > 8000) { neverStartedAt = 0; recoverStall('never started'); }
  }
  // « waiting » se produit à chaque saut : on ne relance pas le flux pour ça.
  video.addEventListener('stalled', () => {
    if (state && state.playing && everPlayed) stallWatch();
  });

  setInterval(() => { correct(); render(); stallWatch(); startWatch(); }, 250);
  connect();
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden && state && state.playing) {
      // Réveil d'onglet / téléphone : le flux HTTP a souvent été tué.
      setTimeout(() => stallWatch(), 400);
    }
  });
})();
