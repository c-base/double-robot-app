// Run in the browser console on the normal simulator join page with the code filled in.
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
  const devices = navigator.mediaDevices;
  const capture = devices.getUserMedia;
  let prompts = 0;
  try {
    devices.getUserMedia = async () => {
      prompts++;
      throw new DOMException('Denied', 'NotAllowedError');
    };
    document.getElementById('connect-form').requestSubmit();
    await until(() => video.videoWidth && video.currentTime > 0.3, 'No video after permission denial');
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
    devices.getUserMedia = capture;
    WebSocket.prototype.send = send;
    sig.start();
  }
})();
