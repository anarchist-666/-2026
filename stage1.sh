#!/usr/bin/env bash
# ALT Server / etcnet, VirtualBox. Запускать через bash.
set -Eeuo pipefail
export LC_ALL=C
die() { echo "Ошибка: $*" >&2; exit 1; }
usage() {
  echo "bash stage1.sh {plan|apply|check} {ISP|HQ-RTR|BR-RTR|HQ-SRV|BR-SRV|HQ-CLI} [адаптер1 [адаптер2 [адаптер3]]]"
  exit 2
}
(( $# >= 2 )) || usage
mode=$1; role=${2^^}; shift 2
case "$mode" in plan|apply|check) ;; *) usage ;; esac
case "$role" in
  ISP) count=3 ;;
  HQ-RTR|BR-RTR) count=2 ;;
  HQ-SRV|BR-SRV|HQ-CLI) count=1 ;;
  *) usage ;;
esac
(( $# <= count )) || usage
a=${1-enp0s3}; b=${2-enp0s8}; c=${3-enp0s9}
physical=("$a" "$b" "$c")
physical=("${physical[@]:0:count}")
declare -A seen=()
for dev in "${physical[@]}"; do
  [[ $dev =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,14}$ && $dev != lo ]] || die "Некорректное имя $dev"
  [[ -z ${seen[$dev]+x} ]] || die "Адаптер $dev указан дважды"
  seen[$dev]=1
done
fqdn=${role,,}.au-team.irpo
names=(); addresses=(); gateways=(); parents=(); vids=(); peers=()
forward=no
iface() {
  (( ${#1} <= 15 )) || die "Слишком длинное имя интерфейса $1"
  names+=("$1"); addresses+=("$2"); gateways+=("${3:-}"); parents+=("${4:-}"); vids+=("${5:-}")
}
case "$role" in
  ISP)
    iface "$a" dhcp; iface "$b" 172.16.1.1/28; iface "$c" 172.16.2.1/28
    forward=yes; peers=(172.16.1.2 172.16.2.2) ;;
  HQ-RTR)
    iface "$a" 172.16.1.2/28 172.16.1.1; iface "$b" none
    iface "$b.100" 192.168.100.1/27 '' "$b" 100
    iface "$b.200" 192.168.200.1/28 '' "$b" 200
    iface "$b.999" 192.168.99.1/29 '' "$b" 999
    forward=yes; peers=(172.16.1.1 192.168.100.2) ;;
  BR-RTR)
    iface "$a" 172.16.2.2/28 172.16.2.1; iface "$b" 192.168.0.1/28
    forward=yes; peers=(172.16.2.1 192.168.0.2) ;;
  HQ-SRV)
    iface "$a" none; iface "$a.100" 192.168.100.2/27 192.168.100.1 "$a" 100
    peers=(192.168.100.1) ;;
  BR-SRV)
    iface "$a" 192.168.0.2/28 192.168.0.1; peers=(192.168.0.1) ;;
  HQ-CLI)
    iface "$a" none; iface "$a.200" dhcp '' "$a" 200 ;;
esac
echo "$fqdn"
printf '%-16s %-19s %-16s %s\n' IFACE IPv4 GATEWAY VLAN
for i in "${!names[@]}"; do
  printf '%-16s %-19s %-16s %s\n' "${names[i]}" "${addresses[i]}" "${gateways[i]:--}" "${vids[i]:--}"
done
[[ $forward != yes ]] || echo 'net.ipv4.ip_forward = 1'
[[ $mode != plan ]] || exit 0
for dev in "${physical[@]}"; do
  [[ -e /sys/class/net/$dev/device ]] || die "Адаптер $dev отсутствует. Сверьте ip -br link и MAC в VirtualBox."
