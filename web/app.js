function currentHostTheme() {
  try {
    if (window.parent === window) return null;
    const theme = window.parent.document.documentElement.dataset.theme;
    return theme === "dark" || theme === "light" ? theme : null;
  } catch {
    return null;
  }
}

function syncHostTheme() {
  const hostTheme = currentHostTheme();
  const theme = hostTheme || (window.matchMedia?.("(prefers-color-scheme: dark)").matches ? "dark" : "light");
  document.documentElement.dataset.theme = theme;
  return hostTheme;
}

function watchHostTheme() {
  if (syncHostTheme()) {
    try {
      new MutationObserver(syncHostTheme).observe(window.parent.document.documentElement, {
        attributes: true,
        attributeFilter: ["data-theme"],
      });
      return;
    } catch {
      /* Cross-origin host: fall back to the system preference below. */
    }
  }
  window.matchMedia?.("(prefers-color-scheme: dark)").addEventListener?.("change", syncHostTheme);
}

watchHostTheme();

const byId = (id) => document.getElementById(id);
const taskDialog = byId("task-dialog");
const viewLinks = [...document.querySelectorAll("[data-route]")];
let currentView;
const taskForm = byId("task-form");
const deleteDialog = byId("delete-dialog");
const deleteForm = byId("delete-form");
const weekdays = ["日", "一", "二", "三", "四", "五", "六"];
const weekdayOrder = [1, 2, 3, 4, 5, 6, 0];
const stateNames = {
  checking: ["检查中", ""],
  sending: ["发送中", ""],
  verifying: ["确认中", ""],
  confirmed: ["新窗口已确认", "success"],
  pending: ["已发送，窗口待确认", "warning"],
  uncertain: ["发送结果未知", "warning"],
  skipped: ["已跳过", ""],
  overlap: ["重叠跳过", ""],
  failed: ["执行失败", "error"],
  cancelled: ["已取消", ""],
};
const activeRunStates = new Set(["checking", "sending", "verifying"]);
let accounts = [];
let overview = {};
let editing;
let deleting;
let overviewVersion = 0;
let overviewRefreshing = false;

function node(tag, text, className) {
  const el = document.createElement(tag);
  if (text != null) el.textContent = text;
  if (className) el.className = className;
  return el;
}

function action(text, run, className) {
  const button = node("button", text, className);
  button.type = "button";
  button.addEventListener("click", () => run(button));
  return button;
}

function startBusy(button, label) {
  const target = button.querySelector(".btn-label") || button;
  const original = target.textContent;
  button.disabled = true;
  target.textContent = label;
  button.setAttribute("aria-busy", "true");
  return () => {
    button.disabled = false;
    target.textContent = original;
    button.removeAttribute("aria-busy");
  };
}

function setNavCount(id, count) {
  const badge = byId(id);
  badge.textContent = String(count);
  badge.hidden = false;
}

async function api(path, method = "GET", body) {
  const response = await fetch(`../api/${path}`, {
    method,
    headers: method === "GET" ? undefined : { "Content-Type": "application/json" },
    body: body == null ? undefined : JSON.stringify(body),
    cache: "no-store",
  });
  const data = await response.json().catch(() => null);
  if (!response.ok || !data) throw new Error(data?.error || `宿主返回 HTTP ${response.status}`);
  return data;
}

function showView() {
  const route = location.hash.slice(1);
  const next = viewLinks.some((link) => link.dataset.route === route) ? route : "tasks";
  if (next === currentView) return false;
  currentView = next;
  for (const link of viewLinks) {
    const active = link.dataset.route === next;
    byId(`view-${link.dataset.route}`).hidden = !active;
    if (active) link.setAttribute("aria-current", "page");
    else link.removeAttribute("aria-current");
  }
  return true;
}

function scheduleDays(task) {
  const values = task.days.split(",").map(Number);
  if (values.length === 7) return "每天";
  return "周" + weekdayOrder.filter((day) => values.includes(day)).map((day) => weekdays[day]).join("、");
}

function statusOf(state) {
  const [text, className] = stateNames[state] || [state, ""];
  const tone = className === "success" ? "success"
    : className === "warning" ? "warning"
      : className === "error" ? "danger"
        : activeRunStates.has(state) ? "info" : "neutral";
  const pill = node("span", null, `pill pill-${tone}`);
  if (activeRunStates.has(state)) pill.append(node("span", null, "spinner"));
  pill.append(document.createTextNode(text));
  return pill;
}

