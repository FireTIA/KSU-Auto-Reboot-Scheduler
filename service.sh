#!/system/bin/sh
export PATH=/data/adb/ksu/bin:/data/adb/magisk:/system/bin:/system/xbin:$PATH
export ASH_STANDALONE=1

MODULE_ID="${KSU_MODULE:-firetia.autoreboot}"
TAG="KSU-AutoReboot"
MODDIR="${0%/*}"
[ -d "/data/adb/modules/$MODULE_ID" ] && MODDIR="/data/adb/modules/$MODULE_ID"
LOGDIR="$MODDIR/logs"
LOGFILE="$LOGDIR/runtime.log"
mkdir -p "$LOGDIR"
touch "$LOGFILE"

cfg_get() {
  local key="$1"
  local def="$2"
  local val
  val="$(ksud module config get "$key" 2>/dev/null)"
  if [ -n "$val" ]; then
    printf '%s' "$val"
  else
    printf '%s' "$def"
  fi
}

cfg_set() {
  ksud module config set "$1" "$2" >/dev/null 2>&1
}

cfg_set_temp() {
  ksud module config set --temp "$1" "$2" >/dev/null 2>&1
}

cfg_delete() {
  ksud module config delete "$1" >/dev/null 2>&1
}

cfg_delete_temp() {
  ksud module config delete --temp "$1" >/dev/null 2>&1
}

sanitize_uint() {
  local value="$1"
  local def="$2"
  local min="$3"
  local max="$4"
  case "$value" in
    *[!0-9]*|'') value="$def" ;;
  esac
  [ "$value" -lt "$min" ] && value="$min"
  [ "$value" -gt "$max" ] && value="$max"
  printf '%s' "$value"
}

now_epoch() {
  date +%s 2>/dev/null || busybox date +%s
}

today_date() {
  date +%F 2>/dev/null || busybox date +%F
}

time_to_epoch_today() {
  local hm="$1"
  local hh mm today
  hh="${hm%%:*}"
  mm="${hm##*:}"
  today="$(today_date)"
  date -d "$today $hh:$mm:00" +%s 2>/dev/null || busybox date -d "$today $hh:$mm:00" +%s
}

trim_logs() {
  local lines
  lines="$(wc -l < "$LOGFILE" 2>/dev/null)"
  [ -z "$lines" ] && return 0
  [ "$lines" -le 1800 ] && return 0
  tail -n 1200 "$LOGFILE" > "$LOGFILE.tmp" 2>/dev/null && mv "$LOGFILE.tmp" "$LOGFILE"
}

log_write() {
  local level="$1"
  shift
  local msg="$*"
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || busybox date '+%Y-%m-%d %H:%M:%S')"
  printf '%s [%s] %s\n' "$ts" "$level" "$msg" >> "$LOGFILE"
  log -t "$TAG" "[$level] $msg" 2>/dev/null
  trim_logs
}

fmt_remaining() {
  local total="$1"
  [ -z "$total" ] && total=0
  [ "$total" -lt 0 ] && total=0
  local h m s out
  h=$((total / 3600))
  m=$(((total % 3600) / 60))
  s=$((total % 60))
  out=""
  [ "$h" -gt 0 ] && out="${out}${h}ч "
  [ "$m" -gt 0 ] && out="${out}${m}м "
  out="${out}${s}с"
  printf '%s' "$out"
}

boot_completed() {
  [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]
}

is_screen_on() {
  dumpsys power 2>/dev/null | grep -Eq 'Display Power: state=ON|mWakefulness=Awake|mInteractive=true'
}

is_keyguard_locked() {
  dumpsys window policy 2>/dev/null | grep -Eq 'keyguardShowingAndNotOccluded=true|isStatusBarKeyguard=true|mShowingLockscreen=true' && return 0
  dumpsys window 2>/dev/null | grep -Eq 'Keyguard[^\n]*visible=true|mDreamingLockscreen=true|Window\{[^}]* Keyguard' && return 0
  return 1
}

is_unlocked() {
  is_screen_on || return 1
  is_keyguard_locked && return 1
  return 0
}

phone_state_matches() {
  local cond="$1"
  case "$cond" in
    any)
      return 0
      ;;
    locked)
      is_unlocked && return 1 || return 0
      ;;
    unlocked)
      is_unlocked
      return $?
      ;;
    *)
      return 0
      ;;
  esac
}

phone_state_label() {
  case "$1" in
    locked) printf '%s' 'когда телефон не разблокирован' ;;
    unlocked) printf '%s' 'когда телефон разблокирован' ;;
    *) printf '%s' 'в любом состоянии' ;;
  esac
}

