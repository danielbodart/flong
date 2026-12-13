/ws/.bridge/gbridge /ws 7000 2>/tmp/gb.err &
/ws/.bridge/gwatch /ws/t 7001
sleep 0.2; kill %1; wait; cat /tmp/gb.err
