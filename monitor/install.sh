#!/bin/sh
# 安装状态监控面板（纯 shell + uhttpd CGI，不依赖任何第三方软件包）
# 用法：已装主程序时只需上传 monitor/，独立安装还需同级 scripts/ 下的两个探测库。

set -e
SRC=$(cd "$(dirname "$0")" && pwd)

echo "== 检查网络状态依赖 =="
mkdir -p /usr/libexec
for lib in wan-probe.sh net-state.sh; do
    if [ -s "$SRC/../scripts/$lib" ]; then
        cp "$SRC/../scripts/$lib" "/usr/libexec/$lib"
        chmod 755 "/usr/libexec/$lib"
    elif [ ! -s "/usr/libexec/$lib" ] || [ ! -r "/usr/libexec/$lib" ]; then
        echo "缺少 $lib，请一并上传 scripts/wan-probe.sh 和 scripts/net-state.sh" >&2
        exit 1
    fi
done

echo "== 安装文件 =="
mkdir -p /www/monitor
cp "$SRC/monitor-daemon" /usr/sbin/monitor-daemon
cp "$SRC/monitor-health.sh" /usr/libexec/monitor-health.sh
cp "$SRC/monitor.init"   /etc/init.d/monitor
cp "$SRC/cgi-monitor"    /www/cgi-bin/monitor
cp "$SRC/index.html"     /www/monitor/index.html
cp "$SRC/detail.html"    /www/monitor/detail.html
chmod 755 /usr/sbin/monitor-daemon /usr/libexec/monitor-health.sh \
          /etc/init.d/monitor /www/cgi-bin/monitor
chmod 644 /www/monitor/index.html /www/monitor/detail.html

echo "== 启动并开机自启 =="
/etc/init.d/monitor enable
/etc/init.d/monitor restart
sleep 3

# 先装主程序再装面板时，通知正在运行的闸门补上独立跳转站点。
# 单装面板不创建防火墙规则，也不启用用户停用的服务。
if [ -x /usr/libexec/gh-monitor-jump/jump ] && [ -x /etc/init.d/disguise-gate ] &&
   ubus call service list '{"name":"disguise-gate"}' 2>/dev/null | grep -q '"running": *true'; then
    /etc/init.d/disguise-gate reload || echo '  跳转入口加载失败，未认证时保持丢弃'
fi

echo "== 自检 =="
echo "  采集进程: $(pgrep -f monitor-daemon | head -1)"
echo "  JSON 大小: $(wc -c < /tmp/monitor.json 2>/dev/null) 字节"
echo "  断网判定: $(sh /usr/libexec/monitor-health.sh 2>/dev/null | cut -c1-60)…"
IP=$(uci -q get network.lan.ipaddr)
echo "  CGI 状态: $(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://${IP:-127.0.0.1}/cgi-bin/monitor")"
echo "  页面状态: $(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://${IP:-127.0.0.1}/monitor/")"
echo
echo "打开：http://${IP:-<路由器IP>}/monitor/"
