// Run in the browser console on the simulator's fresh Congress join page with the code filled in.
// Synthetic tracks keep the computer's camera and microphone off.
(async () => {
  const get = (id) => document.getElementById(id);
  const check = (condition, message) => { if (!condition) throw new Error(message); };
  const waitFor = async (test, message) => {
    const start = performance.now();
    while (!(await test())) {
      check(performance.now() - start < 8000, message);
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
  };
  check(location.hostname === 'localhost' && !get('connect-overlay').hidden, 'Open the simulator join page');
  check(get('in-send-cam').closest('label').hidden, 'Congress mode must hide the camera checkbox');
  const media = navigator.mediaDevices;
  const original = media.getUserMedia;
  const audio = new AudioContext();
  const mic = audio.createMediaStreamDestination().stream.getAudioTracks()[0];
  const canvas = document.createElement('canvas');
  const ctx = canvas.getContext('2d');
  const draw = setInterval(() => ctx.fillRect(0, 0, canvas.width, canvas.height), 100);
  const camera = canvas.captureStream(10).getVideoTracks()[0];
  const late = canvas.captureStream(10).getVideoTracks()[0];
  const shared = canvas.captureStream(10).getVideoTracks()[0];
  const secondCamera = canvas.captureStream(10).getVideoTracks()[0];
  const secondMic = audio.createMediaStreamDestination().stream.getAudioTracks()[0];
  const remote = get('remote-video').srcObject;
  const local = () => get('self-view').srcObject;
  let requestedVideo = false;
  const addTransceiver = RTCPeerConnection.prototype.addTransceiver;
  let outgoing;
  try {
    RTCPeerConnection.prototype.addTransceiver = function (track, init) {
      const transceiver = addTransceiver.call(this, track, init);
      if (track === camera) outgoing = transceiver;
      return transceiver;
    };
    media.getUserMedia = async ({ video }) => {
      requestedVideo ||= !!video;
      return new MediaStream([video ? camera : mic]);
    };
    get('in-send-mic').checked = true;
    get('connect-form').requestSubmit();
    await waitFor(() => remote.getAudioTracks().length, 'No iPad audio track');
    check(!requestedVideo && !remote.getVideoTracks().length, 'Unexpected video on join');
    get('share-camera').click();
    await waitFor(() => local()?.getVideoTracks()[0] === camera, 'Driver camera did not start');
    await waitFor(() => remote.getAudioTracks().length, 'No audio after camera opt-in');
    await waitFor(async () => {
      if (outgoing?.currentDirection !== 'sendonly') return false;
      const stats = await outgoing.sender.getStats();
      return [...stats.values()].some((s) => s.type === 'outbound-rtp' && s.framesSent > 0);
    }, 'Driver video did not reach the outgoing stream');
    check(!remote.getVideoTracks().length, 'iPad sent video');
    get('share-camera').click();
    check(camera.readyState === 'ended', 'Returning to text left the camera on');
    check(local().getAudioTracks()[0] === mic && mic.readyState === 'live', 'Lost the microphone');

    let grant;
    media.getUserMedia = () => new Promise((resolve) => { grant = resolve; });
    get('share-camera').click();
    await Promise.resolve();
    get('btn-mic').click();
    check(!mic.enabled, 'Could not mute while waiting for camera permission');
    get('display-text').value = 'Text wins';
    get('message-form').requestSubmit();
    grant(new MediaStream([late]));
    await waitFor(() => late.readyState === 'ended', 'Late permission replaced the message');
    // A repeat that began inside the editor must never become a steering command.
    const send = WebSocket.prototype.send;
    let steered = false;
    const arrow = { bubbles: true, code: 'ArrowLeft', key: 'ArrowLeft' };
    try {
      WebSocket.prototype.send = function (data) {
        const message = JSON.parse(data);
        if (message.type === 'drive' && (message.turn || message.throttle)) steered = true;
        else send.call(this, data);
      };
      get('display-text').focus();
      get('display-text').dispatchEvent(new KeyboardEvent('keydown', arrow));
      get('message-form').requestSubmit();
      document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { ...arrow, repeat: true }));
      await new Promise((resolve) => setTimeout(resolve, 160));
      check(!steered, 'An editing key repeat started steering');
      window.dispatchEvent(new KeyboardEvent('keyup', arrow));
      get('display-text').focus();
      window.__double.sig.stop();
      await waitFor(() => get('btn-estop').disabled, 'Did not disconnect');
      window.dispatchEvent(new KeyboardEvent('keydown', arrow));
      window.__double.sig.start();
      await waitFor(() => !get('btn-estop').disabled, 'Failed to rejoin Congress mode');
      check(document.activeElement === get('display-text'), 'Reconnection moved focus out of the editor');
      const letter = { bubbles: true, code: 'KeyW', key: 'w' };
      document.activeElement.dispatchEvent(new KeyboardEvent('keydown', letter));
      await new Promise((resolve) => setTimeout(resolve, 160));
      document.activeElement.dispatchEvent(new KeyboardEvent('keyup', letter));
      check(!steered, 'Interrupted editing started motion after reconnect');
    } finally {
      document.activeElement.dispatchEvent(new KeyboardEvent('keyup', arrow));
      WebSocket.prototype.send = send;
    }

    const stick = get('joystick');
    const rect = stick.getBoundingClientRect();
    get('display-text').focus();
    stick.dispatchEvent(new PointerEvent('pointerdown', {
      bubbles: true, pointerId: 1, clientX: rect.x + rect.width / 2, clientY: rect.y + rect.height / 2,
    }));
    document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, code: 'Space', key: ' ' }));
    stick.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, pointerId: 1 }));
    await waitFor(() => !get('estop-banner').hidden, 'Space did not stop after using the joystick');

    mic.stop();
    media.getUserMedia = async () => new MediaStream([secondCamera]);
    get('share-camera').click();
    await waitFor(() => local()?.getVideoTracks()[0] === secondCamera, 'Second opt-in failed');
    media.getUserMedia = () => new Promise((resolve) => { grant = resolve; });
    get('btn-mic').click();
    await Promise.resolve();
    get('share-camera').click();
    check(secondCamera.readyState === 'ended', 'Could not stop camera during microphone prompt');
    grant(new MediaStream([secondMic]));
    await waitFor(() => local()?.getAudioTracks()[0] === secondMic, 'Lost new microphone');
    check(!local().getVideoTracks().length, 'Microphone grant restarted the camera');

    media.getUserMedia = async () => new MediaStream([shared]);
    get('share-camera').click();
    await waitFor(() => local()?.getVideoTracks()[0] === shared, 'Camera did not start before release');
    get('btn-control').click();
    await waitFor(() => shared.readyState === 'ended', 'Release left the driver camera on');
    check(get('message-form').hidden && get('display-text').value === '', 'Viewer kept the draft');
    // An access code change brings the join form back. A fresh choice overrides retained tracks.
    if (get('in-code').value) {
      window.__double.state.code = 'expired';
      window.__double.sig.start();
      await waitFor(() => !get('connect-overlay').hidden, 'Expected a fresh access code prompt');
      get('in-send-mic').checked = false;
      get('connect-form').requestSubmit();
      await waitFor(() => !get('congress').hidden && remote.getAudioTracks().length, 'Could not rejoin');
      check(secondMic.readyState === 'ended' && !local()?.getAudioTracks().length, 'Rejoin ignored mic opt-out');
    }
    return 'Congress camera and control checks passed';
  } finally {
    RTCPeerConnection.prototype.addTransceiver = addTransceiver;
    media.getUserMedia = original;
    clearInterval(draw);
    for (const track of [mic, camera, late, shared, secondMic, secondCamera]) track.stop();
    await audio.close();
  }
})();
