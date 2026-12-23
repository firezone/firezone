const SCRIPT_SRC =
  "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit";

let scriptPromise = null;

function loadScript() {
  if (window.turnstile) return Promise.resolve(window.turnstile);

  scriptPromise ||= new Promise((resolve, reject) => {
    const script = document.createElement("script");
    script.src = SCRIPT_SRC;
    script.async = true;
    script.onload = () => resolve(window.turnstile);
    script.onerror = () => {
      scriptPromise = null;
      reject(new Error("Turnstile failed to load"));
    };
    document.head.appendChild(script);
  });

  return scriptPromise;
}

// Renders one Turnstile widget and copies its token into every
// `input[data-turnstile-token]` on the page. Tokens are single use, so the
// server asks for a reset after it consumes one. The server keeps the submit
// buttons disabled until the hook reports a token. When the script cannot load,
// or the widget cannot run, the hook shows the `[data-turnstile-error]` element.
export const Turnstile = {
  mounted() {
    this.widgetId = null;
    this.removed = false;
    this.target = this.el.querySelector("[data-turnstile-widget]");
    this.errorEl = this.el.querySelector("[data-turnstile-error]");
    this.statusEl = this.el.querySelector("[data-turnstile-status]");
    this.verifyingEl = this.el.querySelector("[data-turnstile-verifying]");
    this.verifiedEl = this.el.querySelector("[data-turnstile-verified]");
    this.fill("");

    this.handleEvent("turnstile:reset", () => {
      this.fill("");
      if (this.widgetId !== null) window.turnstile.reset(this.widgetId);
    });

    loadScript()
      .then((turnstile) => {
        if (this.removed) return;

        this.widgetId = turnstile.render(this.target, {
          sitekey: this.el.dataset.sitekey,
          theme: "auto",
          // Show the widget only when the visitor has to do something.
          appearance: "interaction-only",
          // The hidden inputs rendered by the server carry the token.
          "response-field": false,
          callback: (token) => this.fill(token),
          "before-interactive-callback": () => this.showStatus("interactive"),
          "expired-callback": () => this.fill(""),
          "error-callback": () => this.fail(),
          "unsupported-callback": () => this.fail(),
        });
      })
      .catch(() => this.fail());
  },

  // The server forgets the state when the LiveView process restarts.
  reconnected() {
    this.pushReady();
  },

  destroyed() {
    this.removed = true;
    if (this.widgetId !== null && window.turnstile) {
      window.turnstile.remove(this.widgetId);
    }
  },

  fill(token) {
    this.ready = token !== "";

    // After a click, Cloudflare's widget shows its own success state.
    if (!this.ready) this.showStatus("verifying");
    else if (this.statusEl.dataset.turnstileStatus !== "interactive")
      this.showStatus("verified");

    document
      .querySelectorAll("input[data-turnstile-token]")
      .forEach((input) => (input.value = token));

    this.pushReady();
  },

  fail() {
    this.fill("");
    this.showStatus("error");
  },

  showStatus(status) {
    this.statusEl.dataset.turnstileStatus = status;
    this.verifyingEl.hidden = status === "verified";
    this.verifiedEl.hidden = status !== "verified";
    this.errorEl.hidden = status !== "error";
  },

  pushReady() {
    // With a callback, LiveView ignores a push that fails while disconnected.
    this.pushEvent("turnstile_ready", { ready: this.ready }, () => {});
  },
};
