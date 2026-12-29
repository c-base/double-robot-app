// Boot, the single app state, and wiring between signaling, WebRTC, controls and rendering.

import { Signaling, signalingURL, CLOSE } from './signaling.js';
import { RtcSession, acquireLocalMedia, canCaptureMedia } from './rtc.js';
import { createControls, NORMAL_SCALE } from './controls.js';
import { createUI, createStallDetector, getElements, ESTOP_BANNER_MS } from './ui.js';

// ---------- Storage (may throw in locked-down browsers) ----------

const store = {
  get(area, key) { try { return globalThis[area].getItem(key); } catch { return null; } },
  set(area, key, value) { try { globalThis[area].setItem(key, value); } catch { /* ignore */ } },
};

function randomKey() {
  if (globalThis.crypto?.randomUUID) {
    try { return crypto.randomUUID(); } catch { /* insecure context */ }
  }
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

// Per tab (sessionStorage), so two tabs are two clients, while a reload of the same tab keeps
// its key and can reclaim the driver role within the server's grace period (decision 1).
function loadClientKey() {
  let key = store.get('sessionStorage', 'double.clientKey');
  if (!key) {
    key = randomKey();
    store.set('sessionStorage', 'double.clientKey', key);
  }
  return key;
}

// "Duplicate tab" and links opened from this page copy sessionStorage, and two live tabs with
// one clientKey keep replacing each other on the server (close 4003). A new tab asks whether
// its key is taken; an older tab that owns it answers, and the new tab picks a fresh key.
function guardClientKey() {
  let channel;
  try { channel = new BroadcastChannel('double.clientKey'); } catch { return; }
  channel.onmessage = ({ data }) => {
    if (data?.key !== state.clientKey) return;
    if (data.type === 'hello') {
      channel.postMessage({ type: 'taken', key: data.key });
    } else if (data.type === 'taken' && !state.joinedOnce && state.conn === 'idle') {
      const key = randomKey();
      store.set('sessionStorage', 'double.clientKey', key);
      state.clientKey = key;
    }
  };
  channel.postMessage({ type: 'hello', key: state.clientKey });
}

// `#code=1234` from the QR code wins over the stored one; strip it from the address bar.
function loadCode() {
  const m = /(?:^#|&)code=([^&]*)/.exec(location.hash);
  if (m) {
    const code = decodeURIComponent(m[1]).trim();
    store.set('localStorage', 'double.code', code);
    try { history.replaceState(null, '', location.pathname + location.search); } catch { /* ignore */ }
    return code;
  }
  return store.get('localStorage', 'double.code') ?? '';
}

// ---------- State: everything the UI shows lives here ----------

const state = {
  // signaling
  conn: 'idle',            // idle | connecting | open | joined | closed | waiting | stopped
  retryInMs: 0,
  failedAttempts: 0,       // reconnect attempts since the last welcome
  serverStopped: false,    // closed with 1001 (robot app stopped) and not back yet
  replaced: false,         // closed with 4003: this clientKey connected from somewhere else
  joinedOnce: false,
  clientId: null,
  role: null,              // 'driver' | 'viewer'
  driverId: null,
  driverName: null,
  wantControl: true,
  status: null,            // last status payload
  limits: null,
  rtt: null,
  confirmedAt: null,       // send time of the last ping the server answered
  resumeRotation: null,    // previous turn recognized by the iPad on driver reclaim
  rotationPaused: false,
  // media
  congressMode: null, // Hide the camera choice until the iPad reports its mode.
  audioEnabled: false,
  acquiring: null,
  media: 'idle',           // see RtcSession
  mediaDetail: '',
  hasRemoteVideo: false,
  videoStalled: false,
  localStream: null,
  canCapture: canCaptureMedia(),
  insecureReason: null,
  remoteMuted: false,
  autoplayMuted: false,
  needsTapToPlay: false,
  // input
  boost: false,
  keyboardPaused: false,
  needsNeutral: false,     // held input must be released before driving (after a halt)
  estop: null,             // { who, at } from the last `estop` message

  // connect overlay
  showConnect: true,
  connectBusy: false,
  connectError: null,
  // identity
  clientKey: loadClientKey(),
  code: loadCode(),
  name: store.get('localStorage', 'double.name') ?? '',
};

const els = getElements();
const ui = createUI(els);
let controls = null;
let renderQueued = false;

function update(patch) {
  Object.assign(state, patch);
  if (renderQueued) return;
  renderQueued = true;
  queueMicrotask(() => {
    renderQueued = false;
    try {
      ui.render(state);
      controls?.setGate({
        connected: state.conn === 'joined',
        retrying: state.conn === 'waiting' && !state.serverStopped,
        ended: state.conn === 'stopped' || state.serverStopped,
        clientId: state.clientId,
        resumeRotation: state.resumeRotation,
        driver: state.role === 'driver',
        standing: state.status?.robot?.kickstand === 'retracted',
        poleHeight: state.status?.robot?.poleHeight,
        poleSample: state.status?.robot?.poleSample,
        statusAt: state.status?.ts,
        confirmedAt: state.confirmedAt,
        driveTimeoutMs: state.limits?.driveTimeoutMs ?? 400,
        // Either peer can connect first. Wait for the iPad's drive gate and a local frame.
        autoReady: state.status?.session?.requireVideo === false ||
          (state.status?.session?.driverId === state.clientId && state.status?.session?.driverVideoConnected &&
            state.media === 'connected' && state.hasRemoteVideo && stall.hasCurrentFrame),
        robot: state.status?.robot?.connected === true,
        keyboardPaused: state.keyboardPaused,
        stalled: !state.congressMode && state.videoStalled,
      });
    } catch (err) {
      console.error('[main] render failed', err);
    }
  });
}

// ---------- Remote playback ----------

// One MediaStream stays on the <video> for the whole page; tracks are swapped in and out.
// Keeping the element's source stable keeps the autoplay permission granted by the Connect tap.
const remoteStream = new MediaStream();
els.remoteVideo.srcObject = remoteStream;

function syncRemoteTracks(stream) {
  const next = stream ? stream.getTracks() : [];
  for (const t of remoteStream.getTracks()) if (!next.includes(t)) remoteStream.removeTrack(t);
  for (const t of next) if (!remoteStream.getTracks().includes(t)) remoteStream.addTrack(t);
  update({ hasRemoteVideo: remoteStream.getVideoTracks().length > 0 });
  if (next.length) playRemote();
}

async function playRemote() {
  const v = els.remoteVideo;
  try {
    await v.play();
    if (state.needsTapToPlay) update({ needsTapToPlay: false });
  } catch (err) {
    if (err?.name === 'AbortError') return;   // replaced by a newer play()
    if (!v.muted) {
      // Autoplay with sound was refused: play muted and ask for a tap on the speaker.
      v.muted = true;
      update({ remoteMuted: true, autoplayMuted: true });
      ui.toast('Tap the speaker button to hear the robot.', 'warn', 6000);
      try {
        await v.play();
        return;
      } catch { /* fall through */ }
    }
    update({ needsTapToPlay: true });
  }
}

// ---------- Signaling + RTC ----------

const stall = createStallDetector(els.remoteVideo, (stalled) => update({ videoStalled: stalled }));
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible') {
    stall.rearm();
    requestWakeLock();
    refreshJoinMode();
  }
});

