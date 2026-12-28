// Rendering: status bar, role badge, take-control button, media toggles, overlays, toasts,
// insecure-context banner, and the video-stall detector. Pure DOM; reads state, never owns it.

const $ = (id) => document.getElementById(id);

export function getElements() {
  return {
    congress: $('congress'),
    congressStatus: $('congress-status'),
    messageForm: $('message-form'),
    displayText: $('display-text'),
    clearText: $('clear-text'),
    showText: $('message-form').querySelector('[type=submit]'),
    shareCamera: $('share-camera'),
    remoteVideo: $('remote-video'),
    selfView: $('self-view'),
    videoMsg: $('video-msg'),
    videoMsgTitle: $('video-msg-title'),
    videoMsgDetail: $('video-msg-detail'),
    tapToPlay: $('tap-to-play'),
    stall: $('stall'),
    banner: $('banner'),
    estopBanner: $('estop-banner'),
    toasts: $('toasts'),
    overlay: $('connect-overlay'),
    form: $('connect-form'),
    connectInsecure: $('connect-insecure'),
    connectError: $('connect-error'),
    connectBtn: $('btn-connect'),
    notice: $('notice-overlay'),
    noticeTitle: $('notice-title'),
    noticeText: $('notice-text'),
    btnReconnect: $('btn-reconnect'),
    driveHint: $('drive-hint'),
    inName: $('in-name'),
    inCode: $('in-code'),
    inSendCam: $('in-send-cam'),
    inSendMic: $('in-send-mic'),
    btnControl: $('btn-control'),
    btnMic: $('btn-mic'),
    btnCam: $('btn-cam'),
    btnSound: $('btn-sound'),
    btnBoost: $('btn-boost'),
    btnFullscreen: $('btn-fullscreen'),
    joystick: $('joystick'),
    rotateLeft: $('btn-rotate-left'),
    rotateRight: $('btn-rotate-right'),
    poleUp: $('btn-pole-up'),
    poleDown: $('btn-pole-down'),
    park: $('btn-park'),
    stand: $('btn-stand'),
    estop: $('btn-estop'),
    st: {
      conn: $('st-conn'),
      role: $('st-role'),
      robot: $('st-robot'),
      battery: $('st-battery'),
      kick: $('st-kick'),
      pole: $('st-pole'),
      ipad: $('st-ipad'),
      rtt: $('st-rtt'),
      clients: $('st-clients'),
    },
  };
}

const known = (v) => typeof v === 'number' && Number.isFinite(v);
const pct = (v) => (known(v) ? `${Math.round(v * 100)}%` : '–');

const TOAST_DEDUPE_MS = 3000;
/** How long the E-STOP banner stays up at least (it also stays while input is still held). */
export const ESTOP_BANNER_MS = 4000;
const LOCAL_PAD_ID = 'local-ipad';

const KICKSTAND_TEXT = {
  deployed: 'Parked',
  retracted: 'Standing',
  deploying: 'Parking…',
  retracting: 'Standing up…',
  unknown: 'Kickstand ?',
};

const THERMAL_TONE = { nominal: '', fair: 'warn', serious: 'bad', critical: 'bad' };

function chip(el, text, tone = '', title) {
  const v = el.querySelector('.v');
  if (v && v.textContent !== text) v.textContent = text;
  if (tone) el.dataset.tone = tone;
  else delete el.dataset.tone;
  if (title !== undefined) el.title = title;
}

function setIcon(btn, id) {
  const use = btn.querySelector('use');
  if (use && use.getAttribute('href') !== `#${id}`) use.setAttribute('href', `#${id}`);
}

export function httpsURL(code) {
  const hash = code ? `#code=${encodeURIComponent(code)}` : '';
  return `https://${location.hostname}:8443${location.pathname}${hash}`;
}

/** The server certificate (DER), served by the plain HTTP listener. */
export function certURL() {
  return location.protocol === 'http:' ? `${location.origin}/cert` : `http://${location.hostname}:8080/cert`;
}