done
if [[ $mode == check ]]; then
  status=0
  bad() { echo "ОШИБКА: $*" >&2; status=1; }
  hostnamectl
  ip -br a
  ip r
  [[ $(hostnamectl --static) == "$fqdn" ]] || bad "Ожидается имя $fqdn"
  for i in "${!names[@]}"; do
    dev=${names[i]}; addr=${addresses[i]}; gw=${gateways[i]}
    if ! ip link show dev "$dev" >/dev/null 2>&1; then bad "$dev отсутствует"; continue; fi
    if [[ -n ${vids[i]} ]]; then
      detail=$(ip -d link show dev "$dev")
      echo "$detail"
      [[ $detail == *"$dev@${parents[i]}:"* && $detail == *" id ${vids[i]} "* ]] || bad "Проверьте VLAN $dev"
    fi
    actual=$(ip -o -4 addr show dev "$dev" scope global | awk '{print $4}')
    case "$addr" in
      none) [[ -z $actual ]] || bad "$dev должен быть без IPv4" ;;
      dhcp) [[ -n $actual || $role == HQ-CLI ]] || bad "$dev не получил IPv4" ;;
      *) grep -Fxq "$addr" <<< "$actual" || bad "$dev ожидает $addr" ;;
    esac
    if [[ -n $gw ]]; then
      routes=$(ip -4 route show default dev "$dev")
      grep -Fq "default via $gw " <<< "$routes " || bad "Нет шлюза $gw через $dev"
    fi
  done
  if [[ $forward == yes ]]; then
    [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || bad "Пересылка IPv4 выключена"
  fi
  for peer in "${peers[@]}"; do ping -c 2 -W 2 "$peer" || bad "Нет ответа от $peer"; done
  [[ $role != HQ-CLI ]] || echo "До этапа 6 отсутствие DHCP-адреса ожидаемо."
  exit "$status"
fi

(( EUID == 0 )) || die "Для apply нужен root"
[[ -d /etc/net/ifaces && -f /etc/altlinux-release ]] || die "Нужен Альт с etcnet"
for cmd in hostnamectl systemctl ip tar awk sysctl mktemp flock; do command -v "$cmd" >/dev/null || die "Нет команды $cmd"; done
exec 9>/run/stage1-network.lock
flock -n 9 || die "Другой экземпляр уже работает"
umask 077
backup=$(mktemp -d /root/stage1-backup.XXXXXXXX)
files=(); missing=(); newdirs=()
track() {
  if [[ -e /$1 || -L /$1 ]]; then files+=("$1"); else missing+=("$1"); fi
}
for dev in "${names[@]}"; do
  base=etc/net/ifaces/$dev
  [[ -d /$base ]] || newdirs+=("$base")
  for file in options ipv4address ipv4route; do track "$base/$file"; done
done
[[ $forward != yes ]] || track etc/net/sysctl.conf
tar -C / -cpf "$backup/original.tar" --files-from /dev/null
if (( ${#files[@]} )); then tar -C / -rpf "$backup/original.tar" "${files[@]}"; fi
{
  echo '#!/usr/bin/env bash'
  echo 'set -eu'
  for path in "${missing[@]}"; do printf 'rm -f -- %q\n' "/$path"; done
  for path in "${newdirs[@]}"; do printf 'rmdir -- %q 2>/dev/null || true\n' "/$path"; done
  printf 'tar -C / -xpf %q\n' "$backup/original.tar"
  oldname=$(hostnamectl --static)
  printf 'hostnamectl set-hostname %q\n' "$oldname"
  echo 'systemctl restart network'
  if [[ $forward == yes ]]; then printf 'sysctl -w net.ipv4.ip_forward=%q\n' "$(sysctl -n net.ipv4.ip_forward)"; fi
} > "$backup/restore.sh"
echo "Команда отката из консоли: bash $backup/restore.sh"
trap 'rc=$?; trap - ERR; echo "Настройка прервана, восстанавливаю исходное состояние" >&2; bash "$backup/restore.sh" || echo "Проверьте сеть и архив $backup вручную" >&2; exit "$rc"' ERR
umask 022
for i in "${!names[@]}"; do
  dir=/etc/net/ifaces/${names[i]}
  mkdir -p "$dir"
  proto=static; [[ ${addresses[i]} != dhcp ]] || proto=dhcp
  {
    if [[ -n ${vids[i]} ]]; then
      printf 'TYPE=vlan\nHOST=%s\nVID=%s\n' "${parents[i]}" "${vids[i]}"
    else
      echo TYPE=eth
    fi
    printf 'DISABLED=no\nNM_CONTROLLED=no\nCONFIG_IPV4=yes\nBOOTPROTO=%s\n' "$proto"
  } > "$dir/options"
  case ${addresses[i]} in
    none|dhcp) rm -f "$dir/ipv4address" ;;
    *) echo "${addresses[i]}" > "$dir/ipv4address" ;;
  esac
  if [[ -n ${gateways[i]} ]]; then echo "default via ${gateways[i]}" > "$dir/ipv4route"
  else rm -f "$dir/ipv4route"; fi
done
if [[ $forward == yes ]]; then
  touch /etc/net/sysctl.conf
  sed -i -E '/^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=/d' /etc/net/sysctl.conf
  printf '\nnet.ipv4.ip_forward = 1\n' >> /etc/net/sysctl.conf
fi
hostnamectl set-hostname "$fqdn"
systemctl restart network
[[ $forward != yes ]] || sysctl -w net.ipv4.ip_forward=1
trap - ERR
echo "Настройка применена. После настройки соседей запустите check."