let joinSentAt = 0;
const sig = new Signaling({
  url: signalingURL(),
  makeJoin() {
    joinSentAt = performance.now();
    const m = { type: 'join', v: 1, clientKey: state.clientKey, wantControl: state.wantControl, ackStops: true };
    if (state.name) m.name = state.name;
    if (state.code) m.code = state.code;
    return m;
  },
  onMessage: handleMessage,
  onState(s, info) {
    if (s === 'joined') return;            // handled by `welcome`
    if (s === 'closed') {
      rtc.close();
      if (state.congressMode) stopCamera({ reconnecting: true });
      if (document.activeElement !== els.displayText) els.displayText.value = '';
    }
    const patch = { conn: s, retryInMs: info.retryInMs ?? 0, rtt: s === 'closed' ? null : state.rtt };
    if (s === 'waiting') patch.failedAttempts = state.failedAttempts + 1;
    // Sticky until the next welcome: later attempts fail without a close code while it's down.
    if (info.closeCode === CLOSE.GOING_AWAY) patch.serverStopped = true;
    update(patch);
    if (s === 'stopped') {
      if (info.closeCode === CLOSE.BAD_CODE) promptForCode();
      else if (info.closeCode === CLOSE.REPLACED) onReplaced();
    }
  },
  onRtt(ms, sentAt) { update({ rtt: ms, confirmedAt: sentAt }); },
});

