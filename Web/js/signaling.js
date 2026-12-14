// WebSocket signaling and control channel: join, reconnect with backoff, ping/pong liveness.

const PING_INTERVAL_MS = 1000;
const PONG_TIMEOUT_MS = 3000;   // no pong for this long → the socket is dead
const OPEN_TIMEOUT_MS = 5000;
const BACKOFF_BASE_MS = 500;
const BACKOFF_CAP_MS = 5000;

export function signalingURL(loc = location) {
  return `${loc.protocol === 'https:' ? 'wss' : 'ws'}://${loc.host}/ws`;
}

/**
 * States reported through `onState(state, info)`:
 *  - 'connecting'          socket being opened
 *  - 'open'                socket open, `join` sent, waiting for `welcome`
 *  - 'joined'              `welcome` received
 *  - 'closed'              the socket went away (always followed by 'waiting' or 'stopped')
 *  - 'waiting'             socket lost; info.retryInMs until the next attempt
 *  - 'stopped'             stop() was called; no more reconnects
 */
export class Signaling {
  #url;
  #makeJoin;
  #onMessage;
  #onState;
  #onRtt;
  #ws = null;
  #want = false;
  #attempt = 0;
  #reconnectTimer = 0;
  #pingTimer = 0;
  #openTimer = 0;
  #lastPong = 0;

  constructor({ url, makeJoin, onMessage, onState, onRtt }) {
    this.#url = url;
    this.#makeJoin = makeJoin;
    this.#onMessage = onMessage;
    this.#onState = onState;
    this.#onRtt = onRtt;
  }

  get isOpen() { return this.#ws?.readyState === WebSocket.OPEN; }

  start() {
    this.#want = true;
    this.#attempt = 0;
    clearTimeout(this.#reconnectTimer);
    this.#open();
  }

  /** Stops for good (e.g. bad access code). */
  stop() {
    this.#want = false;
    clearTimeout(this.#reconnectTimer);
    this.#teardown();
    this.#emitState('stopped');
  }

  /** Returns false when the message couldn't be sent. */
  send(msg) {
    const ws = this.#ws;
    if (!ws || ws.readyState !== WebSocket.OPEN) return false;
    try {
      ws.send(JSON.stringify(msg));
      return true;
    } catch (err) {
      console.warn('[signaling] send failed', err);
      return false;
    }
  }

  #open() {
    this.#teardown();
    this.#emitState('connecting');
    let ws;
    try {
      ws = new WebSocket(this.#url);
    } catch (err) {
      console.warn('[signaling] cannot create WebSocket', err);
      this.#lost();
      return;
    }
    this.#ws = ws;
    this.#openTimer = setTimeout(() => { if (this.#ws === ws) this.#lost(); }, OPEN_TIMEOUT_MS);

    ws.onopen = () => {
      if (this.#ws !== ws) return;
      clearTimeout(this.#openTimer);
      // `join` must be the first message on the socket.
      ws.send(JSON.stringify(this.#makeJoin()));
      this.#lastPong = performance.now();
      this.#pingTimer = setInterval(() => this.#ping(ws), PING_INTERVAL_MS);
      this.#emitState('open');
    };
    ws.onmessage = (ev) => {
      if (this.#ws !== ws) return;
      let msg;
      try {
        msg = JSON.parse(ev.data);
      } catch {
        console.warn('[signaling] ignoring non-JSON message');
        return;
      }
      if (!msg || typeof msg.type !== 'string') return;
      if (msg.type === 'pong') {
        this.#lastPong = performance.now();
        if (typeof msg.t === 'number') this.#onRtt?.(Math.max(0, performance.now() - msg.t));
        return;
      }
      if (msg.type === 'welcome') {
        this.#attempt = 0;
        this.#emitState('joined');
      }
      try {
        this.#onMessage(msg);
      } catch (err) {
        console.error('[signaling] handler failed for', msg.type, err);
      }
    };
    ws.onerror = () => { /* onclose follows */ };
    ws.onclose = () => { if (this.#ws === ws) this.#lost(); };
  }

  #ping(ws) {
    if (this.#ws !== ws || ws.readyState !== WebSocket.OPEN) return;
    if (performance.now() - this.#lastPong > PONG_TIMEOUT_MS) {
      console.warn('[signaling] no pong for 3 s, reconnecting');
      this.#lost();
      return;
    }
    this.send({ type: 'ping', t: performance.now() });
  }

  #lost() {
    this.#teardown();
    if (!this.#want) return;
    const ceiling = Math.min(BACKOFF_CAP_MS, BACKOFF_BASE_MS * 2 ** this.#attempt);
    // Jitter: somewhere between half and all of the ceiling.
    const delay = Math.round(ceiling / 2 + Math.random() * ceiling / 2);
    this.#attempt = Math.min(this.#attempt + 1, 10);
    this.#emitState('waiting', { retryInMs: delay });
    clearTimeout(this.#reconnectTimer);
    this.#reconnectTimer = setTimeout(() => { if (this.#want) this.#open(); }, delay);
  }

  #teardown() {
    clearTimeout(this.#openTimer);
    clearInterval(this.#pingTimer);
    const ws = this.#ws;
    this.#ws = null;
    if (ws) {
      ws.onopen = ws.onmessage = ws.onerror = ws.onclose = null;
      try { ws.close(); } catch { /* already closed */ }
      // Tell the owner the socket is gone even when we closed it ourselves.
      this.#emitState('closed');
    }
  }

  #emitState(state, info = {}) {
    try {
      this.#onState?.(state, info);
    } catch (err) {
      console.error('[signaling] state handler failed', err);
    }
  }
}
