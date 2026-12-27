// Run on fresh localhost simulator join pages in normal mode and Congress mode with audio on.
// Fill in the code first. The normal branch also checks an opt-out across mode changes.
// Repeat in normal mode with ?silentJoin to submit a stale, audio-disabled Congress form.
// Synthetic tracks keep the computer's camera and microphone off.
(async () => {
  const get = (id) => document.getElementById(id);
  const check = (condition, message) => { if (!condition) throw new Error(message); };
  const waitFor = async (test, message) => {
    const start = performance.now();
    while (!test()) {
      check(performance.now() - start < 8000, message);
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
  };
  check(location.hostname === 'localhost' && !get('connect-overlay').hidden &&
    !get('in-send-mic').disabled, 'Open the simulator join page with audio on');
  check(get('in-send-mic').checked, 'Missing microphone default');
  const media = navigator.mediaDevices;
  const capture = media.getUserMedia;
  const send = WebSocket.prototype.send;
  const audio = new AudioContext();
  const makeMic = () => audio.createMediaStreamDestination().stream.getAudioTracks()[0];
  const initial = makeMic(), late = makeMic(), active = makeMic(), mic = makeMic();
  const camera = document.createElement('canvas').captureStream(10).getVideoTracks()[0];
  const offers = [];
  const nextOffer = async (message) => {
    await waitFor(() => offers.length, message);
    return offers.shift();
  };
  let socket;
  let join;
  let replacement;
  try {
    // Keep the real join and replacement handshake. Control the timing of media replies.
    WebSocket.prototype.send = function (data) {
      const message = JSON.parse(data);
      if (message.type === 'join' && !socket) {
        socket = this;
        join = data;
      }
      if (this === socket && message.type === 'offer') {
        offers.push(message);
        return;
      }
      if (this === socket && message.type === 'ice') return;
      return send.call(this, data);
    };
    if (!window.__double.state.congressMode) {
      const silentJoin = new URLSearchParams(location.search).has('silentJoin');
      if (!silentJoin) get('in-send-mic').click();
      get('in-send-cam').checked = false;
      const fetchMode = window.fetch;
      try {
        window.fetch = async (url, options) => url === '/mode'
          ? new Response('congress', { headers: { 'X-Audio-Enabled': 'false' } })
          : fetchMode(url, options);
        document.dispatchEvent(new Event('visibilitychange'));
        await waitFor(() => get('in-send-mic').disabled && get('in-send-mic').closest('label').hidden,
          'Join page left the microphone choice visible');
      } finally {
        window.fetch = fetchMode;
      }
      if (!silentJoin) {
        document.dispatchEvent(new Event('visibilitychange'));
        await waitFor(() => !get('in-send-mic').disabled, 'Normal microphone choice did not return');
        check(!get('in-send-mic').checked, 'Mode refresh lost the opt-out');
      }
      let requestedAudio = false;
      media.getUserMedia = async ({ audio }) => {
        requestedAudio ||= !!audio;
        return new MediaStream();
      };
      get('connect-form').requestSubmit();
      const offer = await nextOffer('No normal call offer');
      const audioSection = offer.sdp.split('m=audio')[1]?.split('m=')[0];
      check(!requestedAudio && audioSection?.includes('a=recvonly'),
        silentJoin ? 'Silent form requested a hidden microphone' : 'Normal join ignored mic opt-out');
      return silentJoin ? 'Silent form stayed receive-only' : 'Normal microphone opt-out survived mode changes';
    }

    let grant;
    media.getUserMedia = () => new Promise((resolve) => { grant = resolve; });
    get('connect-form').requestSubmit();
    await waitFor(() => grant, 'Missing initial microphone prompt');
    const { state } = window.__double;
    const id = state.clientId;
    const receive = socket.onmessage;
    socket.onmessage = (event) => {
      if (JSON.parse(event.data).type !== 'status') receive.call(socket, event);
    };
    const deliver = (message) => receive.call(socket, new MessageEvent('message', { data: JSON.stringify(message) }));
    const toggle = (audioEnabled) => deliver({
      ...state.status, type: 'status', session: { ...state.status.session, audioEnabled },
    });
    const rejectOffer = () => deliver({ type: 'error', code: 'offer_failed', message: 'Replaced peer' });

    toggle(false);
    toggle(true);
    grant(new MediaStream([initial]));
    await waitFor(() => initial.readyState === 'ended', 'Used a stale join grant');
    const restored = await nextOffer('No offer on restoring audio');
    check(restored.sdp.includes('a=recvonly'), 'Restoring audio opened the microphone');

    grant = null;
    get('btn-mic').click();
    await waitFor(() => grant, 'Missing manual microphone prompt');
    toggle(false);
    rejectOffer();
    grant(new MediaStream([late]));
    await waitFor(() => late.readyState === 'ended', 'Used a stale manual grant');
    check(state.media === 'idle' && get('btn-mic').hidden && get('btn-sound').hidden,
      'Late offer failure restarted text-only media');

    toggle(true);
    await nextOffer('No receive-only offer');
    media.getUserMedia = async ({ video }) => new MediaStream([video ? camera : active]);
    get('btn-mic').click();
    await nextOffer('No microphone offer');
    rejectOffer(); // Previous receive-only offer.
    get('share-camera').click();
    const both = await nextOffer('No camera and microphone offer');
    rejectOffer(); // Previous microphone offer.
    check(both.shareCamera && both.sdp.includes('m=audio'), 'Expected camera and microphone');

    // The failed answer arrives before the replacement camera-only offer can be sent.
    toggle(false);
    rejectOffer();
    check(state.media === 'negotiating', 'Late failure interrupted camera negotiation');
    const video = await nextOffer('Late failure closed the replacement camera peer');
    check(video.shareCamera && !video.sdp.includes('m=audio'), 'Camera kept an audio transceiver');
    check(active.readyState === 'ended' && camera.readyState === 'live', 'Wrong tracks after disabling audio');
    check(state.clientId === id && state.role === 'driver', 'Audio change interrupted the driver');
    get('share-camera').click();
    rejectOffer();
    toggle(true);
    await nextOffer('No offer after returning to text');
    media.getUserMedia = async () => new MediaStream([mic]);
    get('btn-mic').click();
    await waitFor(() => get('self-view').srcObject?.getAudioTracks()[0] === mic, 'Mic did not start');

    // A tab replaced by another using its client key no longer receives audio policy changes.
    const { signalingURL } = await import('/js/signaling.js');
    replacement = new WebSocket(signalingURL());
    replacement.onopen = () => replacement.send(join);
    await waitFor(() => window.__double.state.replaced, 'Original tab was not replaced');
    check(mic.readyState === 'ended', 'Replaced tab kept capturing microphone audio');
    return 'Congress audio checks passed';
  } finally {
    replacement?.close();
    WebSocket.prototype.send = send;
    media.getUserMedia = capture;
    window.__double.sig.stop();
    for (const track of [initial, late, active, mic, camera]) track.stop();
    await audio.close();
  }
})();
