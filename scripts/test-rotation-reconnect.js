// Run on a fresh localhost simulator or dev-server join page with the code filled in.
(async () => {
  const get = id => document.getElementById(id);
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
  const check = (ok, message) => { if (!ok) throw new Error(message); };
  const { state } = window.__double;
  const left = get('btn-rotate-left');
  const right = get('btn-rotate-right');
  const up = get('btn-pole-up');
  async function until(test, message) {
    const deadline = performance.now() + 8000;
    while (!test()) {
      check(performance.now() < deadline, message);
      await wait(20);
    }
  }
  check(location.hostname === 'localhost' && state.showConnect, 'Open the localhost join page');
  const send = WebSocket.prototype.send;
  const close = WebSocket.prototype.close;
  const queued = [];
  const commands = [];
  let driver;
  let blockedSocket;
  let dropResume = false;
  let holdReady = false;
  let readyStatus;
  let offline = false;
  WebSocket.prototype.send = function (data) {
    const m = JSON.parse(data);
    if (m.type === 'join' && m.clientKey === state.clientKey) {
      if (offline) return this.close();
      driver = this;
      if (holdReady) {
        const receive = this.onmessage;
        this.onmessage = event => {
          const message = JSON.parse(event.data);
          if (holdReady && message.type === 'status' && message.session.driverVideoConnected) {
            readyStatus = event;
          } else receive.call(this, event);
        };
      }
    }
    if (this === driver && dropResume && m.resumeFrom != null) {
      dropResume = false;
      return this.close();
    }
    if (this === driver && (m.type === 'drive' || m.type === 'pole')) commands.push(m);
    if (this === blockedSocket) {
      queued.push(data);
      return;
    }
    return send.call(this, data);
  };
  function flush() {
    for (const data of queued.splice(0)) send.call(blockedSocket, data);
    blockedSocket = null;
  }
  WebSocket.prototype.close = function (...args) {
    // A recovering link may drain the old socket before the new join reaches the iPad.
    if (this === blockedSocket) flush();
    return close.apply(this, args);
  };
  const turning = () => commands.some(m => m.type === 'drive' && m.turn < 0 && !m.throttle && m.refreshOnly);
  async function deliverExpiredRepeat() {
    const repeat = queued.findIndex(data => JSON.parse(data).refreshOnly);
    check(repeat !== -1, 'No delayed refresh to deliver');
    let expired = false;
    driver.addEventListener('message', e => {
      if (JSON.parse(e.data).code === 'motion_expired') expired = true;
    });
    for (const data of queued.splice(0, repeat + 1)) send.call(driver, data);
    await until(() => expired, 'The iPad did not reject the delayed refresh');
    check(state.rotationPaused, 'Expired refresh cancelled a paused turn');
  }
  async function disconnect(button = left) {
    const previous = state.clientId;
    driver.close();
    await until(() => state.conn !== 'joined', 'Socket stayed open');
    check(button.getAttribute('aria-pressed') === 'true' && !button.disabled, 'Paused turn cannot be cancelled');
    commands.length = 0;
    return previous;
  }
  async function expectStopped(previous) {
    await until(() => state.clientId !== previous && !left.disabled &&
      left.getAttribute('aria-pressed') === 'false', 'Controls did not return to idle');
    await wait(250);
    check(!commands.some(m => m.turn || m.throttle), 'Cancelled rotation resumed');
  }
  try {
    get('in-send-mic').checked = get('in-send-cam').checked = false;
    get('connect-form').requestSubmit();
    await until(() => state.conn === 'joined', 'Could not join');
    check(state.status.robot.serial === 'SIM-0001', 'Use the simulated robot');
    get('btn-stand').click();
    await until(() => !left.disabled, 'Rotation unavailable');
    const video = get('remote-video');
    if (!state.congressMode) {
      await until(() => video.videoWidth || state.media === 'unavailable', 'No initial camera result');
    }
    const hadVideo = video.videoWidth > 0;
    left.click();
    await until(turning, 'No rotation before disconnect');
    const original = commands.find(m => m.turn < 0).motionId;
    for (let i = 0; i < 2; i++) {
      up.dispatchEvent(new PointerEvent('pointerdown'));
      up.dispatchEvent(new PointerEvent('pointerup'));
    }
    check(up.classList.contains('held'), 'Expected automatic pole travel');
    const previous = await disconnect();
    const stream = video.srcObject;
    if (hadVideo) video.srcObject = null;
    await until(() => state.clientId !== previous, 'Driver did not reconnect');
    if (hadVideo) {
      await wait(1400);
      if (state.status.session.requireVideo) {
        check(!commands.some(m => m.turn), 'Rotation resumed before the first frame');
      } else {
        check(turning() && commands.at(-1).turn < 0 && !state.videoStalled,
          'The previous camera stalled rotation while optional video was reconnecting');
      }
      video.srcObject = stream;
      video.muted = true;
      await video.play();
    }
    await until(turning, 'Rotation did not resume after a short disconnect');
    const resumed = commands.find(m => m.turn);
    check(resumed.resumeFrom === original && resumed.motionId !== original && !resumed.refreshOnly,
      'First resumed turn must identify the original motion');
    check(!commands.some(m => m.type === 'pole'), 'Pole resumed on reconnect');
    left.click();
    check(commands.at(-1).turn === 0, 'Could not stop resumed rotation');

    // The restart can get lost even after the browser receives a valid welcome.
    commands.length = 0;
    left.click();
    await until(turning, 'No rotation before repeated disconnects');
    const beforeRetry = commands.find(m => m.turn).motionId;
    dropResume = true;
    await disconnect();
    await until(turning, 'Lost turn when the first restart did not reach the iPad');
    check(!dropResume && commands.find(m => m.turn).resumeFrom === beforeRetry, 'Lost original turn identity');
    left.click();

    // The watchdog may reject a late repeat before the video or socket timeout.
    for (const reconnect of [true, false]) {
      commands.length = 0;
      left.click();
      await until(turning, 'No rotation before delayed repeat');
      blockedSocket = driver;
      await wait(550);
      await deliverExpiredRepeat();
      if (reconnect) {
        await disconnect();
        await until(turning, 'No rotation after watchdog expiry followed by disconnect');
        left.click();
      } else {
        commands.length = 0;
        flush();
        await until(() => !state.rotationPaused, 'The surviving socket did not clear the pause');
        await wait(250);
        check(!commands.some(m => m.turn), 'Watchdog expiry resumed on the same socket');
      }
    }

    if (state.status.session.requireVideo) {
      // Reverse the first test's ordering. Frames arrive before the iPad confirms video.
      commands.length = 0;
      left.click();
      await until(turning, 'No rotation before delayed iPad status');
      holdReady = true;
      await disconnect();
      await until(() => readyStatus && state.media === 'connected' && video.videoWidth && !state.videoStalled,
        'No video or driver status on reconnect');
      await wait(300);
      check(!commands.some(m => m.turn), 'Rotation resumed before the iPad confirmed video');
      holdReady = false;
      driver.onmessage(readyStatus);
      await until(turning, 'Rotation did not resume after the iPad confirmed video');
      left.click();

      // When both links go silent, the frame timeout fires before the missing-pong timeout.
      const current = state.clientId;
      const lastPing = state.confirmedAt;
      await until(() => state.confirmedAt > lastPing, 'No pong on the reclaimed socket');
      await wait(550);
      commands.length = 0;
      left.click();
      await until(turning, 'No rotation before simultaneous outage');
      blockedSocket = driver;
      video.pause();
      await until(() => state.videoStalled, 'Video did not stall');
      check(state.clientId === current && commands.at(-1).turn === 0, 'Stall did not stop rotation immediately');
      // One overdue repeat reaches the iPad before signaling abandons the old socket.
      await deliverExpiredRepeat();
      commands.length = 0;
      await until(() => state.clientId !== current, 'No reconnect after missing pongs');
      await until(turning, 'Rotation lost when video stalled before socket loss');
      check(commands.find(m => m.turn).resumeFrom != null, 'Turn restarted without reclaim');
      left.click();

      // A video-only stall stops rotation even when the picture comes back.
      commands.length = 0;
      left.click();
      await until(turning, 'No rotation before video-only stall');
      video.pause();
      await until(() => state.videoStalled, 'No video-only stall');
      commands.length = 0;
      await video.play();
      await until(() => !state.videoStalled && !state.rotationPaused, 'Stall did not clear');
      await wait(250);
      check(!commands.some(m => m.turn), 'Video recovery alone resumed rotation');
    }

    // Drop multiple reconnect attempts and allow video to stall during the outage.
    commands.length = 0;
    right.click();
    const turningRight = () => commands.some(m => m.turn > 0 && !m.throttle && m.refreshOnly);
    await until(turningRight, 'No right turn before disconnect');
    offline = true;
    await disconnect(right);
    await wait(2000);
    check(commands.length === 0, 'Sent motion while disconnected');
    offline = false;
    window.__double.sig.start();
    await until(turningRight, 'Right turn did not resume after two seconds');
    right.click();

    for (const cancel of [
      () => left.click(),
      () => get('btn-estop').click(),
      () => {
        get('btn-park').click();
        check(get('toasts').textContent.includes('Park could not be sent'), 'No offline Park warning');
      },
      () => window.dispatchEvent(new KeyboardEvent('keydown', { code: 'KeyW' })),
      () => { window.dispatchEvent(new Event('blur')); window.dispatchEvent(new Event('focus')); },
    ]) {
      commands.length = 0;
      left.click();
      await until(turning, 'No rotation before cancellation');
      const before = await disconnect();
      cancel();
      await expectStopped(before);
    }

    left.click();
    await until(turning, 'No rotation before timeout');
    offline = true;
    const before = await disconnect();
    await wait(5200);
    check(left.getAttribute('aria-pressed') === 'false', 'Retries extended the five-second timeout');
    offline = false;
    window.__double.sig.start();
    await expectStopped(before);
    return 'Rotation reconnect passed';
  } finally {
    if (state.status?.robot?.serial === 'SIM-0001') get('btn-estop').click();
    WebSocket.prototype.send = send;
    WebSocket.prototype.close = close;
  }
})();
