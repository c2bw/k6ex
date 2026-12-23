# Runs one child for K6Ex.Execution. Arguments: marker, grace seconds, command.
#
# Each line on stdin is a signal to send. End of input means the Erlang side is
# gone, so the child is stopped. The last output line is the marker and the wait
# status, printed only after the child has been reaped. The Erlang side then
# closes the port.
marker=$1
grace=$2
shift 2
exec 3<&0 </dev/null

# A terminal interrupt reaches this shell too. It must outlive the child.
trap : INT TERM HUP

# With setsid the child leads its own group, so its own children stop with it.
if command -v setsid >/dev/null 2>&1; then
  setsid "$@" 2>&1 3<&- &
  child=$!
  target=-$child
else
  "$@" 2>&1 3<&- &
  child=$!
  target=$child
fi

# From here on, hide notices from the shell itself, such as "Terminated".
exec 2>/dev/null

(
  # The group does not exist until setsid has run, so fall back to the child.
  send() { kill -"$1" -- "$target" || kill -"$1" "$child"; }
  while IFS= read -r signal <&3; do
    send "$signal"
  done
  send TERM
  while [ "$grace" -gt 0 ] && kill -0 "$child"; do
    sleep 1
    grace=$((grace - 1))
  done
  send KILL
) >/dev/null 2>&1 &
watcher=$!

while :; do
  wait "$child"
  status=$?
  kill -0 "$child" 2>/dev/null || break
done
kill -KILL "$watcher" 2>/dev/null
printf '\n%s %s\n' "$marker" "$status"

# A signal can still be on its way. Without a reader it would break the port, and
# with it the Erlang process that sent it.
while IFS= read -r _ <&3; do :; done
