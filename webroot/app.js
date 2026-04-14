import { exec, toast, enableEdgeToEdge, fullScreen } from './kernelsu.js';

const MODULE_ID = 'firetia.autoreboot';
const ENV = { KSU_MODULE: MODULE_ID };
const LOGFILE = `/data/adb/modules/${MODULE_ID}/logs/runtime.log`;

const $ = (id) => document.getElementById(id);
const statusText = $('statusText');
const scenario = $('scenario');
const chargingMode = $('chargingMode');
const panels = {
  daily: $('dailyPanel'),
  timer: $('timerPanel'),
  charging: $('chargingPanel'),
};
let allLogsRaw = '';

function q(value) {
  return `'${String(value).replace(/'/g, `'"'"'`)}'`;
}

async function run(command) {
  const result = await exec(command, { env: ENV });
  if (result.errno !== 0) {
    throw new Error(result.stderr || result.stdout || `errno ${result.errno}`);
  }
  return (result.stdout || '').trim();
}

async function runSafe(command) {
  const result = await exec(command, { env: ENV });
  return (result.stdout || '').trim();
}

async function cfgGet(key, fallback = '') {
  const value = await runSafe(`ksud module config get ${q(key)} 2>/dev/null || true`);
  return value === '' ? fallback : value;
}

async function cfgSet(key, value) {
  await run(`ksud module config set ${q(key)} ${q(value)}`);
}

async function cfgDelete(key) {
  await runSafe(`ksud module config delete ${q(key)} 2>/dev/null || true`);
}

async function appendLog(level, message) {
  await runSafe(`mkdir -p ${q(`/data/adb/modules/${MODULE_ID}/logs`)}; printf '%s [${level}] %s\\n' "$(date '+%Y-%m-%d %H:%M:%S')" ${q(message)} >> ${q(LOGFILE)}`);
}

function clampInt(value, min, max, fallback) {
  const num = Number.parseInt(value, 10);
  if (Number.isNaN(num)) return fallback;
  return String(Math.min(Math.max(num, min), max));
}

function showPanel(name) {
  for (const [key, panel] of Object.entries(panels)) {
    panel.classList.toggle('hidden', key !== name);
  }
}

function showPage(name) {
  const main = $('pageMain');
  const logs = $('pageLogs');
  const tabMain = $('tabMain');
  const tabLogs = $('tabLogs');
  const onMain = name === 'main';
  main.classList.toggle('hidden', !onMain);
  logs.classList.toggle('hidden', onMain);
  tabMain.classList.toggle('active', onMain);
  tabLogs.classList.toggle('active', !onMain);
  if (!onMain) {
    loadLogs().catch((error) => {
      console.error(error);
      $('logsBox').textContent = `Ошибка загрузки логов: ${error.message}`;
    });
  }
}

function updateChargingModePanels() {
  const isAfterUnplug = chargingMode.value === 'after_unplug';
  $('chargingOnChargeBox').classList.toggle('hidden', isAfterUnplug);
  $('chargingAfterUnplugBox').classList.toggle('hidden', !isAfterUnplug);
}

function filterLogs(raw, mode) {
  const lines = raw.split(/\r?\n/).filter(Boolean);
  const filtered = lines.filter((line) => {
    const isDebug = line.includes('[DEBUG]');
    if (mode === 'debug') return isDebug;
    if (mode === 'main') return !isDebug;
    return true;
  });
  return filtered.join('\n') || 'Логи пока пустые.';
}

function renderLogs() {
  $('logsBox').textContent = filterLogs(allLogsRaw, $('logFilter').value);
}

function readForm() {
  const selectedChargingState = chargingMode.value === 'after_unplug'
    ? $('chargingPhoneStateAfterUnplug').value
    : $('chargingPhoneState').value;

  return {
    enabled: $('enabled').checked ? '1' : '0',
    scenario: scenario.value,
    dailyTime: $('dailyTime').value || '03:00',
    dailyGrace: clampInt($('dailyGrace').value, 5, 3600, 60),
    dailyDefer: $('dailyDefer').checked ? '1' : '0',
    dailyNotify: $('dailyNotify').checked ? '1' : '0',
    dailyBatteryGuard: $('dailyBatteryGuard').checked ? '1' : '0',
    dailyBatteryThreshold: clampInt($('dailyBatteryThreshold').value, 1, 99, 15),
    timerMinutes: clampInt($('timerMinutes').value, 1, 10080, 60),
    timerGrace: clampInt($('timerGrace').value, 5, 3600, 60),
    timerAutoRestart: $('timerAutoRestart').checked ? '1' : '0',
    timerRestartDelay: clampInt($('timerRestartDelay').value, 1, 1440, 3),
    timerNotify: $('timerNotify').checked ? '1' : '0',
    timerBatteryGuard: $('timerBatteryGuard').checked ? '1' : '0',
    timerBatteryThreshold: clampInt($('timerBatteryThreshold').value, 1, 99, 15),
    chargingMode: chargingMode.value,
    chargingOnDelay: clampInt($('chargingOnDelay').value, 10, 86400, 300),
    chargingMinCharge: clampInt($('chargingMinCharge').value, 10, 86400, 300),
    chargingUnplugDelay: clampInt($('chargingUnplugDelay').value, 5, 86400, 15),
    chargingPhoneState: selectedChargingState,
    chargingNotify: $('chargingNotify').checked ? '1' : '0',
    chargingBatteryGuard: $('chargingBatteryGuard').checked ? '1' : '0',
    chargingBatteryThreshold: clampInt($('chargingBatteryThreshold').value, 1, 99, 15),
    pollSeconds: clampInt($('pollSeconds').value, 5, 300, 15),
  };
}

