#!/bin/sh
# fsmonitor v2 hook stub: "nothing changed since the last token".
# Only correct when the bridge (hwatch) tells the guest what changed; here it gives the lower bound.
printf "tok1\0"