function showConnection(connection) {
  const message = byId("gateway-status");
  const card = byId("gateway-card");
  card.dataset.state = connection.state || "checking";
  if (connection.state === "checking") {
    message.className = "gateway-status";
    message.textContent = accounts.length ? "正在更新，列表显示上次检查结果。" : "正在检查账号和额度…";
    return;
  }
  const checked = byId("gateway-checked");
  const keepPrevious = connection.state === "error" && !Array.isArray(connection.accounts) && accounts.length > 0;
  if (!keepPrevious) {
    checked.hidden = !connection.checkedLocal;
    checked.textContent = connection.checkedLocal ? `上次检查 ${connection.checkedLocal}` : "";
    renderAccounts(Array.isArray(connection.accounts) ? connection.accounts : []);
  }
  message.className = "gateway-status";
  if (connection.state === "ready") {
    const count = accounts.length ? `${accounts.length} 个可用 Codex 账号` : "暂无可用 Codex 账号";
    message.replaceChildren(
      node("span", "已连接", "gateway-state"),
      node("code", connection.url || "网关地址未知", "gateway-url mono"),
      node("span", count, "muted"),
    );
  } else {
    const detail = connection.detail || "请在宿主管理页配置网关，再检查连接。";
    message.textContent = keepPrevious ? `${detail}。列表显示上次检查结果。` : detail;
  }
}

function renderQuotaWindow(label, window) {
  const info = node("div", null, "account-window");
  const head = node("div", null, "window-head");
  head.append(node("span", `${label}窗口`, "window-label"));
  if (typeof window?.remaining !== "number") {
    head.append(node("span", "未知", "caption muted"));
    info.append(head, node("small", window?.error || "请重新检查连接", "warning"));
    return info;
  }

  const remaining = window.remaining;
  const rounded = Math.round(remaining * 10) / 10;
  let percentage = `${rounded}%`;
  if (remaining < 100 && rounded === 100) percentage = "超过 99.9%";
  if (remaining > 0 && rounded === 0) percentage = "不足 0.1%";
  head.append(node("strong", percentage, "window-percent"));
  const meter = node("div", null, "meter");
  meter.dataset.level = remaining < 20 ? "danger" : remaining <= 50 ? "warning" : "ok";
  meter.setAttribute("aria-hidden", "true");
  const bar = node("span");
  bar.style.width = `${Math.max(0, Math.min(100, remaining))}%`;
  meter.append(bar);
  const reset = window.resetLocal ? `重置于 ${window.resetLocal}`
    : window.state === "idle" ? "尚未开始计时" : "重置时间未知";
  info.append(head, meter, node("small", reset, "muted time"));
  return info;
}

function renderAccounts(data) {
  accounts = data;
  byId("account-list").hidden = !accounts.length;
  setNavCount("nav-account-count", accounts.length);
  byId("account-list").replaceChildren(...accounts.map((account) => {
    const li = node("li", null, "account");
    const name = node("p", null, "account-name");
    name.append(node("strong", account.label));
    const windows = node("div", null, "account-windows");
    windows.append(
      renderQuotaWindow("5 小时", account.windows?.["5 hours"]),
      renderQuotaWindow("7 天", account.windows?.["7 days"]),
    );
    li.append(name, windows);
    return li;
  }));
}

async function checkConnection() {
  const button = byId("check");
  if (button.disabled) return;
  const finish = startBusy(button, "检查中…");
  showConnection({ state: "checking" });
  try {
    let result = await api("connection", "POST", {});
    for (let attempt = 0; attempt < 30 && result.state === "checking"; attempt++) {
      await new Promise((resolve) => setTimeout(resolve, 1000));
      result = await api("connection");
    }
    if (result.state === "checking") throw new Error("连接检查尚未完成，请稍后再检查。");
    showConnection(result);
  } catch (error) {
    showConnection({ state: "error", detail: error.message });
  } finally {
    finish();
  }
}

function taskPayload(task, enabled) {
  return { name: task.name, pin: task.pin, clock: task.clock, days: task.days.split(",").map(Number), enabled };
}

async function updateTask(task, payload, button, label, focusTarget) {
  const finish = startBusy(button, label);
  try {
    await api(`tasks?id=${task.id}`, "POST", payload);
    await refreshOverview();
    focusTarget()?.focus();
  } catch (error) {
    const message = byId("tasks-message");
    message.hidden = false;
    message.className = "empty error";
    message.textContent = error.message;
  } finally {
    finish();
  }
}