function fillForm(data) {
  $('enabled').checked = data.enabled === '1';
  scenario.value = data.scenario;
  $('dailyTime').value = data.dailyTime;
  $('dailyGrace').value = data.dailyGrace;
  $('dailyDefer').checked = data.dailyDefer === '1';
  $('dailyNotify').checked = data.dailyNotify === '1';
  $('dailyBatteryGuard').checked = data.dailyBatteryGuard === '1';
  $('dailyBatteryThreshold').value = data.dailyBatteryThreshold;
  $('timerMinutes').value = data.timerMinutes;
  $('timerGrace').value = data.timerGrace;
  $('timerAutoRestart').checked = data.timerAutoRestart === '1';
  $('timerRestartDelay').value = data.timerRestartDelay;
  $('timerNotify').checked = data.timerNotify === '1';
  $('timerBatteryGuard').checked = data.timerBatteryGuard === '1';
  $('timerBatteryThreshold').value = data.timerBatteryThreshold;
  chargingMode.value = data.chargingMode;
  $('chargingOnDelay').value = data.chargingOnDelay;
  $('chargingMinCharge').value = data.chargingMinCharge;
  $('chargingUnplugDelay').value = data.chargingUnplugDelay;
  $('chargingPhoneState').value = data.chargingPhoneState;
  $('chargingPhoneStateAfterUnplug').value = data.chargingPhoneState;
  $('chargingNotify').checked = data.chargingNotify === '1';
  $('chargingBatteryGuard').checked = data.chargingBatteryGuard === '1';
  $('chargingBatteryThreshold').value = data.chargingBatteryThreshold;
  $('pollSeconds').value = data.pollSeconds;
  showPanel(data.scenario);
  updateChargingModePanels();
}

async function loadStatus() {
  const liveStatus = await cfgGet('runtime.last_status', '');
  const status = liveStatus || await cfgGet('override.description', 'Статус пока не записан');
  statusText.textContent = status;
}

async function loadConfig() {
  const data = {
    enabled: await cfgGet('enabled', '0'),
    scenario: await cfgGet('scenario', 'daily'),
    dailyTime: await cfgGet('daily.time', '03:00'),
    dailyGrace: await cfgGet('daily.grace_seconds', '60'),
    dailyDefer: await cfgGet('daily.defer_screen_on', '1'),
    dailyNotify: await cfgGet('daily.notify_enabled', '0'),
    dailyBatteryGuard: await cfgGet('daily.battery_guard_enabled', '1'),
    dailyBatteryThreshold: await cfgGet('daily.battery_guard_threshold', '15'),
    timerMinutes: await cfgGet('timer.duration_minutes', '60'),
    timerGrace: await cfgGet('timer.grace_seconds', '60'),
    timerAutoRestart: await cfgGet('timer.auto_restart_after_boot', '0'),
    timerRestartDelay: await cfgGet('timer.restart_delay_minutes', '3'),
    timerNotify: await cfgGet('timer.notify_enabled', '0'),
    timerBatteryGuard: await cfgGet('timer.battery_guard_enabled', '1'),
    timerBatteryThreshold: await cfgGet('timer.battery_guard_threshold', '15'),
    chargingMode: await cfgGet('charging.trigger_mode', 'on_charge'),
    chargingOnDelay: await cfgGet('charging.on_charge_delay_seconds', '300'),
    chargingMinCharge: await cfgGet('charging.min_charge_seconds', '300'),
    chargingUnplugDelay: await cfgGet('charging.unplug_delay_seconds', '15'),
    chargingPhoneState: await cfgGet('charging.phone_state_condition', 'any'),
    chargingNotify: await cfgGet('charging.notify_enabled', '0'),
    chargingBatteryGuard: await cfgGet('charging.battery_guard_enabled', '1'),
    chargingBatteryThreshold: await cfgGet('charging.battery_guard_threshold', '15'),
    pollSeconds: await cfgGet('global.poll_seconds', '15'),
  };
  fillForm(data);
  await loadStatus();
}