const send = (msg) => sig.send(msg);

const rtc = new RtcSession({
  send,
  canSignal: () => sig.isOpen && state.conn === 'joined',
  onRemoteStream: (stream) => syncRemoteTracks(stream),
  onMediaState(s, detail) {
    if (s === 'unavailable' || s === 'full') stall.reset();
    if (s === 'connected') stall.rearm();
    update({ media: s, mediaDetail: detail });
  },
});

function handleMessage(m) {
  switch (m.type) {
    case 'welcome': {
      const congressMode = m.status?.session?.congressMode === true;
      const audioEnabled = !congressMode || m.status.session.audioEnabled === true;
      if (!audioEnabled) stopMicrophone();
      if (congressMode) {
        // A newly enabled Congress microphone requires a visible choice before capture.
        if (!state.audioEnabled) els.inSendMic.checked = false;
        stopCamera({ reconnecting: true });
        els.inSendCam.checked = false;
      }
      if (!congressMode && document.activeElement === els.displayText) {
        // A mode change removes the editor while the driver may still be typing.
        update({ keyboardPaused: true });
      }
      if (!congressMode || m.role !== 'driver') els.displayText.value = '';
      // When video is optional, start watching for stalls with the new camera's first frame.
      if (congressMode || state.congressMode || m.status?.session?.requireVideo === false) stall.reset();
      const wasJoined = state.joinedOnce;
      const wasDriver = state.role === 'driver';
      update({
        conn: 'joined',
        congressMode,
        audioEnabled,
        acquiring: null,
        insecureReason: state.acquiring
          ? 'Reconnected during a permission request. Select the device again to retry.'
          : state.insecureReason,
        retryInMs: 0,
        failedAttempts: 0,
        serverStopped: false,
        replaced: false,
        joinedOnce: true,
        clientId: m.clientId ?? null,
        // Count time spent waiting for the welcome against the server's remaining window.
        resumeRotation: m.resumeRotation ? {
          ...m.resumeRotation, until: joinSentAt + m.resumeRotation.remainingMs,
        } : null,
        role: m.role === 'driver' ? 'driver' : 'viewer',
        driverId: m.status?.session?.driverId ?? (m.role === 'driver' ? m.clientId : null),
        limits: m.limits ?? null,
        status: m.status ?? state.status,
        wantControl: m.role === 'driver',
        connectError: null,
      });
      if (!wasJoined) {
        ui.toast(m.role === 'driver' ? 'You are driving.' : 'Watching. Use "Take control" to drive.',
          m.role === 'driver' ? 'good' : 'info');
      } else if (wasDriver && m.role === 'driver') {
        if (congressMode && els.displayText.value) {
          ui.toast('Reconnected. Send your message again to show it on the robot display.', 'info', 5000);
        } else {
          ui.toast('Reconnected. You are still driving.', 'good');
        }
      } else if (wasDriver) {
        ui.toast('Reconnected as a viewer: control was not kept.', 'warn', 5000);
      }
      rtc.resetSignaling(m.iceServers, congressMode);
      startMedia().catch((err) => console.error('[main] rtc start failed', err));
      break;
    }
    case 'answer':
      rtc.handleAnswer(m.sdp).catch((err) => console.error('[main] answer failed', err));
      break;
    case 'ice':
      rtc.handleIce(m.candidate).catch((err) => console.error('[main] ice failed', err));
      break;
    case 'role':
      handleRole(m);
      break;
    case 'status': {
      const audioEnabled = !state.congressMode || m.session?.audioEnabled === true;
      update({ status: m, driverId: m.session?.driverId ?? null });
      if (audioEnabled !== state.audioEnabled) {
        if (!audioEnabled) stopMicrophone();
        update({ audioEnabled });
        // Keep the driver's turn and camera. Restoring audio never opens a microphone automatically.
        rtc.start(state.localStream, audioEnabled).catch(console.error);
      }
      break;
    }
    case 'estop':
      handleEStop(m);
      break;
    case 'error':
      handleError(m);
      break;
    default:
      break;
  }
}

