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
//   pole {action:'up'|'down'} immediately and every 200 ms while held; pole {action:'stop'} on release
//   kickstand {action:'deploy'|'retract'} on click (Park / Stand)
//   stop                    E-STOP button or Space, from any role
//
// E-STOP latch: after `stop` (from anyone; the server tells everyone with `estop`) and after
// Park, the server ignores drive and pole moves until the driver sends a neutral drive. On
// either, this client halts (pole released, input must return to neutral, like on blur), sends
// one neutral drive to re-arm once it may, and only drives again after the user has let go.

const DRIVE_INTERVAL_MS = 50;
const POLE_REPEAT_MS = 200;
const POLE_NUDGE_MS = 400;          // keyboard-activated pole button: one short move
export const NORMAL_SCALE = 0.6;
export const BOOST_SCALE = 1.0;

const KEYMAP = {
  KeyW: 'fwd', ArrowUp: 'fwd',
  KeyS: 'back', ArrowDown: 'back',
  KeyA: 'left', ArrowLeft: 'left',
  KeyD: 'right', ArrowRight: 'right',
};

const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));
const round3 = (v) => Math.round(v * 1000) / 1000 || 0;   // `|| 0` turns -0 into 0

function isTextField(el) {
  return el instanceof HTMLElement && (el.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName));
}

/**
 * @param els   { joystick, poleUp, poleDown, park, stand, estop, boost }
 * @param send  (msg) => boolean
 * @param onEStop  () => void, UI feedback
 * @param onBoostChange (boolean) => void
 * @param onNeedsNeutral (boolean) => void, true while held input waits to be released
 */
