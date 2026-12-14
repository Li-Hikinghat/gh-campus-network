#!/bin/sh
# 独立 uhttpd 站点只提供此响应。忽略 Host、路径、查询和请求体。
case "${REQUEST_METHOD:-}" in
    GET|HEAD) ;;
    *) printf 'Status: 405 Method Not Allowed\r\nAllow: GET, HEAD\r\n\r\n'; exit 0 ;;
esac
case "${SERVER_ADDR:-}" in
    ''|*[!0-9.]*) exit 1 ;;
esac
if [ -e /tmp/gh-monitor-stopped ] || [ ! -s /www/monitor/index.html ] ||
   [ ! -x /www/cgi-bin/monitor ] || [ ! -s /tmp/monitor.json ] ||
   ! awk -F '[,:]' 'NR==FNR { now=int($1); next }
       /^\{"t":[0-9]+,"up":[0-9]+,/ { age=now-$4; ok=(age>=-1 && age<=10) }
       END { exit !ok }' /proc/uptime /tmp/monitor.json 2>/dev/null; then
    printf 'Status: 503 Service Unavailable\r\nCache-Control: no-store\r\n\r\n'
    exit 0
fi
printf 'Status: 302 Found\r\nLocation: http://%s/monitor/\r\n' "$SERVER_ADDR"
printf 'Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\n\r\n'