is_charging() {
  local dump
  dump="$(dumpsys battery 2>/dev/null)"
  echo "$dump" | grep -Eq 'AC powered: true|USB powered: true|Wireless powered: true|Dock powered: true' && return 0
  echo "$dump" | grep -Eq 'status: 2|status: 5'
}

battery_level() {
  dumpsys battery 2>/dev/null | awk '/level:/ {print $2; exit}'
}

battery_guard_ok() {
  local mode="$1"
  local enabled threshold level
  enabled="$(cfg_get "$mode.battery_guard_enabled" "1")"
  threshold="$(cfg_get "$mode.battery_guard_threshold" "15")"
  [ "$enabled" != "1" ] && return 0
  level="$(battery_level)"
  [ -z "$level" ] && return 0
  case "$level" in
    *[!0-9]*|'') return 0 ;;
  esac
  threshold="$(sanitize_uint "$threshold" 15 1 99)"
  if [ "$level" -le "$threshold" ]; then
    set_status "Низкий заряд: ${level}% ≤ ${threshold}%, перезагрузка отложена" "WARN"
    return 1
  fi
  return 0
}

post_notification() {
  local title="$1"
  local text="$2"
  if command -v cmd >/dev/null 2>&1; then
    cmd notification post -S bigtext -t "$title" firetia_autoreboot "$text" >/dev/null 2>&1 && return 0
  fi
  return 1
}

clear_notice_flags() {
  local prefix="$1"
  cfg_delete_temp "$prefix.notice120_sent"
  cfg_delete_temp "$prefix.notice30_sent"
}

maybe_send_warnings() {
  local mode="$1"
  local prefix="$2"
  local total="$3"
  local remain="$4"
  local text="$5"
  local notify_enabled
  notify_enabled="$(cfg_get "$mode.notify_enabled" "0")"
  [ "$notify_enabled" = "1" ] || return 0

  if [ "$total" -ge 120 ] && [ "$remain" -le 120 ] && [ -z "$(cfg_get "$prefix.notice120_sent" "")" ]; then
    post_notification 'FireTIA Auto Reboot' "До перезагрузки примерно 2 минуты. $text" && log_write INFO 'Показано уведомление: 2 минуты до перезагрузки'
    cfg_set_temp "$prefix.notice120_sent" 1
  fi

  if [ "$total" -ge 30 ] && [ "$remain" -le 30 ] && [ -z "$(cfg_get "$prefix.notice30_sent" "")" ]; then
    post_notification 'FireTIA Auto Reboot' "До перезагрузки примерно 30 секунд. $text" && log_write INFO 'Показано уведомление: 30 секунд до перезагрузки'
    cfg_set_temp "$prefix.notice30_sent" 1
  fi
}

set_status() {
  local status="$1"
  local level="${2:-INFO}"
  local last
  last="$(cfg_get runtime.last_status "")"
  [ "$last" = "$status" ] && return 0
  cfg_set_temp runtime.last_status "$status"
  case "$status" in
    *" через "*|*" осталось "*)
      ;;
    *)
      cfg_set override.description "$status"
      ;;
  esac
  log_write "$level" "$status"
}

request_reboot() {
  local reason="$1"
  local mark_disconnect="$2"
  [ "$mark_disconnect" = "1" ] && cfg_set charging.require_disconnect_after_reboot 1
  set_status "$reason" INFO
  log_write INFO 'Отправляю команду полной перезагрузки'
  sleep 1
  setprop sys.powerctl reboot >/dev/null 2>&1
  reboot >/dev/null 2>&1
}

clear_daily_runtime() {
  cfg_delete_temp daily.pending_date
  cfg_delete_temp daily.countdown_started_epoch
  clear_notice_flags daily
}

clear_timer_runtime() {
  cfg_delete_temp timer.countdown_started_epoch
  clear_notice_flags timer
}

clear_charging_runtime() {
  cfg_delete_temp charging.was_charging
  cfg_delete_temp charging.connected_since_epoch
  cfg_delete_temp charging.on_charge_deadline_epoch
  cfg_delete_temp charging.unplug_ready
  cfg_delete_temp charging.unplug_deadline_epoch
  clear_notice_flags charging
}

clear_other_runtime() {
  local keep="$1"
  [ "$keep" != 'daily' ] && clear_daily_runtime
  [ "$keep" != 'timer' ] && clear_timer_runtime
  [ "$keep" != 'charging' ] && clear_charging_runtime
}

