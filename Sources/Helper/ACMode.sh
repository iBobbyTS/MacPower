LC_ALL=C
export LC_ALL
channel="$1"
original="$2"
heartbeat="$3"
owned=0
mode() {
  /usr/bin/pmset -g custom | /usr/bin/awk '/^[^ ]+ Power:/ {ac=($1=="AC")} ac && $1=="powermode" {print $2}'
}
alive() {
  [ -d "$channel" ] && [ ! -L "$channel" ] || return 1
  current=$(/bin/date +%s) || return 1
  changed=$(/usr/bin/stat -f %m "$channel") || return 1
  case "$changed" in ''|*[!0-9]*) return 1;; esac
  [ "$changed" -le "$current" ] && [ $((current - changed)) -lt "$heartbeat" ]
}
release_mode() {
  [ "$owned" = 1 ] || return 0
  owned=0
  seen=$(mode)
  [ "$seen" = "$original" ] && return 0
  [ "$seen" = 1 ] || return 1
  /usr/bin/pmset -c powermode "$original" || return 1
  [ "$(mode)" = "$original" ] || return 1
}
finish() {
  result=$?
  trap - EXIT HUP INT TERM
  release_mode || exit 38
  [ "$(mode)" = "$original" ] || exit 39
  echo verified
  exit "$result"
}
alive || exit 30
[ "$(mode)" = "$original" ] || exit 31
trap finish EXIT
trap 'exit 32' INT TERM HUP
while alive; do
  expected=$original
  if [ "$owned" = 1 ]; then expected=1; fi
  seen=$(mode)
  if [ "$seen" != "$expected" ]; then owned=0; exit 34; fi
  # This actuator only owns the AC preference. On battery, restore it and
  # keep the channel alive until an applicable AC request arrives.
  if [ -d "$channel/low" ] && /usr/bin/pmset -g batt | /usr/bin/grep -q "AC Power"; then
    if [ "$owned" = 0 ]; then
      alive && [ -d "$channel/low" ] || break
      [ "$(mode)" = "$original" ] || exit 34
      owned=1
      /usr/bin/pmset -c powermode 1 || exit 35
      [ "$(mode)" = 1 ] || exit 36
    fi
  else
    release_mode || exit 37
  fi
  /bin/sleep 1 || exit 32
done
exit 0
