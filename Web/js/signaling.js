// WebSocket signaling and control channel: join, reconnect with backoff, ping/pong liveness.

const PING_INTERVAL_MS = 1000;
const PONG_TIMEOUT_MS = 3000;   // no pong for this long → the socket is dead
const OPEN_TIMEOUT_MS = 5000;
const BACKOFF_BASE_MS = 500;
const BACKOFF_CAP_MS = 5000;

/** WebSocket close codes the robot's server uses (DoubleKit `HubCloseCode`). */
export const CLOSE = {
  GOING_AWAY: 1001,     // the robot app stopped its server (left the foreground)
  TOO_BIG: 1009,        // we sent a message over the server's size limit
  BAD_CODE: 4001,       // wrong access code (after `error bad_code`)
  BAD_MESSAGE: 4002,    // first message wasn't a valid `join` (after `error bad_message`)
  REPLACED: 4003,       // a newer connection with our clientKey took over (another tab)
  TIMEOUT: 4004,        // the server heard nothing from us for too long
};

// After these the server doesn't want us back until the user acts.
const NO_RECONNECT = new Set([CLOSE.BAD_CODE, CLOSE.REPLACED]);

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
 *  - 'stopped'             stop() was called, or the server closed with a code in NO_RECONNECT;
 *                          no more reconnects until start()
 * 'closed', 'waiting' and 'stopped' carry info.closeCode / info.closeReason when the server
 * closed the socket (absent when we closed it, or the socket was cut without a close frame).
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
        if (typeof msg.t === 'number') this.#onRtt?.(Math.max(0, performance.now() - msg.t), msg.t);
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
    ws.onclose = (ev) => {
      if (this.#ws !== ws) return;
      // 1005/1006: no close frame (refused, cut, TLS failure); nothing to act on.
      const close = ev.code === 1005 || ev.code === 1006 ? {} : { closeCode: ev.code, closeReason: ev.reason };
      this.#logClose(close);
      this.#lost(close);
    };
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

  #logClose({ closeCode: code, closeReason: reason }) {
    if (code === undefined) return;
    const why = reason ? ` (${reason})` : '';
    switch (code) {
      case CLOSE.BAD_MESSAGE: console.warn(`[signaling] server rejected our join, code ${code}${why}`); break;
      case CLOSE.TOO_BIG: console.warn(`[signaling] server closed: message too big${why}`); break;
      case CLOSE.TIMEOUT: console.warn(`[signaling] server timed us out${why}`); break;
      default: console.info(`[signaling] server closed with ${code}${why}`); break;
    }
  }

  #lost(close = {}) {
    this.#teardown(close);
    if (!this.#want) return;
    if (NO_RECONNECT.has(close.closeCode)) {
      this.#want = false;
      clearTimeout(this.#reconnectTimer);
      this.#emitState('stopped', close);
      return;
    }
    const ceiling = Math.min(BACKOFF_CAP_MS, BACKOFF_BASE_MS * 2 ** this.#attempt);
    // Jitter: somewhere between half and all of the ceiling.
    const delay = Math.round(ceiling / 2 + Math.random() * ceiling / 2);
    this.#attempt = Math.min(this.#attempt + 1, 10);
    this.#emitState('waiting', { ...close, retryInMs: delay });
    clearTimeout(this.#reconnectTimer);
    this.#reconnectTimer = setTimeout(() => { if (this.#want) this.#open(); }, delay);
  }

  #teardown(close = {}) {
    clearTimeout(this.#openTimer);
    clearInterval(this.#pingTimer);
    const ws = this.#ws;
    this.#ws = null;
    if (ws) {
      ws.onopen = ws.onmessage = ws.onerror = ws.onclose = null;
      try { ws.close(); } catch { /* already closed */ }
      // Tell the owner the socket is gone even when we closed it ourselves.
      this.#emitState('closed', close);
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