// The iPad's own debug pad drives as client "local-ipad" (DoubleKit `ClientID.localPad`).
const LOCAL_PAD_ID = 'local-ipad';

function handleRole(m) {
  const prev = state.role;
  const role = m.role === 'driver' ? 'driver' : 'viewer';
  const who = m.driverId === LOCAL_PAD_ID ? 'The local operator' : (m.driverName || 'Someone');
  update({
    role,
    driverId: m.driverId ?? null,
    driverName: m.driverName ?? null,
    wantControl: role === 'driver',
  });
  if (state.congressMode && role !== 'driver') {
    els.displayText.value = '';
    if (stopCamera()) rtc.restart(state.localStream);
  }
  if (role === 'driver' && prev !== 'driver') {
    ui.toast(m.reason === 'reclaimed' ? 'Control restored after reconnecting.' : 'You are driving now.', 'good');
  } else if (role === 'viewer' && prev === 'driver') {
    if (m.reason === 'takeover') ui.toast(`${who} took control. The robot stopped.`, 'warn', 5000);
    else if (m.reason === 'released') ui.toast('You released control.');
    else ui.toast('You are no longer driving.', 'warn');
  } else if (role === 'viewer') {
    if (m.reason === 'left') ui.toast('The driver left. Use "Take control" to drive.');
    else if (m.reason === 'released') ui.toast('The driver released control.');
    else if (m.reason === 'reclaimed') ui.toast(`${who} reconnected and is driving again.`);
    else if (m.driverId === LOCAL_PAD_ID) ui.toast('The local operator took control.', 'warn');
    else if (m.driverId) ui.toast(`${who} is driving now.`);
  }
}

let estopTimer = 0;

// Someone (maybe us) pressed E-STOP. The server ignores drive until the driver releases the
// controls, so stop every input loop now and make the user let go before driving again.
function handleEStop(m) {
  controls?.remoteStop(m.stopId);
  const who = m.by === state.clientId ? 'you'
    : m.by === LOCAL_PAD_ID ? 'the local operator'
      : (m.byName || 'another user');
  update({ estop: { who, at: performance.now() } });
  clearTimeout(estopTimer);
  estopTimer = setTimeout(() => update({}), ESTOP_BANNER_MS + 50);
}

const ERROR_TEXT = {
  not_driver: 'You are not driving. Use "Take control" first.',
  takeover_disabled: 'Taking control is turned off on this robot.',
  robot_disconnected: 'The robot base is not connected.',
  bad_message: 'The robot rejected a message.',
};

const ERROR_KIND = { robot_disconnected: 'warn', not_driver: 'warn' };

// The server sends `error bad_code` and then closes with 4001. Either one brings up the prompt;
// stopping signaling on the error detaches the socket, so the 4001 close isn't seen twice, and
// the prompt is idempotent in case only the close arrives.
function promptForCode() {
  sig.stop();
  rtc.close();
  // A new Connect must honor the new media choices, even after an automatic retry.
  state.localStream?.getTracks().forEach((track) => track.stop());
  setLocalStream(null);
  const already = state.showConnect && state.connectError;
  update({
    showConnect: true,
    connectBusy: false,
    connectError: state.code
      ? 'Wrong access code. Check the code on the robot\'s screen.'
      : 'This robot needs an access code. It is shown on the robot\'s screen.',
  });
  if (!already) queueMicrotask(() => { els.inCode.focus(); els.inCode.select(); });
  refreshJoinMode();
}

// Close 4003: the same clientKey joined from another tab or window. Don't fight it; wait for
// the user to press Reconnect (which in turn replaces the other one).
function onReplaced() {
  rtc.close();
  if (state.congressMode) stopMicrophone();
  update({ replaced: true });
}

function handleError(m) {
  if (m.code === 'motion_expired' && !controls.motionExpired(m.motionId)) return;
  if (m.code === 'bad_code') {
    promptForCode();
    return;
  }
  if (rtc.handleError(m.code)) return;
  const text = ERROR_TEXT[m.code] ?? (m.message || `Error: ${m.code}`);
  if (m.code === 'bad_message') console.warn('[main] bad_message', m.message);
  ui.toast(text, ERROR_KIND[m.code] ?? 'error');
}

// ---------- Local media ----------

