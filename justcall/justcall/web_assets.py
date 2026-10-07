"""Small, same-origin enhancements; forms and links also work without JavaScript."""

ADMIN_SCRIPT = r"""
"use strict";

async function requestJSON(url, options = {}) {
  const response = await fetch(url, {
    ...options, credentials: "same-origin", headers: {Accept: "application/json"},
  }).catch(error => {
    if (error.name === "AbortError") throw error;
    throw new Error("连接失败，请重试");
  });
  const json = response.headers.get("content-type")?.includes("application/json");
  const data = json ? await response.json() : {};
  if (!response.ok || !json) {
    const error = new Error(data.error || (response.status === 403
      ? "页面已失效，请重新打开后重试" : "请求失败，请重试"));
    error.status = response.status;
    throw error;
  }
  return data;
}

function showFeedback(element, text, error = null) {
  element.textContent = text;
  element.hidden = !text;
  element.classList.toggle("is-error", Boolean(error));
  if (error?.status === 401) {
    const link = document.createElement("a");
    link.href = "/login";
    link.textContent = "重新登录";
    element.append(" ", link);
  }
}

const tokenForm = document.querySelector("[data-token-form]");
if (tokenForm) {
  const button = tokenForm.querySelector("button");
  const output = document.querySelector("[data-token-output]");
  const feedback = document.querySelector("[data-token-error]");
  if (output.querySelector("input")) button.textContent = "隐藏设备接入令牌";
  tokenForm.addEventListener("submit", async event => {
    event.preventDefault();
    if (button.disabled) return;
    showFeedback(feedback, "");
    if (output.querySelector("input")) {
      output.replaceChildren();
      button.textContent = "显示设备接入令牌";
      return;
    }
    button.disabled = true;
    button.textContent = "正在读取…";
    try {
      const data = await requestJSON(tokenForm.getAttribute("action"), {method: "POST", body: new FormData(tokenForm)});
      if (!data.token) throw new Error("请先启用 iOS 接入并保存");
      const label = document.createElement("label");
      label.textContent = "设备接入令牌";
      const input = document.createElement("input");
      input.readOnly = true;
      input.value = data.token;
      input.setAttribute("aria-label", "设备接入令牌");
      label.append(input);
      output.replaceChildren(label);
      button.textContent = "隐藏设备接入令牌";
    } catch (error) {
      showFeedback(feedback, error.message, error);
      button.textContent = "显示设备接入令牌";
    } finally {
      button.disabled = false;
    }
  });
}

document.addEventListener("click", event => {
  const button = event.target.closest("[data-account-resume],[data-resume-cancel]");
  if (!button) return;
  event.preventDefault();
  const node = button.closest("[data-live-account]");
  const panel = node.querySelector("[data-resume-confirm]");
  const start = node.querySelector("[data-account-resume]");
  const opening = button.matches("[data-account-resume]");
  panel.hidden = !opening;
  start.hidden = opening;
  start.disabled = opening;
  if (opening) node.dataset.resumePending = "true";
  else delete node.dataset.resumePending;
  (opening ? panel.querySelector("[data-resume-confirm-submit]") : start).focus({preventScroll: true});
});

document.addEventListener("keydown", event => {
  if (event.key !== "Enter" || !event.target.matches("form[data-account-form] input[name=label]")) return;
  event.preventDefault();
  const form = event.target.form;
  form.requestSubmit(form.querySelector('button[name="action"][value="update"]'));
});

document.addEventListener("submit", async event => {
  const form = event.target;
  const button = event.submitter;
  const bark = button?.matches("[data-bark-test]");
  const telegramRetry = button?.matches("[data-telegram-retry]") || form.matches("[data-telegram-retry-form]");
  const resume = button?.matches("[data-resume-confirm-submit]");
  const account = form.matches("[data-account-form]");
  const devicePreferences = form.matches("[data-device-preferences]");
  if (!bark && !account && !devicePreferences && !telegramRetry) return;
  event.preventDefault();
  const submit = button || form.querySelector('button[type="submit"],button[name="action"]');
  if (submit.disabled) return;
  const feedback = form.querySelector(bark ? "[data-bark-result]" : telegramRetry ? "[data-telegram-result]" : "[data-inline-result]");
  const body = new FormData(form);
  if (bark || telegramRetry) {
    // A test notification must not submit unrelated credentials being edited.
    for (const name of [...body.keys()]) {
      if (name !== "csrf" && (!bark || !name.startsWith("bark_"))) body.delete(name);
    }
  } else if (account) {
    body.set("action", resume ? "resume" : "update");
    if (resume) body.set("confirm", "resume");
  }
  const label = submit.textContent;
  const resumeNode = resume ? submit.closest("[data-live-account]") : null;
  const cancel = resumeNode?.querySelector("[data-resume-cancel]");
  if (cancel) cancel.disabled = true;
  submit.disabled = true;
  submit.textContent = bark ? "发送中…" : telegramRetry ? "正在连接…" : resume ? "正在恢复…" : "保存中…";
  showFeedback(feedback, "");
  try {
    const data = await requestJSON(bark || telegramRetry ? submit.formAction : form.getAttribute("action"), {method: "POST", body});
    if (bark || telegramRetry || resume || devicePreferences || (form.elements.namedItem("label").value === body.get("label") && form.elements.namedItem("incoming_route").value === body.get("incoming_route"))) {
      showFeedback(feedback, data.message);
    }
    if (resumeNode) {
      delete resumeNode.dataset.resumePending;
      resumeNode.querySelector("[data-resume-confirm]").hidden = true;
      const start = resumeNode.querySelector("[data-account-resume]");
      start.hidden = false;
      start.disabled = true;
      document.dispatchEvent(new Event("account-status-refresh"));
    }
  } catch (error) {
    showFeedback(feedback, error.message, error);
  } finally {
    submit.disabled = false;
    submit.textContent = label;
    if (cancel) cancel.disabled = false;
  }
});

document.addEventListener("input", event => {
  const form = event.target.closest("form[data-account-form]");
  if (form) showFeedback(form.querySelector("[data-inline-result]"), "");
});

const messageForm = document.querySelector("[data-message-filters]");
if (messageForm) {
  const results = document.querySelector("[data-message-results]");
  const feedback = document.querySelector("[data-message-error]");
  let controller;
  let generation = 0;
  async function loadMessages(url, push, scroll = false) {
    controller?.abort();
    controller = new AbortController();
    const current = ++generation;
    results.setAttribute("aria-busy", "true");
    showFeedback(feedback, "");
    try {
      const data = await requestJSON(url, {signal: controller.signal});
      if (current !== generation) return;
      // This fragment is escaped by the authenticated server renderer.
      results.innerHTML = data.html;
      const canonical = new URL(url);
      for (const name of ["account", "q", "page_size", "page"]) canonical.searchParams.set(name, data[name]);
      if (canonical.href !== location.href) {
        if (push) history.pushState(null, "", canonical);
        else history.replaceState(null, "", canonical);
      }
      if (scroll) results.scrollIntoView({
        block: "start", behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "instant" : "smooth",
      });
    } catch (error) {
      if (current === generation && error.name !== "AbortError") showFeedback(feedback, error.message, error);
    } finally {
      if (current === generation) results.removeAttribute("aria-busy");
    }
  }
  messageForm.addEventListener("submit", event => {
    event.preventDefault();
    const url = new URL(messageForm.getAttribute("action"), location.href);
    url.search = new URLSearchParams(new FormData(messageForm)).toString();
    url.searchParams.set("page", "1");
    loadMessages(url, true);
  });
  messageForm.addEventListener("change", event => {
    if (event.target.matches("select")) messageForm.requestSubmit();
  });
  results.addEventListener("click", event => {
    const link = event.target.closest("a[data-page-link]");
    if (!link || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    const url = new URL(link.href);
    if (["account", "q", "page_size"].some(name =>
      messageForm.elements.namedItem(name).value.trim() !== (url.searchParams.get(name) || ""))) {
      messageForm.requestSubmit();
    } else {
      loadMessages(url, true, true);
    }
  });
  addEventListener("popstate", () => {
    const url = new URL(location.href);
    for (const name of ["account", "q", "page_size"]) {
      messageForm.elements.namedItem(name).value = url.searchParams.get(name) || (name === "page_size" ? "20" : "");
    }
    loadMessages(url, false);
  });
}

const liveAccounts = document.querySelector("[data-live-accounts]");
const liveDevices = document.querySelector("[data-live-devices]");
const liveTelegram = document.querySelector("[data-live-telegram]");
if (liveAccounts || liveDevices || liveTelegram) {
  const feedback = document.querySelector("[data-live-status-feedback]");
  const accountNodes = [...document.querySelectorAll("[data-live-account]")];
  const accountKeys = accountNodes.map(node => node.dataset.liveAccount);
  const changes = document.querySelector("[data-live-account-changes]");
  const summary = document.querySelector("[data-live-mobile-summary]");
  let timer = null;
  let pending = null;
  let needsLogin = false;
  function updateFragment(node, html) {
    if (node.dataset.resumePending === "true") return;
    if ((node.dataset.liveHtml ?? node.innerHTML) === html) return;
    const expanded = node.querySelector("details[open]") !== null;
    const focused = node.contains(document.activeElement);
    // These containers hold status only. Forms and their input values stay put.
    node.innerHTML = html;
    node.dataset.liveHtml = html;
    if (expanded) node.querySelector("details")?.setAttribute("open", "");
    if (focused) node.querySelector("summary")?.focus({preventScroll: true});
  }
  function schedule() {
    clearTimeout(timer);
    if (!needsLogin && document.visibilityState === "visible") {
      timer = setTimeout(refreshStatus, 5000);
    }
  }
  async function refreshStatus() {
    if (pending || needsLogin || document.visibilityState !== "visible") return;
    const controller = new AbortController();
    pending = controller;
    try {
      const result = await requestJSON("/api/admin/status", {signal: controller.signal});
      if (controller.signal.aborted || pending !== controller) return;
      const accounts = new Map(result.accounts.map(account => [account.account, account]));
      for (const node of accountNodes) {
        const account = accounts.get(node.dataset.liveAccount);
        updateFragment(node, account ? account.html : '<p class="status-hint">此账户已移除</p>');
      }
      if (changes) {
        changes.hidden = JSON.stringify(accountKeys) === JSON.stringify(result.accounts.map(account => account.account));
      }
      if (liveDevices) updateFragment(liveDevices, result.mobile.devices_html);
      if (liveTelegram) updateFragment(liveTelegram, result.telegram.html);
      if (summary && summary.textContent !== result.mobile.summary) summary.textContent = result.mobile.summary;
      showFeedback(feedback, "");
    } catch (error) {
      if (error.name !== "AbortError") {
        needsLogin = error.status === 401;
        showFeedback(feedback, needsLogin ? "网页登录已失效，请重新登录" : "状态更新失败，正在重试", error);
      }
    } finally {
      if (pending === controller) pending = null;
      schedule();
    }
  }
  document.addEventListener("visibilitychange", () => {
    clearTimeout(timer);
    if (document.visibilityState === "visible") refreshStatus();
    else { pending?.abort(); pending = null; }
  });
  document.addEventListener("account-status-refresh", refreshStatus);
  addEventListener("pagehide", () => { clearTimeout(timer); pending?.abort(); pending = null; });
  addEventListener("pageshow", () => refreshStatus());
  refreshStatus();
}
"""
