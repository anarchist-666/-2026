#!/usr/bin/env bash
# ALT Server / VirtualBox: ISP IPv4 configuration for Module 1.
set -euo pipefail

usage() {
    printf '%s\n' 'Использование: bash setup-isp.sh [NAT_интерфейс HQ_интерфейс BR_интерфейс]' \
        'По умолчанию: enp0s3 enp0s8 enp0s9. Запускайте под root в консоли ВМ ISP.'
}

fail() {
    printf 'Ошибка: %s\n' "$*" >&2
    exit 1
}

case $# in
    0)
        wan_if=enp0s3
        hq_if=enp0s8
        br_if=enp0s9
        ;;
    1)
        if [[ $1 == -h || $1 == --help ]]; then usage; exit 0; fi
        usage >&2
        exit 2
        ;;
    3)
        wan_if=$1
        hq_if=$2
        br_if=$3
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac

[[ $EUID -eq 0 ]] || fail 'Требуются права root.'
rpm -q etcnet >/dev/null || fail 'Пакет etcnet не установлен.'
systemctl cat network.service >/dev/null || fail 'Служба network.service недоступна.'

interfaces=("$wan_if" "$hq_if" "$br_if")
[[ $wan_if != "$hq_if" && $wan_if != "$br_if" && $hq_if != "$br_if" ]] ||
    fail 'Укажите три разных интерфейса.'
for iface in "${interfaces[@]}"; do
    [[ $iface =~ ^[[:alnum:]][[:alnum:]_.-]{0,14}$ && $iface != lo ]] ||
        fail "Недопустимое имя интерфейса: $iface"
    ip link show dev "$iface" >/dev/null 2>&1 ||
        fail "Интерфейс $iface не найден. Проверьте вывод ip -br link."
done

ifaces_dir=/etc/net/ifaces
[[ -d $ifaces_dir ]] || fail "Каталог $ifaces_dir не найден."

backup_dir=$(mktemp -d /root/isp-network-backup.XXXXXX)
for iface in "${interfaces[@]}"; do
    profile="$ifaces_dir/$iface"
    if [[ -e $profile || -L $profile ]]; then
        [[ -d $profile && ! -L $profile ]] ||
            fail "$profile должен быть обычным каталогом."
        for file in options ipv4address ipv4route; do
            [[ ! -L $profile/$file ]] ||
                fail "$profile/$file является символической ссылкой."
        done
        cp -a -- "$profile" "$backup_dir/"
    fi
done
printf 'Резервная копия исходных профилей: %s\n' "$backup_dir"

configure_interface() {
    local profile="$ifaces_dir/$1"
    local bootproto=$2
    local address=${3:-}
    local temp_file

    mkdir -p -- "$profile"
    temp_file=$(mktemp "$profile/.options.XXXXXX")
    if [[ -f $profile/options ]]; then
        awk '!/^[[:space:]]*(export[[:space:]]+)?(TYPE|BOOTPROTO|CONFIG_IPV4|ONBOOT|DISABLED|NM_CONTROLLED|SYSTEMD_CONTROLLED)[[:space:]]*=/' \
            "$profile/options" > "$temp_file"
    fi
    printf '%s\n' TYPE=eth "BOOTPROTO=$bootproto" CONFIG_IPV4=yes ONBOOT=yes \
        DISABLED=no NM_CONTROLLED=no SYSTEMD_CONTROLLED=no >> "$temp_file"
    mv -f -- "$temp_file" "$profile/options"

    if [[ -n $address ]]; then
        printf '%s\n' "$address" > "$profile/ipv4address"
    else
        rm -f -- "$profile/ipv4address"
    fi

    if [[ -f $profile/ipv4route ]]; then
        temp_file=$(mktemp "$profile/.ipv4route.XXXXXX")
        awk '$1 != "default" && $1 != "0.0.0.0/0"' "$profile/ipv4route" > "$temp_file"
        mv -f -- "$temp_file" "$profile/ipv4route"
    fi
}

configure_interface "$wan_if" dhcp
configure_interface "$hq_if" static 172.16.1.1/28
configure_interface "$br_if" static 172.16.2.1/28

if ! systemctl restart network.service; then
    fail "Сеть не перезапустилась. Посмотрите журнал: journalctl -u network -b -n 40"
fi

for iface in "${interfaces[@]}"; do
    ip -br -4 addr show dev "$iface"
done
ip -4 route

[[ $(ip -o -4 addr show dev "$hq_if") == *" 172.16.1.1/28 "* ]] ||
    fail "На $hq_if не появился адрес 172.16.1.1/28."
[[ $(ip -o -4 addr show dev "$br_if") == *" 172.16.2.1/28 "* ]] ||
    fail "На $br_if не появился адрес 172.16.2.1/28."
if [[ -z $(ip -o -4 addr show dev "$wan_if" scope global) ||
      -z $(ip -4 route show default dev "$wan_if") ]]; then
    fail "На $wan_if нет IPv4 или маршрута по умолчанию. Проверьте NAT и кабель в VirtualBox."
fi
printf 'Настройка интерфейсов ISP завершена.\n'
