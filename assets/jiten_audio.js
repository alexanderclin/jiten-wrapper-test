(function () {
  if (location.origin !== 'https://jiten.moe' || window.__jitenAudioFinished) return;

  // Keep Web Audio (such as the study timer) on WebKit's mixing path.
  try { navigator.audioSession.type = 'ambient'; } catch (_) {}

  const documentId = Date.now().toString(36) + Math.random().toString(36).slice(2);
  let nextId = 0;
  let current;

  async function call(method, data) {
    return window.flutter_inappwebview.callHandler('jitenAudio', { method, ...data });
  }

  function finish(request, outcome) {
    if (current !== request) return;
    current = undefined;
    clearTimeout(request.startTimeout);
    clearTimeout(request.finishTimeout);
    request.observer?.disconnect();
    if (request.volumeChange) request.element.removeEventListener('volumechange', request.volumeChange);
    request.abort.abort();

    if (outcome === 'stopped') {
      call('stop', { id: request.id }).catch(() => {});
    } else if (outcome === 'error') {
      call('failed', { id: request.id }).catch(() => {});
    }
    if (outcome === 'ended') request.resolve();
    else if (outcome === 'stopped') request.reject(new DOMException('Playback stopped', 'AbortError'));
    else request.reject(new DOMException('Native playback failed', 'NotSupportedError'));

    if (request.utterance) {
      const type = outcome === 'ended' ? 'end' : 'error';
      request.utterance.dispatchEvent(new Event(type));
    } else if (outcome === 'ended') {
      request.element.dispatchEvent(new Event('ended'));
    } else if (outcome === 'stopped') {
      request.element.dispatchEvent(new Event('pause'));
    } else if (request.started) {
      request.element.dispatchEvent(new Event('error'));
    }
  }

  window.__jitenAudioFinished = function (id, outcome) {
    if (current?.id === id) finish(current, outcome);
  };

  function start(target, play) {
    if (current) finish(current, 'stopped');
    const request = { id: `${documentId}-${++nextId}`, abort: new AbortController(), ...target };
    request.promise = new Promise((resolve, reject) => Object.assign(request, { resolve, reject }));
    current = request;
    request.startTimeout = setTimeout(() => finish(request, 'error'), 16000);
    Promise.resolve().then(async () => {
      if (current !== request) return;
      const started = await play(request);
      if (current !== request) return;
      clearTimeout(request.startTimeout);
      if (!started) {
        finish(request, 'error');
        return;
      }
      request.started = true;
      request.resolve();
      request.element?.dispatchEvent(new Event('playing'));
      // Recover if an OS interruption prevents a completion callback.
      if (!request.element?.loop && current === request) {
        request.finishTimeout = setTimeout(() => finish(request, 'error'), 120000);
      }
    }).catch(() => finish(request, 'error'));
    return request;
  }

  function encode(bytes) {
    let binary = '';
    for (let offset = 0; offset < bytes.length; offset += 0x8000) {
      binary += String.fromCharCode.apply(null, bytes.subarray(offset, offset + 0x8000));
    }
    return btoa(binary);
  }

  function source(element) {
    return element.src || element.currentSrc || element.querySelector('source[src]')?.src;
  }

  const maxBytes = 5 * 1024 * 1024; // Jiten's card upload limit.

  async function decode(bytes) {
    const header = String.fromCharCode(...bytes.subarray(0, 128));
    if (header.startsWith('OggS') && header.includes('OpusHead')) {
      // Some versions of WKWebView can play Ogg Opus but cannot decode
      // it with OfflineAudioContext. Use the bundled decoder for Jiten TTS.
      const Decoder = window.__jitenOpusDecoder();
      const chunks = [];
      let length = 0;
      const decoder = new Decoder({ onDecode({ left, right, samplesDecoded }) {
        length += samplesDecoded;
        if (length * 2 + 44 > maxBytes) throw new RangeError('Audio clip is too long');
        chunks.push(Float32Array.from(left.subarray(0, samplesDecoded), (sample, i) => (sample + right[i]) / 2));
      } });
      await decoder.ready;
      try {
        decoder.decode(bytes);
        const mono = new Float32Array(length);
        let offset = 0;
        for (const chunk of chunks) {
          mono.set(chunk, offset);
          offset += chunk.length;
        }
        return { channels: [mono], sampleRate: 48000, length };
      } finally {
        decoder.free();
      }
    }

    const Context = window.OfflineAudioContext || window.webkitOfflineAudioContext;
    if (!Context) throw new Error('Web Audio decoding is unavailable');
    const audio = await new Context(1, 1, 24000).decodeAudioData(bytes.buffer);
    const channels = Array.from({ length: audio.numberOfChannels }, (_, i) => audio.getChannelData(i));
    return { channels, sampleRate: audio.sampleRate, length: audio.length };
  }

  function encodeWav({ channels, sampleRate, length }) {
    const wav = new DataView(new ArrayBuffer(44 + length * 2));
    wav.setUint32(0, 0x52494646);  // RIFF
    wav.setUint32(4, wav.byteLength - 8, true);
    wav.setUint32(8, 0x57415645);  // WAVE
    wav.setUint32(12, 0x666d7420); // fmt
    wav.setUint32(16, 16, true);
    wav.setUint16(20, 1, true);    // PCM
    wav.setUint16(22, 1, true);    // Mono
    wav.setUint32(24, sampleRate, true);
    wav.setUint32(28, sampleRate * 2, true);
    wav.setUint16(32, 2, true);
    wav.setUint16(34, 16, true);
    wav.setUint32(36, 0x64617461); // data
    wav.setUint32(40, length * 2, true);
    for (let i = 0; i < length; i++) {
      const sample = channels.reduce((sum, channel) => sum + channel[i], 0) / channels.length;
      wav.setInt16(44 + i * 2, Math.max(-1, Math.min(sample, 1)) * 32767, true);
    }
    return encode(new Uint8Array(wav.buffer));
  }

  async function playClip(request, url) {
    const { element, id, abort } = request;
    const settings = { id, volume: element.muted ? 0 : element.volume, rate: element.playbackRate, loop: element.loop };
    const isHttp = url.protocol === 'https:';
    let response;
    try {
      response = await fetch(url, { signal: abort.signal, credentials: url.origin === location.origin ? 'same-origin' : 'omit' });
    } catch (error) {
      if (!isHttp || abort.signal.aborted) throw error;
    }
    if (abort.signal.aborted) return false;
    let bytes, base64;
    if (response?.ok) {
      if (Number(response.headers.get('content-length')) > maxBytes) return false;
      bytes = new Uint8Array(await response.arrayBuffer());
    } else if (isHttp) {
      base64 = await call('download', { id, url: url.href });
      if (typeof base64 !== 'string') return false;
      bytes = Uint8Array.from(atob(base64), (byte) => byte.charCodeAt(0));
    } else {
      return false;
    }
    if (abort.signal.aborted || !bytes.length || bytes.length > maxBytes) return false;
    if (await call('play', { ...settings, base64: base64 ?? encode(bytes) })) return true;
    if (abort.signal.aborted) return false;

    const audio = await decode(bytes);
    if (abort.signal.aborted || !audio.length || audio.length * 2 + 44 > maxBytes) return false;
    return await call('play', { ...settings, base64: encodeWav(audio) });
  }

  const browserPause = HTMLAudioElement.prototype.pause;
  HTMLAudioElement.prototype.play = function () {
    const originalSource = source(this);
    if (current?.element === this && current.source === originalSource) return current.promise;
    if (!originalSource) return Promise.reject(new DOMException('Missing audio source', 'NotSupportedError'));

    const request = start({ element: this, source: originalSource }, (request) =>
      playClip(request, new URL(originalSource, document.baseURI)));
    request.observer = new MutationObserver(() => {
      if (source(this) !== originalSource) finish(request, 'stopped');
    });
    request.observer.observe(this, { attributes: true, attributeFilter: ['src'], childList: true, subtree: true });
    request.volumeChange = () => call('volume', {
      id: request.id, volume: this.muted ? 0 : this.volume,
    }).catch(() => {});
    this.addEventListener('volumechange', request.volumeChange);
    return request.promise;
  };
  HTMLAudioElement.prototype.pause = function () {
    if (current?.element === this) finish(current, 'stopped');
    else browserPause.call(this);
  };

  if (window.speechSynthesis) {
    speechSynthesis.speak = function (utterance) {
      start({ utterance }, ({ id }) => call('speak', {
        id, text: utterance.text, lang: utterance.voice?.lang || utterance.lang,
        rate: utterance.rate, pitch: utterance.pitch, volume: utterance.volume,
      })).promise.catch(() => {});
    };
    speechSynthesis.cancel = function () {
      if (current?.utterance) finish(current, 'stopped');
    };
  }

  window.addEventListener('pagehide', () => {
    if (current) finish(current, 'stopped');
  });
})();
