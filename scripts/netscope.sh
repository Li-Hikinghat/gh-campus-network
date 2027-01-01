#!/bin/sh
# netscope：在 OpenWrt（iptables legacy + ipset）上观察或限速非白名单设备的境外流量。
# observe 模式只计数；enforce 模式对“其他境外”目的地址按设备做 10 KB/s 令牌桶限速。

NS_ENV="${NS_ENV:-/etc/netscope.env}"
if [ -r "$NS_ENV" ]; then
  . "$NS_ENV"
fi

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

: "${NS_LAN_IF:=br-lan}"
: "${NS_WAN_IF:=br-campus}"
: "${NS_UA3F_CHAIN:=UA3F}"
: "${NS_WL_IPS:=}"
: "${NS_WL_HOSTNAMES:=}"
: "${NS_BIG3_CIDRS:=17.0.0.0/8 13.107.0.0/16}"
: "${NS_LOCAL_CIDRS:=0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4 255.255.255.255/32}"
: "${NS_EDGE_HOSTS:=/etc/wb-pin.hosts}"
: "${NS_EDGE_POOL:=/etc/wb-pin.pool}"
: "${NS_CN_URL:=https://ispip.clang.cn/all_cn.txt}"
: "${NS_BASE:=/etc/netscope}"
: "${NS_CN_FILE:=$NS_BASE/cn.txt}"
: "${NS_DATA_DIR:=$NS_BASE/data}"
: "${NS_STATE_DIR:=$NS_BASE/state}"
: "${NS_CSV:=$NS_DATA_DIR/observe.csv}"
: "${NS_DEV_CSV:=$NS_DATA_DIR/devices.csv}"
: "${NS_EVENTS:=$NS_DATA_DIR/events.log}"
: "${NS_PHASE_FILE:=$NS_BASE/phase}"
: "${NS_LOCK:=/tmp/netscope.lock}"
: "${NS_LIMIT_RATE:=10kb/s}"
: "${NS_LIMIT_BURST:=20kb}"
: "${NS_LIMIT_MODE:=perdevice}"
: "${NS_LIMIT_HTABLE_SIZE:=256}"
: "${NS_LIMIT_HTABLE_MAX:=512}"
: "${NS_LIMIT_HTABLE_EXPIRE:=60000}"
: "${NS_CSV_MAX_BYTES:=5242880}"
: "${NS_EVENTS_MAX_BYTES:=1048576}"

ensure_dirs() {
  mkdir -p "$NS_BASE" "$NS_DATA_DIR" "$NS_STATE_DIR" 2>/dev/null
}

log_event() {
  ensure_dirs
  if [ -f "$NS_EVENTS" ] && [ "$(wc -c < "$NS_EVENTS" 2>/dev/null || echo 0)" -gt "$NS_EVENTS_MAX_BYTES" ]; then
    mv -f "$NS_EVENTS" "$NS_EVENTS.1" 2>/dev/null
  fi
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$NS_EVENTS" 2>/dev/null
}

acquire_lock() {
  wait_seconds="${1:-0}"
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$NS_LOCK"
    if flock -n 9 2>/dev/null; then
      return 0
    fi
    if [ "$wait_seconds" -le 0 ]; then
      return 1
    fi
    attempt_index=0
    while [ "$attempt_index" -lt "$wait_seconds" ]; do
      sleep 1
      attempt_index=$((attempt_index + 1))
      flock -n 9 2>/dev/null && return 0
    done
    return 1
  fi
  # 没有 flock 时用目录锁兜底
  attempt_index=0
  while ! mkdir "$NS_LOCK.d" 2>/dev/null; do
    if [ "$wait_seconds" -le 0 ]; then
      return 1
    fi
    attempt_index=$((attempt_index + 1))
    [ "$attempt_index" -gt "$wait_seconds" ] && return 1
    sleep 1
  done
  return 0
}

release_lock() {
  if command -v flock >/dev/null 2>&1; then
    flock -u 9 2>/dev/null
  else
    rmdir "$NS_LOCK.d" 2>/dev/null
  fi
}

ipset_exists() {
  ipset list -n 2>/dev/null | grep -qx "$1"
}

set_entries() {
  value=$(ipset list -t "$1" 2>/dev/null | awk '/^Number of entries:/{print $NF}')
  echo "${value:-0}"
}

set_mem() {
  value=$(ipset list -t "$1" 2>/dev/null | awk '/^Size in memory:/{print $NF}')
  echo "${value:-0}"
}

ensure_sets() {
  modprobe xt_set 2>/dev/null
  modprobe xt_hashlimit 2>/dev/null
  modprobe xt_comment 2>/dev/null
  ipset create NS_CN hash:net hashsize 4096 maxelem 65536 -exist
  ipset create NS_LOCAL hash:net hashsize 64 maxelem 64 -exist
  ipset create NS_BIG3 hash:net hashsize 64 maxelem 64 -exist
  ipset create NS_EDGE hash:ip hashsize 256 maxelem 4096 -exist
  ipset create NS_WL hash:ip hashsize 64 maxelem 256 -exist
  ipset create NS_DEV_OUT hash:ip hashsize 256 maxelem 512 counters -exist
  ipset create NS_DEV_IN hash:ip hashsize 256 maxelem 512 counters -exist
}

