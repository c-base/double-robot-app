// Rendering: status bar, role badge, take-control button, media toggles, overlays, toasts,
// insecure-context banner, and the video-stall detector. Pure DOM; reads state, never owns it.

const $ = (id) => document.getElementById(id);

export function getElements() {
  return {
    remoteVideo: $('remote-video'),
    selfView: $('self-view'),
    videoMsg: $('video-msg'),
    videoMsgTitle: $('video-msg-title'),
    videoMsgDetail: $('video-msg-detail'),
    tapToPlay: $('tap-to-play'),
    stall: $('stall'),
    banner: $('banner'),
    toasts: $('toasts'),
    overlay: $('connect-overlay'),
    form: $('connect-form'),
    connectInsecure: $('connect-insecure'),
    connectError: $('connect-error'),
    connectBtn: $('btn-connect'),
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

const pct = (v) => (typeof v === 'number' && Number.isFinite(v) ? `${Math.round(v * 100)}%` : '–');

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

export function createUI(els) {
  const recentToasts = new Map();

  function toast(text, kind = 'info', ms = 3500) {
    const now = performance.now();
    // Collapse repeats (e.g. not_driver from a burst of messages).
    if (now - (recentToasts.get(text) ?? -1e9) < 2500) return;
    recentToasts.set(text, now);
    const el = document.createElement('div');
    el.className = 'toast';
    el.dataset.kind = kind;
    el.textContent = text;
    els.toasts.append(el);
    while (els.toasts.children.length > 4) els.toasts.firstChild.remove();
    setTimeout(() => {
      el.classList.add('out');
      setTimeout(() => el.remove(), 350);
    }, ms);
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
    const [text, tone] = map[s.conn] ?? ['–', ''];
    chip(els.st.conn, text, tone);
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

    if (!ipad) chip(els.st.ipad, '–');
    else {
      const thermal = ipad.thermal && ipad.thermal !== 'nominal' ? ` · ${ipad.thermal}` : '';
      chip(els.st.ipad, `${pct(ipad.battery)}${thermal}`, THERMAL_TONE[ipad.thermal] ?? '',
        `iPad battery ${pct(ipad.battery)}, thermal ${ipad.thermal ?? 'unknown'}`);
      els.st.ipad.querySelector('.bolt').hidden = !ipad.charging;
    }

    if (s.rtt == null || s.conn !== 'joined') chip(els.st.rtt, '–');
    else {
      const ms = Math.round(s.rtt);
      chip(els.st.rtt, ms < 1 ? '<1 ms' : `${ms} ms`, ms > 300 ? 'bad' : ms > 120 ? 'warn' : '');
    }

    chip(els.st.clients, session ? String(session.clients) : '–', '',
      session ? `${session.clients} connected, ${session.mediaPeers} with video` : 'Connected browsers');
  }

  function renderRole(s) {
    const joined = s.conn === 'joined';
    const role = joined ? s.role : null;
    els.st.role.hidden = !role;
    if (role) {
      els.st.role.dataset.role = role;
      const otherDriver = role === 'viewer' && s.driverId ? ` · ${s.driverName || 'someone'} driving` : '';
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
    els.btnMic.hidden = !canCapture;   // insecure page: nothing to send
    setIcon(els.btnMic, micOn ? 'i-mic' : 'i-mic-off');

    els.btnCam.setAttribute('aria-pressed', String(camOn));
    els.btnCam.setAttribute('aria-label', camOn ? 'Turn camera off' : 'Turn camera on');
    els.btnCam.hidden = !canCapture;
    setIcon(els.btnCam, camOn ? 'i-cam' : 'i-cam-off');

    const soundOn = !s.remoteMuted;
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
    if (s.conn === 'joined' || s.conn === 'waiting' || s.conn === 'closed') {
      switch (s.media) {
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
    els.videoMsg.hidden = !title;
    els.videoMsgTitle.textContent = title;
    els.videoMsgDetail.textContent = detail;
    els.videoMsgDetail.hidden = !detail;
    els.tapToPlay.hidden = !s.needsTapToPlay;
    els.stall.hidden = !s.videoStalled;
  }

  function renderBanner(s) {
    if (s.insecureReason && s.joinedOnce) {
      els.banner.hidden = false;
      els.banner.replaceChildren(
        document.createTextNode(`${s.insecureReason} `),
      );
      if (!window.isSecureContext) {
        const a = document.createElement('a');
        a.href = httpsURL(s.code);
        a.textContent = `Open ${a.href.split('#')[0]}`;
        els.banner.append(a, document.createTextNode(' (accept the certificate warning).'));
      }
    } else {
      els.banner.hidden = true;
    }
  }

  function renderOverlay(s) {
    els.overlay.hidden = !s.showConnect;
    if (!s.showConnect) return;
    els.connectBtn.disabled = s.connectBusy;
    els.connectBtn.textContent = s.connectBusy ? 'Connecting…' : 'Connect';
    els.connectError.hidden = !s.connectError;
    els.connectError.textContent = s.connectError ?? '';
    const insecure = !window.isSecureContext;
    els.connectInsecure.hidden = !insecure;
    if (insecure) {
      const url = httpsURL(s.code);
      els.connectInsecure.replaceChildren(
        document.createTextNode('Not secure: your camera and mic can\'t be sent from this page. You can still watch, listen and drive. For two-way video open '),
        Object.assign(document.createElement('a'), { href: url, textContent: url.split('#')[0] }),
        document.createTextNode(' and accept the certificate warning.'),
      );
      els.inSendCam.closest('fieldset').hidden = true;
    }
  }

  function render(s) {
    renderConnection(s);
    renderStatus(s);
    renderRole(s);
    renderMediaButtons(s);
    renderVideo(s);
    renderBanner(s);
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
  let stalled = false;
  let rvfcHandle = 0;
  let lastTime = -1;

  const hasRVFC = typeof video.requestVideoFrameCallback === 'function';

  function frame() {
    lastFrame = performance.now();
    hadVideo = true;
    if (stalled) { stalled = false; onChange(false); }
  }

  function onRVFC() {
    frame();
    rvfcHandle = video.requestVideoFrameCallback(onRVFC);
  }
  if (hasRVFC) rvfcHandle = video.requestVideoFrameCallback(onRVFC);

  const timer = setInterval(() => {
    if (!hasRVFC) {
      // Fallback: currentTime advances while frames are presented.
      if (video.currentTime !== lastTime && !video.paused) { lastTime = video.currentTime; frame(); }
    }
    // Hidden tabs don't render frames; the controls stop driving there anyway.
    if (document.visibilityState === 'hidden') return;
    if (hadVideo && !stalled && performance.now() - lastFrame > timeoutMs) {
      stalled = true;
      onChange(true);
    }
  }, 200);

  return {
    get hadVideo() { return hadVideo; },
    /** Forget past frames, e.g. when the server says there's no media. */
    reset() {
      hadVideo = false;
      if (stalled) { stalled = false; onChange(false); }
    },
    /** Re-arm after the <video> got a new source. */
    rearm() {
      lastFrame = performance.now();   // give frames a fresh second to show up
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