function renderTask(task) {
  const once = task.type === "once";
  const row = node("li", null, "task");
  row.dataset.task = task.id;
  row.dataset.enabled = String(task.enabled);
  const time = node("div", null, "task-time");
  time.append(node("p", task.clock, "time"),
    node("small", once ? task.planned_local.slice(0, 10) : scheduleDays(task), "muted"));
  const detail = node("div", null, "task-main");
  const title = node("p", null, "task-title");
  title.append(node("strong", task.name));
  detail.append(title, node("p", task.account_label, "muted"));
  const actions = node("div", null, "task-actions");

  if (once) {
    const taskStates = { waiting: "待执行", missed: "已错过", cancelled: "已取消" };
    title.append(task.last_state ? statusOf(task.last_state)
      : node("span", taskStates[task.status], `pill pill-${task.status === "waiting" ? "info" : "neutral"}`));
    detail.append(node("small", "仅一次", "muted"));
    if (task.status === "waiting") {
      actions.append(action("改期", () => openEditor(task)),
        action("取消任务", (button) => updateTask(task, { type: "once", action: "cancel" },
          button, "取消中…", () => byId("ended-summary")), "danger-text"));
    }
  } else {
    title.append(node("span", task.enabled ? "已启用" : "已停用",
      task.enabled ? "pill pill-success" : "pill pill-neutral"));
    detail.append(node("small",
      task.enabled ? (task.next_local ? `下次 ${task.next_local}` : "计划暂不可用") : "暂停调度", "muted time"));
    actions.append(action("编辑", () => openEditor(task)),
      action(task.enabled ? "停用" : "启用", (button) => updateTask(task, taskPayload(task, !task.enabled),
        button, task.enabled ? "停用中…" : "启用中…",
        () => document.querySelector(`[data-task="${task.id}"] .task-actions button:nth-child(2)`))),
      action("立即执行", (button) => runTaskNow(task.id, button), "soft"));
  }
  if (!once || !task.enabled) actions.append(action("删除", () => openDelete(task), "danger-text"));
  row.append(time, detail, actions);
  return row;
}

function showTasks(tasks) {
  const list = byId("task-list");
  const ended = byId("ended-tasks");
  const endedList = byId("ended-task-list");
  const activeRows = [];
  const endedRows = [];
  for (const task of tasks) {
    const rows = task.type === "once" && !task.enabled ? endedRows : activeRows;
    rows.push(renderTask(task));
  }
  list.hidden = !activeRows.length;
  list.replaceChildren(...activeRows);
  ended.hidden = !endedRows.length;
  if (ended.hidden) ended.open = false;
  byId("ended-summary").textContent = `已结束（${endedRows.length}）`;
  endedList.replaceChildren(...endedRows);

  const message = byId("tasks-message");
  message.hidden = !!tasks.length;
  message.className = "empty";
  message.textContent = tasks.length ? "" : "暂无定时任务。检查连接后，选择账号和触发时间。";
  setNavCount("nav-task-count", tasks.length);
}

function renderRun(entry) {
  const row = node("tr");
  row.dataset.run = entry.id;
  const time = node("td", entry.start_local, "time");
  time.append(node("small", entry.trigger_source === "manual" ? "手动触发" : "定时触发", "muted"));
  const task = node("td", entry.name);
  const account = entry.actual ? `实际账号 ${entry.actual}` : `目标账号 ${entry.account_label}`;
  task.append(node("small", account, "muted"));
  const status = node("td");
  status.append(statusOf(entry.state), node("small", entry.detail, "muted"));
  if (entry.http > 0) status.append(node("span", `HTTP ${entry.http}`, "http-code mono"));
  const tokens = node("td", null, "time run-tokens");
  if (entry.tokens) {
    const usage = entry.tokens;
    tokens.append(node("strong", `总计 ${usage.total ?? "—"}`),
      node("small", `输入 ${usage.input ?? "—"} / 输出 ${usage.output ?? "—"}`, "muted"));
  } else {
    tokens.textContent = entry.session && !activeRunStates.has(entry.state) ? "未记录" : "—";
  }
  const window = node("td", entry.reset_local ? `重置 ${entry.reset_local}` : "—", "time");
  if (entry.state === "confirmed" && entry.window_start) {
    window.append(node("small", `推算开始 ${entry.window_start}`, "muted"));
  }
  row.append(time, task, status, tokens, window);
  return row;
}

