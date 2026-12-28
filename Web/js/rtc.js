// WebRTC: local media, one RTCPeerConnection per session, restart policy.
// The browser offers, the iPad answers. Every offer replaces this client's peer on the server,
// so a "restart" is simply a fresh peer connection and a new offer.

const DISCONNECTED_RESTART_MS = 3000;
const FAILED_RESTART_MS = 1000;
const MEDIA_FULL_RETRY_MS = 10000;
const OFFER_FAILED_RETRY_MS = 3000;
const OFFER_FAILED_MAX_RETRIES = 3;
const ANSWER_TIMEOUT_MS = 10000;

export function canCaptureMedia() {
  return window.isSecureContext && !!navigator.mediaDevices?.getUserMedia;
}

const AUDIO_CONSTRAINTS = { echoCancellation: true, noiseSuppression: true, autoGainControl: true };
const VIDEO_CONSTRAINTS = {
  width: { ideal: 1280 }, height: { ideal: 720 }, frameRate: { ideal: 30 }, facingMode: 'user',
};

/**
 * Asks for camera and/or mic. If both fail together, tries each alone, so a busy camera
 * doesn't also cost the microphone. Returns { stream, error } (stream null if nothing worked).
 */
export async function acquireLocalMedia({ video, audio }, isCurrent = () => true) {
  if (!video && !audio) return { stream: null, error: null };
  if (!canCaptureMedia()) return { stream: null, error: new Error('insecure context') };
  const attempts = [];
  if (video && audio) attempts.push({ video: VIDEO_CONSTRAINTS, audio: AUDIO_CONSTRAINTS });
  if (audio) attempts.push({ audio: AUDIO_CONSTRAINTS });
  if (video) attempts.push({ video: VIDEO_CONSTRAINTS });
  let lastError = null;
  for (const constraints of attempts) {
    // A previous permission prompt may have outlasted the session that requested it.
    if (!isCurrent()) break;
    try {
      return { stream: await navigator.mediaDevices.getUserMedia(constraints), error: lastError };
    } catch (err) {
      lastError = err;
      // Permission denied applies to all attempts; don't prompt again.
      if (err?.name === 'NotAllowedError' || err?.name === 'SecurityError') break;
    }
  }
  return { stream: null, error: lastError };
}

/** Puts H.264 first (hardware on both ends); VP8 and the rest stay as fallbacks. */
function preferH264(transceiver) {
  try {
    const caps = globalThis.RTCRtpReceiver?.getCapabilities?.('video');
    if (!caps || typeof transceiver.setCodecPreferences !== 'function') return;
    const rank = (c) => (/h264/i.test(c.mimeType) ? 0 : /vp8/i.test(c.mimeType) ? 1 : 2);
    const codecs = [...caps.codecs].sort((a, b) => rank(a) - rank(b));
    transceiver.setCodecPreferences(codecs);
  } catch (err) {
    console.warn('[rtc] setCodecPreferences failed; using defaults', err);
  }
}

/**
 * Media states reported through `onMediaState(state, detail)`:
 *  'idle' | 'negotiating' | 'connecting' | 'connected' | 'reconnecting' |
 *  'unavailable' (server has no media) | 'full' (too many media peers) | 'failed'
 */
export class RtcSession {
  #send;
  #onRemoteStream;
  #onMediaState;
  #canSignal;
  #iceServers = [];
  #congressMode = false;
  #audioEnabled = false;
  #localStream = null;
  #pc = null;
  #gen = 0;
  #pendingRemoteIce = [];
  #pendingLocalIce = [];
  #offerSent = false;
  // The iPad can still have a peer after a local restart fails before sending its offer.
  #mediaRequested = false;
  #restartTimer = 0;
  #offerFailures = 0;
  #answerTimer = 0;
  // Offers sent on this socket that haven't had an answer or media error yet. The server
  // replies to every offer exactly once, in order, so a reply that arrives while a newer offer
  // is still outstanding belongs to an older peer connection and is dropped. Only a new socket
  // (`resetSignaling` on `welcome`) resets it.
  #outstandingOffers = 0;

  /**
   * @param send          (msg) => boolean, sends on the signaling socket
   * @param canSignal     () => boolean, true while the socket is joined
   * @param onRemoteStream (MediaStream|null)
   * @param onMediaState  (state, detail)
   */
  constructor({ send, canSignal, onRemoteStream, onMediaState }) {
    this.#send = send;
    this.#canSignal = canSignal;
    this.#onRemoteStream = onRemoteStream;
    this.#onMediaState = onMediaState;
  }