# 从 IPv4 地址或网段文件原子重建集合：先写临时集合，条目数一致再 swap。
rebuild_from_file() {
  set_name="$1"
  set_type="$2"
  set_options="$3"
  source_file="$4"
  if [ ! -s "$source_file" ]; then
    return 1
  fi
  unique_file="/tmp/netscope.uniq.$$"
  restore_file="/tmp/netscope.restore.$$"
  awk '
    { gsub(/\r/,""); gsub(/^[ \t]+/,""); gsub(/[ \t]+$/,"");
      if ($0 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) print $0 }
  ' "$source_file" | sort -u > "$unique_file"
  entry_count=$(wc -l < "$unique_file" 2>/dev/null | tr -d ' ')
  if [ "${entry_count:-0}" -le 0 ]; then
    rm -f "$unique_file"
    log_event "rebuild $set_name: no valid entries"
    return 1
  fi

  if ! ipset_exists "$set_name"; then
    ipset create "$set_name" "$set_type" $set_options -exist || {
      log_event "rebuild $set_name: create failed"
      rm -f "$unique_file"
      return 1
    }
  fi
  temp_set="${set_name}_tmp"
  ipset destroy "$temp_set" 2>/dev/null
  if ! ipset create "$temp_set" "$set_type" $set_options; then
    log_event "rebuild $set_name: create tmp failed"
    rm -f "$unique_file"
    return 1
  fi
  awk -v set_name="$temp_set" '{ print "add " set_name " " $0 " -exist" }' "$unique_file" > "$restore_file"
  ipset restore -! < "$restore_file" 2>/dev/null
  loaded_count=$(set_entries "$temp_set")
  rm -f "$unique_file" "$restore_file"
  if [ "$loaded_count" = "$entry_count" ]; then
    if ipset swap "$temp_set" "$set_name" 2>/dev/null; then
      ipset destroy "$temp_set" 2>/dev/null
      return 0
    fi
  fi
  log_event "rebuild $set_name: failed entries=$loaded_count want=$entry_count"
  ipset destroy "$temp_set" 2>/dev/null
  return 1
}

validate_cn_file() {
  awk '
    { gsub(/\r/,""); gsub(/^[ \t]+/,""); gsub(/[ \t]+$/,"");
      if ($0 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) valid_count++ }
    END { print valid_count+0 }
  ' "$1" 2>/dev/null
}

load_cn_file() {
  if [ ! -s "$NS_CN_FILE" ]; then
    log_event "cn: file missing $NS_CN_FILE"
    return 1
  fi
  valid_count=$(validate_cn_file "$NS_CN_FILE")
  if [ "${valid_count:-0}" -lt 1000 ]; then
    log_event "cn: invalid file entries=$valid_count"
    return 1
  fi
  if rebuild_from_file NS_CN hash:net "hashsize 4096 maxelem 65536" "$NS_CN_FILE"; then
    log_event "cn set loaded entries=$valid_count"
    return 0
  fi
  return 1
}

build_simple_set() {
  set_name="$1"
  words="$2"
  set_type="$3"
  set_options="$4"
  temp_file="/tmp/netscope.words.$$.$set_name"
  : > "$temp_file"
  for entry in $words; do
    printf '%s\n' "$entry" >> "$temp_file"
  done
  rebuild_from_file "$set_name" "$set_type" "$set_options" "$temp_file"
  rm -f "$temp_file"
}

sync_static_sets() {
  build_simple_set NS_LOCAL "$NS_LOCAL_CIDRS" hash:net "hashsize 64 maxelem 64"
  build_simple_set NS_BIG3 "$NS_BIG3_CIDRS" hash:net "hashsize 64 maxelem 64"
}

sync_edge() {
  temp_file="/tmp/netscope.edge.$$"
  {
    if [ -r "$NS_EDGE_HOSTS" ]; then
      awk '{ gsub(/\r/,""); if ($1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $1 }' "$NS_EDGE_HOSTS"
    fi
    if [ -r "$NS_EDGE_POOL" ]; then
      awk '{ gsub(/\r/,""); for (field_index=2; field_index<=NF; field_index++) if ($(field_index) ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $(field_index) }' "$NS_EDGE_POOL"
    fi
  } | sort -u > "$temp_file"
  entry_count=$(wc -l < "$temp_file" 2>/dev/null | tr -d ' ')
  if [ "${entry_count:-0}" -le 0 ]; then
    rm -f "$temp_file"
    return 0
  fi
  digest=$(md5sum "$temp_file" 2>/dev/null | awk '{print $1}')
  old_digest=$(cat "$NS_STATE_DIR/edge.md5" 2>/dev/null)
  current_count=$(set_entries NS_EDGE)
  if [ "$digest" != "$old_digest" ] || [ "$current_count" != "$entry_count" ]; then
    if rebuild_from_file NS_EDGE hash:ip "hashsize 256 maxelem 4096" "$temp_file"; then
      printf '%s\n' "$digest" > "$NS_STATE_DIR/edge.md5"
      log_event "edge updated entries=$entry_count"
    fi
  fi
  rm -f "$temp_file"
}

