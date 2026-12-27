// Run in the browser console on the simulator's fresh Congress join page with the code filled in.
// Run once per two-way audio setting. Synthetic tracks keep the computer's camera and microphone off.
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
  check(get('message-form').querySelector('label').textContent === 'Robot display', 'Wrong display label');
  check(get('message-form').querySelector('[type=submit]').textContent === 'Show message', 'Wrong submit label');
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
  const interrupted = canvas.captureStream(10).getVideoTracks()[0];
  const secondCamera = canvas.captureStream(10).getVideoTracks()[0];
  const secondMic = audio.createMediaStreamDestination().stream.getAudioTracks()[0];
  const remote = get('remote-video').srcObject;
  const local = () => get('self-view').srcObject;
  const audioEnabled = window.__double.state.audioEnabled;
  check(get('in-send-mic').closest('label').hidden === !audioEnabled &&
    get('in-send-mic').disabled === !audioEnabled, 'Wrong microphone choice on join page');
  let requestedVideo = false;
  let requestedAudio = false;
  let offeredAudio = false;
  const addTransceiver = RTCPeerConnection.prototype.addTransceiver;
  let outgoing;
  let microphone;
  try {
    RTCPeerConnection.prototype.addTransceiver = function (track, init) {
      const transceiver = addTransceiver.call(this, track, init);
      if (track === camera) outgoing = transceiver;
      if (track === 'audio' || track.kind === 'audio') offeredAudio = true;
      if (track === mic) microphone = transceiver;
      return transceiver;
    };
    media.getUserMedia = async ({ video, audio }) => {
      requestedAudio ||= !!audio;
      requestedVideo ||= !!video;
      return new MediaStream([video ? camera : mic]);
    };
    get('in-send-mic').checked = true;
    get('connect-form').requestSubmit();
    await waitFor(() => window.__double.state.conn === 'joined', 'Could not join');
    check(window.__double.state.status.session.audioEnabled === audioEnabled, 'Audio policy changed on join');
    for (const id of ['btn-mic', 'btn-sound']) {
      check(get(id).hidden === !audioEnabled && get(id).disabled === !audioEnabled, 'Wrong state for ' + id);
    }
    if (audioEnabled) await waitFor(() => remote.getAudioTracks().length, 'No robot audio track');
    else {
      get('btn-mic').click();
      check(!requestedAudio && !offeredAudio && get('tap-to-play').hidden, 'Audio active on silent join');
    }
    check(!requestedVideo && !remote.getVideoTracks().length, 'Unexpected video on join');
    get('share-camera').click();
    await waitFor(() => local()?.getVideoTracks()[0] === camera, 'Driver camera did not start');
    if (audioEnabled) await waitFor(() => remote.getAudioTracks().length, 'No audio after camera opt-in');
    await waitFor(async () => {
      if (outgoing?.currentDirection !== 'sendonly') return false;
      const stats = await outgoing.sender.getStats();
      return [...stats.values()].some((s) => s.type === 'outbound-rtp' && s.framesSent > 0);
    }, 'Driver video did not reach the outgoing stream');
    check(!remote.getVideoTracks().length, 'Robot sent video');
    if (!audioEnabled) {
      check(!requestedAudio && !offeredAudio && !remote.getAudioTracks().length, 'Camera enabled audio');
      // The iPad still owns the original camera peer if a replacement offer never reaches it.
      await waitFor(() => window.__double.state.status.session.mediaPeers === 1, 'No camera slot on the iPad');
      const createOffer = RTCPeerConnection.prototype.createOffer;
      try {
        RTCPeerConnection.prototype.createOffer = async () => { throw new Error('Simulated camera restart failure'); };
        await window.__double.rtc.start(local(), false);
        check(window.__double.state.media === 'reconnecting', 'Camera restart did not schedule a retry');
      } finally {
        RTCPeerConnection.prototype.createOffer = createOffer;
      }
      get('share-camera').click();
      await waitFor(() => camera.readyState === 'ended' && window.__double.state.media === 'idle' &&
        window.__double.state.status.session.mediaPeers === 0, 'Camera peer did not close');

      // Even an older browser explicitly offering two-way audio must get an inactive answer.
      const legacy = new RTCPeerConnection();
      try {
        const tr = legacy.addTransceiver(mic, { direction: 'sendrecv' });
        await legacy.setLocalDescription(await legacy.createOffer());
        const { sig, rtc } = window.__double;
        const handleAnswer = rtc.handleAnswer;
        try {
          rtc.handleAnswer = (sdp) => legacy.setRemoteDescription({ type: 'answer', sdp });
          sig.send({ type: 'offer', sdp: legacy.localDescription.sdp });
          await waitFor(() => tr.currentDirection, 'No answer to legacy audio offer');
          check(tr.currentDirection === 'inactive', 'Robot accepted audio while disabled');
        } finally {
          rtc.handleAnswer = handleAnswer;
          sig.send({ type: 'stopMedia' });
        }
      } finally {
        legacy.close();
      }
      return 'Congress audio disabled and camera-only checks passed';
    }
    const send = WebSocket.prototype.send;
    const createOffer = RTCPeerConnection.prototype.createOffer;
    let revoked = false;
    try {
      WebSocket.prototype.send = function (data) {
        if (JSON.parse(data).type === 'returnToText') revoked = true;
        return send.call(this, data);
      };
      // The first audio-only offer fails. The display must change immediately and audio recover.
      RTCPeerConnection.prototype.createOffer = async () => {
        RTCPeerConnection.prototype.createOffer = createOffer;
        throw new Error('Simulated offer failure on return to text');
      };
      get('share-camera').focus();
      get('share-camera').click();
      check(revoked, 'Return to text waited for a new media offer');
      check(camera.readyState === 'ended', 'Returning to text left the camera on');
      await waitFor(() => window.__double.state.media === 'connected' &&
        microphone?.currentDirection === 'sendrecv' &&
        remote.getAudioTracks().some((track) => track.readyState === 'live'),
        'Two-way audio did not recover after returning to text');
    } finally {
      RTCPeerConnection.prototype.createOffer = createOffer;
      WebSocket.prototype.send = send;
    }
    check(document.activeElement === get('display-text'), 'Return to text exposed drive keys');
    check(local().getAudioTracks()[0] === mic && mic.readyState === 'live', 'Lost the microphone');

    let grant;
    media.getUserMedia = () => new Promise((resolve) => { grant = resolve; });
    get('share-camera').click();
    await Promise.resolve();
    check(get('congress-status').textContent.includes('camera permission'), 'Missing camera permission notice');
    get('btn-mic').click();
    check(!mic.enabled, 'Could not mute while waiting for camera permission');
    get('display-text').value = 'Text wins';
    get('message-form').requestSubmit();
    await Promise.resolve();
    check(!get('congress-status').textContent.includes('camera permission'), 'Stale camera permission notice');
    grant(new MediaStream([late]));
    await waitFor(() => late.readyState === 'ended', 'Late permission replaced the message');
    const before = window.__double.state.clientId;
    get('share-camera').click();
    await Promise.resolve();
    window.__double.sig.start();
    await waitFor(() => window.__double.state.clientId !== before, 'Did not rejoin during camera prompt');
    grant(new MediaStream([interrupted]));
    await waitFor(() => interrupted.readyState === 'ended', 'Used a stale camera grant');
    check(!get('banner').hidden && get('banner').textContent.includes('permission'),
      'Reconnect hid the interrupted camera request while the mic was on');
    check(local().getAudioTracks()[0] === mic, 'Reconnect lost the existing mic');

    // Keep typing after Enter, then leave the editor while holding an arrow key.
    const drives = [];
    const steered = () => drives.some((d) => d.turn || d.throttle);
    const arrow = { bubbles: true, code: 'ArrowLeft', key: 'ArrowLeft' };
    try {
      WebSocket.prototype.send = function (data) {
        const message = JSON.parse(data);
        if (message.type !== 'drive') return send.call(this, data);
        drives.push(message);
      };
      get('display-text').focus();
      const letter = { bubbles: true, code: 'KeyW', key: 'w' };
      for (const button of [null, get('message-form').querySelector('[type=submit]'), get('clear-text')]) {
        if (button) {
          button.focus();
          button.click();
        } else {
          get('message-form').requestSubmit();
        }
        document.activeElement.dispatchEvent(new KeyboardEvent('keydown', letter));
        await new Promise((resolve) => setTimeout(resolve, 160));
        document.activeElement.dispatchEvent(new KeyboardEvent('keyup', letter));
        check(!steered() && document.activeElement === get('display-text'),
          `${button?.textContent ?? 'Enter'} exposed drive keys`);
      }
      get('display-text').dispatchEvent(new KeyboardEvent('keydown', arrow));
      get('display-text').dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, key: 'Escape' }));
      check(document.activeElement !== get('display-text'), 'Escape did not leave the editor');
      document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { ...arrow, repeat: true }));
      await new Promise((resolve) => setTimeout(resolve, 160));
      check(!steered(), 'An editing key repeat started steering');
      window.dispatchEvent(new KeyboardEvent('keyup', arrow));
      document.activeElement.dispatchEvent(new KeyboardEvent('keydown', letter));
      try {
        await waitFor(() => drives.some((d) => d.throttle > 0), 'Could not drive without cameras');
      } finally {
        document.activeElement.dispatchEvent(new KeyboardEvent('keyup', letter));
      }
      check(drives.at(-1).throttle === 0 && drives.at(-1).turn === 0, 'Release did not stop driving');
      drives.length = 0;
      get('display-text').focus();
      window.__double.sig.stop();
      await waitFor(() => get('btn-estop').disabled, 'Did not disconnect');
      window.dispatchEvent(new KeyboardEvent('keydown', arrow));
      window.__double.sig.start();
      await waitFor(() => !get('btn-estop').disabled, 'Failed to rejoin Congress mode');
      check(document.activeElement === get('display-text'), 'Reconnection moved focus out of the editor');
      document.activeElement.dispatchEvent(new KeyboardEvent('keydown', letter));
      await new Promise((resolve) => setTimeout(resolve, 160));
      document.activeElement.dispatchEvent(new KeyboardEvent('keyup', letter));
      check(!steered(), 'Interrupted editing started motion after reconnect');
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
    check(get('congress-status').textContent.includes('microphone permission'), 'Missing mic permission notice');
    get('share-camera').click();
    check(secondCamera.readyState === 'ended', 'Could not stop camera during microphone prompt');
    grant(new MediaStream([secondMic]));
    await waitFor(() => local()?.getAudioTracks()[0] === secondMic, 'Lost new microphone');
    check(!local().getVideoTracks().length, 'Microphone grant restarted the camera');

    media.getUserMedia = async () => new MediaStream([shared]);
    get('share-camera').click();
    await waitFor(() => local()?.getVideoTracks()[0] === shared, 'Camera did not start before takeover');
    const editor = get('display-text');
    editor.focus();
    editor.value = 'Unfinished message';
    const { signalingURL } = await import('/js/signaling.js');
    // A viewer using an older client may offer video before taking control.
    const viewer = new RTCPeerConnection({ bundlePolicy: 'max-bundle' });
    const video = viewer.addTransceiver('video', { direction: 'sendonly' });
    const sound = viewer.addTransceiver('audio', { direction: 'recvonly' });
    const other = new WebSocket(signalingURL());
    try {
      let joined = false;
      let answer;
      other.onopen = () => other.send(JSON.stringify({
        type: 'join', v: 1, code: get('in-code').value, clientKey: 'takeover-test', wantControl: false,
      }));
      other.onmessage = ({ data }) => {
        const message = JSON.parse(data);
        if (message.type === 'welcome') joined = message.role === 'viewer';
        if (message.type === 'answer') answer = message.sdp;
      };
      await waitFor(() => joined, 'Second browser did not join as viewer');
      async function expectAudioOnly(options, reason) {
        answer = null;
        const offer = await viewer.createOffer();
        await viewer.setLocalDescription(offer);
        other.send(JSON.stringify({ type: 'offer', sdp: offer.sdp, ...options }));
        await waitFor(() => answer, 'No answer to video offer');
        await viewer.setRemoteDescription({ type: 'answer', sdp: answer });
        check(sound.currentDirection === 'recvonly', 'Lost robot audio');
        check(video.currentDirection === 'inactive', reason);
      }
      await expectAudioOnly({ shareCamera: true }, 'Robot accepted viewer video');
      other.send('{"type":"takeControl"}');
      await waitFor(() => shared.readyState === 'ended', 'Takeover left the driver camera on');
      check(editor.value === '' && editor.readOnly, 'Viewer kept an editable draft');
      check(document.activeElement === editor, 'Takeover turned typing into keyboard shortcuts');
      const space = new KeyboardEvent('keydown', { bubbles: true, cancelable: true, code: 'Space', key: ' ' });
      check(editor.dispatchEvent(space), 'Space triggered E-STOP while typing after takeover');
      editor.blur();
      await waitFor(() => get('message-form').hidden, 'Viewer kept the message form after blur');
      await expectAudioOnly({}, 'Legacy driver video appeared without opting in');
    } finally {
      viewer.close();
      other.close();
    }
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
    for (const track of [mic, camera, late, shared, interrupted, secondMic, secondCamera]) track.stop();
    await audio.close();
  }
})();
