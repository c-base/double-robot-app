// Run in the browser console on a fresh localhost double-dev-server join page.
(async () => {
  const get = id => document.getElementById(id);
  const check = (ok, message) => { if (!ok) throw new Error(message); };
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
  async function until(test, message) {
    const start = performance.now();
    while (!test()) {
      check(performance.now() - start < 8000, message);
      await wait(25);
    }
  }

  check(location.hostname === 'localhost' && !get('connect-overlay').hidden, 'Open the dev server join page');
  get('in-send-mic').checked = get('in-send-cam').checked = false;
  get('connect-form').requestSubmit();
  await until(() => !get('btn-stand').disabled, 'No driver controls');
  check(get('st-robot').title.includes('SIM-0001'), 'Use the simulated robot');

  const messages = [];
  let driverSocket;
  const send = WebSocket.prototype.send;
  WebSocket.prototype.send = function (data) {
    driverSocket ??= this;
    messages.push(JSON.parse(data));
    return send.call(this, data);
  };
  const drive = () => messages.findLast(m => m.type === 'drive');
  const pole = () => messages.findLast(m => m.type === 'pole')?.action;
  const height = () => get('st-pole').querySelector('.v').textContent;
  let nextPointerId = 1;
  function tap(button, pointerId = nextPointerId++) {
    const r = button.getBoundingClientRect();
    for (const type of ['pointerdown', 'pointerup', 'lostpointercapture']) {
      button.dispatchEvent(new PointerEvent(type, {
        pointerId, pointerType: 'touch', clientX: r.x + r.width / 2, clientY: r.y + r.height / 2,
      }));
    }
  }
  function tapArrow(button) {
    tap(button);
    button.dispatchEvent(new MouseEvent('click', { detail: 1 }));
  }
  const pressed = button => button.getAttribute('aria-pressed') === 'true';
  try {
    const left = get('btn-rotate-left');
    const right = get('btn-rotate-right');
    check(left && right, 'Missing rotation controls');
    get('btn-stand').click();
    await until(() => !left.disabled, 'Rotation unavailable while standing');
    tapArrow(left);
    await until(() => drive()?.turn < 0, 'No left turn');
    await wait(500);
    check(drive().throttle === 0 && pressed(left), 'Left turn must stay in place');
    check(drive().refreshOnly && drive().turn < 0, 'Rotation must refresh without restarting');
    tap(right);  // A second finger can reverse without a synthetic click.
    await until(() => drive()?.turn > 0, 'No right turn');
    check(drive().throttle === 0 && pressed(right) && !pressed(left), 'Wrong direction selected');
    right.dispatchEvent(new PointerEvent('pointerdown', { isPrimary: false }));
    check(drive().turn === 0 && !pressed(right), 'A second finger must stop even without click');
    right.dispatchEvent(new MouseEvent('click', { detail: 1 }));
    check(!pressed(right), 'A click after pointerdown must not restart rotation');

    left.click();
    window.dispatchEvent(new KeyboardEvent('keydown', { code: 'KeyW' }));
    await until(() => drive().throttle > 0, 'Manual drive did not take over');
    window.dispatchEvent(new KeyboardEvent('keyup', { code: 'KeyW' }));
    check(!pressed(left) && drive().turn === 0, 'Rotation resumed after manual drive');

    const up = get('btn-pole-up');
    const down = get('btn-pole-down');
    const hold = { pointerId: 10, pointerType: 'touch' };
    up.dispatchEvent(new PointerEvent('pointerdown', hold));
    await wait(400);
    check(pole() === 'up', 'Hold must move the pole');
    up.dispatchEvent(new PointerEvent('pointerup', hold));
    check(pole() === 'stop', 'Release must end a hold');
    tap(up);
    check(pole() === 'stop', 'A hold must not count as a tap');
    tap(up, 0);
    check(pole() === 'up', 'Releasing pointer capture must not cancel full travel');
    tap(down);
    check(pole() === 'stop', 'Tap must cancel pole travel');

    tap(up);
    up.dispatchEvent(new PointerEvent('pointerdown', hold));
    await wait(240);
    check(messages.findLast(m => m.type === 'pole').refreshOnly, 'A slow second tap sent a new start');
    up.dispatchEvent(new PointerEvent('pointerup', hold));
    down.click();
    check(pole() === 'stop', 'Keyboard activation must stop automatic travel without reversing');
    const repeat = new KeyboardEvent('keydown', { key: 'Enter', repeat: true, cancelable: true });
    if (down.dispatchEvent(repeat)) down.click();
    check(pole() === 'stop', 'Holding Enter must not restart pole movement');

    left.click();
    tap(up);
    tap(up);
    check(pressed(left) && pole() === 'up', 'Expected both controls to be active');
    window.dispatchEvent(new Event('blur'));
    window.dispatchEvent(new Event('focus'));
    await wait(350);
    check(!pressed(left) && drive().turn === 0 && pole() === 'stop', 'Motion resumed after blur');

    if (!get('congress').hidden) {
      left.click();
      tap(up);
      tap(up);
      check(pressed(left) && pole() === 'up', 'Expected motion before editing a message');
      get('display-text').focus();
      check(!pressed(left) && drive().turn === 0 && pole() === 'stop', 'Typing must stop motion');
      tapArrow(left);
      check(pressed(left) && document.activeElement === left, 'Rotation must leave the message field');
      document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { code: 'Space', bubbles: true }));
      check(!pressed(left), 'Space must stop rotation after editing a message');
      await wait(350);
    }

    left.click();
    tap(up);
    tap(up);
    // Block the browser long enough for both server watchdogs to expire.
    const resumeAt = performance.now() + 750;
    while (performance.now() < resumeAt) { /* simulate a stalled tab */ }
    await wait(300);
    check(!pressed(left) && drive().turn === 0 && pole() === 'stop', 'Motion resumed after a missed refresh');

    for (const [dir, limit] of [['up', '100%'], ['down', '0%']]) {
      const button = get('btn-pole-' + dir);
      tap(button);
      check(pole() === 'stop', 'Single tap must stop on release');
      tap(button);
      check(pole() === dir, 'Double-tap must keep moving ' + dir);
      await until(() => height() === limit && pole() === 'stop', 'Failed to stop at ' + limit);
    }

    // A different driver moves away from the limit between two height reports.
    const { signalingURL } = await import('/js/signaling.js');
    const other = new WebSocket(signalingURL());
    let heartbeat;
    try {
      await until(() => other.readyState === WebSocket.OPEN, 'Could not open a second connection');
      other.send(JSON.stringify({
        type: 'join', v: 1, code: get('in-code').value, clientKey: 'pole-test', wantControl: false,
      }));
      heartbeat = setInterval(() => other.send(JSON.stringify({ type: 'ping', t: performance.now() })), 1000);
      other.send(JSON.stringify({ type: 'takeControl' }));
      await until(() => down.disabled, 'The second driver could not take control');
      other.send(JSON.stringify({ type: 'pole', action: 'up' }));
      await wait(160);
      get('btn-control').click();
      await until(() => !down.disabled, 'Could not retake control');
      tap(down);
      tap(down);
      check(pole() === 'down', 'A stale height prevented travel after takeover');
      await until(() => pole() === 'stop' && height() === '0%', 'Takeover stopped short');

      const key = (type, code) => window.dispatchEvent(new KeyboardEvent(type, { code }));
      key('keydown', 'KeyW');
      await until(() => drive()?.throttle > 0, 'No drive before viewer E-STOP');
      other.send(JSON.stringify({ type: 'stop' }));
      await until(() => window.__double.state.needsNeutral, 'Viewer E-STOP did not require release');
      check(drive().stopId == null, 'The driver acknowledged E-STOP with a key still held');
      const stopped = messages.length;
      if (!get('congress').hidden) {
        get('display-text').focus();
        check(drive().stopId == null, 'Editing a message cleared the held W key');
      }
      tap(up);
      tap(up);
      up.click();
      key('keydown', 'KeyR');
      key('keyup', 'KeyR');
      key('keydown', 'KeyS');
      key('keyup', 'KeyS');
      key('keydown', 'ArrowUp');
      key('keyup', 'ArrowUp');
      check(drive().stopId == null, 'Releasing ArrowUp cleared the held W key');
      window.dispatchEvent(new Event('blur'));
      window.dispatchEvent(new Event('focus'));
      check(drive().stopId == null, 'Window blur cleared the held W key');
      tap(up);
      tap(up);
      await wait(250);
      check(!messages.slice(stopped).some(m =>
        m.type === 'pole' || (m.type === 'drive' && (m.stopId != null || m.turn || m.throttle))
      ), 'Motion started before releasing the held drive key');
      const stick = get('joystick');
      const rect = stick.getBoundingClientRect();
      stick.dispatchEvent(new PointerEvent('pointerdown', {
        pointerId: 99, clientX: rect.x + rect.width / 2, clientY: rect.y + rect.height / 2,
      }));
      // If the original keyup was lost while unfocused, tapping the same key recovers.
      key('keydown', 'KeyW');
      key('keyup', 'KeyW');
      check(drive().stopId == null, 'A finger on the centered joystick re-armed motion');
      window.dispatchEvent(new Event('blur'));
      stick.dispatchEvent(new PointerEvent('lostpointercapture', { pointerId: 99 }));
      window.dispatchEvent(new Event('focus'));
      left.click();
      check(!pressed(left) && drive().stopId == null, 'Window blur released the joystick');
      if (!get('congress').hidden) {
        get('display-text').focus();
        left.click();
        check(!pressed(left) && drive().stopId == null, 'Editing a message released the joystick');
      }
      // The old release never reached the page. A new joystick tap must not steer.
      tap(stick, 100);
      check(drive().stopId != null, 'Release did not acknowledge the viewer E-STOP');
      tap(up);
      tap(up);
      check(pole() === 'up', 'Pole travel stayed blocked after releasing the drive key');
      tap(up);

      // The stop can arrive after focus was lost, while either input is still held.
      for (const input of ['key', 'stick']) {
        if (input === 'key') key('keydown', 'KeyW');
        else stick.dispatchEvent(new PointerEvent('pointerdown', {
          pointerId: 101, clientX: rect.x + rect.width / 2, clientY: rect.y + 5,
        }));
        await until(() => drive()?.throttle > 0, 'No drive before losing focus');
        window.dispatchEvent(new Event('blur'));
        const previousStop = window.__double.state.estop;
        other.send(JSON.stringify({ type: 'stop' }));
        await until(() => window.__double.state.estop !== previousStop, 'Viewer stop did not arrive');
        window.dispatchEvent(new Event('focus'));
        const beforeTap = messages.length;
        tap(up);
        tap(up);
        left.click();
        check(drive().stopId == null && !pressed(left) &&
          !messages.slice(beforeTap).some(m => m.type === 'pole'), 'Blur before E-STOP cleared ' + input);
        if (input === 'key') key('keyup', 'KeyW');
        else stick.dispatchEvent(new PointerEvent('pointerup', { pointerId: 101 }));
        check(drive().stopId != null, 'Release did not re-arm after blur with ' + input);
      }
    } finally {
      clearInterval(heartbeat);
      other.close();
    }

    // Reverse before the next height report. The last reported 0% may already be stale.
    up.dispatchEvent(new PointerEvent('pointerdown', hold));
    await wait(140);
    up.dispatchEvent(new PointerEvent('pointerup', hold));
    tap(down);
    tap(down);
    check(pole() === 'down', 'A stale height prevented reversal');
    await until(() => pole() === 'stop' && height() === '0%', 'Quick reversal stopped short');

    // The hub can keep broadcasting the same reading while the robot misses a poll.
    const onMessage = driverSocket.onmessage;
    const { poleHeight, poleSample } = window.__double.state.status.robot;
    driverSocket.onmessage = event => {
      const m = JSON.parse(event.data);
      if (m.type === 'status') Object.assign(m.robot, { poleHeight, poleSample });
      onMessage.call(driverSocket, new MessageEvent('message', { data: JSON.stringify(m) }));
    };
    try {
      up.dispatchEvent(new PointerEvent('pointerdown', hold));
      await wait(500);
      up.dispatchEvent(new PointerEvent('pointerup', hold));
      await wait(1200);
      tap(down);
      tap(down);
      await wait(220);
      check(pole() === 'down', 'A missed poll made the old endpoint look current');
      // The robot can retransmit an earlier 0% packet between two real readings.
      for (const [i, value] of [0.10, 0, 0.06].entries()) {
        const status = structuredClone(window.__double.state.status);
        status.type = 'status';
        status.robot.poleHeight = value;
        status.robot.poleSample = poleSample + i + 1;
        onMessage.call(driverSocket, new MessageEvent('message', { data: JSON.stringify(status) }));
        await wait(0);
      }
      check(pole() === 'down', 'A retransmitted endpoint stopped the reversal');
    } finally {
      driverSocket.onmessage = onMessage;
    }
    await until(() => pole() === 'stop' && height() === '0%', 'Missed poll stopped travel early');

    // A queued limit from before the move and one later retransmission are not two polls.
    const oldLimit = structuredClone(window.__double.state.status);
    const outbound = [];
    driverSocket.onmessage = event => {
      if (JSON.parse(event.data).type !== 'status') onMessage.call(driverSocket, event);
    };
    try {
      // The move and subsequent pings wait upstream before the connection recovers.
      driverSocket.send = data => outbound.push(data);
      up.dispatchEvent(new PointerEvent('pointerdown', hold));
      await wait(500);
      const move = outbound.splice(0);
      up.dispatchEvent(new PointerEvent('pointerup', hold));
      const released = performance.now();
      await wait(900);
      for (const data of move) WebSocket.prototype.send.call(driverSocket, data);
      await wait(500);
      delete driverSocket.send;
      for (const data of outbound) driverSocket.send(data);
      const reportLimit = () => {
        oldLimit.robot.poleSample++;
        onMessage.call(driverSocket, new MessageEvent('message', { data: JSON.stringify(oldLimit) }));
      };
      reportLimit();
      await until(() => window.__double.state.confirmedAt > released, 'No pong after raising the pole');
      tap(down);
      tap(down);
      oldLimit.ts += 1500;
      reportLimit();
      await wait(20);
      check(pole() === 'down', 'A queued limit and one retransmission stopped travel');
      // Delivery stalls for a second, but the iPad sent both reports within 100 ms.
      await wait(1100);
      oldLimit.ts += 100;
      reportLimit();
      await wait(20);
      check(pole() === 'down', 'Network delay made duplicates look like separate polls');
      // One missed poll can leave only retries of the old packet, even a second apart.
      for (let i = 0; i < 4; i++) {
        oldLimit.ts += 250;
        reportLimit();
        await wait(0);
      }
      check(pole() === 'down', 'A burst of stale retries stopped travel');
      await until(() => window.__double.state.confirmedAt > released + 3000, 'No pong after recovery');
      oldLimit.ts += 250;
      reportLimit();
      await wait(20);
      check(pole() === 'down', 'Outbound delay consumed the retry window');
    } finally {
      delete driverSocket.send;
      driverSocket.onmessage = onMessage;
    }
    await until(() => pole() === 'stop' && height() === '0%', 'Travel never reached the confirmed limit');

    // Queue an actual endpoint report from before the opposite move, including any pongs
    // behind it. WebSocket delivery preserves that order even when the network stalls.
    const queued = [];
    const previous = window.__double.state.status.robot.poleSample;
    driverSocket.onmessage = event => {
      const m = JSON.parse(event.data);
      if (queued.length || (m.type === 'status' && m.robot.poleSample !== previous)) queued.push(event);
      else onMessage.call(driverSocket, event);
    };
    try {
      await until(() => queued.length, 'No new height sample');
      up.dispatchEvent(new PointerEvent('pointerdown', hold));
      await wait(500);
      up.dispatchEvent(new PointerEvent('pointerup', hold));
      await wait(1100);
      onMessage.call(driverSocket, queued.shift());
      await wait(0);
      tap(down);
      tap(down);
      check(pole() === 'down', 'A delayed endpoint prevented reversal');
    } finally {
      driverSocket.onmessage = onMessage;
      for (const event of queued) onMessage.call(driverSocket, event);
    }
    await until(() => pole() === 'stop' && height() === '0%', 'Delayed report stopped travel early');

    left.click();
    await wait(120);
    const expired = drive().motionId;
    left.click();
    up.dispatchEvent(new PointerEvent('pointerdown', hold));
    driverSocket.dispatchEvent(new MessageEvent('message', {
      data: JSON.stringify({ type: 'error', code: 'motion_expired', motionId: expired }),
    }));
    check(pole() === 'up', 'An old rotation timeout stopped a new pole hold');
    await wait(350);
    up.dispatchEvent(new PointerEvent('pointerup', hold));

    right.click();
    tap(up);
    tap(up);
    const r = left.getBoundingClientRect();
    const press = { pointerId: 23, clientX: r.x + 10, clientY: r.y + 10 };
    left.dispatchEvent(new PointerEvent('pointerdown', press));
    get('btn-estop').click();
    left.dispatchEvent(new PointerEvent('pointerup', press));
    left.dispatchEvent(new MouseEvent('click', { detail: 1 }));
    check(!pressed(left), 'A press that began before E-STOP must not start rotation');
    right.click();
    get('btn-estop').click();
    check(!pressed(right), 'A second E-STOP must work immediately');
    const stoppedAt = messages.length;
    await wait(350);
    check(messages.slice(stoppedAt).some(m =>
      m.type === 'drive' && m.stopId != null && m.throttle === 0 && m.turn === 0
    ), 'The driver did not acknowledge E-STOP with a neutral command');
    check(!pressed(right) && !messages.slice(stoppedAt).some(m =>
      (m.type === 'drive' && (m.turn || m.throttle)) || (m.type === 'pole' && m.action !== 'stop')
    ), 'Motion resumed after E-STOP');

    return 'Driver controls passed';
  } finally {
    get('btn-estop').click();
    WebSocket.prototype.send = send;
  }
})();