maybe_auto_arm_timer_after_boot() {
  local done enabled scenario auto_restart delay now started
  done="$(cfg_get runtime.timer_boot_rearm_checked '')"
  [ "$done" = '1' ] && return 0
  cfg_set_temp runtime.timer_boot_rearm_checked 1

  enabled="$(cfg_get enabled '0')"
  scenario="$(cfg_get scenario 'daily')"
  [ "$enabled" = '1' ] || return 0
  [ "$scenario" = 'timer' ] || return 0

  auto_restart="$(cfg_get timer.auto_restart_after_boot '0')"
  [ "$auto_restart" = '1' ] || return 0

  started="$(cfg_get timer.started_epoch '')"
  [ -n "$started" ] && return 0

  delay="$(sanitize_uint "$(cfg_get timer.restart_delay_minutes '3')" 3 1 1440)"
  now="$(now_epoch)"
  cfg_set timer.started_epoch $((now + (delay * 60)))
  cfg_delete_temp timer.countdown_started_epoch
  clear_notice_flags timer
  log_write INFO "Режим таймера: автозапуск после загрузки через ${delay}м активирован"
}

handle_daily() {
  local hm grace defer_wait now today target last_fired pending started remain next_info
  hm="$(cfg_get daily.time '03:00')"
  grace="$(sanitize_uint "$(cfg_get daily.grace_seconds '60')" 60 5 3600)"
  defer_wait="$(cfg_get daily.defer_screen_on '1')"
  now="$(now_epoch)"
  today="$(today_date)"
  target="$(time_to_epoch_today "$hm")"
  last_fired="$(cfg_get daily.last_fired_date '')"
  pending="$(cfg_get daily.pending_date '')"

  if [ -n "$pending" ] && [ "$pending" != "$today" ]; then
    clear_daily_runtime
    pending=''
  fi

  if [ -n "$target" ] && [ "$now" -ge "$target" ] && [ "$last_fired" != "$today" ] && [ "$pending" != "$today" ]; then
    cfg_set_temp daily.pending_date "$today"
    pending="$today"
    clear_notice_flags daily
    log_write INFO 'Режим по времени: время наступило, сценарий активирован'
    log_write DEBUG "daily.target=$hm daily.date=$today"
  fi

  if [ "$pending" = "$today" ]; then
    if [ "$defer_wait" = '1' ] && is_screen_on; then
      cfg_delete_temp daily.countdown_started_epoch
      clear_notice_flags daily
      set_status 'Режим по времени: время наступило, жду выключения экрана'
      return 0
    fi

    started="$(cfg_get daily.countdown_started_epoch '')"
    if [ -z "$started" ]; then
      cfg_set_temp daily.countdown_started_epoch "$now"
      log_write DEBUG "Режим по времени: старт отсчёта grace=${grace}s"
      set_status "Режим по времени: запускаю отсчёт ${grace}с"
      return 0
    fi

    remain=$((grace - (now - started)))
    if [ "$remain" -gt 0 ]; then
      maybe_send_warnings daily daily "$grace" "$remain" 'Сценарий «В заданное время».'
      set_status "Режим по времени: перезагрузка через $(fmt_remaining "$remain")"
      return 0
    fi

    battery_guard_ok daily || return 0
    cfg_set daily.last_fired_date "$today"
    clear_daily_runtime
    request_reboot 'Режим по времени: выполняю перезагрузку' 0
    return 0
  fi

  if [ -n "$target" ]; then
    if [ "$now" -lt "$target" ]; then
      remain=$((target - now))
      next_info="сегодня через $(fmt_remaining "$remain")"
    else
      next_info="завтра в $hm"
    fi
    set_status "Режим по времени активен: следующий запуск $next_info"
  else
    set_status 'Режим по времени: неверное время, открой WebUI' WARN
  fi
}