sync_wl() {
  now_epoch=$(date +%s)
  temp_file="/tmp/netscope.wl.$$"
  {
    for whitelist_ip in $NS_WL_IPS; do
      printf '%s\n' "$whitelist_ip"
    done
    if [ -r /tmp/dhcp.leases ]; then
      awk -v now_epoch="$now_epoch" -v names="$NS_WL_HOSTNAMES" '
        BEGIN { name_count=split(names,name_parts," "); for (name_index=1; name_index<=name_count; name_index++) if (name_parts[name_index]!="") wl_names[name_parts[name_index]]=1 }
        { gsub(/\r/,"");
          if ($1+0 > now_epoch && ($4 in wl_names) && $3 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $3 }
      ' /tmp/dhcp.leases
    fi
  } | sort -u > "$temp_file"
  entry_count=$(wc -l < "$temp_file" 2>/dev/null | tr -d ' ')
  if [ "${entry_count:-0}" -le 0 ]; then
    rm -f "$temp_file"
    log_event "wl: empty, skipped"
    return 1
  fi
  digest=$(md5sum "$temp_file" 2>/dev/null | awk '{print $1}')
  old_digest=$(cat "$NS_STATE_DIR/wl.md5" 2>/dev/null)
  current_count=$(set_entries NS_WL)
  if [ "$digest" != "$old_digest" ] || [ "$current_count" != "$entry_count" ]; then
    if rebuild_from_file NS_WL hash:ip "hashsize 64 maxelem 256" "$temp_file"; then
      printf '%s\n' "$digest" > "$NS_STATE_DIR/wl.md5"
      log_event "wl updated entries=$entry_count ips=$(tr '\n' ' ' < "$temp_file")"
    fi
  fi
  rm -f "$temp_file"
}

sync_dev() {
  now_epoch=$(date +%s)
  {
    if [ -r /tmp/dhcp.leases ]; then
      awk -v now_epoch="$now_epoch" '{ gsub(/\r/,""); if ($1+0 > now_epoch && $3 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $3 }' /tmp/dhcp.leases
    fi
    for whitelist_ip in $NS_WL_IPS; do
      printf '%s\n' "$whitelist_ip"
    done
    ipset list NS_WL 2>/dev/null | awk '/^Members:/{in_members=1; next} in_members && /^[0-9]/{print $1}'
  } | sort -u | while read -r device_ip; do
    case "$device_ip" in
      [0-9]*.[0-9]*.[0-9]*.[0-9]*)
        ipset test NS_DEV_OUT "$device_ip" >/dev/null 2>&1 || ipset add NS_DEV_OUT "$device_ip" -exist 2>/dev/null
        ipset test NS_DEV_IN "$device_ip" >/dev/null 2>&1 || ipset add NS_DEV_IN "$device_ip" -exist 2>/dev/null
        ;;
    esac
  done
}

get_phase() {
  if [ -r "$NS_PHASE_FILE" ]; then
    phase_name=$(head -n 1 "$NS_PHASE_FILE" 2>/dev/null | tr -d ' \r\n')
    case "$phase_name" in
      observe|enforce|off) echo "$phase_name"; return ;;
    esac
  fi
  echo "observe"
}

ensure_chains() {
  iptables -t mangle -N NS_OBS_PRE 2>/dev/null
  iptables -t mangle -F NS_OBS_PRE 2>/dev/null
  iptables -t mangle -N NS_ENF_SKIP 2>/dev/null
  iptables -t mangle -F NS_ENF_SKIP 2>/dev/null
  iptables -N NS_OBS_OUT 2>/dev/null
  iptables -F NS_OBS_OUT 2>/dev/null
  iptables -N NS_OBS_IN 2>/dev/null
  iptables -F NS_OBS_IN 2>/dev/null
  iptables -N NS_OBS_REP 2>/dev/null
  iptables -F NS_OBS_REP 2>/dev/null
  iptables -N NS_ENF_OUT 2>/dev/null
  iptables -F NS_ENF_OUT 2>/dev/null
  iptables -N NS_ENF_IN 2>/dev/null
  iptables -F NS_ENF_IN 2>/dev/null
}

