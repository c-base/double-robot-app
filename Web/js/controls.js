// Driver input: keyboard, on-screen joystick, hold-to-repeat pole buttons, kickstand, E-STOP.
//
// Speed design (decision 5): the server multiplies throttle by maxSpeed (default 0.6) and turn
// by maxTurn (default 0.7), so a client value of 1.0 means "the configured maximum". The client
// sends NORMAL_SCALE (0.6) of the input by default and the full 1.0 while boosting (Shift, or
// the boost toggle on touch screens). Joystick deflection is analog and is scaled the same way,
// so full deflection without boost equals a held key without boost.
//
// Messages:
//   drive {throttle, turn}  every 50 ms (20 Hz) while the input is non-zero, then one zero
//   pole {action:'up'|'down'} every 200 ms while held or travelling to a limit after a double-tap
//   kickstand {action:'deploy'|'retract'} on click (Park / Stand)
//   stop                    E-STOP button or Space, from any role
//
// E-STOP latch: after `stop` (from anyone; the server tells everyone with `estop`) and after
// Park, the server ignores drive and pole moves until the driver sends a neutral drive. On
// either, this client halts (pole released, input must return to neutral, like on blur), sends
// one neutral drive to re-arm once it may, and only drives again after the user has let go.

const DRIVE_INTERVAL_MS = 50;
const ROTATION_RECONNECT_MS = 5000;
const POLE_REPEAT_MS = 200;
const POLE_NUDGE_MS = 400;          // keyboard-activated pole button: one short move
const TAP_MS = 300;
const POLE_TRAVEL_MS = 15000;      // Stop even if the robot never reports the limit.
const POLE_TIMEOUT_MS = 600;       // HubTimings.poleTimeout
const HEIGHT_POLL_MS = 1000;       // RobotLink.statusPollInterval
const STATUS_RETRY_MS = 3000;      // DRSession defaults: 12 sends at 250 ms intervals
export const NORMAL_SCALE = 0.6;
export const BOOST_SCALE = 1.0;

const DRIVE_KEYS = {
  fwd: ['KeyW', 'ArrowUp'],
  back: ['KeyS', 'ArrowDown'],
  left: ['KeyA', 'ArrowLeft'],
  right: ['KeyD', 'ArrowRight'],
};
const DRIVE_CODES = new Set(Object.values(DRIVE_KEYS).flat());

const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));
const round3 = (v) => Math.round(v * 1000) / 1000 || 0;   // `|| 0` turns -0 into 0

function isTextField(el) {
  return el instanceof HTMLElement && (el.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName));
}

/**
 * @param els   { joystick, rotateLeft, rotateRight, poleUp, poleDown, park, stand, estop, boost }
 * @param send  (msg) => boolean
 * @param onEStop  (sent) => void, UI feedback
 * @param onParkUnavailable () => void, the kickstand command could not be sent
 * @param onRotationPause (paused) => void, waiting for driver reclaim
 * @param onBoostChange (boolean) => void
 * @param onNeedsNeutral (boolean) => void, true while held input waits to be released
 */