  /** Call on every `welcome`: new socket, new server-side state. */
  resetSignaling(iceServers, congressMode) {
    this.#congressMode = congressMode;
    this.#iceServers = Array.isArray(iceServers) ? iceServers : [];
    this.#outstandingOffers = 0;
    this.#mediaRequested = false;
    this.#offerFailures = 0;
  }

  /** Builds a fresh peer connection and sends an offer. Safe to call repeatedly. */
  async start(localStream, audioEnabled = this.#audioEnabled) {
    this.#audioEnabled = audioEnabled;
    this.#localStream = localStream ?? null;
    this.close();
    if (!audioEnabled && !localStream?.getVideoTracks().some((t) => t.readyState === 'live')) {
      // Text-only sessions need no peer. Release a previous camera's slot on the iPad.
      if (this.#mediaRequested) this.#send({ type: 'stopMedia' });
      this.#mediaRequested = false;
      this.#offerFailures = 0;
      this.#state('idle');
      return;
    }
    if (typeof RTCPeerConnection !== 'function') {
      this.#state('unavailable', 'This browser has no WebRTC.');
      return;
    }
    const gen = ++this.#gen;
    let pc;
    try {
      pc = new RTCPeerConnection({ iceServers: this.#iceServers, bundlePolicy: 'max-bundle' });
    } catch (err) {
      console.error('[rtc] cannot create peer connection', err);
      this.#offerFailed('Could not start the media connection.');
      return;
    }
    this.#pc = pc;
    this.#pendingRemoteIce = [];
    this.#pendingLocalIce = [];
    const remote = new MediaStream();
    this.#onRemoteStream(remote);
    this.#state('negotiating');

    const stream = this.#localStream;
    let shareCamera = false;
    for (const kind of ['video', 'audio']) {
      if (kind === 'audio' && !audioEnabled) continue;
      const track = stream?.getTracks().find((t) => t.kind === kind && t.readyState === 'live');
      const sendOnly = this.#congressMode && kind === 'video';
      if (sendOnly && !track) continue;
      if (sendOnly) shareCamera = true;
      const tr = track
        ? pc.addTransceiver(track, { direction: sendOnly ? 'sendonly' : 'sendrecv', streams: [stream] })
        : pc.addTransceiver(kind, { direction: 'recvonly' });
      if (kind === 'video') preferH264(tr);
    }

    pc.ontrack = (e) => {
      if (gen !== this.#gen) return;
      if (!remote.getTracks().includes(e.track)) remote.addTrack(e.track);
      this.#onRemoteStream(remote, e.track);
    };
    pc.onicecandidate = (e) => {
      if (gen !== this.#gen) return;
      // Chrome may emit an empty-string candidate per m-line; the null event is the real end.
      if (e.candidate && !e.candidate.candidate) return;
      const msg = { type: 'ice', candidate: e.candidate ? e.candidate.toJSON() : null };
      // The server must see the offer before any of its candidates.
      if (this.#offerSent) this.#send(msg);
      else this.#pendingLocalIce.push(msg);
    };
    pc.onconnectionstatechange = () => {
      if (gen !== this.#gen) return;
      const s = pc.connectionState;
      if (s === 'connected') {
        clearTimeout(this.#restartTimer);
        this.#offerFailures = 0;
        this.#state('connected');
      } else if (s === 'connecting') {
        this.#state('connecting');
      } else if (s === 'disconnected') {
        this.#state('reconnecting');
        this.#scheduleRestart(DISCONNECTED_RESTART_MS);   // cancelled if it gets back to 'connected'
      } else if (s === 'failed') {
        this.#state('reconnecting');
        this.#scheduleRestart(FAILED_RESTART_MS);
      }
    };

    try {
      const offer = await pc.createOffer();
      if (gen !== this.#gen) return;
      await pc.setLocalDescription(offer);
      if (gen !== this.#gen) return;
      const message = { type: 'offer', sdp: pc.localDescription.sdp };
      if (shareCamera) message.shareCamera = true;
      if (!this.#send(message)) {
        // Socket is down; the next `welcome` starts over.
        return;
      }
      this.#offerSent = true;
      this.#mediaRequested = true;
      this.#outstandingOffers++;
      this.#answerTimer = setTimeout(() => {
        if (gen !== this.#gen || pc.signalingState !== 'have-local-offer') return;
        console.warn('[rtc] no answer, starting over');
        // Keep counting this offer: the server answers every offer in order, so its late
        // answer must still be recognized as stale and not be applied to the new peer.
        this.#state('reconnecting');
        this.restart();
      }, ANSWER_TIMEOUT_MS);
      for (const msg of this.#pendingLocalIce.splice(0)) this.#send(msg);
    } catch (err) {
      if (gen !== this.#gen) return;
      console.error('[rtc] offer failed', err);
      this.#offerFailed('Could not create a media offer.');
    }
  }

  // A replacement offer also carries audio. Recover from either end failing to negotiate it.
  #offerFailed(detail) {
    this.close();
    if (this.#offerFailures++ < OFFER_FAILED_MAX_RETRIES) {
      this.#state('reconnecting', detail + ' Retrying…');
      this.#scheduleRestart(OFFER_FAILED_RETRY_MS);
    } else {
      this.#state('failed', detail);
    }
  }

  /** Returns true when a server reply belongs to an older offer. */
  #isStaleReply() {
    this.#outstandingOffers = Math.max(0, this.#outstandingOffers - 1);
    // A reply can arrive after closing the old peer but before sending its replacement offer.
    return !this.#offerSent || this.#outstandingOffers > 0;
  }

  async handleAnswer(sdp) {
    if (this.#isStaleReply()) return;
    clearTimeout(this.#answerTimer);
    const pc = this.#pc;
    const gen = this.#gen;
    if (!pc || typeof sdp !== 'string' || pc.signalingState !== 'have-local-offer') return;
    try {
      await pc.setRemoteDescription({ type: 'answer', sdp });
      if (gen !== this.#gen) return;
      this.#state(pc.connectionState === 'connected' ? 'connected' : 'connecting');
      for (const c of this.#pendingRemoteIce.splice(0)) await this.#addIce(pc, c);
    } catch (err) {
      if (gen !== this.#gen) return;
      console.error('[rtc] setRemoteDescription failed', err);
      this.#state('reconnecting');
      this.#scheduleRestart(FAILED_RESTART_MS);
    }
  }

  async handleIce(candidate) {
    const pc = this.#pc;
    if (!pc || !candidate) return;   // null = end of candidates; nothing to do
    if (!pc.remoteDescription) {
      this.#pendingRemoteIce.push(candidate);
      return;
    }
    await this.#addIce(pc, candidate);
  }

  /** Server-side media errors. Returns true if it was one of ours. */
  handleError(code) {
    if (!['media_unavailable', 'media_full', 'offer_failed'].includes(code)) return false;
    if (this.#isStaleReply()) return true;
    clearTimeout(this.#answerTimer);
    switch (code) {
      case 'media_unavailable':
        this.close();
        this.#state('unavailable', 'The robot is not sending video. Driving still works.');
        return true;
      case 'media_full':
        this.close();
        this.#state('full', 'Too many people are watching. Retrying shortly; driving still works.');
        this.#scheduleRestart(MEDIA_FULL_RETRY_MS);
        return true;
      case 'offer_failed':
        this.#offerFailed('The robot could not start the media connection.');
        return true;
      default:
        return false;
    }
  }

  /** Renegotiates with a (possibly changed) local stream. */
  restart(localStream = this.#localStream) {
    if (!this.#canSignal()) {
      this.#localStream = localStream;
      return;
    }
    this.start(localStream).catch((err) => console.error('[rtc] restart failed', err));
  }

  close() {
    clearTimeout(this.#restartTimer);
    clearTimeout(this.#answerTimer);
    this.#gen++;
    const pc = this.#pc;
    this.#pc = null;
    this.#offerSent = false;
    this.#pendingRemoteIce = [];
    this.#pendingLocalIce = [];
    if (pc) {
      pc.ontrack = pc.onicecandidate = pc.onconnectionstatechange = null;
      try { pc.close(); } catch { /* ignore */ }
      this.#onRemoteStream(null);
      this.#state('idle');
    }
  }

  async #addIce(pc, candidate) {
    try {
      await pc.addIceCandidate(candidate);
    } catch (err) {
      console.warn('[rtc] addIceCandidate failed', err);
    }
  }

  #scheduleRestart(ms) {
    clearTimeout(this.#restartTimer);
    this.#restartTimer = setTimeout(() => {
      if (this.#canSignal()) this.restart();
    }, ms);
  }

  #state(state, detail = '') {
    try {
      this.#onMediaState(state, detail);
    } catch (err) {
      console.error('[rtc] state handler failed', err);
    }
  }
}