del_jumps_all() {
  while iptables -t mangle -D PREROUTING -i "$NS_LAN_IF" -p tcp -j NS_OBS_PRE 2>/dev/null; do :; done
  while iptables -t mangle -D PREROUTING -i "$NS_LAN_IF" -p tcp -j NS_ENF_SKIP 2>/dev/null; do :; done
  while iptables -D FORWARD -i "$NS_LAN_IF" -j NS_OBS_OUT 2>/dev/null; do :; done
  while iptables -D FORWARD -o "$NS_LAN_IF" -j NS_OBS_IN 2>/dev/null; do :; done
  while iptables -D OUTPUT -o "$NS_LAN_IF" -p tcp -j NS_OBS_REP 2>/dev/null; do :; done
  while iptables -D FORWARD -i "$NS_LAN_IF" -j NS_ENF_OUT 2>/dev/null; do :; done
  while iptables -D FORWARD -o "$NS_LAN_IF" -j NS_ENF_IN 2>/dev/null; do :; done
}

find_ua3f_pos() {
  iptables -t mangle -S PREROUTING 2>/dev/null | awk -v ua3f_chain="$NS_UA3F_CHAIN" '
    /^-A / {
      rule_index++
      for (field_index=1; field_index<=NF; field_index++) if ($(field_index)=="-j" && $(field_index+1)==ua3f_chain) { print rule_index; exit }
    }'
}

insert_pre_jump() {
  chain_name="$1"
  ua3f_pos=$(find_ua3f_pos)
  if [ -n "$ua3f_pos" ]; then
    iptables -t mangle -I PREROUTING "$ua3f_pos" -i "$NS_LAN_IF" -p tcp -j "$chain_name"
  else
    iptables -t mangle -A PREROUTING -i "$NS_LAN_IF" -p tcp -j "$chain_name"
  fi
}

fill_obs_pre() {
  iptables -t mangle -A NS_OBS_PRE -m set --match-set NS_WL src -m comment --comment ns_pre_wl -j RETURN
  iptables -t mangle -A NS_OBS_PRE -m set --match-set NS_EDGE dst -m comment --comment ns_pre_edge -j RETURN
  iptables -t mangle -A NS_OBS_PRE -m set --match-set NS_BIG3 dst -m comment --comment ns_pre_big3 -j RETURN
  iptables -t mangle -A NS_OBS_PRE -m set --match-set NS_CN dst -m comment --comment ns_pre_cn -j RETURN
  iptables -t mangle -A NS_OBS_PRE -m set --match-set NS_LOCAL dst -m comment --comment ns_pre_local -j RETURN
  iptables -t mangle -A NS_OBS_PRE -m set --match-set NS_DEV_OUT src -m comment --comment ns_pre_dev -j RETURN
  iptables -t mangle -A NS_OBS_PRE -m comment --comment ns_pre_other -j RETURN
}

fill_obs_out() {
  iptables -A NS_OBS_OUT -m set --match-set NS_WL src -m comment --comment ns_out_wl -j RETURN
  iptables -A NS_OBS_OUT -m set --match-set NS_EDGE dst -m comment --comment ns_out_edge -j RETURN
  iptables -A NS_OBS_OUT -m set --match-set NS_BIG3 dst -m comment --comment ns_out_big3 -j RETURN
  iptables -A NS_OBS_OUT -m set --match-set NS_CN dst -m comment --comment ns_out_cn -j RETURN
  iptables -A NS_OBS_OUT -m set --match-set NS_LOCAL dst -m comment --comment ns_out_local -j RETURN
  iptables -A NS_OBS_OUT -m set --match-set NS_DEV_OUT src -m comment --comment ns_out_dev -j RETURN
  iptables -A NS_OBS_OUT -m comment --comment ns_out_other -j RETURN
}

fill_obs_in() {
  iptables -A NS_OBS_IN -m set --match-set NS_WL dst -m comment --comment ns_in_wl -j RETURN
  iptables -A NS_OBS_IN -m set --match-set NS_EDGE src -m comment --comment ns_in_edge -j RETURN
  iptables -A NS_OBS_IN -m set --match-set NS_BIG3 src -m comment --comment ns_in_big3 -j RETURN
  iptables -A NS_OBS_IN -m set --match-set NS_CN src -m comment --comment ns_in_cn -j RETURN
  iptables -A NS_OBS_IN -m set --match-set NS_LOCAL src -m comment --comment ns_in_local -j RETURN
  iptables -A NS_OBS_IN -m set --match-set NS_DEV_IN dst -m comment --comment ns_in_dev -j RETURN
  iptables -A NS_OBS_IN -m comment --comment ns_in_other -j RETURN
}

fill_obs_rep() {
  iptables -A NS_OBS_REP -m set --match-set NS_WL dst -m comment --comment ns_rep_wl -j RETURN
  iptables -A NS_OBS_REP -m set --match-set NS_EDGE src -m comment --comment ns_rep_edge -j RETURN
  iptables -A NS_OBS_REP -m set --match-set NS_BIG3 src -m comment --comment ns_rep_big3 -j RETURN
  iptables -A NS_OBS_REP -m set --match-set NS_CN src -m comment --comment ns_rep_cn -j RETURN
  iptables -A NS_OBS_REP -m set --match-set NS_LOCAL src -m comment --comment ns_rep_local -j RETURN
  iptables -A NS_OBS_REP -m set --match-set NS_DEV_IN dst -m comment --comment ns_rep_dev -j RETURN
  iptables -A NS_OBS_REP -m comment --comment ns_rep_other -j RETURN
}