handle_timer() {
  local started grace duration now deadline remain started_countdown
  duration="$(sanitize_uint "$(cfg_get timer.duration_minutes '60')" 60 1 10080)"
  grace="$(sanitize_uint "$(cfg_get timer.grace_seconds '60')" 60 5 3600)"
  started="$(cfg_get timer.started_epoch '')"
  now="$(now_epoch)"

  if [ -z "$started" ]; then
    clear_timer_runtime
    set_status 'Режим таймера: ожидание запуска, нажми «Сохранить» в WebUI'
    return 0
  fi
  case "$started" in
    *[!0-9]*)
      cfg_delete timer.started_epoch
      clear_timer_runtime
      set_status 'Режим таймера: сбросил поврежденное значение таймера' WARN
      return 0
      ;;
  esac

  if [ "$started" -gt "$now" ]; then
    remain=$((started - now))
    cfg_delete_temp timer.countdown_started_epoch
    clear_notice_flags timer
    set_status "Режим таймера: автозапуск после загрузки через $(fmt_remaining "$remain")"
    return 0
  fi

  deadline=$((started + (duration * 60)))
  if [ "$now" -lt "$deadline" ]; then
    remain=$((deadline - now))
    cfg_delete_temp timer.countdown_started_epoch
    clear_notice_flags timer
    set_status "Режим таймера активен: срабатывание через $(fmt_remaining "$remain")"
    return 0
  fi

  if is_screen_on; then
    cfg_delete_temp timer.countdown_started_epoch
    clear_notice_flags timer
    set_status 'Режим таймера: время вышло, жду выключения экрана'
    return 0
  fi

  started_countdown="$(cfg_get timer.countdown_started_epoch '')"
  if [ -z "$started_countdown" ]; then
    cfg_set_temp timer.countdown_started_epoch "$now"
    log_write DEBUG "Режим таймера: старт отсчёта grace=${grace}s"
    set_status "Режим таймера: запускаю отсчёт ${grace}с"
    return 0
  fi

  remain=$((grace - (now - started_countdown)))
  if [ "$remain" -gt 0 ]; then
    maybe_send_warnings timer timer "$grace" "$remain" 'Сценарий «Режим таймера».'
    set_status "Режим таймера: перезагрузка через $(fmt_remaining "$remain")"
    return 0
  fi

  battery_guard_ok timer || return 0
  cfg_delete timer.started_epoch
  clear_timer_runtime
  request_reboot 'Режим таймера: выполняю перезагрузку' 0
}

