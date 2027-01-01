// Offline KaTeX renderer bridge called by HCKaTeXRenderer (WebKitKaTeXRenderPage).
// Uses KaTeX (MIT License, see KaTeX-LICENSE.txt) strictly offline via katex.renderToString
// with trust: false, maxSize, maxExpand, and fresh per-call macros to prevent HTML/JS injection
// and macro-expansion DoS.
//
// Returns:
// - Display math: [x, y, width, height] in CSS points
// - Inline math:  [x, y, width, height, baseline, strutTop, strutBottom] in CSS points
// - Syntax / limit error: { sourceError: string }
"use strict";

const KATEX_FONT_FAMILIES = [
  "Main",
  "Math",
  "AMS",
  "Size1",
  "Size2",
  "Size3",
  "Size4",
  "Caligraphic",
  "Fraktur",
  "SansSerif",
  "Script",
  "Typewriter",
];

let fontsLoadPromise = null;

function ensureKaTeXFontsLoaded() {
  if (!fontsLoadPromise) {
    fontsLoadPromise = Promise.all(
      KATEX_FONT_FAMILIES.flatMap((family) =>
        ["", "italic ", "bold "].map((style) =>
          document.fonts.load(style + "16px KaTeX_" + family).catch(() => null)
        )
      )
    );
  }
  return fontsLoadPromise;
}

// Wait two animation frames so KaTeX glyph layout and painting settle; fall back to a short timer
// for offscreen windows on macOS where requestAnimationFrame may not fire.
function settleFrame() {
  return new Promise((done) => {
    const fallback = setTimeout(done, 80);
    requestAnimationFrame(() =>
      requestAnimationFrame(() => {
        clearTimeout(fallback);
        done();
      })
    );
  });
}

// Measure the visible union bounding box of #out and its descendants in page coordinates,
// respecting overflow clipping (critical for KaTeX `.hide-tail` 400000em radical/overline SVGs).
function measureBox(el) {
  let x0 = Infinity;
  let y0 = Infinity;
  let x1 = -Infinity;
  let y1 = -Infinity;

  function walk(node, clip) {
    const r = node.getBoundingClientRect();
    const cs = window.getComputedStyle(node);
    if (cs.display === "none" || cs.visibility === "hidden") return;

    const vx0 = clip ? Math.max(r.left, clip[0]) : r.left;
    const vy0 = clip ? Math.max(r.top, clip[1]) : r.top;
    const vx1 = clip ? Math.min(r.right, clip[2]) : r.right;
    const vy1 = clip ? Math.min(r.bottom, clip[3]) : r.bottom;
    if (vx1 > vx0 && vy1 > vy0) {
      x0 = Math.min(x0, vx0);
      y0 = Math.min(y0, vy0);
      x1 = Math.max(x1, vx1);
      y1 = Math.max(y1, vy1);
    }

    const clipsX = cs.overflowX === "hidden" || cs.overflowX === "clip";
    const clipsY = cs.overflowY === "hidden" || cs.overflowY === "clip";
    if (clipsX && clipsY) {
      return;
    }

    let nextClip = clip;
    if (clipsX || clipsY) {
      const cx0 = clipsX ? (clip ? Math.max(r.left, clip[0]) : r.left) : (clip ? clip[0] : -Infinity);
      const cy0 = clipsY ? (clip ? Math.max(r.top, clip[1]) : r.top) : (clip ? clip[1] : -Infinity);
      const cx1 = clipsX ? (clip ? Math.min(r.right, clip[2]) : r.right) : (clip ? clip[2] : Infinity);
      const cy1 = clipsY ? (clip ? Math.min(r.bottom, clip[3]) : r.bottom) : (clip ? clip[3] : Infinity);
      nextClip = [cx0, cy0, cx1, cy1];
    }

    for (const child of node.children) {
      walk(child, nextClip);
    }
  }

  walk(el, null);
  if (!isFinite(x0)) return [0, 0, 0, 0];
  const sx = window.scrollX;
  const sy = window.scrollY;
  return [
    Math.floor(x0 + sx),
    Math.floor(y0 + sy),
    Math.ceil(x1 - x0) + 1,
    Math.ceil(y1 - y0) + 1,
  ];
}

// Measure baseline, top strut, and bottom strut in page coordinates for inline math cropping.
function measureInlineLine(el) {
  const marker = document.createElement("span");
  marker.style.cssText = "display:inline-block;width:0;height:0;vertical-align:baseline";
  el.appendChild(marker);
  const sy = window.scrollY;
  const baseline = marker.getBoundingClientRect().bottom + sy;
  marker.remove();
  let top = baseline;
  let bottom = baseline;
  for (const strut of el.querySelectorAll(".strut")) {
    const r = strut.getBoundingClientRect();
    top = Math.min(top, r.top + sy);
    bottom = Math.max(bottom, r.bottom + sy);
  }
  return [baseline, top, bottom];
}

function sanitizeColorHex(raw) {
  if (typeof raw === "string" && /^#[0-9a-fA-F]{6}$/.test(raw)) {
    return raw;
  }
  return "#000000";
}

window.renderKaTeX = async (tex, display, points, colorHex, maxWidth, maxHeight) => {
  if (typeof window.katex?.renderToString !== "function") {
    throw new Error("KaTeX engine is unavailable");
  }
  await ensureKaTeXFontsLoaded();

  const out = document.getElementById("out");
  if (!out) {
    throw new Error("Render container #out is missing");
  }
  out.textContent = "";

  if (typeof tex !== "string" || tex.trim().length === 0) {
    return { sourceError: "LaTeX 公式为空" };
  }

  const isDisplay = Boolean(display);
  const rawPoints = Number(points);
  const safePoints = Number.isFinite(rawPoints) ? Math.min(Math.max(rawPoints, 8), 96) : 17;
  const safeColor = sanitizeColorHex(colorHex);

  out.className = isDisplay ? "block" : "inline";
  out.style.fontSize = safePoints + "px";
  out.style.color = safeColor;

  let renderedHTML;
  try {
    renderedHTML = window.katex.renderToString(tex, {
      displayMode: isDisplay,
      throwOnError: true,
      output: "html",
      strict: "ignore",
      trust: false,
      maxSize: 100,
      maxExpand: 500,
      macros: {},
    });
  } catch (error) {
    const parseError = window.katex?.ParseError;
    const message = error && typeof error.message === "string" ? error.message : String(error);
    if ((parseError && error instanceof parseError) || /Too many expansions|KaTeX parse error/i.test(message)) {
      return { sourceError: message };
    }
    throw error;
  }

  out.innerHTML = renderedHTML;
  // Belt-and-suspenders DOM guard: trust:false should never emit links, scripts, frames, or images.
  if (out.querySelector("a, script, iframe, object, embed, img, form, audio, video")) {
    out.textContent = "";
    return { sourceError: "公式包含受限 HTML 元素，已回退文本排版" };
  }
  out.getBoundingClientRect();
  await document.fonts.ready;
  await settleFrame();

  const box = measureBox(out);
  const capW = Number(maxWidth) > 0 ? Number(maxWidth) : 2048;
  const capH = Number(maxHeight) > 0 ? Number(maxHeight) : 2048;
  if (box[2] <= 0 || box[3] <= 0) {
    return { sourceError: "KaTeX 渲染输出为空" };
  }
  if (box[2] > capW * 2 || box[3] > capH * 2) {
    return { sourceError: "公式尺寸超过安全渲染上限" };
  }

  if (isDisplay) {
    return box;
  }
  return [...box, ...measureInlineLine(out)];
};
