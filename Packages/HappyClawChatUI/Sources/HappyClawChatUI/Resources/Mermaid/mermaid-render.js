// Offline Mermaid renderer bridge called by HCMermaidRenderer (WebKitMermaidRenderPage).
// Draws into #out and returns [x, y, width, height] in CSS points, or { sourceError: string }
// for non-retryable syntax/diagram errors. Rejected promises signal environment failures so the
// native renderer can reset and retry.
"use strict";

let renderCounter = 0;
let mermaidLoadPromise = null;

function loadMermaid() {
  if (!mermaidLoadPromise) {
    mermaidLoadPromise = new Promise((resolve, reject) => {
      if (typeof window.mermaid?.render === "function") {
        resolve();
        return;
      }
      const script = document.createElement("script");
      script.src = "mermaid.min.js";
      const fail = () => {
        mermaidLoadPromise = null;
        script.remove();
        reject(new Error("Mermaid script failed to load"));
      };
      script.onerror = fail;
      script.onload = () => {
        if (typeof window.mermaid?.render === "function") {
          resolve();
        } else {
          fail();
        }
      };
      document.head.appendChild(script);
    });
  }
  return mermaidLoadPromise;
}

// Wait two animation frames so SVG layout and painting settle; fall back to a short timer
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

// Measure the union bounding box of #out and its descendants in page coordinates.
function measureElement(el) {
  let x0 = Infinity;
  let y0 = Infinity;
  let x1 = -Infinity;
  let y1 = -Infinity;
  for (const node of [el, ...el.querySelectorAll("*")]) {
    const r = node.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) continue;
    x0 = Math.min(x0, r.left);
    y0 = Math.min(y0, r.top);
    x1 = Math.max(x1, r.right);
    y1 = Math.max(y1, r.bottom);
  }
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

function extractErrorMessage(error) {
  if (!error) return "Mermaid 语法解析失败";
  if (typeof error === "string") return error;
  if (typeof error.message === "string" && error.message.length > 0) return error.message;
  if (typeof error.str === "string" && error.str.length > 0) return error.str;
  return String(error);
}

window.renderMermaid = async (source, themeConfig, maxWidth, maxHeight, maxArea) => {
  await loadMermaid();
  const out = document.getElementById("out");
  if (!out) throw new Error("Render container #out is missing");
  out.innerHTML = "";

  const cfg = themeConfig && typeof themeConfig === "object" ? themeConfig : {};
  const isDark = Boolean(cfg.isDark);
  const fontSize = Number(cfg.fontSize) > 0 ? Number(cfg.fontSize) : 14;
  const background = typeof cfg.background === "string" && cfg.background.length > 0
    ? cfg.background
    : (isDark ? "#141311" : "#EDEAE0");
  const rawVars = cfg.themeVariables && typeof cfg.themeVariables === "object"
    ? cfg.themeVariables
    : {};

  document.documentElement.style.background = background;
  document.body.style.background = background;
  out.style.background = background;
  out.style.fontSize = fontSize + "px";

  const themeVariables = Object.assign(
    {
      darkMode: isDark,
      background: background,
      fontSize: fontSize + "px",
      fontFamily: "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', 'Helvetica Neue', sans-serif",
    },
    rawVars
  );

  window.mermaid.initialize({
    startOnLoad: false,
    securityLevel: "strict",
    suppressErrorRendering: true,
    theme: "base",
    darkMode: isDark,
    fontFamily: themeVariables.fontFamily,
    fontSize: fontSize,
    htmlLabels: false,
    flowchart: { htmlLabels: false, useMaxWidth: false, curve: "basis" },
    sequence: { useMaxWidth: false },
    gantt: { useMaxWidth: false },
    journey: { useMaxWidth: false },
    class: { useMaxWidth: false },
    state: { useMaxWidth: false },
    er: { useMaxWidth: false },
    pie: { useMaxWidth: false },
    gitGraph: { useMaxWidth: false },
    themeVariables: themeVariables,
  });

  renderCounter += 1;
  const diagramId = "hc_mermaid_" + renderCounter;
  let rendered;
  try {
    rendered = await window.mermaid.render(diagramId, source);
  } catch (error) {
    const stray = document.getElementById("d" + diagramId);
    if (stray) stray.remove();
    // Once mermaid.min.js has loaded, mermaid.render rejections (including Jison {str, hash}
    // objects and diagram-specific validation errors) are non-retryable source errors.
    return { sourceError: extractErrorMessage(error) };
  }

  out.innerHTML = rendered && typeof rendered.svg === "string" ? rendered.svg : "";
  const svg = out.querySelector("svg");
  if (!svg) {
    return { sourceError: "Mermaid did not produce an SVG element." };
  }

  const maxW = Number(maxWidth) > 0 ? Number(maxWidth) : 2048;
  const maxH = Number(maxHeight) > 0 ? Number(maxHeight) : Math.min(Math.round(maxW * 1.5), 3072);
  const areaCap = Number(maxArea) > 0 ? Number(maxArea) : maxW * maxW;
  const box = svg.viewBox && svg.viewBox.baseVal;
  if (box && box.width > 0 && box.height > 0) {
    let scale = 1.0;
    if (box.width > maxW) scale = Math.min(scale, maxW / box.width);
    if (box.height * scale > maxH) scale = Math.min(scale, maxH / box.height);
    const area = (box.width * scale) * (box.height * scale);
    if (area > areaCap) scale *= Math.sqrt(areaCap / area);
    const targetWidth = Math.max(1, Math.ceil(box.width * scale));
    const targetHeight = Math.max(1, Math.ceil(box.height * scale));
    svg.style.maxWidth = "none";
    svg.setAttribute("width", String(targetWidth));
    svg.setAttribute("height", String(targetHeight));
  } else {
    svg.style.maxWidth = "none";
  }

  await settleFrame();
  return measureElement(out);
};