function setLocalStream(stream) {
  els.selfView.srcObject = stream;
  if (stream) els.selfView.play().catch(() => { /* muted self-view; harmless */ });
  update({ localStream: stream });
}

function describeMediaError(err) {
  switch (err?.name) {
    case 'NotAllowedError': return 'permission denied';
    case 'NotFoundError': return 'no device found';
    case 'NotReadableError': return 'device busy';
    default: return err?.message || 'not available';
  }
}

// Only welcome authorizes initial capture. The mode on the join page can be stale.
let requestMediaOnJoin = false;
let microphoneRequest = 0;
function stopMicrophone() {
  microphoneRequest++;
  els.inSendMic.checked = false;
  const stream = state.localStream;
  if (stream?.getAudioTracks().length) {
    stream.getAudioTracks().forEach((track) => track.stop());
    setLocalStream(new MediaStream(stream.getVideoTracks()));
  }
  if (state.acquiring === 'audio') update({ acquiring: null });
  update({ insecureReason: null, needsTapToPlay: false, autoplayMuted: false });
}

async function startMedia() {
  const { clientId, congressMode } = state;
  const request = requestMediaOnJoin;
  requestMediaOnJoin = false;
  if (request && !state.localStream && canCaptureMedia()) {
    const video = !congressMode && els.inSendCam.checked;
    const audio = state.audioEnabled && els.inSendMic.checked;
    const micRequest = microphoneRequest;
    update({ acquiring: video ? 'video' : audio ? 'audio' : null });
    const isCurrent = () => state.conn === 'joined' && state.clientId === clientId &&
      state.congressMode === congressMode && (!audio || micRequest === microphoneRequest);
    const { stream, error } = await acquireLocalMedia({ video, audio }, isCurrent);
    if (!isCurrent()) {
      stream?.getTracks().forEach((t) => t.stop());
      return;
    }
    update({ acquiring: null });
    if (stream) setLocalStream(stream);
    const missing = [
      video && !stream?.getVideoTracks().length && 'camera',
      audio && !stream?.getAudioTracks().length && 'microphone',
    ].filter(Boolean);
    if (!stream && error) {
      update({ insecureReason: `Media unavailable (${describeMediaError(error)}). You joined receive-only.` });
    } else if (missing.length) {
      ui.toast(`No ${missing.join(' or ')} (${describeMediaError(error)}).`, 'warn', 5000);
    }
  }
  if (!canCaptureMedia()) {
    update({ insecureReason: congressMode ? null : 'Your camera and microphone are unavailable.' });
  }
  await rtc.start(state.localStream, state.audioEnabled);
}

// Discard a pending permission result if the driver returned to text or lost control.
let cameraRequest = 0;
function stopCamera({ reconnecting = false } = {}) {
  cameraRequest++;
  if (!reconnecting && state.congressMode && state.acquiring === 'video') update({ acquiring: null });
  const stream = state.localStream;
  const video = stream?.getVideoTracks()[0];
  if (!video) return false;
  video.stop();
  setLocalStream(new MediaStream(stream.getAudioTracks()));
  return true;
}

// Hide the last frame on the iPad even if the next WebRTC offer fails.
function returnToText() {
  if (!stopCamera()) return false;
  send({ type: 'returnToText' });
  rtc.restart(state.localStream);
  return true;
}

