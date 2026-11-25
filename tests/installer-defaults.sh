#!/usr/bin/env bash
# Run on a Debian ARM64 eHive as root with the original 1.0.4 and 1.1.3 .deb files.
set -euo pipefail
if [[ $# != 2 || $EUID != 0 ]]; then
  echo "Usage: sudo bash $0 iomanager_1.0.4_arm64.deb iomanager_1.1.3_arm64.deb" >&2
  exit 2
fi
old=$(realpath "$1")
new=$(realpath "$2")
[[ $(dpkg-deb -f "$old" Version) == 1.0.4 && $(dpkg-deb -f "$new" Version) == 1.1.3 ]]
if [[ ${IOMANAGER_TEST_NAMESPACE:-0} != 1 ]]; then
  exec unshare --mount --propagation private --net env IOMANAGER_TEST_NAMESPACE=1 bash "$0" "$old" "$new"
fi

installer=$(realpath "$(dirname "$0")/../install.sh")
export fixture
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
root="$fixture/root"
mkdir -p "$fixture/bin" "$root"/{bin,etc/default,var/lib/dpkg/updates,opt/iomanager/data}
# The old postinst runs /bin/sh and install. Service commands and networking
# are unavailable in its disposable root. The new postinst supports acceptance mode.
cp -L /bin/sh "$root/bin/sh"
cp -L --parents /usr/bin/install "$root"
for binary in /bin/sh /usr/bin/install; do
  while read -r lib; do cp -L --parents "$lib" "$root"; done < <(ldd "$binary" | awk '$2=="=>" {print $3} $1~/^\// {print $1}')
done
for dependency in systemd curl gpiod libc6 libstdc++6; do
  dpkg-query -s "$dependency"
  echo
done > "$root/var/lib/dpkg/status"
[[ $(readlink /proc/self/ns/mnt) != "$(readlink /proc/1/ns/mnt)" ]] || { echo 'Private mount namespace required' >&2; exit 1; }
mount --bind "$root/etc/default" /etc/default

cat > "$fixture/bin/dpkg" <<'SH'
#!/bin/sh
set -eu
if [ -f "$fixture/fail-once" ]; then
  case " $* " in *' --install '*) rm "$fixture/fail-once"; exit 1;; esac
fi
exec /usr/bin/dpkg --root="$fixture/root" --log="$fixture/dpkg.log" \
  --path-exclude='/opt/*' --path-exclude='/usr/lib/iomanager/*' \
  --force-confdef,confold "$@"
SH
cat > "$fixture/bin/dpkg-query" <<'SH'
#!/bin/sh
exec /usr/bin/dpkg-query --admindir="$fixture/root/var/lib/dpkg" "$@"
SH
cat > "$fixture/bin/gh" <<'SH'
#!/bin/sh
case "$1" in auth) exit 0;; api) cat "$fixture/release.json";; *) exit 2;; esac
SH
cat > "$fixture/bin/curl" <<'SH'
#!/bin/sh
case "$*" in *http://127.0.0.1:3000/healthz*) echo '{"ok":true}';; *) exec /usr/bin/curl "$@";; esac
SH
cat > "$fixture/bin/apt-get" <<'SH'
#!/bin/sh
set -eu
case "$*" in
  'update -y') ;;
  '-o Dpkg::Options::=--force-confold --no-remove -f install -y') touch "$fixture/repaired";;
  *) exit 2;;
esac
SH
printf '#!/bin/sh\necho LISTEN :3000 ready\n' > "$fixture/bin/ss"
printf '#!/bin/sh\nexit 0\n' > "$fixture/bin/systemctl"
chmod +x "$fixture/bin/"*
export PATH="$fixture/bin:$PATH" EHIVE_RELEASE_ACCEPTANCE=1
jq -n --arg url "file://$new" '{tag_name:"v1.1.3",assets:[{name:"iomanager_1.1.3_arm64.deb",browser_download_url:$url}]}' > "$fixture/release.json"
dpkg-deb --fsys-tarfile "$new" | tar -xOf - ./etc/default/iomanager > "$fixture/expected"
config="$root/etc/default/iomanager"
trend="$root/opt/iomanager/data/trend.json"
printf '{"fixture":true}\n' > "$trend"
dpkg -i "$old" </dev/null > "$fixture/old.log" 2>&1 || { cat "$fixture/old.log"; exit 1; }

check_install() {
  if ! bash "$installer" --tag v1.1.3 </dev/null > "$fixture/install.log" 2>&1; then
    cat "$fixture/install.log" >&2; exit 1
  fi
  cmp "$fixture/expected" "$config"
  grep -Fxq '{"fixture":true}' "$trend"
  [[ $(dpkg-query -W -f='${Status} ${Version}' iomanager) == 'install ok installed 1.1.3' ]]
  echo "PASS $1"
}
echo PORT=3111 > "$config"
check_install '1.0.4 to 1.1.3 with a local configuration'
echo PORT=3222 > "$config"
check_install 'same version, modified configuration'
rm "$config"
check_install 'same version, missing configuration'
echo PORT=3333 > "$config"
touch "$fixture/fail-once"
check_install 'targeted retry after dependency repair'
test -e "$fixture/repaired"