export function createControls({ els, send, onEStop, onBoostChange, onNeedsNeutral }) {
  const keys = { fwd: false, back: false, left: false, right: false };
  const joy = { pointerId: null, throttle: 0, turn: 0 };
  let shiftHeld = false;
  let boostToggle = false;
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
  let rearmPending = false;
  let pole = { dir: null, timer: 0, source: null };

  function setNeedsNeutral(v) {
    if (needsNeutral === v) return;
    needsNeutral = v;
    onNeedsNeutral?.(v);
  }

  const canDrive = () => gate.connected && gate.driver && gate.robot && !gate.stalled && focused && visible;
  const boosting = () => shiftHeld || boostToggle;

  function rawInput() {
    let throttle = (keys.fwd ? 1 : 0) - (keys.back ? 1 : 0);
    let turn = (keys.right ? 1 : 0) - (keys.left ? 1 : 0);
    if (joy.pointerId !== null) {
      throttle += joy.throttle;
      turn += joy.turn;
    }
    return { throttle: clamp(throttle, -1, 1), turn: clamp(turn, -1, 1) };
  }

  function currentDrive() {
    const { throttle, turn } = rawInput();
    if (throttle === 0 && turn === 0) {
      setNeedsNeutral(false);
      return { throttle: 0, turn: 0 };
    }
    if (needsNeutral || rearmPending || !canDrive()) return { throttle: 0, turn: 0 };
    const s = boosting() ? BOOST_SCALE : NORMAL_SCALE;
    return { throttle: round3(throttle * s), turn: round3(turn * s) };
  }

  function tick() {
    const d = currentDrive();
    const nonZero = d.throttle !== 0 || d.turn !== 0;
    const mayControl = gate.connected && gate.driver && gate.robot;
    if (nonZero) {
      send({ type: 'drive', throttle: d.throttle, turn: d.turn });
      lastSentNonZero = true;
    } else if (lastSentNonZero || (rearmPending && mayControl)) {
      // After losing the driver role or the robot the server has already stopped it. The zero
      // also re-arms a latched stop; until it goes out, currentDrive() stays at zero.
      if (mayControl && send({ type: 'drive', throttle: 0, turn: 0 })) rearmPending = false;
      lastSentNonZero = false;
    }
  }

  // Release → zero goes out immediately rather than on the next tick.
  function inputChanged() {
    const d = currentDrive();
    if (d.throttle === 0 && d.turn === 0 && lastSentNonZero) tick();
  }

  const driveTimer = setInterval(tick, DRIVE_INTERVAL_MS);

  /** Stops everything this client is doing; inputs must go neutral before driving again. */
  function halt({ clearInputs = false } = {}) {
    if (clearInputs) {
      for (const k in keys) keys[k] = false;
      shiftHeld = false;
      releaseJoystick();
    }
    setNeedsNeutral(true);
    stopPole();
    tick();
  }

  /** The server latched a stop: halt, and re-arm with a neutral drive once input is released. */
  function latched() {
    rearmPending = true;
    halt();
  }

  // ---------- Pole ----------

  function startPole(dir, source) {
    if (!canDrive()) return;
    if (pole.dir === dir) return;
    stopPole();
    pole = { dir, source, timer: 0 };
    send({ type: 'pole', action: dir });
    pole.timer = setInterval(() => {
      if (!canDrive()) { stopPole(); return; }
      send({ type: 'pole', action: dir });
    }, POLE_REPEAT_MS);
    const btn = dir === 'up' ? els.poleUp : els.poleDown;
    btn.classList.add('held');
  }

  function stopPole(source, { silent = false } = {}) {
    if (!pole.dir) return;
    if (source && pole.source !== source) return;
    clearInterval(pole.timer);
    els.poleUp.classList.remove('held');
    els.poleDown.classList.remove('held');
    pole = { dir: null, timer: 0, source: null };
    if (!silent && gate.connected && gate.driver && gate.robot) send({ type: 'pole', action: 'stop' });
  }

  function bindHold(btn, dir) {
    btn.addEventListener('pointerdown', (e) => {
      if (btn.disabled || e.button > 0) return;
      e.preventDefault();
      btn.focus({ preventScroll: true });
      try { btn.setPointerCapture(e.pointerId); } catch { /* ignore */ }
      startPole(dir, `ptr${e.pointerId}`);
    });
    const end = (e) => stopPole(`ptr${e.pointerId}`);
    btn.addEventListener('pointerup', end);
    btn.addEventListener('pointercancel', end);
    btn.addEventListener('lostpointercapture', end);
    btn.addEventListener('contextmenu', (e) => e.preventDefault());
    // Keyboard activation (Enter on a focused button): a short nudge.
    btn.addEventListener('click', (e) => {
      if (e.detail !== 0 || btn.disabled) return;
      startPole(dir, 'nudge');
      setTimeout(() => stopPole('nudge'), POLE_NUDGE_MS);
    });
  }
  bindHold(els.poleUp, 'up');
  bindHold(els.poleDown, 'down');

  // ---------- Kickstand ----------

  // Parking latches on the server like E-STOP.
  function park() {
    if (!canDrive()) return;
    send({ type: 'kickstand', action: 'deploy' });
    latched();
  }
  els.park.addEventListener('click', park);
  els.stand.addEventListener('click', () => {
    if (canDrive()) send({ type: 'kickstand', action: 'retract' });
  });

  // ---------- E-STOP ----------

  let lastEStop = 0;
  function eStop() {
    const now = performance.now();
    if (now - lastEStop < 300) return;   // pointerdown + click from the same press
    lastEStop = now;
    send({ type: 'stop' });
    // `stop` already zeroes drive and pole on the server. Inputs aren't cleared: a held key or
    // stick must really be released (a cleared key would come back with the next auto-repeat).
    lastSentNonZero = false;
    stopPole(undefined, { silent: true });
    latched();
    onEStop?.();
  }
  els.estop.addEventListener('pointerdown', (e) => { if (e.button <= 0) eStop(); });
  els.estop.addEventListener('click', eStop);

  // ---------- Boost ----------

  function setBoostToggle(on) {
    boostToggle = on;
    onBoostChange?.(boosting());
  }
  els.boost.addEventListener('click', () => setBoostToggle(!boostToggle));

  // ---------- Keyboard ----------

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
    const dir = KEYMAP[e.code];
    if (dir) {
      e.preventDefault();
      // The first keydown may have been in the message field before focus changed.
      if (canDrive() && !e.repeat && !keys[dir]) { keys[dir] = true; inputChanged(); }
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
    const dir = KEYMAP[e.code];
    if (dir) {
      keys[dir] = false;
      inputChanged();
      return;
    }
    if (['KeyR', 'PageUp', 'KeyF', 'PageDown'].includes(e.code)) stopPole('key');
  });

  // ---------- Focus / visibility ----------

  window.addEventListener('blur', () => {
    focused = false;
    halt({ clearInputs: true });
  });
  window.addEventListener('focus', () => { focused = true; });
  document.addEventListener('visibilitychange', () => {
    visible = document.visibilityState !== 'hidden';
    if (!visible) halt({ clearInputs: true });
  });
  window.addEventListener('pagehide', () => halt({ clearInputs: true }));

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
    // One finger owns the stick; extra fingers (multi-touch) are ignored.
    if (joy.pointerId !== null || e.button > 0) return;
    focused = true;
    if (!canDrive()) return;
    e.preventDefault();
    // Leave the message field so Space stops motion while the stick is held.
    els.joystick.focus({ preventScroll: true });
    joy.pointerId = e.pointerId;
    try { els.joystick.setPointerCapture(e.pointerId); } catch { /* ignore */ }
    els.joystick.classList.add('active');
    updateJoystick(e);
  });
  els.joystick.addEventListener('pointermove', (e) => {
    if (e.pointerId === joy.pointerId) updateJoystick(e);
  });
  for (const type of ['pointerup', 'pointercancel', 'lostpointercapture']) {
    els.joystick.addEventListener(type, (e) => {
      if (e.pointerId === joy.pointerId) releaseJoystick();
    });
  }
  els.joystick.addEventListener('contextmenu', (e) => e.preventDefault());

  // ---------- Gate ----------

  function setGate(next) {
    const before = canDrive();
    gate = { ...gate, ...next };
    const after = canDrive();
    const ctlEnabled = gate.connected && gate.driver && gate.robot;
    for (const b of [els.poleUp, els.poleDown, els.park, els.stand]) b.disabled = !ctlEnabled;
    els.joystick.classList.toggle('disabled', !ctlEnabled);
    els.joystick.setAttribute('aria-disabled', String(!ctlEnabled));
    els.estop.disabled = !gate.connected;   // E-STOP works in every role and robot state
    if (before && !after) {
      // Lost the right to drive (role change, socket loss, stall): stop now.
      halt({ clearInputs: !gate.connected || !gate.driver });
    }
  }
  setGate({});

  return {
    setGate,
    halt,
    /** The server sent `estop`: stop all input loops; driving resumes after a release. */
    remoteStop: latched,
    needsNeutral: () => needsNeutral,
    isBoosting: boosting,
    dispose() {
      clearInterval(driveTimer);
      stopPole();
    },
  };
}
