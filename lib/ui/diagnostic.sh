#!/system/bin/sh
# Loaded only on explicit export. Never send data from the daemon.
qc_diag_snapshot() {
    local model rom version batt='?' cap='?' st='?' temp='?' age='?' daemon=missing
    local hz='?' power='?' policy='?' screen='?' sensor='?' cool='?' mounts='?' guard=off
    local _sd_lv=0 _qc_log_ready=1
    model=$(getprop ro.product.model 2>/dev/null); rom=$(getprop ro.build.display.id 2>/dev/null)
    version=$(sed -n 's/^version=//p' "$MODDIR/module.prop" | head -n 1)
    sd_batt_temp_v && temp=$_sd_rv
    sd_ps_attr_v capacity && cap=$_sd_rv
    sd_batt_status_v && st=$_sd_rv
    sd_ps_attr_v voltage_now && batt=$_sd_rv
    sd_daemon_pid >/dev/null 2>&1 && daemon=running
    sd_hb_age && age=$_sd_rv
    sd_telemetry_read && sensor="zone=${_sd_tl_zone:-?} real=${_sd_tl_real:-?} reported=${_sd_tl_out:-?} age=${_sd_tl_age:-?}s"
    sd_screen_nodes; sd_screen_sample_v && screen=$_sd_screen_raw
    sd_cool_node && sd_read1 "$SD_COOL_NODE" && cool=$_sd_rv
    sd_proto_resolve >/dev/null 2>&1
    qc_overrides_state >/dev/null 2>&1; mounts=${_qc_ov_state:-?}
    [ -f "$SD_RUN/ovp.hold" ] && guard=held
    sd_hz_readpair || { _hz_peak='?'; _hz_min='?'; }
    hz=$(sd_hz_now 2>/dev/null) || hz='?'
    power=$(settings get global low_power 2>/dev/null) || power='?'
    policy=$(settings get secure match_content_frame_rate 2>/dev/null) || policy='?'
    printf 'Quick Charge %s | %s\n' "${version:-?}" "$(date '+%Y-%m-%d %H:%M:%S %z')"
    printf 'Device: %s | ROM: %s | kernel: %s\n' "${model:-?}" "${rom:-?}" "$(uname -r)"
    printf 'Daemon: %s heartbeat=%ss tick=%ss log=%s | overlays=%s %s/%s\n' "$daemon" "$age" "${_st_tick:-15}" "${_st_log_level:-2}" "$mounts" "${_qc_mnt_hit:-?}" "${_qc_mnt_all:-?}"
    printf 'Battery: %s %s%% temp=%sC voltage_raw=%s protocol=%s cool_down=%s screen=%s\n' "$st" "$cap" "$temp" "$batt" "${_sd_proto:-?}" "$cool" "$screen"
    printf 'Thermal: mode=%s target=%s battery=%s stop=%s/%s core=%s noncore=%s | %s\n' "${_st_temp_mode:-off}" "${_st_shell_temp:-30}" "${_st_batt_spoof:-off}" "${_st_batt_stop:-44}" "${_st_batt_stop_chg:-40}" "${_st_core_temp:-off}" "${_st_noncore_temp:-off}" "$sensor"
    printf 'Charging: UFCS=%s active=%s boost=%s target_mA=%s OVP=%s/%s latch=%s unlock=%s cool=%s cells=%s scale=%s%%\n' "${_st_ufcs_auto:-1}" "$(sd_uf_state)" "${_st_boost:-1}" "${_st_boost_ma:-0}" "${_st_ovp_guard:-1}" "${_st_ovp_mv:-4575}" "$guard" "${_st_chg_unlock:-0}" "${_st_cool_unlock:-1}" "${_st_cells_mode:-auto}" "${_st_power_scale:-100}"
    printf 'Display: target=%s hard=%s active=%sHz min=%s peak=%s policy=%s low_power=%s (Hz, not app FPS)\n' "${_st_hz:-off}" "${_st_hz_hard:-0}" "$hz" "${_hz_min:-unset}" "${_hz_peak:-unset}" "$policy" "$power"
    [ "$daemon" = running ] || echo '! 未检测到守护进程，请核对启动状态。'
    [ "$temp" != '?' ] || echo '! 当前无法读取电池温度。'
    [ "$guard" != held ] || echo '! 已触发电压保护锁存。'
    if [ "${_st_hz:-off}" != off ]; then
        if [ "$power" = 1 ]; then echo '! 省电模式已开启，可能限制刷新率。'
        elif ! _sd_hz_matches "$_st_hz"; then echo '! 刷新率上下限未确认或偏离目标。'
        elif [ "$hz" != '?' ] && [ "$hz" != "$_st_hz" ]; then echo '! 设置与当前屏幕刷新率不一致，不能据此判断应用 FPS。'; fi
    fi
    [ "${_st_log_level:-2}" != 0 ] || echo '! 日志已关闭，以下是历史记录，不代表本次复现。'
}

qc_diag_report() {
    # Bound bridge traffic. Preserve early warnings separately from the recent timeline.
    {
        qc_diag_snapshot 2>/dev/null
        echo '--- EVENTS ---'
        [ ! -s "$SD_OLD" ] || tail -n 180 "$SD_OLD"
        [ ! -s "$SD_LOG" ] || tail -n 600 "$SD_LOG"
    } | awk '
    function clean(s, l) {
        l=tolower(s)
        if (l ~ /token|authorization|cookie|password|passwd|secret|imei|imsi|serialno|android_id|authkey|https?:\/\/|bearer |github_pat_|ghp_/) return (s ~ /^[0-9][0-9]-[0-9][0-9] / ? substr(s,1,17) : "") "[已隐藏可能含隐私的行]"
        gsub(/\/storage\/emulated\/[^[:space:]]+|\/sdcard\/[^[:space:]]+|\/data\/user\/[^[:space:]]+/,"[private]",s)
        gsub(/[[:cntrl:]]/," ",s)
        return length(s)>640 ? "[长记录省略]" : s
    }
    /^--- EVENTS ---$/ {events=1; next}
    !events { print clean($0); next }
    !/^[0-9][0-9]-[0-9][0-9] / || / \[env\] state=| \[daemon\] 摘要 | D \[/ {next}
    {
        line=clean($0); key=substr($0,16)
        if(line ~ / [WE] \[/){if(key!=lastErr){errors[ne%12]=line;ne++;lastErr=key};warnings++}
        if(key==last && line !~ / E \[/){repeats++;next}
        last=key;recent[n%100]=line;n++
    }
    END {
        printf "\n[近期警告和错误] 共 %d 条，最多列出 12 条\n",warnings
        for(i=(ne>12?ne-12:0);i<ne;i++)print errors[i%12]
        printf "\n[事件时间线] 最近 %d 条，合并连续重复 %d 条\n",(n>100?100:n),repeats
        if(!n)print "暂无事件。请开启诊断日志并复现后再次导出。"
        for(i=(n>100?n-100:0);i<n;i++)print recent[i%100]
        print "--- END QC ---"
    }'
}

qc_diag_save() (
    umask 077
    dir=/sdcard/Download/QuickCharge
    mkdir -p "$dir" || exit 1
    file=$(mktemp "$dir/QuickCharge-$(date +%Y%m%d-%H%M%S)-XXXXXX") || exit 1
    if qc_diag_report >"$file" && [ -s "$file" ] && [ ! -e "$file.txt" ] && mv "$file" "$file.txt"; then
        printf '%s.txt\n' "$file"
    else
        rm -f "$file"; exit 1
    fi
)
