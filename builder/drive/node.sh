#!/bin/sh
# The publishing node. Each workspace Drive is one space; drive-bind writes the
# wanted spaces to /state/spaces, and this node publishes each one. The hosted
# replica (cloud-1, in synch-dp) then holds it in object storage and takes writes.
set -eu
st=/state
d=/var/lib/synch/node
s="synch --data-dir $d"
# The init output is kept next to the node, so its key survives a lost /state.
if [ ! -s /var/lib/synch/init.out ]; then
  $s init --domain "default.comma.$CP_BASE_DOMAIN" > /var/lib/synch/init.out.tmp
  mv /var/lib/synch/init.out.tmp /var/lib/synch/init.out
fi
awk '/^device key:/ {print $3}' /var/lib/synch/init.out > "$st/node.nk"
mkdir -p "$st/published"
until [ -f "$st/node.registered" ]; do sleep 2; done
(
  until [ -S "$d/control.sock" ]; do sleep 2; done
  while :; do
    for f in "$st"/spaces/*; do
      [ -f "$f" ] || continue
      sp=$(basename "$f")
      [ -f "$d/.space-$sp" ] && continue
      mkdir -p "/var/lib/synch/spaces/$sp"
      [ -e "/var/lib/synch/spaces/$sp/.keep" ] || echo "Comma Drive" > "/var/lib/synch/spaces/$sp/.keep"
      $s source add "$sp" "/var/lib/synch/spaces/$sp" && $s source scan "$sp" && touch "$d/.space-$sp"
      touch "$st/published/$sp"
    done
    sleep 10
  done
) &
exec $s --bind 127.0.0.1:7470 --offline --doh http://127.0.0.1:8090/dns-query \
  --dnssec-anchor /etc/synch-controlplane/anchor.key --rekor off --no-tuf daemon run