handle_charging() {
  local mode now prev curr on_delay min_charge unplug_delay condition connected_since on_deadline unplug_deadline remain require_disconnect label
  mode="$(cfg_get charging.trigger_mode 'on_charge')"
  on_delay="$(sanitize_uint "$(cfg_get charging.on_charge_delay_seconds '300')" 300 10 86400)"
  min_charge="$(sanitize_uint "$(cfg_get charging.min_charge_seconds '300')" 300 10 86400)"
  unplug_delay="$(sanitize_uint "$(cfg_get charging.unplug_delay_seconds '15')" 15 5 86400)"
  condition="$(cfg_get charging.phone_state_condition 'any')"
  now="$(now_epoch)"
  prev="$(cfg_get charging.was_charging '0')"
  curr='0'
  is_charging && curr='1'
  require_disconnect="$(cfg_get charging.require_disconnect_after_reboot '0')"

  if [ "$require_disconnect" = '1' ]; then
    if [ "$curr" = '1' ]; then
      set_status 'Режим зарядки: после прошлого ребута жду отключения кабеля'
      cfg_set_temp charging.was_charging 1
      return 0
    fi
    cfg_delete charging.require_disconnect_after_reboot
  fi

  if [ "$curr" = '1' ] && [ "$prev" != '1' ]; then
    cfg_set_temp charging.was_charging 1
    cfg_set_temp charging.connected_since_epoch "$now"
    cfg_delete_temp charging.unplug_ready
    cfg_delete_temp charging.unplug_deadline_epoch
    clear_notice_flags charging
    if [ "$mode" = 'on_charge' ]; then
      cfg_set_temp charging.on_charge_deadline_epoch $((now + on_delay))
    else
      cfg_delete_temp charging.on_charge_deadline_epoch
    fi
    log_write DEBUG 'Режим зарядки: обнаружено подключение питания'
  elif [ "$curr" = '0' ] && [ "$prev" = '1' ]; then
    cfg_set_temp charging.was_charging 0
    if [ "$mode" = 'after_unplug' ] && [ "$(cfg_get charging.unplug_ready '0')" = '1' ]; then
      cfg_set_temp charging.unplug_deadline_epoch $((now + unplug_delay))
      clear_notice_flags charging
      log_write DEBUG 'Режим зарядки: питание отключено, запущен отсчёт после снятия с зарядки'
    else
      cfg_delete_temp charging.connected_since_epoch
      cfg_delete_temp charging.unplug_ready
      cfg_delete_temp charging.on_charge_deadline_epoch
      cfg_delete_temp charging.unplug_deadline_epoch
      clear_notice_flags charging
    fi
  fi

  label="$(phone_state_label "$condition")"

  if [ "$mode" = 'on_charge' ]; then
    if [ "$curr" != '1' ]; then
      cfg_delete_temp charging.connected_since_epoch
      cfg_delete_temp charging.on_charge_deadline_epoch
      clear_notice_flags charging
      set_status 'Режим зарядки: ожидание подключения зарядки'
      return 0
    fi

    on_deadline="$(cfg_get charging.on_charge_deadline_epoch '')"
    [ -z "$on_deadline" ] && on_deadline=$((now + on_delay)) && cfg_set_temp charging.on_charge_deadline_epoch "$on_deadline"
    remain=$((on_deadline - now))
    if [ "$remain" -gt 0 ]; then
      maybe_send_warnings charging charging "$on_delay" "$remain" 'Сценарий «Во время зарядки».'
      set_status "Режим зарядки: перезагрузка через $(fmt_remaining "$remain")"
      return 0
    fi

    if ! phone_state_matches "$condition"; then
      set_status "Режим зарядки: жду условие состояния телефона — $label"
      return 0
    fi

    battery_guard_ok charging || return 0
    cfg_delete_temp charging.on_charge_deadline_epoch
    clear_notice_flags charging
    request_reboot 'Режим зарядки: выполняю перезагрузку' 1
    return 0
  fi

  if [ "$curr" = '1' ]; then
    connected_since="$(cfg_get charging.connected_since_epoch '')"
    [ -z "$connected_since" ] && connected_since="$now" && cfg_set_temp charging.connected_since_epoch "$now"
    remain=$((min_charge - (now - connected_since)))
    if [ "$remain" -gt 0 ]; then
      cfg_delete_temp charging.unplug_ready
      cfg_delete_temp charging.unplug_deadline_epoch
      clear_notice_flags charging
      set_status "Режим зарядки: до готовности после снятия осталось $(fmt_remaining "$remain")"
      return 0
    fi

    cfg_set_temp charging.unplug_ready 1
    cfg_delete_temp charging.unplug_deadline_epoch
    clear_notice_flags charging
    log_write DEBUG "Режим зарядки: достигнут минимум времени на зарядке (${min_charge}s)"
    set_status 'Режим зарядки: можно снимать с зарядки, сценарий готов'
    return 0
  fi

  unplug_deadline="$(cfg_get charging.unplug_deadline_epoch '')"
  if [ -z "$unplug_deadline" ]; then
    set_status 'Режим зарядки: ожидание подключения зарядки'
    return 0
  fi

  remain=$((unplug_deadline - now))
  if [ "$remain" -gt 0 ]; then
    maybe_send_warnings charging charging "$unplug_delay" "$remain" 'Сценарий «После снятия с зарядки».'
    set_status "Режим зарядки: после снятия кабеля перезагрузка через $(fmt_remaining "$remain")"
    return 0
  fi

  if ! phone_state_matches "$condition"; then
    set_status "Режим зарядки: жду условие состояния телефона — $label"
    return 0
  fi

  battery_guard_ok charging || return 0
  cfg_delete_temp charging.connected_since_epoch
  cfg_delete_temp charging.unplug_ready
  cfg_delete_temp charging.unplug_deadline_epoch
  clear_notice_flags charging
  request_reboot 'Режим зарядки: выполняю перезагрузку после снятия кабеля' 0
}

main_loop() {
  local enabled scenario poll
  log_write INFO 'Служба модуля запущена'
  log_write DEBUG "MODDIR=$MODDIR LOGFILE=$LOGFILE"

  while true; do
    enabled="$(cfg_get enabled '0')"
    scenario="$(cfg_get scenario 'daily')"
    poll="$(sanitize_uint "$(cfg_get global.poll_seconds '15')" 15 5 300)"

    if ! boot_completed; then
      set_status 'Ожидание завершения загрузки системы'
      sleep 10
      continue
    fi

    maybe_auto_arm_timer_after_boot

    if [ "$enabled" != '1' ]; then
      clear_daily_runtime
      clear_timer_runtime
      clear_charging_runtime
      set_status 'Модуль выключен в WebUI'
      sleep 20
      continue
    fi

    clear_other_runtime "$scenario"

    case "$scenario" in
      daily)
        handle_daily
        ;;
      timer)
        handle_timer
        ;;
      charging)
        handle_charging
        ;;
      *)
        set_status 'Неизвестный сценарий, открой WebUI' WARN
        ;;
    esac

    sleep "$poll"
  done
}

main_loop
