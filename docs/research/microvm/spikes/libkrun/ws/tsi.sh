exec 3<>/dev/tcp/127.0.0.1/18765 || exit 9
printf "GET /x HTTP/1.0\r\n\r\n" >&3
cat <&3 | tail -1
cat /proc/net/dev | tail -n +3