export function createControls({ els, send, onEStop, onParkUnavailable, onBoostChange, onNeedsNeutral, onRotationPause }) {
  const keys = new Set();
  const held = direction => DRIVE_KEYS[direction].some(code => keys.has(code));
  const joy = { pointerId: null, throttle: 0, turn: 0 };
  let shiftHeld = false;
  let boostToggle = false;
  let rotation = 0;
  let pausedTurn = null;
  let resumeSource = null;
  let nextMotionId = 1;
  let rotationId;
  let pendingTurn = null;
  let lastRotation = null;
  // robot: the robot base is connected (status.robot.connected); the server refuses drive, pole
  // and kickstand with `robot_disconnected` otherwise, so don't send them.
  let gate = { connected: false, driver: false, robot: false, stalled: false };
  let focused = true;
  let visible = document.visibilityState !== 'hidden';
  let lastSentNonZero = false;
  // After any safety halt the input must return to neutral before driving resumes, so a key
  // or finger that was down when video stalled can't restart the robot by itself.
  let needsNeutral = false;
  // The server latched a stop (E-STOP or Park) and waits for a neutral drive from the driver.
  let rearmPending = null;
  let pole = { dir: null, timer: 0, source: null };
  let lastTap = null;
  const lastPoleStop = { up: pendingStop(), down: pendingStop() };
  let limit = null;

  function setNeedsNeutral(v) {
    if (needsNeutral === v) return;
    needsNeutral = v;
    onNeedsNeutral?.(v);
  }

  const canDrive = () => gate.connected && gate.driver && gate.robot && !gate.stalled && focused && visible;
  const steeringReleased = () => joy.pointerId === null && keys.size === 0;
  const boosting = () => shiftHeld || boostToggle;

  function setRotation(turn, paused = null) {
    if (!!pausedTurn !== !!paused) onRotationPause?.(!!paused);
    if (!paused) resumeSource = null;
    pausedTurn = paused;
    pendingTurn = null;
    lastRotation = null;
    rotation = turn;
    rotationId = turn ? nextMotionId++ : undefined;
    const selected = paused?.turn ?? turn;
    els.rotateLeft.setAttribute('aria-pressed', String(selected < 0));
    els.rotateRight.setAttribute('aria-pressed', String(selected > 0));
  }

  function canRotate() {
    return canDrive() && gate.autoReady && gate.standing && !needsNeutral && !rearmPending && steeringReleased();
  }

  function bindRotation(button, turn) {
    function toggle() {
      if (pausedTurn) return setRotation(0);
      if (!canRotate()) return;
      // Leave the message field so Space stops rotation after a tap.
      button.focus({ preventScroll: true });
      setRotation(rotation === turn ? 0 : turn);
      tick();
    }

    button.addEventListener('pointerdown', (e) => {
      if (e.button > 0) return;
      if (pausedTurn) return setRotation(0);
      // Stop on contact. Start only after a release inside the button, even for a second finger.
      const start = rotation !== turn && canRotate();
      if (rotation) {
        setRotation(0);
        tick();
      }
      if (!start) return;
      pendingTurn = { turn, id: e.pointerId };
      try { button.setPointerCapture(e.pointerId); } catch { /* ignore */ }
    });
    function ownsPress(e) {
      return pendingTurn?.turn === turn && pendingTurn.id === e.pointerId;
    }
    button.addEventListener('pointerup', (e) => {
      if (!ownsPress(e)) return;
      pendingTurn = null;
      if (button.contains(document.elementFromPoint(e.clientX, e.clientY))) toggle();
    });
    for (const type of ['pointercancel', 'lostpointercapture']) {
      button.addEventListener(type, (e) => { if (ownsPress(e)) pendingTurn = null; });
    }
    button.addEventListener('click', (e) => { if (e.detail === 0) toggle(); });
  }
  bindRotation(els.rotateLeft, -1);
  bindRotation(els.rotateRight, 1);

  function rawInput() {
    if (rotation) return { throttle: 0, turn: rotation };
    let throttle = Number(held('fwd')) - Number(held('back'));
    let turn = Number(held('right')) - Number(held('left'));
    if (joy.pointerId !== null) {
      throttle += joy.throttle;
      turn += joy.turn;
    }
    return { throttle: clamp(throttle, -1, 1), turn: clamp(turn, -1, 1) };
  }

  function currentDrive() {
    const { throttle, turn } = rawInput();
    if (throttle === 0 && turn === 0) {
      // Opposite keys or a centered stick can produce zero while still held.
      if (needsNeutral && steeringReleased()) setNeedsNeutral(false);
      return { throttle: 0, turn: 0 };
    }
    if (needsNeutral || rearmPending || !canDrive()) return { throttle: 0, turn: 0 };
    const s = boosting() ? BOOST_SCALE : NORMAL_SCALE;
    return { throttle: round3(throttle * s), turn: round3(turn * s) };
  }

  function tick(resumeFrom) {
    const now = performance.now();
    if (pausedTurn && now >= pausedTurn.until) setRotation(0);
    if (lastRotation !== null && now - lastRotation >= gate.driveTimeoutMs) setRotation(0);
    const d = currentDrive();
    const nonZero = d.throttle !== 0 || d.turn !== 0;
    const mayControl = gate.connected && gate.driver && gate.robot;
    if (nonZero) {
      send({ type: 'drive', throttle: d.throttle, turn: d.turn,
        refreshOnly: lastRotation !== null, motionId: rotationId, resumeFrom });
      if (rotation) lastRotation = now;
      lastSentNonZero = true;
    } else if (lastSentNonZero || (rearmPending && mayControl)) {
      // After losing the driver role or the robot the server has already stopped it. The zero
      // also re-arms a latched stop; until it goes out, currentDrive() stays at zero.
      if (rearmPending && needsNeutral) return;
      if (mayControl && send({ type: 'drive', throttle: 0, turn: 0,
        stopId: rearmPending?.stopId, motionId: pausedTurn?.motionId })) {
        rearmPending = null;
      }
      lastSentNonZero = false;
    }
  }

  // Release → zero goes out immediately rather than on the next tick.
  function inputChanged() {
    const d = currentDrive();
    if (d.throttle === 0 && d.turn === 0 && (lastSentNonZero || rearmPending)) tick();
  }

  const driveTimer = setInterval(tick, DRIVE_INTERVAL_MS);

  // Keep tracking steering until release. A viewer's stop can arrive on either side of blur.
  function halt({ keepTurn = null } = {}) {
    setRotation(0, keepTurn);
    lastTap = null;
    if (shiftHeld) {
      shiftHeld = false;
      onBoostChange?.(boosting());
    }
    setNeedsNeutral(true);
    stopPole();
    tick();
  }

  /** The server latched a stop: halt, and re-arm with a neutral drive once input is released. */
  function latched(stopId = rearmPending?.stopId) {
    rearmPending = { stopId };
    halt();
  }

  // ---------- Pole ----------

  function pendingStop() {
    return { sentAt: performance.now(), acknowledgedAt: null };
  }

  function observeHeight({ poleHeight, confirmedAt, statusAt }) {
    const dir = poleHeight === 0 ? 'down' : poleHeight === 1 ? 'up' : null;
    const opposite = lastPoleStop[dir === 'up' ? 'down' : 'up'];
    // Both readings must follow a pong for a ping sent after moving away from this limit.
    if (!dir || opposite.acknowledgedAt === null) {
      limit = null;
    } else if (limit?.dir !== dir) {
      limit = { dir, firstAt: statusAt, confirmed: false };
    } else {
      // Retries can span multiple polls. The final report must follow the retry window,
      // and the iPad's timestamps keep network delay from spacing out duplicates.
      limit.confirmed = confirmedAt - opposite.acknowledgedAt >= STATUS_RETRY_MS &&
        statusAt - limit.firstAt >= HEIGHT_POLL_MS;
    }
  }

  function atLimit(dir) {
    return limit?.dir === dir && limit.confirmed;
  }

  function startPole(dir, source) {
    lastTap = null;
    if (!canDrive() || needsNeutral || rearmPending) return false;
    if (pole.dir === dir && pole.source !== 'auto') return false;
    stopPole();
    pole = { dir, source, timer: 0, lastSent: performance.now(), motionId: nextMotionId++ };
    send({ type: 'pole', action: dir, motionId: pole.motionId });
    pole.timer = setInterval(() => {
      const now = performance.now();
      const auto = pole.source === 'auto';
      if (!canDrive() || now - pole.lastSent >= POLE_TIMEOUT_MS || (auto && now >= pole.deadline)) {
        stopPole();
        return;
      }
      send({ type: 'pole', action: dir, refreshOnly: true, motionId: pole.motionId });
      pole.lastSent = now;
    }, POLE_REPEAT_MS);
    const btn = dir === 'up' ? els.poleUp : els.poleDown;
    btn.classList.add('held');
    return true;
  }

  function stopPole(source, { silent = false } = {}) {
    if (!pole.dir) return;
    if (source !== undefined && pole.source !== source) return;
    lastPoleStop[pole.dir] = pendingStop();
    if (limit?.dir !== pole.dir) limit = null;
    clearInterval(pole.timer);
    els.poleUp.classList.remove('held');
    els.poleDown.classList.remove('held');
    pole = { dir: null, timer: 0, source: null };
    if (!silent && gate.connected && gate.driver && gate.robot) send({ type: 'pole', action: 'stop' });
  }

  function bindPole(btn, dir) {
    function cancelTravel() {
      if (pole.source !== 'auto') return false;
      stopPole();
      return true;
    }

    btn.addEventListener('pointerdown', (e) => {
      if (btn.disabled || e.button > 0 || !canDrive()) return;
      e.preventDefault();
      btn.focus({ preventScroll: true });
      if (cancelTravel() || pole.dir) return;
      const second = lastTap?.dir === dir && lastTap.type === e.pointerType &&
        e.timeStamp - lastTap.time <= TAP_MS;
      if (!startPole(dir, e.pointerId)) return;
      try { btn.setPointerCapture(e.pointerId); } catch { /* ignore */ }
      pole.press = { time: e.timeStamp, x: e.clientX, y: e.clientY, second };
    });
    btn.addEventListener('pointerup', (e) => {
      if (pole.source !== e.pointerId) return;
      const press = pole.press;
      const tap = e.timeStamp - press.time <= TAP_MS &&
        Math.hypot(e.clientX - press.x, e.clientY - press.y) <= 16;
      if (tap && press.second && gate.autoReady && !atLimit(dir)) {
        pole.source = 'auto';
        pole.deadline = performance.now() + POLE_TRAVEL_MS;
        return;
      }
      stopPole();
      if (tap && !press.second && gate.autoReady) lastTap = { dir, time: e.timeStamp, type: e.pointerType };
    });
    const end = (e) => stopPole(e.pointerId);
    btn.addEventListener('pointercancel', end);
    btn.addEventListener('lostpointercapture', end);
    btn.addEventListener('contextmenu', (e) => e.preventDefault());
    // Keyboard activation (Enter on a focused button): a short nudge.
    btn.addEventListener('click', (e) => {
      if (e.detail !== 0 || btn.disabled || cancelTravel()) return;
      if (startPole(dir, 'nudge')) setTimeout(() => stopPole('nudge'), POLE_NUDGE_MS);
    });
  }
  bindPole(els.poleUp, 'up');
  bindPole(els.poleDown, 'down');

  // ---------- Kickstand ----------

  // Parking latches on the server like E-STOP.
  function park() {
    if (!canDrive()) {
      if (pausedTurn) {
        setRotation(0);
        onParkUnavailable?.();
      }
      return;
    }
    if (!send({ type: 'kickstand', action: 'deploy' })) onParkUnavailable?.();
    latched();
  }
  els.park.addEventListener('click', park);
  els.stand.addEventListener('click', () => {
    if (canDrive()) send({ type: 'kickstand', action: 'retract' });
  });

  // ---------- E-STOP ----------

  function eStop() {
    const sent = send({ type: 'stop' });
    // The server stops drive and pole. Keep tracking held inputs until the driver releases them.
    lastSentNonZero = false;
    stopPole(undefined, { silent: true });
    latched();
    onEStop?.(sent);
  }
  els.estop.addEventListener('pointerdown', (e) => { if (e.button <= 0) eStop(); });
  els.estop.addEventListener('click', (e) => { if (e.detail === 0) eStop(); });

  // ---------- Boost ----------

  function setBoostToggle(on) {
    boostToggle = on;
    onBoostChange?.(boosting());
  }
  els.boost.addEventListener('click', () => setBoostToggle(!boostToggle));

  // ---------- Keyboard ----------

  // Holding Enter after cancelling automatic motion must not activate the button again.
  for (const button of [els.rotateLeft, els.rotateRight, els.poleUp, els.poleDown]) {
    button.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' && e.repeat) e.preventDefault();
    });
  }

  window.addEventListener('keydown', (e) => {
    if (isTextField(e.target) || e.metaKey || e.ctrlKey || e.altKey) return;
    if (gate.keyboardPaused && e.code !== 'Space') return;
    focused = true;
    if (e.key === 'Shift') {
      if (!shiftHeld) { shiftHeld = true; onBoostChange?.(true); }
      return;
    }
    if (e.code === 'Space') {
      e.preventDefault();
      if (!e.repeat) eStop();
      return;
    }
    if (DRIVE_CODES.has(e.code)) {
      e.preventDefault();
      if (pausedTurn) setRotation(0);
      // The first keydown may have been in the message field before focus changed.
      if (canDrive() && !e.repeat && !keys.has(e.code)) {
        setRotation(0);
        keys.add(e.code);
        inputChanged();
      }
      return;
    }
    if (e.repeat) return;
    switch (e.code) {
      case 'KeyR': case 'PageUp': e.preventDefault(); startPole('up', 'key'); break;
      case 'KeyF': case 'PageDown': e.preventDefault(); startPole('down', 'key'); break;
      case 'Digit1': if (canDrive()) send({ type: 'kickstand', action: 'retract' }); break;
      case 'Digit2': park(); break;
      default: break;
    }
  });

  window.addEventListener('keyup', (e) => {
    if (e.code === 'Space' && !isTextField(e.target)) {
      e.preventDefault();   // don't also "click" a focused button
      return;
    }
    if (e.key === 'Shift') {
      shiftHeld = false;
      onBoostChange?.(boosting());
      return;
    }
    if (keys.delete(e.code)) {
      inputChanged();
      return;
    }
    if (['KeyR', 'PageUp', 'KeyF', 'PageDown'].includes(e.code)) stopPole('key');
  });

  // ---------- Focus / visibility ----------

  window.addEventListener('blur', () => {
    focused = false;
    halt();
  });
  window.addEventListener('focus', () => { focused = true; });
  document.addEventListener('visibilitychange', () => {
    visible = document.visibilityState !== 'hidden';
    if (!visible) halt();
  });
  window.addEventListener('pagehide', halt);

  // ---------- Joystick ----------

  const knob = els.joystick.querySelector('.knob');

  function setKnob(x, y) {
    knob.style.transform = x || y ? `translate(${x}px, ${y}px)` : '';
  }

  function updateJoystick(e) {
    const r = els.joystick.getBoundingClientRect();
    const radius = r.width / 2;
    const travel = radius * 0.62;          // how far the knob centre may move
    let dx = e.clientX - (r.left + radius);
    let dy = e.clientY - (r.top + radius);
    const dist = Math.hypot(dx, dy);
    if (dist > travel) { dx *= travel / dist; dy *= travel / dist; }
    setKnob(dx, dy);
    let nx = dx / travel;
    let ny = -dy / travel;
    // Small dead zone so a resting thumb doesn't creep.
    const mag = Math.hypot(nx, ny);
    if (mag < 0.12) { nx = 0; ny = 0; }
    joy.throttle = clamp(ny, -1, 1);
    joy.turn = clamp(nx, -1, 1);
    const d = currentDrive();
    els.joystick.setAttribute('aria-valuetext',
      d.throttle || d.turn ? `throttle ${d.throttle}, turn ${d.turn}` : 'stopped');
    inputChanged();
  }

  function releaseJoystick() {
    if (joy.pointerId === null) return;
    try { els.joystick.releasePointerCapture(joy.pointerId); } catch { /* ignore */ }
    joy.pointerId = null;
    joy.throttle = 0;
    joy.turn = 0;
    els.joystick.classList.remove('active');
    els.joystick.setAttribute('aria-valuetext', 'stopped');
    setKnob(0, 0);
    inputChanged();
  }

  els.joystick.addEventListener('pointerdown', (e) => {
    if (e.button > 0) return;
    if (pausedTurn) setRotation(0);
    // A fresh press can replace a lost pointer only while motion is blocked.
    if (joy.pointerId !== null && (!needsNeutral || els.joystick.hasPointerCapture(joy.pointerId))) return;
    focused = true;
    if (!canDrive()) return;
    e.preventDefault();
    // Leave the message field so Space stops motion while the stick is held.
    els.joystick.focus({ preventScroll: true });
    setRotation(0);
    joy.pointerId = e.pointerId;
    try { els.joystick.setPointerCapture(e.pointerId); } catch { /* ignore */ }
    els.joystick.classList.add('active');
    updateJoystick(e);
  });
  els.joystick.addEventListener('pointermove', (e) => {
    if (e.pointerId === joy.pointerId) updateJoystick(e);
  });
  // Capture can be lost when switching windows. A release may then land outside the stick.
  window.addEventListener('pointerup', (e) => {
    if (e.pointerId === joy.pointerId) releaseJoystick();
  }, true);
  for (const type of ['pointercancel', 'lostpointercapture']) {
    els.joystick.addEventListener(type, (e) => {
      if (e.pointerId === joy.pointerId) halt();
    });
  }
  els.joystick.addEventListener('contextmenu', (e) => e.preventDefault());

  // ---------- Gate ----------

  function resumableTurn() {
    const now = performance.now();
    if (!rotation || lastRotation === null || now - lastRotation >= gate.driveTimeoutMs) return null;
    return { turn: rotation, motionId: rotationId, clientId: gate.clientId,
      pausedAt: now, until: lastRotation + ROTATION_RECONNECT_MS };
  }

  function reclaimRotation() {
    const offer = gate.resumeRotation;
    // If the previous socket lost the restart command, the hub still knows the original turn.
    const source = offer && [pausedTurn, resumeSource].find(turn =>
      turn && turn.clientId === offer.clientId && turn.motionId === offer.motionId);
    if (!source || !(performance.now() < Math.min(offer.until, source.until))) {
      setRotation(0);
    } else if (canRotate()) {
      setRotation(source.turn);
      resumeSource = source;
      tick(source.motionId);
    }
  }

  function setGate(next) {
    const before = canDrive();
    // Keep only the selected turn, never a pending press, manual drive or pole command.
    // The video timeout can fire before signaling notices missing pongs.
    const interrupted = next.retrying || next.stalled || !next.autoReady;
    const pause = interrupted && before ? resumableTurn() : null;
    // The previous driver may have moved either way since the last height report.
    if (next.driver && next.connected && !(gate.driver && gate.connected)) {
      lastPoleStop.up = pendingStop();
      lastPoleStop.down = pendingStop();
      limit = null;
    }
    // The stop may have waited in the outgoing queue. Start timing retries only when
    // the iPad has answered a ping sent behind it on the same socket.
    for (const stop of Object.values(lastPoleStop)) {
      if (next.confirmedAt > stop.sentAt) stop.acknowledgedAt ??= performance.now();
    }
    // The hub repeats cached heights between replies, including during missed polls.
    if (next.poleSample !== gate.poleSample || next.poleHeight !== gate.poleHeight) {
      observeHeight(next);
    }
    gate = { ...gate, ...next };
    const after = canDrive();
    const ctlEnabled = gate.connected && gate.driver && gate.robot;
    if (pause || (before && !after)) {
      // The old video can time out while the reclaimed socket waits for its first frame.
      halt({ keepTurn: pause ?? pausedTurn });
    }
    if (pausedTurn && (gate.ended || !gate.driver || !gate.robot || !gate.standing)) setRotation(0);
    if (pausedTurn && gate.connected && gate.clientId === pausedTurn.clientId) {
      // A pong for a ping sent after the stop confirms the old socket survived.
      if (gate.confirmedAt > pausedTurn.pausedAt) setRotation(0);
    } else if (pausedTurn && gate.connected) {
      reclaimRotation();
    }
    if (!gate.autoReady) {
      lastTap = null;
      if (pole.press) pole.press.second = false;
    }
    if (pole.source === 'auto' && (!gate.autoReady || atLimit(pole.dir))) stopPole();
    const blocked = !ctlEnabled || !gate.standing || gate.stalled || !gate.autoReady;
    els.rotateLeft.disabled = blocked && pausedTurn?.turn !== -1;
    els.rotateRight.disabled = blocked && pausedTurn?.turn !== 1;
    if ((rotation || pendingTurn) && (!gate.standing || !gate.autoReady)) {
      setRotation(0);
      tick();
    }
    for (const b of [els.poleUp, els.poleDown, els.stand]) b.disabled = !ctlEnabled;
    els.park.disabled = !ctlEnabled && !pausedTurn;
    els.joystick.classList.toggle('disabled', !ctlEnabled);
    els.joystick.setAttribute('aria-disabled', String(!ctlEnabled));
    els.estop.disabled = !gate.connected && !pausedTurn;
  }
  setGate({});

  return {
    setGate,
    halt,
    /** The server sent `estop`: stop all input loops; driving resumes after a release. */
    remoteStop: latched,
    motionExpired(motionId) {
      if (motionId == null) return false;
      // The watchdog may be the first sign of an outage. Only a new socket can resume.
      if (motionId === rotationId) {
        setRotation(0, resumableTurn());
        tick();
      } else if (motionId === pole.motionId) {
        stopPole();
      } else return false;
      return true;
    },
    needsNeutral: () => needsNeutral,
    isBoosting: boosting,
    dispose() {
      clearInterval(driveTimer);
      stopPole();
    },
  };
}
