// The access map: hovering a box traces everything it reaches and everything
// that reaches it. The selected box (data-pinned) locks its trace: hovering
// or focusing other boxes leaves it alone until the box is unselected. Hover
// is also ignored while the map moves, since boxes sliding under a still
// cursor would otherwise each take the trace in turn.
//
// The map pans and zooms by moving the SVG viewBox:
//   - drag, scroll, or the arrow keys (Shift for bigger steps) move it,
//   - Ctrl or Cmd + scroll (and trackpad pinch), the +/- keys and the buttons zoom,
//   - 0 fits the whole map.
// 100% means one SVG unit per CSS pixel.
//
// The map opens fitted, at most 100%. Once zoomed, a search keeps that zoom
// and starts again from the top-left corner; fitting forgets it.
//
// The drawer slides over the right edge of the map. Opening it never rescales
// the map: when the selected box would sit under the drawer, the map pans just
// far enough to show it.

const MAX_SCALE = 4;
const KEY_STEP = 60;
const DRAG_THRESHOLD = 4;
const REVEAL_PADDING = 24;
// Screen pixels kept clear at the top, so the column headings start below the
// zoom controls, and at the bottom, for the legend.
const TOP_INSET = 56;
const BOTTOM_INSET = 48;
const REVEAL_MS = 200;
// How long after the map last moved before hovering traces again.
const SETTLE_MS = 150;