async function loadLogs() {
  allLogsRaw = await runSafe(`cat ${q(LOGFILE)} 2>/dev/null || true`);
  renderLogs();
}

async function saveConfig() {
  const data = readForm();
  const nowEpoch = String(Math.floor(Date.now() / 1000));

  await cfgSet('enabled', data.enabled);
  await cfgSet('scenario', data.scenario);
  await cfgSet('global.poll_seconds', data.pollSeconds);

  await cfgSet('daily.time', data.dailyTime);
  await cfgSet('daily.grace_seconds', data.dailyGrace);
  await cfgSet('daily.defer_screen_on', data.dailyDefer);
  await cfgSet('daily.notify_enabled', data.dailyNotify);
  await cfgSet('daily.battery_guard_enabled', data.dailyBatteryGuard);
  await cfgSet('daily.battery_guard_threshold', data.dailyBatteryThreshold);

  await cfgSet('timer.duration_minutes', data.timerMinutes);
  await cfgSet('timer.grace_seconds', data.timerGrace);
  await cfgSet('timer.auto_restart_after_boot', data.timerAutoRestart);
  await cfgSet('timer.restart_delay_minutes', data.timerRestartDelay);
  await cfgSet('timer.notify_enabled', data.timerNotify);
  await cfgSet('timer.battery_guard_enabled', data.timerBatteryGuard);
  await cfgSet('timer.battery_guard_threshold', data.timerBatteryThreshold);

  await cfgSet('charging.trigger_mode', data.chargingMode);
  await cfgSet('charging.on_charge_delay_seconds', data.chargingOnDelay);
  await cfgSet('charging.min_charge_seconds', data.chargingMinCharge);
  await cfgSet('charging.unplug_delay_seconds', data.chargingUnplugDelay);
  await cfgSet('charging.phone_state_condition', data.chargingPhoneState);
  await cfgSet('charging.notify_enabled', data.chargingNotify);
  await cfgSet('charging.battery_guard_enabled', data.chargingBatteryGuard);
  await cfgSet('charging.battery_guard_threshold', data.chargingBatteryThreshold);

  await cfgDelete('charging.require_disconnect_after_reboot');

  if (data.enabled === '1' && data.scenario === 'timer') {
    await cfgSet('timer.started_epoch', nowEpoch);
  } else {
    await cfgDelete('timer.started_epoch');
  }

  if (data.scenario !== 'daily') {
    await cfgDelete('daily.last_fired_date');
  }

  await appendLog('INFO', `Настройки сохранены. Сценарий: ${data.scenario}.`);
  toast('Сохранено');
  await loadStatus();
  await loadLogs();
}

scenario.addEventListener('change', () => showPanel(scenario.value));
chargingMode.addEventListener('change', () => updateChargingModePanels());
$('tabMain').addEventListener('click', () => showPage('main'));
$('tabLogs').addEventListener('click', () => showPage('logs'));
$('logFilter').addEventListener('change', renderLogs);
$('refreshLogsBtn').addEventListener('click', async () => {
  try {
    await loadLogs();
    toast('Логи обновлены');
  } catch (error) {
    console.error(error);
    toast(`Ошибка: ${error.message}`);
  }
});
$('exportLogsBtn').addEventListener('click', async () => {
  try {
    if (!allLogsRaw) {
      await loadLogs();
    }
    const blob = new Blob([allLogsRaw || ''], { type: 'text/plain;charset=utf-8' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    const stamp = new Date().toISOString().replace(/[:.]/g, '-');
    link.href = url;
    link.download = `firetia-autoreboot-logs-${stamp}.txt`;
    document.body.appendChild(link);
    link.click();
    link.remove();
    URL.revokeObjectURL(url);
    toast('TXT экспортирован');
  } catch (error) {
    console.error(error);
    toast(`Ошибка: ${error.message}`);
  }
});
$('saveBtn').addEventListener('click', async () => {
  $('saveBtn').disabled = true;
  try {
    await saveConfig();
  } catch (error) {
    console.error(error);
    toast(`Ошибка: ${error.message}`);
  } finally {
    $('saveBtn').disabled = false;
  }
});
$('reloadBtn').addEventListener('click', async () => {
  try {
    await loadConfig();
    await loadLogs();
    toast('Обновлено');
  } catch (error) {
    console.error(error);
    toast(`Ошибка: ${error.message}`);
  }
});

(async function init() {
  try {
    enableEdgeToEdge(true);
    fullScreen(false);
  } catch (error) {
    console.warn(error);
  }

  try {
    await loadConfig();
    await loadLogs();
    setInterval(() => {
      loadStatus().catch((error) => console.warn(error));
    }, 5000);
  } catch (error) {
    console.error(error);
    statusText.textContent = `Ошибка загрузки: ${error.message}`;
    toast('Не удалось прочитать настройки');
  }
})();