fill_enf_skip() {
  iptables -t mangle -A NS_ENF_SKIP -m set --match-set NS_WL src -m comment --comment ns_enf_skip_wl -j RETURN
  iptables -t mangle -A NS_ENF_SKIP -m set --match-set NS_EDGE dst -m comment --comment ns_enf_skip_edge -j RETURN
  iptables -t mangle -A NS_ENF_SKIP -m set --match-set NS_BIG3 dst -m comment --comment ns_enf_skip_big3 -j RETURN
  iptables -t mangle -A NS_ENF_SKIP -m set --match-set NS_CN dst -m comment --comment ns_enf_skip_cn -j RETURN
  iptables -t mangle -A NS_ENF_SKIP -m set --match-set NS_LOCAL dst -m comment --comment ns_enf_skip_local -j RETURN
  iptables -t mangle -A NS_ENF_SKIP -m comment --comment ns_enf_skip_other -j ACCEPT
}

fill_enf_out() {
  limit_mode_args=""
  case "$NS_LIMIT_MODE" in
    perdevice) limit_mode_args="--hashlimit-mode srcip" ;;
    global) limit_mode_args="" ;;
    *) limit_mode_args="--hashlimit-mode srcip" ;;
  esac
  iptables -A NS_ENF_OUT -m set --match-set NS_WL src -m comment --comment ns_enf_out_wl -j RETURN
  iptables -A NS_ENF_OUT -m set --match-set NS_EDGE dst -m comment --comment ns_enf_out_edge -j RETURN
  iptables -A NS_ENF_OUT -m set --match-set NS_BIG3 dst -m comment --comment ns_enf_out_big3 -j RETURN
  iptables -A NS_ENF_OUT -m set --match-set NS_CN dst -m comment --comment ns_enf_out_cn -j RETURN
  iptables -A NS_ENF_OUT -m set --match-set NS_LOCAL dst -m comment --comment ns_enf_out_local -j RETURN
  iptables -A NS_ENF_OUT -m hashlimit --hashlimit-name NS_OUT --hashlimit-above "$NS_LIMIT_RATE" --hashlimit-burst "$NS_LIMIT_BURST" $limit_mode_args --hashlimit-htable-size "$NS_LIMIT_HTABLE_SIZE" --hashlimit-htable-max "$NS_LIMIT_HTABLE_MAX" --hashlimit-htable-expire "$NS_LIMIT_HTABLE_EXPIRE" --hashlimit-htable-gcinterval 10000 -m comment --comment ns_enf_out -j DROP
  iptables -A NS_ENF_OUT -j RETURN
}

fill_enf_in() {
  limit_mode_args=""
  case "$NS_LIMIT_MODE" in
    perdevice) limit_mode_args="--hashlimit-mode dstip" ;;
    global) limit_mode_args="" ;;
    *) limit_mode_args="--hashlimit-mode dstip" ;;
  esac
  iptables -A NS_ENF_IN -m set --match-set NS_WL dst -m comment --comment ns_enf_in_wl -j RETURN
  iptables -A NS_ENF_IN -m set --match-set NS_EDGE src -m comment --comment ns_enf_in_edge -j RETURN
  iptables -A NS_ENF_IN -m set --match-set NS_BIG3 src -m comment --comment ns_enf_in_big3 -j RETURN
  iptables -A NS_ENF_IN -m set --match-set NS_CN src -m comment --comment ns_enf_in_cn -j RETURN
  iptables -A NS_ENF_IN -m set --match-set NS_LOCAL src -m comment --comment ns_enf_in_local -j RETURN
  iptables -A NS_ENF_IN -m hashlimit --hashlimit-name NS_IN --hashlimit-above "$NS_LIMIT_RATE" --hashlimit-burst "$NS_LIMIT_BURST" $limit_mode_args --hashlimit-htable-size "$NS_LIMIT_HTABLE_SIZE" --hashlimit-htable-max "$NS_LIMIT_HTABLE_MAX" --hashlimit-htable-expire "$NS_LIMIT_HTABLE_EXPIRE" --hashlimit-htable-gcinterval 10000 -m comment --comment ns_enf_in -j DROP
  iptables -A NS_ENF_IN -j RETURN
}