export const AccessMap = {
  mounted() {
    this.viewport =
      this.el.closest("#access-map-viewport") || this.el.parentElement;
    this.scaleLabel = this.viewport.querySelector("[data-map-scale]");
    this.frame = null;
    this.animation = null;
    this.zoomed = false;
    this.movedAt = 0;

    this.indexGraph();
    this.home();
    this.pinned = this.el.dataset.pinned || null;
    if (this.pinned) this.reveal(this.pinned, false);

    this.onOver = (event) => {
      if (this.el.dataset.pinned || this.moving()) return;
      const node = event.target.closest("[data-node]");
      this.trace(node ? node.dataset.node : null);
    };
    this.onLeave = () => this.trace(this.el.dataset.pinned);
    this.onFocusIn = (event) => {
      if (this.el.dataset.pinned) return;
      const node = event.target.closest("[data-node]");
      if (node) this.trace(node.dataset.node);
    };
    this.onWheel = (event) => this.wheel(event);
    this.onKey = (event) => this.key(event);
    this.onDown = (event) => this.pointerDown(event);
    this.onMove = (event) => this.pointerMove(event);
    this.onUp = (event) => this.pointerUp(event);
    // A drag must not also select the box it started on.
    this.onClickCapture = (event) => {
      if (this.suppressClick) {
        event.stopPropagation();
        event.preventDefault();
        this.suppressClick = false;
      }
    };
    this.onButton = (event) => {
      const button = event.target.closest("[data-map-zoom]");
      if (!button) return;
      const action = button.dataset.mapZoom;
      if (action === "in") this.zoomBy(1.25);
      if (action === "out") this.zoomBy(0.8);
      if (action === "fit") this.fit();
    };

    this.el.addEventListener("mouseover", this.onOver);
    this.el.addEventListener("mouseleave", this.onLeave);
    this.el.addEventListener("focusin", this.onFocusIn);
    this.el.addEventListener("pointerdown", this.onDown);
    this.el.addEventListener("pointermove", this.onMove);
    this.el.addEventListener("pointerup", this.onUp);
    this.el.addEventListener("pointercancel", this.onUp);
    this.el.addEventListener("click", this.onClickCapture, true);
    this.viewport.addEventListener("wheel", this.onWheel, { passive: false });
    this.viewport.addEventListener("keydown", this.onKey);
    this.viewport.addEventListener("click", this.onButton);

    this.resizeObserver = new ResizeObserver(() => this.apply());
    this.resizeObserver.observe(this.viewport);

    this.trace(this.el.dataset.pinned);
  },

  updated() {
    // A server render puts back the original viewBox; keep the view unless the
    // map itself changed (a search or a toggle). A search that matches nothing
    // hides the map, so the view waits for the next one.
    const size = `${this.el.dataset.width}x${this.el.dataset.height}`;
    const pinned = this.el.dataset.pinned || null;
    this.indexGraph();

    if (this.el.dataset.empty === "true") {
      this.apply();
    } else if (size !== this.size) {
      if (this.zoomed) this.keepZoom();
      else this.home();
      if (pinned) this.reveal(pinned, false);
    } else {
      this.apply();
      if (pinned && pinned !== this.pinned) this.reveal(pinned, true);
    }

    if (!pinned && this.pinned) this.viewport.focus({ preventScroll: true });
    this.pinned = pinned;
    this.trace(pinned);
  },

  destroyed() {
    this.viewport.removeEventListener("wheel", this.onWheel);
    this.viewport.removeEventListener("keydown", this.onKey);
    this.viewport.removeEventListener("click", this.onButton);
    if (this.resizeObserver) this.resizeObserver.disconnect();
    if (this.frame) cancelAnimationFrame(this.frame);
    if (this.animation) cancelAnimationFrame(this.animation);
  },

  // ── View ────────────────────────────────────────────────────────────────

  content() {
    return {
      w: Number(this.el.dataset.width) || 1,
      h: Number(this.el.dataset.height) || 1,
    };
  },

  // The whole SVG, drawer or not: the drawer never changes the scale.
  box() {
    const rect = this.el.getBoundingClientRect();
    return { w: rect.width || 1, h: rect.height || 1 };
  },

  // The width the drawer covers while a box is selected.
  inset() {
    return this.el.dataset.pinned
      ? Number(this.el.dataset.drawerWidth) || 0
      : 0;
  },

  fitScale() {
    const box = this.box();
    const content = this.content();
    return Math.min(
      box.w / content.w,
      (box.h - TOP_INSET - BOTTOM_INSET) / content.h
    );
  },

  minScale() {
    return Math.min(this.fitScale() * 0.5, 1);
  },

  clampScale(scale) {
    return Math.min(MAX_SCALE, Math.max(this.minScale(), scale));
  },

  // The whole map, but never blown up past actual size.
  home() {
    const content = this.content();
    this.size = `${content.w}x${content.h}`;
    this.fit(1);
  },

  fit(maxScale = MAX_SCALE) {
    this.stopAnimation();
    this.zoomed = false;
    const box = this.box();
    const content = this.content();
    const scale = Math.min(maxScale, this.clampScale(this.fitScale()));
    this.view = {
      scale,
      x: (content.w - box.w / scale) / 2,
      y: -TOP_INSET / scale,
    };
    this.apply();
  },

  // A new map at the zoom picked for the last one, from its top-left corner,
  // centred when it is narrower than the viewport.
  keepZoom() {
    this.stopAnimation();
    const content = this.content();
    this.size = `${content.w}x${content.h}`;
    const box = this.box();
    const scale = this.clampScale(this.view.scale);
    const pad = REVEAL_PADDING / scale;
    this.view = {
      scale,
      x: Math.min((content.w - box.w / scale) / 2, -pad),
      y: -TOP_INSET / scale,
    };
    this.apply();
  },

  moving() {
    return (
      (this.drag && this.drag.moved) ||
      performance.now() - this.movedAt < SETTLE_MS
    );
  },

  // Zoom keeping the SVG point under (clientX, clientY) still.
  zoomBy(factor, clientX, clientY) {
    this.stopAnimation();
    this.movedAt = performance.now();
    this.zoomed = true;
    const rect = this.el.getBoundingClientRect();
    const px = clientX === undefined ? rect.width / 2 : clientX - rect.left;
    const py = clientY === undefined ? rect.height / 2 : clientY - rect.top;
    const { x, y, scale } = this.view;
    const next = this.clampScale(scale * factor);
    this.view = {
      scale: next,
      x: x + px / scale - px / next,
      y: y + py / scale - py / next,
    };
    this.apply();
  },

  panBy(dxPixels, dyPixels) {
    this.stopAnimation();
    this.movedAt = performance.now();
    this.view.x += dxPixels / this.view.scale;
    this.view.y += dyPixels / this.view.scale;
    this.apply();
  },

  // Pan, at the current scale, just enough to keep the box `id` clear of the
  // drawer and the edges.
  reveal(id, animate) {
    const node = this.nodes.find((n) => n.dataset.node === id);
    const rect = node && node.querySelector(".access-map-box");
    if (!rect || !this.view) return;

    const box = this.box();
    const { scale } = this.view;
    const pad = REVEAL_PADDING / scale;
    const left = Number(rect.getAttribute("x"));
    const top = Number(rect.getAttribute("y"));
    const right = left + Number(rect.getAttribute("width"));
    const bottom = top + Number(rect.getAttribute("height"));
    const visibleW = (box.w - this.inset()) / scale;
    const visibleH = (box.h - BOTTOM_INSET) / scale;

    let x = this.view.x;
    let y = this.view.y;
    if (right + pad > x + visibleW) x = right + pad - visibleW;
    if (left - pad < x) x = left - pad;
    if (bottom + pad > y + visibleH) y = bottom + pad - visibleH;
    if (top - TOP_INSET / scale < y) y = top - TOP_INSET / scale;
    if (x === this.view.x && y === this.view.y) return;

    if (
      !animate ||
      window.matchMedia("(prefers-reduced-motion: reduce)").matches
    ) {
      this.view = { ...this.view, x, y };
      this.apply();
      return;
    }

    this.stopAnimation();
    const from = { x: this.view.x, y: this.view.y };
    const start = performance.now();
    const ease = (t) => 1 - Math.pow(1 - t, 3);
    const step = (now) => {
      const t = Math.min(1, (now - start) / REVEAL_MS);
      const k = ease(t);
      this.view.x = from.x + (x - from.x) * k;
      this.view.y = from.y + (y - from.y) * k;
      this.write();
      this.animation = t < 1 ? requestAnimationFrame(step) : null;
    };
    this.animation = requestAnimationFrame(step);
  },

  stopAnimation() {
    if (this.animation) cancelAnimationFrame(this.animation);
    this.animation = null;
  },

  // Keep at least a quarter of the viewport over the map.
  clampView() {
    const box = this.box();
    const content = this.content();
    const w = box.w / this.view.scale;
    const h = box.h / this.view.scale;
    const clamp = (value, size, span) => {
      const margin = span * 0.75;
      const lo = Math.min(0, size - span) - margin;
      const hi = Math.max(0, size - span) + margin;
      return Math.min(hi, Math.max(lo, value));
    };
    this.view.x = clamp(this.view.x, content.w, w);
    this.view.y = clamp(this.view.y, content.h, h);
    return { w, h };
  },

  write() {
    const { w, h } = this.clampView();
    const { x, y, scale } = this.view;
    this.el.setAttribute("viewBox", `${x} ${y} ${w} ${h}`);
    if (this.scaleLabel)
      this.scaleLabel.textContent = `${Math.round(scale * 100)}%`;
  },

  apply() {
    if (!this.view || this.frame) return;
    this.frame = requestAnimationFrame(() => {
      this.frame = null;
      this.write();
    });
  },

  // ── Input ───────────────────────────────────────────────────────────────

  wheel(event) {
    event.preventDefault();
    if (event.ctrlKey || event.metaKey) {
      // Pixel deltas from wheels and trackpad pinches vary a lot; keep steps gentle.
      const delta = event.deltaMode === 1 ? event.deltaY * 16 : event.deltaY;
      this.zoomBy(Math.exp(-delta * 0.0025), event.clientX, event.clientY);
    } else if (event.shiftKey && event.deltaX === 0) {
      this.panBy(event.deltaY, 0);
    } else {
      const unit = event.deltaMode === 1 ? 16 : 1;
      this.panBy(event.deltaX * unit, event.deltaY * unit);
    }
  },

  key(event) {
    if (event.target.closest("input, textarea, select, button")) return;

    // Enter or Space on a focused box selects it, like a click. Boxes carry no
    // phx-keydown of their own, so the drawer's window-level Escape keeps working.
    const node = event.target.closest("[data-node]");
    if (node && (event.key === "Enter" || event.key === " ")) {
      event.preventDefault();
      this.pushEvent("pin", { node: node.dataset.node });
      return;
    }

    const step = event.shiftKey ? KEY_STEP * 4 : KEY_STEP;
    const actions = {
      "+": () => this.zoomBy(1.25),
      "=": () => this.zoomBy(1.25),
      "-": () => this.zoomBy(0.8),
      _: () => this.zoomBy(0.8),
      0: () => this.fit(),
      ArrowLeft: () => this.panBy(-step, 0),
      ArrowRight: () => this.panBy(step, 0),
      ArrowUp: () => this.panBy(0, -step),
      ArrowDown: () => this.panBy(0, step),
    };
    const action = actions[event.key];
    if (!action || event.altKey || event.ctrlKey || event.metaKey) return;
    event.preventDefault();
    action();
  },

  pointerDown(event) {
    if (event.button !== 0) return;
    this.drag = {
      x: event.clientX,
      y: event.clientY,
      moved: false,
      id: event.pointerId,
    };
  },

  pointerMove(event) {
    if (!this.drag || event.pointerId !== this.drag.id) return;
    const dx = event.clientX - this.drag.x;
    const dy = event.clientY - this.drag.y;
    if (!this.drag.moved && Math.hypot(dx, dy) < DRAG_THRESHOLD) return;
    if (!this.drag.moved) {
      this.drag.moved = true;
      this.el.setPointerCapture(event.pointerId);
    }
    this.drag.x = event.clientX;
    this.drag.y = event.clientY;
    this.panBy(-dx, -dy);
  },

  pointerUp(event) {
    if (!this.drag || event.pointerId !== this.drag.id) return;
    if (this.drag.moved) {
      this.suppressClick = true;
      setTimeout(() => (this.suppressClick = false), 0);
      if (this.el.hasPointerCapture(event.pointerId))
        this.el.releasePointerCapture(event.pointerId);
    }
    this.drag = null;
  },

  // ── Tracing ─────────────────────────────────────────────────────────────

  indexGraph() {
    this.paths = Array.from(this.el.querySelectorAll("path[data-from]"));
    this.nodes = Array.from(this.el.querySelectorAll("[data-node]"));
    this.down = new Map();
    this.up = new Map();
    const add = (map, key, value) => {
      if (!map.has(key)) map.set(key, []);
      map.get(key).push(value);
    };
    this.paths.forEach((path) => {
      add(this.down, path.dataset.from, path.dataset.to);
      add(this.up, path.dataset.to, path.dataset.from);
    });
    this.traced = undefined;
  },

  walk(adjacency, start) {
    const seen = new Set([start]);
    const queue = [start];
    while (queue.length) {
      const id = queue.pop();
      (adjacency.get(id) || []).forEach((next) => {
        if (!seen.has(next)) {
          seen.add(next);
          queue.push(next);
        }
      });
    }
    return seen;
  },

  trace(id) {
    const key = id && this.nodes.some((n) => n.dataset.node === id) ? id : null;
    if (key === this.traced) return;
    this.traced = key;

    if (!key) {
      this.el.classList.remove("tracing");
      this.nodes.forEach((node) => node.classList.remove("lit"));
      this.paths.forEach((path) => path.classList.remove("lit"));
      return;
    }

    const down = this.walk(this.down, key);
    const up = this.walk(this.up, key);

    this.el.classList.add("tracing");
    this.nodes.forEach((node) => {
      const id = node.dataset.node;
      node.classList.toggle("lit", down.has(id) || up.has(id));
    });
    // A curve is on the path only when both its ends are on the same side of
    // the traced box, so curves between two unrelated boxes stay dim.
    this.paths.forEach((path) => {
      const { from, to } = path.dataset;
      const on =
        (down.has(from) && down.has(to)) || (up.has(from) && up.has(to));
      path.classList.toggle("lit", on);
    });
  },
};