/** Toggles a local track; if we don't have one yet, asks for it and renegotiates. */
async function toggleLocal(kind) {
  if (kind === 'audio' && !state.audioEnabled) return;
  const clientId = state.clientId;
  if (kind === 'video' && state.congressMode) {
    if (state.role !== 'driver') return;
    if (returnToText()) {
      els.displayText.focus({ preventScroll: true });
      return;
    }
  }
  const stream = state.localStream;
  const track = kind === 'audio' ? stream?.getAudioTracks()[0] : stream?.getVideoTracks()[0];
  if (track && track.readyState === 'live') {
    track.enabled = !track.enabled;
    update({});
    return;
  }
  if (state.acquiring || state.conn !== 'joined' || !canCaptureMedia()) return;
  update({ acquiring: kind });
  const request = kind === 'video' ? cameraRequest : microphoneRequest;
  const { stream: got, error } = await acquireLocalMedia({ video: kind === 'video', audio: kind === 'audio' });
  if (clientId !== state.clientId || state.conn !== 'joined' ||
      (kind === 'audio' && request !== microphoneRequest)) {
    got?.getTracks().forEach((t) => t.stop());
    return;
  }
  if (state.congressMode && kind === 'video' && (state.role !== 'driver' || request !== cameraRequest)) {
    got?.getTracks().forEach((t) => t.stop());
    return;
  }
  update({ acquiring: null });
  if (!got) {
    ui.toast(`${kind === 'video' ? 'Camera' : 'Microphone'}: ${describeMediaError(error)}.`, 'error');
    return;
  }
  if (state.congressMode && kind === 'video') {
    const video = got.getVideoTracks()[0];
    video.addEventListener('ended', () => {
      if (state.localStream?.getVideoTracks()[0] === video) returnToText();
    });
  }
  const merged = new MediaStream([
    ...(state.localStream?.getTracks().filter((t) => t.kind !== kind && t.readyState === 'live') ?? []),
    ...got.getTracks(),
  ]);
  setLocalStream(merged);
  update({ insecureReason: null });
  rtc.restart(merged);   // new offer replaces the peer on the server
}

// ---------- Connect ----------

// Until the socket joins, /mode is the only way to learn about changes on the iPad.
let joinModeTimer;
let fetchingMode = false;
async function refreshJoinMode() {
  clearTimeout(joinModeTimer);
  if (!state.showConnect || document.hidden || fetchingMode) return;
  fetchingMode = true;
  try {
    const response = await fetch('/mode', { signal: AbortSignal.timeout?.(5000) });
    const mode = await response.text();
    if (!state.showConnect || !['congress', 'normal'].includes(mode)) return;
    const congressMode = mode === 'congress';
    const audioEnabled = !congressMode || response.headers.get('X-Audio-Enabled') === 'true';
    if (state.congressMode === congressMode && state.audioEnabled === audioEnabled) return;
    // Keep the user's choices across refreshes. Only preselect the camera on initial load.
    if (state.congressMode === null) els.inSendCam.checked = !congressMode && state.canCapture;
    if (congressMode) els.inSendCam.checked = false;
    update({ congressMode, audioEnabled });
  } catch {
    // The welcome message still enforces the current settings before any capture.
  } finally {
    fetchingMode = false;
    if (state.showConnect && !document.hidden) joinModeTimer = setTimeout(refreshJoinMode, 3000);
  }
}

async function onConnect(e) {
  e.preventDefault();
  if (state.connectBusy) return;
  const name = els.inName.value.trim();
  const code = els.inCode.value.trim();
  store.set('localStorage', 'double.name', name);
  store.set('localStorage', 'double.code', code);
  // A silent Congress form stays receive-only even if the iPad changes mode before welcome.
  if (state.congressMode && !state.audioEnabled) els.inSendMic.checked = false;
  requestMediaOnJoin = true;
  update({ name, code, connectBusy: true, connectError: null, insecureReason: null, acquiring: null });

  // Inside the click: lets the remote <video> play with sound later (autoplay policies).
  els.remoteVideo.muted = false;
  els.remoteVideo.play().catch(() => { /* nothing to play yet */ });

  update({ showConnect: false, connectBusy: false, failedAttempts: 0, serverStopped: false });
  requestWakeLock();
  sig.start();
}

function onReconnect() {
  update({ replaced: false, failedAttempts: 0, serverStopped: false });
  requestWakeLock();
  sig.start();
}

// ---------- Wake lock (keeps phones awake while driving) ----------

let wakeLock = null;
async function requestWakeLock() {
  if (!navigator.wakeLock || wakeLock || state.showConnect || document.visibilityState !== 'visible') return;
  try {
    wakeLock = await navigator.wakeLock.request('screen');
    wakeLock.addEventListener('release', () => { wakeLock = null; });
  } catch { /* not allowed; fine */ }
}

// ---------- Buttons ----------