apply_rules_for_phase() {
  current_phase=$(get_phase)
  del_jumps_all
  ensure_chains
  case "$current_phase" in
    enforce)
      fill_enf_skip
      fill_enf_out
      fill_enf_in
      insert_pre_jump NS_ENF_SKIP
      iptables -I FORWARD 1 -i "$NS_LAN_IF" -j NS_ENF_OUT
      iptables -I FORWARD 1 -o "$NS_LAN_IF" -j NS_ENF_IN
      ;;
    observe)
      fill_obs_pre
      fill_obs_out
      fill_obs_in
      fill_obs_rep
      insert_pre_jump NS_OBS_PRE
      iptables -I FORWARD 1 -i "$NS_LAN_IF" -j NS_OBS_OUT
      iptables -I FORWARD 1 -o "$NS_LAN_IF" -j NS_OBS_IN
      iptables -I OUTPUT 1 -o "$NS_LAN_IF" -p tcp -j NS_OBS_REP
      ;;
    off)
      ;;
    *)
      log_event "unknown phase=$current_phase, rules not applied"
      ;;
  esac
}

do_sync() {
  ensure_dirs
  ensure_sets
  sync_static_sets
  sync_edge
  sync_wl
  sync_dev
  if [ -s "$NS_CN_FILE" ]; then
    current_count=$(set_entries NS_CN)
    if [ "${current_count:-0}" -le 0 ]; then
      load_cn_file
    fi
  else
    log_event "sync: cn file missing $NS_CN_FILE"
  fi
  apply_rules_for_phase
  log_event "sync phase=$(get_phase) sets=$(ipset list -n 2>/dev/null | grep -c '^NS_') rules_mangle=$(iptables -t mangle -S PREROUTING 2>/dev/null | grep -c 'NS_')"
}

cmd_sync() {
  acquire_lock 15 || { log_event "sync: lock timeout"; return 1; }
  do_sync
  sync_rc=$?
  release_lock
  return $sync_rc
}

cmd_set_phase() {
  target_phase="$1"
  ensure_dirs
  acquire_lock 15 || { log_event "phase $target_phase: lock timeout"; return 1; }
  printf '%s\n' "$target_phase" > "$NS_PHASE_FILE"
  log_event "phase set $target_phase"
  do_sync
  phase_rc=$?
  release_lock
  return $phase_rc
}

cmd_down() {
  acquire_lock 15 || return 1
  del_jumps_all
  for chain_name in NS_OBS_PRE NS_ENF_SKIP; do
    iptables -t mangle -F "$chain_name" 2>/dev/null
  done
  for chain_name in NS_OBS_OUT NS_OBS_IN NS_OBS_REP NS_ENF_OUT NS_ENF_IN; do
    iptables -F "$chain_name" 2>/dev/null
  done
  log_event "down: rules removed"
  release_lock
  return 0
}

cmd_update_cn() {
  ensure_dirs
  acquire_lock 15 || { log_event "update-cn: lock timeout"; return 1; }
  download_file="/tmp/netscope.cn.new.$$"
  download_ok=0
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 10 --max-time 60 --retry 2 "$NS_CN_URL" -o "$download_file" && download_ok=1
  elif command -v wget >/dev/null 2>&1; then
    wget -q -T 20 -O "$download_file" "$NS_CN_URL" && download_ok=1
  fi
  if [ "$download_ok" != "1" ]; then
    log_event "update-cn: download failed"
    rm -f "$download_file"
    release_lock
    return 1
  fi
  entry_count=$(validate_cn_file "$download_file")
  if [ "${entry_count:-0}" -lt 1000 ]; then
    log_event "update-cn: invalid download entries=$entry_count"
    rm -f "$download_file"
    release_lock
    return 1
  fi
  cp "$download_file" "$NS_CN_FILE.tmp" 2>/dev/null && mv "$NS_CN_FILE.tmp" "$NS_CN_FILE" 2>/dev/null
  rm -f "$download_file"
  if load_cn_file; then
    date +%s > "$NS_STATE_DIR/cn.updated"
    log_event "update-cn: ok entries=$entry_count"
    update_rc=0
  else
    log_event "update-cn: apply failed"
    update_rc=1
  fi
  release_lock
  return $update_rc
}

build_header() {
  header="ts,phase,uptime_ms,load1,memfree_kb,memavail_kb,conntrack,conntrack_max,cpu_busy_pct,softirq_pct,tick_ms,lan_rx_bytes,lan_tx_bytes,wan_rx_bytes,wan_tx_bytes,mem_cn,mem_local,mem_big3,mem_edge,mem_wl,mem_dev_out,mem_dev_in,mem_ns_total,cnt_cn,cnt_edge,cnt_big3,cnt_wl,cnt_dev_out,cnt_dev_in,cnt_local"
  for channel in pre out in rep; do
    for bucket in wl edge big3 cn local dev other; do
      header="$header,${channel}_${bucket}_p,${channel}_${bucket}_b"
    done
  done
  printf '%s\n' "$header"
}

iface_bytes() {
  pair=$(awk -v iface="$1:" '$1==iface {print $2, $10}' /proc/net/dev 2>/dev/null)
  if [ -n "$pair" ]; then
    echo "$pair"
  else
    echo "0 0"
  fi
}