function showRuns(runs) {
  byId("runs-message").hidden = !!runs.length;
  byId("runs-wrap").hidden = !runs.length;
  byId("run-rows").replaceChildren(...runs.map(renderRun));
}

async function runTaskNow(taskId, button) {
  const finish = startBusy(button, "正在启动…");
  let runId;
  try {
    ({ id: runId } = await api(`runs?id=${taskId}`, "POST", {}));
  } catch (error) {
    const message = byId("tasks-message");
    message.hidden = false;
    message.className = "empty error";
    message.textContent = error.message;
    return;
  } finally {
    finish();
  }

  if (currentView === "tasks") location.hash = "runs";
  try {
    for (let attempt = 0; attempt < 110; attempt++) {
      const entry = await api(`runs?id=${runId}`);
      const rows = byId("run-rows");
      const previous = rows.querySelector(`[data-run="${runId}"]`);
      if (previous) previous.replaceWith(renderRun(entry));
      else {
        rows.prepend(renderRun(entry));
        if (rows.children.length > 100) rows.lastElementChild.remove();
      }
      byId("runs-message").hidden = true;
      byId("runs-wrap").hidden = false;
      if (!activeRunStates.has(entry.state)) return;
      await new Promise((resolve) => setTimeout(resolve, 1000));
    }
    throw new Error("任务仍在执行，请稍后刷新记录。");
  } catch (error) {
    const message = byId("runs-error");
    message.hidden = false;
    message.textContent = error.message;
  }
}

async function refreshOverview(background = false) {
  if (background && overviewRefreshing) return;
  const version = ++overviewVersion;
  overviewRefreshing = true;
  try {
    const data = await api("overview");
    if (version !== overviewVersion) return;
    if (!background || JSON.stringify(data.tasks) !== JSON.stringify(overview.tasks)) showTasks(data.tasks || []);
    if (!background || JSON.stringify(data.runs) !== JSON.stringify(overview.runs)) {
      byId("runs-error").hidden = true;
      byId("runs-message").textContent = "暂无运行记录";
      showRuns(data.runs || []);
    }
    overview = data;
    taskForm.elements.planned_local.min = data.min_planned_local || "";
    for (const metadata of document.querySelectorAll("[data-timezone]")) {
      metadata.textContent = `宿主时区 ${data.timezone || ""} (UTC${data.offset})`;
      metadata.hidden = false;
    }
  } catch (error) {
    if (background || version !== overviewVersion) return;
    const message = byId("tasks-message");
    message.hidden = false;
    message.className = "empty error";
    message.textContent = error.message;
    const runsError = byId("runs-error");
    runsError.textContent = error.message;
    runsError.hidden = false;
    byId("runs-message").hidden = true;
  } finally {
    if (version === overviewVersion) overviewRefreshing = false;
  }
}

async function refreshRuns() {
  const button = byId("refresh");
  if (button.disabled) return;
  const finish = startBusy(button, "刷新中…");
  try {
    await refreshOverview();
  } finally {
    finish();
  }
}

function readDays(form) {
  return [...form.querySelectorAll("[name=days]:checked")].map((input) => Number(input.value));
}

function updateTaskMode() {
  const { type, clock, planned_local, enabled } = taskForm.elements;
  const once = (editing?.type || type.value) === "once";
  byId("weekly-clock").hidden = byId("weekly-days").hidden = byId("weekly-enabled").hidden = once;
  clock.disabled = byId("weekly-days").disabled = enabled.disabled = once;
  byId("once-clock").hidden = planned_local.disabled = !once;
  taskForm.querySelector("button[type=submit]").textContent = once ? (editing ? "保存改期" : "创建并启用") : "保存任务";
  if (once) void refreshOverview(true);
}

