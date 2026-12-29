// Run in the browser console on the normal simulator join page with the code filled in.
// Repeat with /mode blocked to check the microphone default before mode discovery.
// Pause playback and withhold the next offer so no new frames can clear a stall.
(async () => {
  const { state, sig } = window.__double;
  const video = document.getElementById('remote-video');
  const stall = document.getElementById('stall');
  if (location.hostname !== 'localhost' || state.congressMode || document.getElementById('connect-overlay').hidden) {
    throw new Error('Open the normal simulator join page first');
  }
  const until = async (test, message) => {
    const start = performance.now();
    while (!test()) {
      if (performance.now() - start > 8000) throw new Error(message);
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
  };
  const send = WebSocket.prototype.send;
  const stream = video.srcObject;
  const devices = navigator.mediaDevices;
  const capture = devices.getUserMedia;
  let prompts = 0;
  let requestedMic = false;
  try {
    let failCapture;
    devices.getUserMedia = async ({ audio }) => {
      requestedMic ||= !!audio;
      prompts++;
      if (prompts > 1) throw new DOMException('Missing device', 'NotFoundError');
      return new Promise((_, reject) => {
        failCapture = () => reject(new DOMException('Device busy', 'NotReadableError'));
      });
    };
    // Let the peer connect without presenting a frame from the robot camera.
    video.srcObject = null;
    document.getElementById('in-send-cam').checked = true;
    document.getElementById('connect-form').requestSubmit();
    await until(() => failCapture, 'No initial capture request');
    if (!requestedMic) throw new Error('Normal call lost its default microphone request');
    const pending = state.clientId;
    sig.start();
    await until(() => state.clientId !== pending, 'Did not reconnect during capture');
    failCapture();
    await until(() => state.media === 'connected', 'No peer after reconnect');
    if (state.status.robot.serial !== 'SIM-0001') throw new Error('Use the simulated robot');
    if (!state.status.session.requireVideo) throw new Error('Enable Require video for driving');
    const left = document.getElementById('btn-rotate-left');
    const pole = document.getElementById(state.status.robot.poleHeight > 0.5 ? 'btn-pole-down' : 'btn-pole-up');
    document.getElementById('btn-stand').click();
    await until(() => state.status.robot.kickstand === 'retracted', 'Could not stand');
    left.click();
    for (let i = 0; i < 2; i++) {
      pole.dispatchEvent(new PointerEvent('pointerdown'));
      pole.dispatchEvent(new PointerEvent('pointerup'));
    }
    if (!left.disabled || pole.classList.contains('held')) throw new Error('Automatic motion without a frame');
    video.srcObject = stream;
    video.muted = true;
    await video.play();
    await until(() => video.videoWidth && video.currentTime > 0.3, 'No video after reconnect');
    await until(() => !left.disabled, 'Rotation stayed disabled after the first frame');
    if (prompts !== 1) throw new Error('A stale request retried media capture');
    video.pause();
    await until(() => !stall.hidden, 'The paused video did not stall');
    const before = state.clientId;
    WebSocket.prototype.send = function (data) {
      if (JSON.parse(data).type !== 'offer') send.call(this, data);
    };
    sig.start();
    await until(() => state.clientId !== before, 'Did not reconnect');
    if (prompts !== 1) throw new Error('Reconnect repeated the media prompt');
    if (document.getElementById('banner').hidden) throw new Error('No receive-only notice');
    if (stall.hidden) throw new Error('The stall cleared without a new frame');
    return 'Normal video stall survived reconnect';
  } finally {
    if (!video.srcObject) video.srcObject = stream;
    devices.getUserMedia = capture;
    WebSocket.prototype.send = send;
    sig.start();
  }
})();