collect_dev_rows() {
  timestamp="$1"
  for direction in out in; do
    if [ "$direction" = "out" ]; then
      set_name=NS_DEV_OUT
    else
      set_name=NS_DEV_IN
    fi
    ipset list "$set_name" 2>/dev/null | awk -v timestamp="$timestamp" -v direction="$direction" '
      BEGIN {
        while ((getline lease_line < "/tmp/dhcp.leases") > 0) {
          field_count = split(lease_line, lease_fields, " ");
          if (field_count >= 4) lease_host[lease_fields[3]] = lease_fields[4];
        }
      }
      /^Members:/ { in_members = 1; next }
      in_members && NF >= 3 && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
        hostname = ($1 in lease_host) ? lease_host[$1] : "-";
        if ($2 == "packets" && $4 == "bytes") { packets = $3; bytes = $5 }
        else { packets = $(NF-1); bytes = $NF }
        print timestamp "," direction "," $1 "," hostname "," packets "," bytes;
      }' >> "$NS_DEV_CSV"
  done
}

cmd_tick() {
  ensure_dirs
  acquire_lock 0 || return 0
  tick_start_ms=$(awk '{printf "%.0f", $1*1000}' /proc/uptime 2>/dev/null)
  timestamp=$(date +%s)
  current_phase=$(get_phase)

  if ! ipset_exists NS_WL; then
    ensure_sets
  fi
  sync_edge
  sync_wl
  sync_dev

  # ---------- CPU / memory / interfaces ----------
  read -r cpu_label user_ticks nice_ticks system_ticks idle_ticks iowait_ticks irq_ticks softirq_ticks steal_ticks rest_fields < /proc/stat 2>/dev/null
  total_ticks=$((user_ticks + nice_ticks + system_ticks + idle_ticks + iowait_ticks + irq_ticks + softirq_ticks + steal_ticks))
  idle_all=$((idle_ticks + iowait_ticks))
  previous_cpu=$(cat "$NS_STATE_DIR/cpu.prev" 2>/dev/null)
  if [ -n "$previous_cpu" ]; then
    set -- $previous_cpu
    prev_total=$1; prev_idle=$2; prev_softirq=$3
    cpu_stats=$(awk -v total_now="$total_ticks" -v total_prev="$prev_total" -v idle_now="$idle_all" -v idle_prev="$prev_idle" -v soft_now="$softirq_ticks" -v soft_prev="$prev_softirq" 'BEGIN {
      delta = total_now - total_prev;
      if (delta <= 0) { printf "0.00 0.00"; exit }
      busy = 100.0 * (delta - (idle_now - idle_prev)) / delta;
      if (busy < 0) busy = 0; if (busy > 100) busy = 100;
      soft = 100.0 * (soft_now - soft_prev) / delta;
      if (soft < 0) soft = 0;
      printf "%.2f %.2f", busy, soft;
    }')
  else
    cpu_stats="0.00 0.00"
  fi
  printf '%s %s %s\n' "$total_ticks" "$idle_all" "$softirq_ticks" > "$NS_STATE_DIR/cpu.prev"
  cpu_busy="${cpu_stats%% *}"
  soft_pct="${cpu_stats#* }"

  load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null); [ -n "$load1" ] || load1=0
  memfree=$(awk '/^MemFree:/{print $2}' /proc/meminfo 2>/dev/null); [ -n "$memfree" ] || memfree=0
  memavail=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null); [ -n "$memavail" ] || memavail=0
  conntrack_count=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null); [ -n "$conntrack_count" ] || conntrack_count=0
  conntrack_max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null); [ -n "$conntrack_max" ] || conntrack_max=0
  set -- $(iface_bytes "$NS_LAN_IF"); lan_rx="${1:-0}"; lan_tx="${2:-0}"
  set -- $(iface_bytes "$NS_WAN_IF"); wan_rx="${1:-0}"; wan_tx="${2:-0}"

  # ---------- ipset stats ----------
  mem_cn=$(set_mem NS_CN); mem_local=$(set_mem NS_LOCAL); mem_big3=$(set_mem NS_BIG3)
  mem_edge=$(set_mem NS_EDGE); mem_wl=$(set_mem NS_WL); mem_dev_out=$(set_mem NS_DEV_OUT); mem_dev_in=$(set_mem NS_DEV_IN)
  mem_total=$((mem_cn + mem_local + mem_big3 + mem_edge + mem_wl + mem_dev_out + mem_dev_in))
  cnt_cn=$(set_entries NS_CN); cnt_edge=$(set_entries NS_EDGE); cnt_big3=$(set_entries NS_BIG3)
  cnt_wl=$(set_entries NS_WL); cnt_dev_out=$(set_entries NS_DEV_OUT); cnt_dev_in=$(set_entries NS_DEV_IN); cnt_local=$(set_entries NS_LOCAL)

  # ---------- observe counters ----------
  counts_file="/tmp/netscope.cnts.$$"
  iptables-save -c 2>/dev/null | awk '
    /^\[/ {
      if (match($0, /^\[[0-9]+:[0-9]+\]/)) {
        counter = substr($0, 2, RLENGTH - 2);
        split(counter, counter_parts, ":");
        packet_count = counter_parts[1]; byte_count = counter_parts[2];
        for (field_index=1; field_index<=NF; field_index++) {
          if ($(field_index) == "--comment" && field_index < NF) {
            comment = $(field_index + 1);
            if (comment ~ /^ns_(pre|out|in|rep)_/) print comment, packet_count, byte_count;
            break;
          }
        }
      }
    }' > "$counts_file"
  counter_row=$(awk '
    {
      packet_map[$1] = $2; byte_map[$1] = $3;
    }
    END {
      channel_count = split("pre out in rep", channel_names, " ");
      bucket_count = split("wl edge big3 cn local dev other", bucket_names, " ");
      row_out = "";
      for (channel_index=1; channel_index<=channel_count; channel_index++) {
        for (bucket_index=1; bucket_index<=bucket_count; bucket_index++) {
          key = "ns_" channel_names[channel_index] "_" bucket_names[bucket_index];
          row_out = row_out "," ((key in packet_map) ? packet_map[key] : 0) "," ((key in byte_map) ? byte_map[key] : 0);
        }
      }
      print row_out;
    }' "$counts_file")
  rm -f "$counts_file"

  # ---------- timestamps / tick duration ----------
  uptime_ms=$(awk '{printf "%.0f", $1*1000}' /proc/uptime 2>/dev/null)
  tick_end_ms=$(awk '{printf "%.0f", $1*1000}' /proc/uptime 2>/dev/null)
  tick_ms=$((tick_end_ms - tick_start_ms))
  [ "$tick_ms" -ge 0 ] 2>/dev/null || tick_ms=0

  # ---------- rotate / write CSV ----------
  if [ -f "$NS_CSV" ] && [ "$(wc -c < "$NS_CSV" 2>/dev/null || echo 0)" -gt "$NS_CSV_MAX_BYTES" ]; then
    mv -f "$NS_CSV" "$NS_CSV.1" 2>/dev/null
  fi
  if [ ! -s "$NS_CSV" ]; then
    build_header > "$NS_CSV"
  fi
  csv_row="$timestamp,$current_phase,$uptime_ms,$load1,$memfree,$memavail,$conntrack_count,$conntrack_max,$cpu_busy,$soft_pct,$tick_ms,$lan_rx,$lan_tx,$wan_rx,$wan_tx,$mem_cn,$mem_local,$mem_big3,$mem_edge,$mem_wl,$mem_dev_out,$mem_dev_in,$mem_total,$cnt_cn,$cnt_edge,$cnt_big3,$cnt_wl,$cnt_dev_out,$cnt_dev_in,$cnt_local$counter_row"
  printf '%s\n' "$csv_row" >> "$NS_CSV"

  # ---------- per-device counters ----------
  if [ -f "$NS_DEV_CSV" ] && [ "$(wc -c < "$NS_DEV_CSV" 2>/dev/null || echo 0)" -gt "$NS_CSV_MAX_BYTES" ]; then
    mv -f "$NS_DEV_CSV" "$NS_DEV_CSV.1" 2>/dev/null
  fi
  if [ ! -s "$NS_DEV_CSV" ]; then
    printf 'ts,dir,ip,hostname,packets,bytes\n' > "$NS_DEV_CSV"
  fi
  collect_dev_rows "$timestamp"

  release_lock
  return 0
}

cmd_status() {
  echo "phase=$(get_phase)"
  echo "--- ipsets ---"
  for set_name in NS_CN NS_LOCAL NS_BIG3 NS_EDGE NS_WL NS_DEV_OUT NS_DEV_IN; do
    if ipset_exists "$set_name"; then
      echo "$set_name entries=$(set_entries "$set_name") mem=$(set_mem "$set_name")"
    else
      echo "$set_name missing"
    fi
  done
  echo "--- mangle PREROUTING ---"
  iptables -t mangle -S PREROUTING 2>/dev/null
  echo "--- filter FORWARD (NS) ---"
  iptables -S FORWARD 2>/dev/null | grep 'NS_' || true
  echo "--- filter OUTPUT (NS) ---"
  iptables -S OUTPUT 2>/dev/null | grep 'NS_' || true
}

case "${1:-}" in
  sync) cmd_sync ;;
  tick) cmd_tick ;;
  observe) cmd_set_phase observe ;;
  enforce) cmd_set_phase enforce ;;
  off) cmd_set_phase off ;;
  down) cmd_down ;;
  update-cn) cmd_update_cn ;;
  status) cmd_status ;;
  *)
    echo "usage: $0 {sync|tick|observe|enforce|off|down|update-cn|status}" >&2
    exit 2
    ;;
esac
