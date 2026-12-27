#!/bin/sh
# monitor_hp_printer.sh
# 监控 HP Laser MFP 136a（USB ID 03f0:f22a）的连接状态：
#   - 打印机断开：不停容器（网页服务保持可用），仅记录日志
#   - 打印机重新接入 / USB 设备号变化 / 开机首次检测到打印机 / 容器未运行：
#       启动或重启 cups_hp、scanservjs_m1136，刷新容器内 /dev/bus/usb 节点
#       （AirSane 已退役：扫描改由 cups_hp 容器内 ipp-usb 的 eSCL 提供）
#   - 运行中但容器内看不到当前 USB 节点：重启对应容器兜底
# 默认 ID/容器/间隔可用环境变量覆盖，便于测试：
#   PRINTER_USB_ID=dead:beef CONTAINERS="cups_hp scanservjs_m1136" INTERVAL=2 sh monitor_hp_printer.sh

PRINTER_USB_ID="${PRINTER_USB_ID:-03f0:f22a}"
CONTAINERS="${CONTAINERS:-cups_hp scanservjs_m1136}"
INTERVAL="${INTERVAL:-10}"
DOCKER_BIN="${DOCKER_BIN:-docker}"

log() { echo "$(date '+%F %T') $*"; }

is_running() {
    timeout 15 "$DOCKER_BIN" ps --format '{{.Names}}' 2>/dev/null | grep -qx "$1"
}

# 返回当前打印机 usb 设备 sysfs 路径，如 /sys/bus/usb/devices/2-1；未连接返回空
find_printer_syspath() {
    for d in /sys/bus/usb/devices/*; do
        [ -f "$d/idVendor" ] || continue
        if [ "$(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null)" = "$PRINTER_USB_ID" ]; then
            echo "$d"
            return 0
        fi
    done
    return 1
}

# 签名 = sysfs 名:busnum:devnum（USB 重新枚举会改变 devnum）
dev_sig() {
    printf '%s:%s:%s' "$(basename "$1")" "$(cat "$1/busnum" 2>/dev/null)" "$(cat "$1/devnum" 2>/dev/null)"
}

node_path() {
    bus=$(cat "$1/busnum" 2>/dev/null)
    dev=$(cat "$1/devnum" 2>/dev/null)
    [ -n "$bus" ] && [ -n "$dev" ] || return 1
    printf '/dev/bus/usb/%03d/%03d' "$bus" "$dev"
}

container_sees_device() {
    node=$(node_path "$2") || return 1
    timeout 15 "$DOCKER_BIN" exec "$1" test -e "$node" >/dev/null 2>&1
}

start_or_restart() {
    if is_running "$1"; then
        timeout 120 "$DOCKER_BIN" restart -t 20 "$1" >/dev/null 2>&1
    else
        timeout 120 "$DOCKER_BIN" start "$1" >/dev/null 2>&1
    fi
}

# 等待 docker 就绪（开机早期 systemd 可能已起了 docker 但 daemon 尚未响应）
while ! timeout 10 "$DOCKER_BIN" info >/dev/null 2>&1; do
    sleep 3
done

last_sig=""      # 上一次检测到的设备签名；空表示上一次打印机不在
state="unknown"  # unknown / present / absent

while true; do
    if dev=$(find_printer_syspath); then
        sig="$(dev_sig "$dev")"
        node="$(node_path "$dev")"
        reasons=""
        if [ "$state" = "absent" ]; then
            reasons="reconnected"
        elif [ "$state" = "unknown" ]; then
            reasons="init"
        elif [ "$sig" != "$last_sig" ]; then
            reasons="usb-changed"
        fi
        for c in $CONTAINERS; do
            is_running "$c" || reasons="${reasons:+$reasons,}$c-stopped"
        done
        if [ "$sig" = "$last_sig" ] && [ "$state" = "present" ]; then
            # 即使签名不变也兜底：容器在跑但看不到当前设备节点 -> 重启
            for c in $CONTAINERS; do
                if is_running "$c" && ! container_sees_device "$c" "$dev"; then
                    reasons="${reasons:+$reasons,}$c-missing-usb-node"
                fi
            done
        fi
        if [ -n "$reasons" ]; then
            log "printer present ($sig; reason=$reasons) -> start/restart: $CONTAINERS"
            for c in $CONTAINERS; do
                start_or_restart "$c"
            done
            sleep 3
            for c in $CONTAINERS; do
                if is_running "$c"; then
                    if container_sees_device "$c" "$dev"; then
                        log "OK $c running and sees $node"
                    else
                        log "WARN $c running but cannot see $node"
                    fi
                else
                    log "WARN $c is not running after start attempt"
                fi
            done
        fi
        last_sig="$sig"
        state="present"
    else
        if [ "$state" = "present" ]; then
            log "printer disconnected ($PRINTER_USB_ID) -> keep containers running; will restart on reconnect"
        elif [ "$state" = "unknown" ]; then
            log "printer absent at startup ($PRINTER_USB_ID) -> containers left as-is; will restart on reconnect"
        fi
        last_sig=""
        state="absent"
    fi
    sleep "$INTERVAL"
done
