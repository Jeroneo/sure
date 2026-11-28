import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["button", "label", "panel", "code", "status"];
  static values = {
    initiateUrl: String,
    pollUrl: String,
    cancelUrl: String,
    challengeRef: String,
    returnUrl: String,
    autoPoll: { type: Boolean, default: false },
    loadingText: String,
    instructionText: String,
    successText: String,
    errorText: String,
    interval: { type: Number, default: 1000 },
    timeout: { type: Number, default: 120000 },
    maxRetryDelay: { type: Number, default: 8000 },
    loginText: String,
    cancelText: String,
  };

  connect() {
    this.polling = false;
    this.stopped = false;
    this.pollRequest = null;
    this.retryCount = 0;
    this.challengeRef = this.challengeRefValue;
    if (this.autoPollValue && this.challengeRef) {
      this.polling = true;
      this.startedAt = Date.now();
      this.panelTarget.hidden = false;
      this.setButtonLabel(this.cancelTextValue);
      this.statusTarget.textContent = this.instructionTextValue;
      this.poll();
    }
  }

  disconnect() {
    this.stopped = true;
    clearTimeout(this.timer);
    this.pollRequest?.abort();
  }

  async start(event) {
    event.preventDefault();
    if (this.polling) return;

    this.stopped = false;
    this.polling = true;
    this.retryCount = 0;
    this.challengeRef = "";
    this.startedAt = Date.now();
    this.panelTarget.hidden = false;
    this.setButtonLabel(this.cancelTextValue);
    this.codeTarget.replaceChildren();
    this.statusTarget.textContent = this.loadingTextValue;

    let initiation = null;
    try {
      // A cancel during initiation also needs the reference from this response.
      initiation = fetch(this.initiateUrlValue, {
        method: "POST",
        headers: this.headers(),
        credentials: "same-origin",
        body: this.body(),
      }).then(async (response) => {
        if (!response.ok)
          throw new Error(`QR login initiation failed: ${response.status}`);
        const result = await this.jsonResponse(response);
        if (!result.challenge_ref) throw new Error("Missing QR challenge reference");
        return result;
      });
      this.initiation = initiation;
      const result = await initiation;
      if (this.stopped) return;
      this.challengeRef = result.challenge_ref;
      this.renderQr(result);

      await this.poll();
    } catch (error) {
      this.showError(error);
    } finally {
      if (this.initiation === initiation) this.initiation = null;
    }
  }

  async poll() {
    if (this.stopped) return;
    this.pollRequest?.abort();
    const request = new AbortController();
    this.pollRequest = request;

    try {
      const response = await fetch(this.pollUrlValue, {
        method: "POST",
        headers: { ...this.headers(), Accept: "application/json" },
        credentials: "same-origin",
        body: this.body(this.challengeRef),
        signal: request.signal,
      });
      const result = await this.jsonResponse(response);
      if (this.stopped || this.pollRequest !== request) return;
      if (!response.ok) {
        const error = new Error(result.error || "QR login failed");
        error.retryable =
          result.retryable ?? this.retryableStatus(response.status);
        throw error;
      }

      this.retryCount = 0;
      this.renderQr(result);

      if (result.status === "ok") {
        this.statusTarget.textContent = this.successTextValue;
        // "replace" forces a fetch; an advance visit to the same path with only
        // a new #anchor is treated as a same-page scroll and never reloads.
        window.Turbo.visit(this.returnUrlValue, { action: "replace" });
        return;
      }

      if (result.status !== "pending") {
        const message = result.status === "duplicate_connection" ? result.error : null;
        this.showError(new Error("QR login was not accepted"), message);
        return;
      }

      this.schedulePoll(this.nextPollDelay(result));
    } catch (error) {
      if (this.stopped || this.pollRequest !== request || error.name === "AbortError") return;

      if (
        this.isRetryableError(error) &&
        Date.now() - this.startedAt < this.timeoutValue
      ) {
        this.retryCount += 1;
        this.schedulePoll(this.retryDelay());
      } else {
        this.showError(error);
      }
    } finally {
      if (this.pollRequest === request) this.pollRequest = null;
    }
  }

  schedulePoll(delay) {
    clearTimeout(this.timer);
    if (this.stopped) return;

    if (Date.now() - this.startedAt >= this.timeoutValue) {
      this.showError(new Error("QR login expired"));
      return;
    }

    this.timer = setTimeout(() => this.poll(), delay);
  }

  retryDelay() {
    return Math.min(
      this.intervalValue * 2 ** Math.min(this.retryCount - 1, 4),
      this.maxRetryDelayValue,
    );
  }

  retryableStatus(status) {
    return status === 408 || status === 425 || status === 429 || status >= 500;
  }

  isRetryableError(error) {
    return error.retryable === true || error.name === "TypeError";
  }

  async jsonResponse(response) {
    try {
      return await response.json();
    } catch {
      const error = new Error(
        `QR login returned invalid JSON: ${response.status}`,
      );
      error.retryable = this.retryableStatus(response.status);
      throw error;
    }
  }

  showError(error, message) {
    if (this.stopped) return;
    console.warn("[Trade Republic] QR login failed", error);
    this.polling = false;
    this.setButtonLabel(this.loginTextValue);
    this.buttonTarget.disabled = false;
    this.statusTarget.textContent = message || this.errorTextValue;
  }

  toggle(event) {
    event.preventDefault();
    if (this.polling) {
      this.hideQr();
    } else {
      this.start(event);
    }
  }

  async hideQr() {
    this.stopped = true;
    clearTimeout(this.timer);
    this.pollRequest?.abort();
    this.polling = false;
    this.panelTarget.hidden = true;
    this.codeTarget.replaceChildren();
    // Keep the UI disabled until cancellation of this challenge is resolved.
    this.buttonTarget.disabled = true;
    this.setButtonLabel(this.loginTextValue);

    try {
      const initiated = await this.initiation?.catch(() => null);
      const challengeRef = this.challengeRef || initiated?.challenge_ref;
      if (!challengeRef) {
        this.buttonTarget.disabled = false;
        return;
      }
      const response = await fetch(this.cancelUrlValue, {
        method: "POST",
        headers: { ...this.headers(), Accept: "text/vnd.turbo-stream.html" },
        credentials: "same-origin",
        body: this.body(challengeRef),
      });
      if (response.status === 409) {
        this.buttonTarget.disabled = false;
        return;
      }
      if (!response.ok)
        throw new Error(`QR login cancellation failed: ${response.status}`);

      const stream = await response.text();
      if (!this.element.isConnected) return;

      // In Settings this replaces the connection card, which brings back the
      // credentials form hidden while the login was pending. Turbo replaces
      // it on the next repaint, so the old button stays disabled until the
      // new card brings an enabled one. The Accounts page has no such card.
      const replacesCard = this.streamReplacesElement(stream);
      Turbo.renderStreamMessage(stream);
      if (!replacesCard) this.buttonTarget.disabled = false;
    } catch (error) {
      this.stopped = false;
      this.buttonTarget.disabled = false;
      console.warn("[Trade Republic] QR login cancellation failed", error);
    }
  }

  streamReplacesElement(stream) {
    const template = document.createElement("template");
    template.innerHTML = stream;
    const targetId = template.content
      .querySelector("turbo-stream")
      ?.getAttribute("target");
    const target = targetId && document.getElementById(targetId);
    return Boolean(target?.contains(this.element));
  }

  renderQr(result) {
    if (!result.qr_code_svg) return;
    this.codeTarget.innerHTML = result.qr_code_svg;
    this.statusTarget.textContent = this.instructionTextValue;
  }

  nextPollDelay(result) {
    const expiresAt = result.qr_code_token_expires_at;
    if (!expiresAt) return this.intervalValue;

    const remaining = Date.parse(expiresAt) - Date.now();
    return remaining > 0 && remaining <= 1500 ? 100 : this.intervalValue;
  }

  setButtonLabel(label) {
    // DS::Button renders its text in a span, so without a label target the
    // button's own text is updated.
    const target = this.hasLabelTarget
      ? this.labelTarget
      : this.buttonTarget.querySelector("span");
    if (target) target.textContent = label;
  }

  headers() {
    return {
      Accept: "application/json",
      "X-CSRF-Token":
        document.querySelector("meta[name='csrf-token']")?.content || "",
      "X-Requested-With": "XMLHttpRequest",
    };
  }

  body(challengeRef) {
    const csrfToken =
      document.querySelector("meta[name='csrf-token']")?.content || "";
    const body = new URLSearchParams({ authenticity_token: csrfToken });
    if (challengeRef) body.set("challenge_ref", challengeRef);
    return body;
  }
}