const link = (href, text) => Object.assign(document.createElement('a'), { href, textContent: text });
const text = (t) => document.createTextNode(t);

/** "Open https://host:8443/ … or install the certificate": shared by the overlay and the banner. */
function secureLinks(code, audioEnabled) {
  const url = httpsURL(code);
  return [
    text(audioEnabled ? 'To share your camera or microphone, open ' : 'To share your camera, open '),
    link(url, url.split('#')[0]),
    text(' and accept the certificate warning. If that page won\'t connect on iOS, '),
    link(certURL(), 'install the robot\'s certificate'),
    text(' and trust it first.'),
  ];
}

export function createUI(els) {
  const recentToasts = new Map();   // text → { at, el, timer }

  function scheduleOut(entry, ms) {
    clearTimeout(entry.timer);
    entry.timer = setTimeout(() => {
      entry.el.classList.add('out');
      setTimeout(() => entry.el.remove(), 350);
    }, ms);
  }

  function toast(message, kind = 'info', ms = 3500) {
    const now = performance.now();
    const prev = recentToasts.get(message);
    // Identical messages within 3 s (e.g. robot_disconnected, which the server repeats up to
    // once a second) don't stack: the one on screen just stays up longer.
    if (prev && now - prev.at < TOAST_DEDUPE_MS) {
      if (prev.el.isConnected && !prev.el.classList.contains('out')) {
        prev.at = now;
        scheduleOut(prev, ms);
      }
      return;
    }
    if (recentToasts.size > 50) {
      for (const [k, v] of recentToasts) if (now - v.at >= TOAST_DEDUPE_MS) recentToasts.delete(k);
    }
    const el = document.createElement('div');
    el.className = 'toast';
    el.dataset.kind = kind;
    el.textContent = message;
    els.toasts.append(el);
    while (els.toasts.children.length > 4) els.toasts.firstChild.remove();
    const entry = { at: now, el, timer: 0 };
    recentToasts.set(message, entry);
    scheduleOut(entry, ms);
  }

  function renderConnection(s) {
    const map = {
      idle: ['Offline', 'bad'],
      connecting: ['Connecting…', 'warn'],
      open: ['Joining…', 'warn'],
      joined: ['Connected', 'good'],
      closed: ['Disconnected', 'bad'],
      waiting: [`Reconnecting${s.retryInMs ? ` in ${Math.ceil(s.retryInMs / 1000)} s` : '…'}`, 'warn'],
      stopped: ['Disconnected', 'bad'],
    };
    let [label, tone] = map[s.conn] ?? ['–', ''];
    if (s.conn !== 'joined' && s.serverStopped) label = 'Robot session ended';
    if (s.conn === 'stopped' && s.replaced) label = 'Opened elsewhere';
    chip(els.st.conn, label, tone);
  }

  function renderStatus(s) {
    const st = s.status;
    const robot = st?.robot;
    const ipad = st?.ipad;
    const session = st?.session;

    if (!robot) chip(els.st.robot, '–', '');
    else chip(els.st.robot, robot.connected ? 'Robot' : 'Robot offline', robot.connected ? 'good' : 'bad',
      [robot.firmware && `Firmware ${robot.firmware}`, robot.serial && `Serial ${robot.serial}`]
        .filter(Boolean).join(' · ') || 'Robot base');

    const battLow = typeof robot?.battery === 'number' && robot.battery < 0.15;
    chip(els.st.battery, robot?.fullyCharged ? 'Full' : pct(robot?.battery), battLow ? 'bad' : '');
    els.st.battery.querySelector('.bolt').hidden = !robot?.charging;

    chip(els.st.kick, robot ? (KICKSTAND_TEXT[robot.kickstand] ?? KICKSTAND_TEXT.unknown) : '–');
    chip(els.st.pole, pct(robot?.poleHeight));

    // iPad battery is null when unknown (simulator, monitoring off): show only what's known,
    // and hide the chip when that's nothing.
    const hot = ipad?.thermal && ipad.thermal !== 'nominal' ? ipad.thermal : '';
    els.st.ipad.hidden = !!ipad && !known(ipad.battery) && !hot;
    if (!ipad) chip(els.st.ipad, '–');
    else {
      const label = [known(ipad.battery) && pct(ipad.battery), hot].filter(Boolean).join(' · ');
      chip(els.st.ipad, label || '–', THERMAL_TONE[ipad.thermal] ?? '',
        `Display battery ${known(ipad.battery) ? pct(ipad.battery) : 'unknown'}, thermal ${ipad.thermal ?? 'unknown'}`);
      els.st.ipad.querySelector('.bolt').hidden = !ipad.charging || !known(ipad.battery);
    }

    if (s.rtt == null || s.conn !== 'joined') chip(els.st.rtt, '–');
    else {
      const ms = Math.round(s.rtt);
      chip(els.st.rtt, ms < 1 ? '<1 ms' : `${ms} ms`, ms > 300 ? 'bad' : ms > 120 ? 'warn' : '');
    }

    chip(els.st.clients, session ? String(session.clients) : '–', '',
      session ? `${session.clients} connected, ${session.mediaPeers} with media` : 'Connected browsers');
  }

  function renderRole(s) {
    const joined = s.conn === 'joined';
    const role = joined ? s.role : null;
    els.st.role.hidden = !role;
    if (role) {
      els.st.role.dataset.role = role;
      const who = s.driverId === LOCAL_PAD_ID ? 'Local operator' : (s.driverName || 'someone');
      const otherDriver = role === 'viewer' && s.driverId ? ` · ${who} driving` : '';
      els.st.role.textContent = role === 'driver' ? 'Driver' : `Viewer${otherDriver}`;
    }
    els.btnControl.hidden = !joined;
    if (joined) {
      const driver = role === 'driver';
      els.btnControl.textContent = driver ? 'Release' : 'Take control';
      els.btnControl.classList.toggle('secondary', driver);
      els.btnControl.setAttribute('aria-label', driver ? 'Release driving control' : 'Take driving control');
    }
  }

  function renderMediaButtons(s) {
    const audio = s.localStream?.getAudioTracks()[0];
    const video = s.localStream?.getVideoTracks()[0];
    const micOn = !!audio && audio.enabled;
    const camOn = !!video && video.enabled;
    const canCapture = s.canCapture;

    els.btnMic.setAttribute('aria-pressed', String(micOn));
    els.btnMic.setAttribute('aria-label', micOn ? 'Mute microphone' : 'Unmute microphone');
    els.btnMic.hidden = !canCapture || !s.audioEnabled;
    setIcon(els.btnMic, micOn ? 'i-mic' : 'i-mic-off');

    els.btnCam.setAttribute('aria-pressed', String(camOn));
    els.btnCam.setAttribute('aria-label', camOn ? 'Turn camera off' : 'Turn camera on');
    els.btnCam.hidden = !canCapture || s.congressMode;
    els.btnMic.disabled = els.btnMic.hidden || (s.acquiring && audio?.readyState !== 'live');
    els.btnCam.disabled = els.shareCamera.disabled = s.acquiring && video?.readyState !== 'live';
    els.shareCamera.hidden = !canCapture;
    els.shareCamera.textContent = camOn ? 'Return to text' : 'Use my camera';
    setIcon(els.btnCam, camOn ? 'i-cam' : 'i-cam-off');

    const soundOn = !s.remoteMuted;
    els.btnSound.hidden = els.btnSound.disabled = !s.audioEnabled;
    els.btnSound.setAttribute('aria-pressed', String(soundOn));
    els.btnSound.setAttribute('aria-label', soundOn ? 'Mute robot sound' : 'Unmute robot sound');
    els.btnSound.classList.toggle('attention', !!s.autoplayMuted);
    setIcon(els.btnSound, soundOn ? 'i-vol' : 'i-vol-off');

    els.btnBoost.setAttribute('aria-pressed', String(!!s.boost));

    const fsSupported = !!(document.fullscreenEnabled || document.webkitFullscreenEnabled);
    els.btnFullscreen.hidden = !fsSupported;
    const isFs = !!(document.fullscreenElement || document.webkitFullscreenElement);
    setIcon(els.btnFullscreen, isFs ? 'i-shrink' : 'i-expand');
    els.btnFullscreen.setAttribute('aria-label', isFs ? 'Exit full screen' : 'Full screen');

    els.selfView.hidden = !camOn;
  }

  function renderVideo(s) {
    let title = '';
    let detail = '';
    if (s.conn === 'stopped' && s.replaced) {
      title = 'Opened elsewhere';
    } else if (s.joinedOnce && s.serverStopped && s.conn !== 'joined') {
      title = 'Robot session ended';
      detail = 'Reconnecting to the robot…';
    } else if (s.conn === 'joined' || s.conn === 'waiting' || s.conn === 'closed') {
      switch (s.media) {
        case 'idle':
          if (s.acquiring) title = 'Waiting for media permission…';
          break;
        case 'negotiating':
        case 'connecting':
          title = 'Connecting video…';
          break;
        case 'reconnecting':
          title = 'Reconnecting video…';
          detail = s.mediaDetail;
          break;
        case 'unavailable':
          title = 'Video unavailable';
          detail = s.mediaDetail;
          break;
        case 'full':
          title = 'Video unavailable';
          detail = s.mediaDetail;
          break;
        case 'failed':
          title = 'Video failed';
          detail = s.mediaDetail;
          break;
        case 'connected':
          if (!s.hasRemoteVideo) title = 'Waiting for the robot camera…';
          break;
        default:
          break;
      }
      if (s.conn !== 'joined') {
        title = 'Connection lost';
        detail = 'Reconnecting to the robot…';
      }
    }
    // Keep the focused editor mounted during a retry. Typing must never become driving.
    const joined = s.conn === 'joined';
    const congress = s.congressMode && s.joinedOnce;
    const driver = s.role === 'driver';
    els.clearText.disabled = els.showText.disabled = !joined || !driver;
    if (!joined || !driver) els.shareCamera.disabled = true;
    els.congress.hidden = !congress;
    // On takeover, keep typing (including Space) inside the cleared field until blur.
    els.displayText.readOnly = !driver;
    els.messageForm.hidden = !driver && document.activeElement !== els.displayText;
    if (congress) {
      const problem = ['failed', 'unavailable', 'full', 'reconnecting'].includes(s.media);
      els.congressStatus.textContent = !joined ? 'Reconnecting…'
        : s.acquiring === 'video' ? 'Waiting for camera permission…'
        : s.acquiring === 'audio' ? 'Waiting for microphone permission…'
        : problem ? 'Media unavailable. Controls still work.'
        : s.role !== 'driver' ? 'Take control to post a message.'
        : s.localStream?.getVideoTracks().length ? 'Sharing your camera' : 'Drive without video';
    }
    els.remoteVideo.hidden = s.congressMode;
    $('stage').setAttribute('aria-label', s.congressMode ? 'Congress mode' : 'Robot camera');
    els.tapToPlay.textContent = s.congressMode ? 'Tap for audio' : 'Tap to start video';
    els.videoMsg.hidden = congress || !title;
    els.videoMsgTitle.textContent = title;
    els.videoMsgDetail.textContent = detail;
    els.videoMsgDetail.hidden = !detail;
    els.tapToPlay.disabled = !s.audioEnabled;
    els.tapToPlay.hidden = !s.needsTapToPlay || els.tapToPlay.disabled;
    els.stall.hidden = s.congressMode || !s.videoStalled;
  }

  function renderBanner(s) {
    // An HTTPS page that never got through: likely a clicked-through certificate that the
    // browser still refuses for WebSockets (iOS Safari does this).
    const secureStuck = location.protocol === 'https:' && !s.joinedOnce && !s.showConnect
      && s.failedAttempts >= 2 && s.conn !== 'joined' && s.conn !== 'stopped';
    if (secureStuck) {
      const plain = `http://${location.hostname}:8080/`;
      els.banner.hidden = false;
      els.banner.replaceChildren(
        text('Can\'t reach the robot over the secure connection. If you clicked through a certificate warning, '),
        link(certURL(), 'install the robot\'s certificate'),
        text(' and trust it on iOS under Settings › General › About › Certificate Trust Settings, or open '),
        link(plain, plain),
        text(!s.congressMode ? ' to watch and drive without sending your camera.'
          : s.audioEnabled ? ' to listen and drive.' : ' to drive.'),
      );
    } else if (s.insecureReason && s.joinedOnce) {
      els.banner.hidden = false;
      els.banner.replaceChildren(text(`${s.insecureReason} `));
      if (!window.isSecureContext) els.banner.append(...secureLinks(s.code, s.audioEnabled));
    } else {
      els.banner.hidden = true;
    }
  }

  // "E-STOP by X": at least a few seconds, and as long as the driver still holds input.
  function renderEStop(s) {
    const e = s.estop;
    const driver = s.role === 'driver';
    const held = driver && s.needsNeutral;
    const recent = e && performance.now() - e.at < ESTOP_BANNER_MS;
    const show = s.conn === 'joined' && (held || recent);
    els.estopBanner.hidden = !show;
    if (!show) return;
    const prefix = recent ? `E-STOP by ${e.who}. ` : '';
    const text = prefix + (held
      ? 'Release the controls. If already released, tap the same controls again.'
      : driver ? 'The robot stopped. Drive again when ready.' : 'The robot stopped.');
    if (els.estopBanner.textContent !== text) els.estopBanner.textContent = text;
  }

  function renderDriveHint(s) {
    const robot = s.status?.robot;
    let hint = '';
    let tone = '';
    if (s.rotationPaused) {
      hint = 'Rotation paused. Tap the lit arrow to cancel auto-resume.';
    } else if (s.conn === 'joined' && robot) {
      if (!robot.connected) {
        hint = 'Robot offline: driving is unavailable';
        tone = 'bad';
      } else if (s.keyboardPaused) {
        hint = 'Keyboard controls paused. Click or press Esc to resume.';
      } else if (s.role === 'driver' && robot.kickstand === 'deployed') {
        hint = 'Parked: press Stand to drive';
      }
    }
    els.driveHint.hidden = !hint;
    if (els.driveHint.textContent !== hint) els.driveHint.textContent = hint;
    if (tone) els.driveHint.dataset.tone = tone;
    else delete els.driveHint.dataset.tone;
  }

  function renderNotice(s) {
    const show = s.replaced && s.conn === 'stopped' && !s.showConnect;
    els.notice.hidden = !show;
    if (!show) return;
    els.noticeTitle.textContent = 'Opened elsewhere';
    els.noticeText.textContent = 'This robot was opened in another tab or window, so this one was disconnected. '
      + 'Reconnect here to continue in this tab (the other one will disconnect).';
  }

  function renderOverlay(s) {
    els.overlay.hidden = !s.showConnect;
    els.inSendMic.closest('label').hidden = els.inSendMic.disabled = !s.audioEnabled;
    if (!s.showConnect) return;
    els.inSendCam.closest('label').hidden = s.congressMode !== false;
    $('connect-title').textContent = s.congressMode ? '40C3 · double robot' : 'double robot';
    $('connect-sub').textContent = s.congressMode
      ? 'The robot camera is off. You can drive, post a message or share your camera after joining.'
      : 'If prompted, enter the code shown on the robot display.';
    els.connectBtn.disabled = s.connectBusy;
    els.connectBtn.textContent = s.connectBusy ? 'Connecting…' : 'Connect';
    els.connectError.hidden = !s.connectError;
    els.connectError.textContent = s.connectError ?? '';
    const insecure = !window.isSecureContext;
    els.inSendCam.closest('fieldset').hidden = insecure || !s.audioEnabled;
    els.connectInsecure.hidden = !insecure;
    if (insecure) {
      els.connectInsecure.replaceChildren(
        text(s.audioEnabled ? "This page is insecure. You can't share your camera or microphone. "
          : "This page is insecure. You can't share your camera. "),
        text(!s.congressMode ? 'You can still watch, listen and drive. '
          : s.audioEnabled ? 'You can still listen, drive and post messages. ' : 'You can still drive and post messages. '),
        ...secureLinks(s.code, s.audioEnabled),
      );
    }
  }

  function render(s) {
    document.documentElement.classList.toggle('congress', s.congressMode);
    renderConnection(s);
    renderStatus(s);
    renderRole(s);
    renderMediaButtons(s);
    renderVideo(s);
    renderBanner(s);
    renderEStop(s);
    renderDriveHint(s);
    renderNotice(s);
    renderOverlay(s);
  }

  return { render, toast };
}

