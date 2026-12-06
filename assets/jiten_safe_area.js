(function () {
  if (location.origin !== 'https://jiten.moe') return;

  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = 1;
  const pixel = canvas.getContext('2d', { willReadFrequently: true });
  if (!pixel) return;

  function backgroundAt(x, y, styles) {
    pixel.fillStyle = 'white';
    pixel.fillRect(0, 0, 1, 1);
    // Paint the hit elements back to front so translucent panels blend into
    // the page. The canvas converts CSS colors such as OKLCH into sRGB.
    for (const element of document.elementsFromPoint(x, y).reverse()) {
      if (!styles.has(element)) styles.set(element, getComputedStyle(element).backgroundColor);
      pixel.fillStyle = 'transparent';
      pixel.fillStyle = styles.get(element);
      pixel.fillRect(0, 0, 1, 1);
    }
    const [r, g, b] = pixel.getImageData(0, 0, 1, 1).data;
    return (r << 16) | (g << 8) | b;
  }

  function edgeColor(width, y, styles) {
    const inset = Math.min(2, width / 4);
    const left = backgroundAt(inset, y, styles);
    const right = backgroundAt(width - inset, y, styles);
    if (left === right) return left;
    const middle = backgroundAt(width / 2, y, styles);
    // A card or button touching the edge should not recolor the whole bar.
    return middle === right ? right : left;
  }

  let timer;
  let lastSent;
  function sample() {
    timer = undefined;
    const bridge = window.flutter_inappwebview;
    if (!bridge?.callHandler || !innerWidth || !innerHeight) return;

    const styles = new Map();
    const top = edgeColor(innerWidth, Math.min(1, innerHeight / 2), styles);
    const bottom = edgeColor(innerWidth, Math.max(0, innerHeight - 2), styles);
    const key = `${top}:${bottom}`;
    if (lastSent === key) return;
    lastSent = key;
    bridge.callHandler('jitenSafeArea', top, bottom).then((accepted) => {
      if (!accepted && lastSent === key) lastSent = undefined;
    }).catch(() => {
      if (lastSent === key) lastSent = undefined;
    });
  }

  function schedule() {
    if (timer === undefined) timer = setTimeout(sample, 50);
  }

  window.addEventListener('flutterInAppWebViewPlatformReady', schedule);
  window.addEventListener('pageshow', schedule);
  window.addEventListener('resize', schedule);
  window.addEventListener('scroll', schedule, { capture: true, passive: true });
  document.addEventListener('load', schedule, true);
  document.addEventListener('transitionend', schedule, true);
  new MutationObserver(schedule).observe(document.documentElement, {
    subtree: true, childList: true, attributes: true, attributeFilter: ['class', 'style'],
  });
  schedule();
})();
