#!/usr/bin/env bash
# Keeps every container in the runners' distro off the private networks, so a job reaches
# the internet and nothing at home: not Windows (through WSL's own network or the home
# one), the router or modem, or another device. Set-CiFirewall installs it as
# /usr/local/sbin/ci-firewall and runs it as root inside the distro:
#
#   ci-firewall install   writes ci-firewall.service, which runs it before Docker starts
#                         and which Docker requires, so after a reboot no container starts
#                         without the rules; then applies the rules and checks them
#   ci-firewall           applies the rules (what the unit runs)
#   ci-firewall check     changes nothing, and fails unless every rule is in place
#
# The rules sit in a chain of their own, which DOCKER-USER sends every packet a container
# forwards to: Docker leaves DOCKER-USER to its owner and runs it before its own rules.
# A container still reaches the others on its own bridge, as Docker allows it, and answers
# a connection something else opened to it; it opens none to a private address. The
# distro itself, and the DNS it serves the containers, are not forwarded, so they stay as
# they are.
set -euo pipefail

chain=CI-PRIVATE
unit=ci-firewall.service

# Private networks (the home network, and WSL's between the distro and Windows), shared
# address space (a carrier's or a VPN's), link-local, multicast and reserved.
ranges=(10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 224.0.0.0/4 240.0.0.0/4)

# The chain's rules, as iptables -S lists them.
rules() {
    echo "-A $chain -o docker0 -j RETURN"
    echo "-A $chain -o br-+ -j RETURN"
    echo "-A $chain -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN"
    for range in "${ranges[@]}"; do
        echo "-A $chain -d $range -j REJECT --reject-with icmp-admin-prohibited"
    done
}

# DOCKER-USER's jumps to the chain: from Docker's default bridge, and from every network
# made with docker network create, the jobs' own among them.
jumps=("-i docker0 -j $chain" "-i br-+ -j $chain")

apply() {
    # Docker makes DOCKER-USER when it starts, and keeps one already there with its rules.
    iptables -w -N DOCKER-USER 2>/dev/null || true
    # One transaction: the chain is made or emptied and filled at once, so a run while
    # jobs are running never leaves it empty.
    { echo '*filter'; echo ":$chain - [0:0]"; rules; echo 'COMMIT'; } | iptables-restore -w --noflush
    local jump
    for jump in "${jumps[@]}"; do
        # shellcheck disable=SC2086 # each jump is several arguments
        iptables -w -C DOCKER-USER $jump 2>/dev/null || iptables -w -I DOCKER-USER 1 $jump
    done
}

check() {
    local want have jump
    want=$(rules)
    have=$(iptables -w -S "$chain" 2>/dev/null | grep -v -- "^-N $chain\$" || true)
    if [ "$have" != "$want" ]; then
        echo "The $chain chain doesn't hold the rules that keep the jobs off the private networks." >&2
        return 1
    fi
    for jump in "${jumps[@]}"; do
        # shellcheck disable=SC2086 # each jump is several arguments
        if ! iptables -w -C DOCKER-USER $jump 2>/dev/null; then
            echo "DOCKER-USER doesn't send the containers' packets to $chain ($jump)." >&2
            return 1
        fi
    done
    if ! iptables -w -S FORWARD | grep -q -- '-j DOCKER-USER$'; then
        echo "FORWARD doesn't send the containers' packets to DOCKER-USER." >&2
        return 1
    fi
}

install_unit() {
    local self
    self=$(readlink -f "$0")
    cat > "/etc/systemd/system/$unit.new" <<EOF
[Unit]
Description=Keep the CI containers off the private networks
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$self

[Install]
RequiredBy=docker.service
EOF
    if ! cmp -s "/etc/systemd/system/$unit.new" "/etc/systemd/system/$unit"; then
        mv -f "/etc/systemd/system/$unit.new" "/etc/systemd/system/$unit"
        systemctl daemon-reload
    else
        rm -f "/etc/systemd/system/$unit.new"
    fi
    systemctl enable --quiet "$unit"
}

case "${1:-apply}" in
    install)
        install_unit
        apply
        check
        ;;
    apply) apply ;;
    check) check ;;
    *)
        echo "usage: $0 [install|apply|check]" >&2
        exit 2
        ;;
esac