function openEditor(task) {
  editing = task;
  byId("task-title").textContent = task ? (task.type === "once" ? "改期" : "编辑任务") : "新建任务";
  byId("form-error").textContent = "";
  taskForm.reset();
  const { name, pin, clock, planned_local, enabled } = taskForm.elements;
  byId("task-type").hidden = byId("task-type").disabled = !!task;
  name.value = task?.name || "";
  clock.value = task?.clock || "";
  planned_local.value = task?.planned_local || "";
  enabled.checked = task?.enabled ?? false;
  pin.replaceChildren(new Option("选择 Codex 账号", ""));
  for (const account of accounts) pin.add(new Option(account.label, account.pin));
  if (task && !accounts.some((account) => account.pin === task.pin)) {
    pin.add(new Option(task.account_label, task.pin));
  }
  pin.value = task?.pin || (accounts.length === 1 ? accounts[0].pin : "");
  const days = task?.type === "once" ? [] : task ? task.days.split(",").map(Number) : weekdayOrder;
  for (const input of taskForm.querySelectorAll("[name=days]")) {
    input.checked = days.includes(Number(input.value));
  }
  const needsAccounts = !task && !accounts.length;
  byId("open-accounts").hidden = !needsAccounts;
  if (needsAccounts) byId("form-error").textContent = "暂无可选账号。";
  updateTaskMode();
  taskDialog.showModal();
}

function openDelete(task) {
  deleting = task;
  byId("delete-description").textContent = `删除「${task.name}」后，后续计划将取消，既有运行记录会保留。`;
  byId("delete-error").textContent = "";
  deleteDialog.showModal();
}

for (const day of weekdayOrder) {
  const label = node("label", null, "weekday");
  const input = node("input");
  input.type = "checkbox";
  input.name = "days";
  input.value = day;
  input.setAttribute("aria-label", `星期${weekdays[day]}`);
  label.append(input, node("span", weekdays[day]));
  byId("weekdays").append(label);
}

async function submitForm(form, run, errorId, pendingLabel) {
  const button = form.querySelector("button[type=submit]");
  if (button.disabled) return;
  const cancel = form.querySelector("button[type=button]");
  const finish = startBusy(button, pendingLabel);
  cancel.disabled = true;
  byId(errorId).textContent = "";
  try {
    await run();
  } catch (error) {
    byId(errorId).textContent = error.message;
  } finally {
    finish();
    cancel.disabled = false;
  }
}

for (const dialog of [taskDialog, deleteDialog]) {
  dialog.addEventListener("cancel", (event) => {
    if (dialog.querySelector("button[type=submit]").disabled) event.preventDefault();
  });
}

taskForm.addEventListener("change", (event) => {
  if (event.target.name === "type") updateTaskMode();
});

taskForm.addEventListener("submit", (event) => {
  event.preventDefault();
  const { name, pin, type, clock, planned_local, enabled } = taskForm.elements;
  const kind = editing?.type || type.value;
  const days = readDays(taskForm);
  if (kind === "weekly" && !days.length) {
    byId("form-error").textContent = "请至少选择一天。";
    taskForm.querySelector("[name=days]").focus();
    return;
  }
  const payload = { type: kind, name: name.value, pin: pin.value };
  if (kind === "once") payload.planned_local = planned_local.value;
  else Object.assign(payload, { clock: clock.value, enabled: enabled.checked, days });
  void submitForm(taskForm, async () => {
    const { id } = await api(editing ? `tasks?id=${editing.id}` : "tasks", "POST", payload);
    taskDialog.close();
    await refreshOverview();
    document.querySelector(`[data-task="${id}"] button`)?.focus();
  }, "form-error", "保存中…");
});

deleteForm.addEventListener("submit", (event) => {
  event.preventDefault();
  void submitForm(deleteForm, async () => {
    await api(`tasks?id=${deleting.id}`, "DELETE");
    deleteDialog.close();
    await refreshOverview();
    byId("add").focus();
  }, "delete-error", "删除中…");
});

byId("check").addEventListener("click", checkConnection);
byId("add").addEventListener("click", () => openEditor());
byId("refresh").addEventListener("click", refreshRuns);
byId("cancel-task").addEventListener("click", () => taskDialog.close());
byId("cancel-delete").addEventListener("click", () => deleteDialog.close());

byId("open-accounts").addEventListener("click", () => taskDialog.close());
window.addEventListener("hashchange", () => {
  if (showView() && currentView === "runs" && overview.tasks) void refreshRuns();
});

async function start() {
  byId("app-heading").hidden = window.self !== window.top;
  showView();
  await refreshOverview();
  if (overview.configurationError) {
    showConnection({ state: "error", detail: overview.configurationError });
  } else if (overview.gateway) {
    await checkConnection();
  }
}

void start();

setInterval(() => {
  const editingOnce = taskDialog.open && !taskForm.elements.planned_local.disabled;
  const hasPending = overview.tasks?.some((task) => task.type === "once" && task.enabled);
  if (!document.hidden && (editingOnce || hasPending)) void refreshOverview(true);
}, 10000);
