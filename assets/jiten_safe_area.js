(function () {
  if (location.origin !== 'https://jiten.moe' || window.__jitenRefreshInsets) return;

  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = 1;
  const pixel = canvas.getContext('2d', { willReadFrequently: true });
  if (!pixel) return;

  // Keep space at the scroll boundaries and move Jiten's pinned controls
  // clear of the system bars. Normal page content can scroll under the glass.
  const rules = document.createElement('style');
  rules.textContent = String.raw`
    html.jiten-insets {
      scroll-padding-top: var(--jiten-inset-top);
      scroll-padding-bottom: var(--jiten-inset-bottom);
    }
    html.jiten-insets body::before,
    html.jiten-insets body::after {
      content: '';
      display: block;
      pointer-events: none;
    }
    html.jiten-insets body::before {
      height: var(--jiten-inset-top);
      background-color: var(--jiten-edge-top, transparent);
    }
    html.jiten-insets body::after {
      height: var(--jiten-inset-bottom);
      background-color: var(--jiten-edge-bottom, transparent);
    }
    html.jiten-insets #app {
      min-height: calc(100vh - var(--jiten-inset-top) - var(--jiten-inset-bottom));
    }
    html.jiten-home-backdrop,
    html.jiten-home-backdrop body {
      background-color: var(--jiten-home-edge, #312e81);
    }
    html.jiten-home-backdrop #app { background-color: var(--jiten-page-bg, Canvas); }
    html.jiten-insets .fixed.bottom-0 { bottom: var(--jiten-inset-bottom); }
    html.jiten-insets .fixed.bottom-4 { bottom: calc(1rem + var(--jiten-inset-bottom)); }
    html.jiten-insets .fixed.top-0,
    html.jiten-insets .sticky.top-0:not(thead) { top: var(--jiten-inset-top); }
    @media (max-width: 767px) {
      html.jiten-insets .max-md\:sticky.max-md\:top-0 { top: var(--jiten-inset-top); }
    }
    .jiten-viewport-bar {
      position: fixed;
      inset-inline: 0;
      z-index: 2147483647;
      pointer-events: none;
    }
    .jiten-viewport-bar[data-edge="top"] {
      top: 0;
      height: var(--jiten-inset-top, 0px);
      --jiten-frost-direction: to bottom;
    }
    .jiten-viewport-bar[data-edge="bottom"] {
      bottom: 0;
      height: var(--jiten-inset-bottom, 0px);
      --jiten-frost-direction: to top;
    }
    .jiten-viewport-bar[data-frosted] {
      -webkit-backdrop-filter: blur(8px);
      backdrop-filter: blur(8px);
      -webkit-mask-image: linear-gradient(var(--jiten-frost-direction), black 15%, transparent);
      mask-image: linear-gradient(var(--jiten-frost-direction), black 15%, transparent);
    }
  `;
  document.head.append(rules);
  function makeBar(edge) {
    const bar = document.createElement('div');
    bar.className = 'jiten-viewport-bar';
    bar.dataset.edge = edge;
    bar.setAttribute('aria-hidden', 'true');
    document.body.append(bar);
    return bar;
  }
  const topBar = makeBar('top');
  const bottomBar = makeBar('bottom');
  const root = document.documentElement;
  root.classList.toggle('jiten-home-backdrop', location.pathname === '/');
  const reduceTransparency = matchMedia('(prefers-reduced-transparency: reduce)');
  let insets;
  let insetRequest = 0;

  window.__jitenRefreshInsets = async function () {
    const bridge = window.flutter_inappwebview;
    if (!bridge?.callHandler) return;
    const request = ++insetRequest;
    try {
      const next = await bridge.callHandler('jitenViewportInsets');
      if (request !== insetRequest || !next || next.top < 0 || next.bottom < 0 ||
          !Number.isFinite(next.top) || !Number.isFinite(next.bottom)) return;
      if (insets?.top === next.top && insets?.bottom === next.bottom) return;
      insets = next;
      root.style.setProperty('--jiten-inset-top', `${insets.top}px`);
      root.style.setProperty('--jiten-inset-bottom', `${insets.bottom}px`);
      root.classList.add('jiten-insets');
      schedule();
    } catch (_) {
      // The platform bridge may be starting up or navigating away.
    }
  };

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

  function solidBackground(selector) {
    const element = document.querySelector(selector);
    if (!element) return;
    pixel.clearRect(0, 0, 1, 1);
    pixel.fillStyle = 'transparent';
    pixel.fillStyle = getComputedStyle(element).backgroundColor;
    pixel.fillRect(0, 0, 1, 1);
    const [r, g, b, a] = pixel.getImageData(0, 0, 1, 1).data;
    if (a === 255) return (r << 16) | (g << 8) | b;
  }

  let timer;
  let lastSent;
  let topEdge;
  let bottomEdge;

  function edgeAt(edge, previous, y, pulling, styles, solidColor) {
    // Hit testing an exposed gap can return the dark page background. During
    // rubber-banding, keep the last color sampled inside the content edge.
    if (solidColor == null && ((pulling && previous != null) || y < 0 || y >= innerHeight)) return previous;
    const color = solidColor ?? edgeColor(innerWidth, y, styles);
    if (color !== previous) {
      root.style.setProperty(`--jiten-edge-${edge}`, `#${color.toString(16).padStart(6, '0')}`);
    }
    return color;
  }

  function paint(bar, color, frosted) {
    const hex = color.toString(16).padStart(6, '0');
    const state = `${hex}:${frosted}`;
    if (bar.dataset.paint === state) return;
    bar.dataset.paint = state;
    bar.toggleAttribute('data-frosted', frosted);
    bar.style.backgroundColor = `#${hex}${frosted ? '38' : ''}`;
  }

  function sample() {
    timer = undefined;
    const bridge = window.flutter_inappwebview;
    if (!bridge?.callHandler || !insets || !innerWidth || !innerHeight) return;

    const scroll = document.scrollingElement || root;
    const offset = scroll.scrollTop;
    const maxScroll = Math.max(0, scroll.scrollHeight - scroll.clientHeight);
    const atTop = offset <= 2;
    const atBottom = offset >= maxScroll - 2;
    const page = document.body.getBoundingClientRect();
    const pullingTop = atTop && (offset < -1 || page.top > 2);
    const pullingBottom = atBottom && (offset > maxScroll + 1 ||
      (page.height >= innerHeight - 2 && page.bottom < innerHeight - 2));
    const visibleY = (y) => Math.min(innerHeight - 1, Math.max(0, y));

    const styles = new Map();
    const topY = page.top + insets.top + 1;
    const bottomY = page.bottom - insets.bottom - 2;
    // The homepage has a full-width header and footer. Read their fills even
    // when they're off-screen, before a fling can reach either edge.
    const home = location.pathname === '/';
    root.classList.toggle('jiten-home-backdrop', home);
    topEdge = edgeAt('top', topEdge, topY, pullingTop, styles,
      home ? solidBackground('#app .app-header-bar') : undefined);
    bottomEdge = edgeAt('bottom', bottomEdge, bottomY, pullingBottom, styles,
      home ? solidBackground('#app > footer') : undefined);
    const top = (atTop ? topEdge : undefined) ??
      edgeColor(innerWidth, visibleY(atTop ? topY : insets.top / 2), styles);
    const bottom = (atBottom ? bottomEdge : undefined) ??
      edgeColor(innerWidth, visibleY(atBottom ? bottomY : innerHeight - insets.bottom / 2), styles);
    paint(topBar, top, !atTop && !reduceTransparency.matches);
    paint(bottomBar, bottom, !atBottom && !reduceTransparency.matches);

    // WKWebView has one overhang color. Set it to the nearer edge before the
    // scroll view bounces, and follow the pull direction on short pages.
    const nearerTop = pullingTop || (!pullingBottom && offset <= maxScroll / 2);
    const overhang = (nearerTop ? topEdge ?? bottomEdge : bottomEdge ?? topEdge) ?? null;
    if (home && overhang != null) {
      const backing = `#${overhang.toString(16).padStart(6, '0')}`;
      if (root.style.getPropertyValue('--jiten-home-edge') !== backing) {
        root.style.setProperty('--jiten-home-edge', backing);
      }
    }
    const key = `${top}:${bottom}:${overhang}`;
    if (lastSent === key) return;
    lastSent = key;
    bridge.callHandler('jitenSafeArea', top, bottom, overhang).then((accepted) => {
      if (!accepted && lastSent === key) lastSent = undefined;
    }).catch(() => {
      if (lastSent === key) lastSent = undefined;
    });
  }

  function schedule() {
    if (timer === undefined) timer = setTimeout(sample, 32);
  }

  window.addEventListener('flutterInAppWebViewPlatformReady', window.__jitenRefreshInsets);
  window.addEventListener('pageshow', window.__jitenRefreshInsets);
  window.addEventListener('resize', () => {
    window.__jitenRefreshInsets();
    schedule();
  });
  window.addEventListener('scroll', schedule, { capture: true, passive: true });
  document.addEventListener('load', schedule, true);
  document.addEventListener('transitionend', schedule, true);
  reduceTransparency.addEventListener('change', schedule);
  new MutationObserver(schedule).observe(document.documentElement, {
    subtree: true, childList: true, attributes: true, attributeFilter: ['class', 'style'],
  });
  window.__jitenRefreshInsets();
})();