function wire() {
  els.inName.value = state.name;
  els.inCode.value = state.code;
  els.inSendMic.checked = state.canCapture;
  els.form.addEventListener('submit', (e) => {
    onConnect(e).catch((err) => {
      console.error('[main] connect failed', err);
      update({ connectBusy: false, connectError: 'Could not connect.' });
    });
  });

  function resumeKeyboard() {
    if (state.keyboardPaused) update({ keyboardPaused: false });
  }
  window.addEventListener('pointerdown', resumeKeyboard);
  window.addEventListener('keydown', (event) => {
    if (event.key !== 'Escape' || event.isComposing) return;
    if (event.target === els.displayText) els.displayText.blur();
    resumeKeyboard();
  });
  // Keep tracking held controls until their release, even while typing.
  els.displayText.addEventListener('focus', () => controls.halt());
  els.displayText.addEventListener('blur', () => update({}));
  els.messageForm.addEventListener('submit', (e) => {
    e.preventDefault();
    if (state.conn !== 'joined' || !state.congressMode || state.role !== 'driver') return;
    // Show and Clear move focus to a button, where typing would drive the robot.
    els.displayText.focus({ preventScroll: true });
    if (send({ type: 'displayText', text: els.displayText.value }) && stopCamera()) {
      rtc.restart(state.localStream);
    }
  });
  els.clearText.addEventListener('click', () => {
    els.displayText.value = '';
    els.messageForm.requestSubmit();
  });
  els.shareCamera.addEventListener('click', () => toggleLocal('video').catch(console.error));

  els.btnReconnect.addEventListener('click', onReconnect);

  els.btnControl.addEventListener('click', () => {
    if (state.role === 'driver') {
      controls.halt();
      update({ wantControl: false });
      send({ type: 'releaseControl' });
    } else {
      update({ wantControl: true });
      send({ type: 'takeControl' });
    }
  });

  els.btnMic.addEventListener('click', () => toggleLocal('audio').catch((err) => console.error(err)));
  els.btnCam.addEventListener('click', () => toggleLocal('video').catch((err) => console.error(err)));

  els.btnSound.addEventListener('click', () => {
    const v = els.remoteVideo;
    v.muted = !v.muted;
    update({ remoteMuted: v.muted, autoplayMuted: false });
    if (!v.muted) playRemote();
  });

  els.tapToPlay.addEventListener('click', () => {
    els.remoteVideo.muted = false;
    update({ remoteMuted: false, autoplayMuted: false, needsTapToPlay: false });
    playRemote();
  });

  els.btnFullscreen.addEventListener('click', () => {
    const doc = document;
    const root = doc.documentElement;
    const active = doc.fullscreenElement || doc.webkitFullscreenElement;
    const p = active
      ? (doc.exitFullscreen?.() ?? doc.webkitExitFullscreen?.())
      : (root.requestFullscreen?.({ navigationUI: 'hide' }) ?? root.webkitRequestFullscreen?.());
    Promise.resolve(p).catch(() => ui.toast('Full screen is not available here.'));
  });
  for (const ev of ['fullscreenchange', 'webkitfullscreenchange']) {
    document.addEventListener(ev, () => update({}));
  }

  els.btnBoost.title = `Boost (hold Shift): full speed instead of ${Math.round(NORMAL_SCALE * 100)}%`;

  controls = createControls({
    els: {
      joystick: els.joystick,
      rotateLeft: els.rotateLeft,
      rotateRight: els.rotateRight,
      poleUp: els.poleUp,
      poleDown: els.poleDown,
      park: els.park,
      stand: els.stand,
      estop: els.estop,
      boost: els.btnBoost,
    },
    send,
    onEStop(sent) {
      els.estop.classList.add('flash');
      setTimeout(() => els.estop.classList.remove('flash'), 250);
      ui.toast(sent ? 'Emergency stop sent.' : 'Offline. Emergency stop could not be sent.', 'error', 2500);
    },
    onParkUnavailable() { ui.toast('Park could not be sent. Check the kickstand.', 'warn'); },
    onRotationPause(rotationPaused) { update({ rotationPaused }); },
    onBoostChange(on) { update({ boost: on }); },
    onNeedsNeutral(on) { update({ needsNeutral: on }); },
  });
}

// ---------- Safety net: never let an error escape silently ----------

window.addEventListener('error', (e) => console.error('[main] uncaught', e.error ?? e.message));
window.addEventListener('unhandledrejection', (e) => {
  console.error('[main] unhandled rejection', e.reason);
  e.preventDefault();
});

guardClientKey();
wire();
refreshJoinMode();
update({});

// For debugging from the console.
Object.defineProperty(window, '__double', { value: { state, sig, rtc } });
