// Run in the browser console on the simulator's fresh Congress join page with the code filled in.
// Synthetic tracks keep the computer's camera and microphone off.
(async () => {
  const get = (id) => document.getElementById(id);
  const check = (condition, message) => { if (!condition) throw new Error(message); };
  const waitFor = async (test, message) => {
    const start = performance.now();
    while (!test()) {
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
  const remote = get('remote-video').srcObject;
  const local = () => get('self-view').srcObject;
  let requestedVideo = false;
  try {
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
    check(!remote.getVideoTracks().length, 'iPad sent video');
    get('share-camera').click();
    check(camera.readyState === 'ended', 'Returning to text left the camera on');
    check(local().getAudioTracks()[0] === mic && mic.readyState === 'live', 'Lost the microphone');

    let grant;
    media.getUserMedia = () => new Promise((resolve) => { grant = resolve; });
    get('share-camera').click();
    get('display-text').value = 'Text wins';
    get('message-form').requestSubmit();
    grant(new MediaStream([late]));
    await waitFor(() => late.readyState === 'ended', 'Late permission replaced the message');
    const stick = get('joystick');
    const rect = stick.getBoundingClientRect();
    get('display-text').focus();
    stick.dispatchEvent(new PointerEvent('pointerdown', {
      bubbles: true, pointerId: 1, clientX: rect.x + rect.width / 2, clientY: rect.y + rect.height / 2,
    }));
    document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, code: 'Space', key: ' ' }));
    stick.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, pointerId: 1 }));
    await waitFor(() => !get('estop-banner').hidden, 'Space did not stop after using the joystick');

    media.getUserMedia = async () => new MediaStream([shared]);
    get('share-camera').click();
    await waitFor(() => local()?.getVideoTracks()[0] === shared, 'Second opt-in failed');
    get('btn-control').click();
    await waitFor(() => shared.readyState === 'ended', 'Release left the driver camera on');
    check(get('message-form').hidden && get('display-text').value === '', 'Viewer kept the draft');
    return 'Congress camera and control checks passed';
  } finally {
    media.getUserMedia = original;
    clearInterval(draw);
    for (const track of [mic, camera, late, shared]) track.stop();
    await audio.close();
  }
})();