/**
 * Watches decoded frames on a <video>. Reports `true` when frames had been arriving and then
 * none came for `timeoutMs`; never reports a stall for a video that hasn't shown a frame yet.
 */
export function createStallDetector(video, onChange, timeoutMs = 1000) {
  let lastFrame = 0;
  let hadVideo = false;
  let hasCurrentFrame = false;
  let stalled = false;
  let rvfcHandle = 0;
  let lastCount = 0;

  const hasRVFC = typeof video.requestVideoFrameCallback === 'function';
  function frameCount() {
    // Firefox can report zero playback-quality frames for a live WebRTC stream.
    if (typeof video.mozPaintedFrames === 'number') return video.mozPaintedFrames;
    const quality = video.getVideoPlaybackQuality?.();
    return quality ? quality.totalVideoFrames - quality.droppedVideoFrames : video.webkitDecodedFrameCount;
  }

  function frame() {
    lastFrame = performance.now();
    hadVideo = true;
    if (!hasCurrentFrame || stalled) {
      hasCurrentFrame = true;
      stalled = false;
      onChange(false);
    }
  }

  function onRVFC() {
    frame();
    rvfcHandle = video.requestVideoFrameCallback(onRVFC);
  }
  if (hasRVFC) rvfcHandle = video.requestVideoFrameCallback(onRVFC);

  const timer = setInterval(() => {
    if (!hasRVFC) {
      // Audio alone can advance currentTime. Count video frames instead.
      const count = frameCount();
      if (count > lastCount && !video.paused && video.videoWidth) frame();
      lastCount = count;
    }
    // Hidden tabs don't render frames; the controls stop driving there anyway.
    if (document.visibilityState === 'hidden') return;
    if (hadVideo && !stalled && performance.now() - lastFrame > timeoutMs) {
      stalled = true;
      onChange(true);
    }
  }, 200);

  return {
    get hasCurrentFrame() { return hasCurrentFrame; },
    /** Forget past frames, e.g. when the server says there's no media. */
    reset() {
      hadVideo = false;
      hasCurrentFrame = false;
      if (stalled) { stalled = false; onChange(false); }
    },
    /** Re-arm after the <video> got a new source. */
    rearm() {
      hasCurrentFrame = false;
      onChange(stalled);
      lastFrame = performance.now();   // give frames a fresh second to show up
      if (!hasRVFC) lastCount = frameCount();
      if (hasRVFC) {
        try { video.cancelVideoFrameCallback(rvfcHandle); } catch { /* ignore */ }
        rvfcHandle = video.requestVideoFrameCallback(onRVFC);
      }
    },
    dispose() {
      clearInterval(timer);
      if (hasRVFC) try { video.cancelVideoFrameCallback(rvfcHandle); } catch { /* ignore */ }
    },
  };
}
