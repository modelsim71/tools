#!/bin/bash
set -euo pipefail

PHY_PORT1="ens3"
PHY_PORT2=""
DB_HOST="10.10.0.18"

NB_PORT=7641
SB_PORT=7642
DB_CONN_NB="--db=tcp:$DB_HOST:$NB_PORT"
DB_CONN_SB="--db=tcp:$DB_HOST:$SB_PORT"
OVS_BR_EX="br-ex"
OVS_BR_INT="br-int"
HOST_IP="10.10.0.18"
HOST_NIC="ens3"
CONTROLLER_HOST="${CONTROLLER_HOST:-$DB_HOST}"

SUBNET_MASK=28

VROUTER1="router1"
VROUTER1_SUBNET1_IP="100.0.10.10"
VROUTER1_SUBNET1_MAC="04:00:00:00:01:01"
VROUTER1_SUBNET2_IP="100.0.20.10"
VROUTER1_SUBNET2_MAC="04:00:00:00:02:01"

POD1_NET="100.0.10.0/$SUBNET_MASK"
POD2_NET="100.0.20.0/$SUBNET_MASK"

VSWITCH1="switch1"
VSWITCH1_P1="sw1-p1"
VSWITCH1_P1_IP1="100.0.10.2"
VSWITCH1_P1_MAC="04:00:00:00:01:02"

VSWITCH2="switch2"
VSWITCH2_P1="sw2-p1"
VSWITCH2_P1_IP1="100.0.20.2"
VSWITCH2_P1_MAC="04:00:00:00:02:02"

VROUTER2="vrouter2"
VROUTER2_SUBNET1_IP="10.10.0.18"
VROUTER2_SUBNET1_MAC="02:00:00:00:01:02"
VROUTER2_SUBNET1_GATEWAY="10.10.0.17"
VROUTER2_SUBNET1_PORTMAC="06:00:00:00:01:02"
VROUTER2_SUBNET2_IP="10.10.0.50"
VROUTER2_SUBNET2_MAC="02:00:00:00:02:02"
VROUTER2_SUBNET2_GATEWAY="10.10.0.49"
VROUTER2_SUBNET2_PORTMAC="06:00:00:00:02:02"


VM_POD="c1"
VM_LAUNCHER="rhel-vm-launcher"
VM_MTU=8900

VM_IP="10.88.188.188"
VM_SSH="sshpass -p redhat ssh -o StrictHostKeyChecking=no root@$VM_IP"

cleanup_ovn_services() {
    systemctl stop ovn-controller
    systemctl stop ovn-northd
}

cleanup_ovs_state() {
    ovs-vsctl --if-exists del-br "$OVS_BR_INT"
    ovs-vsctl --if-exists del-br "$OVS_BR_EX"
    ovs-vsctl clear Open_vSwitch . external-ids
}

cleanup_ovn_databases() {
    systemctl stop openvswitch
    rm -rf /etc/ovn/ovnnb_db.db /etc/ovn/ovnsb_db.db
    rm -rf /var/lib/ovn/ovnnb_db.db /var/lib/ovn/ovnsb_db.db
    rm -f /var/log/ovn/*
    rm -f /var/log/openvswitch/*
}

cleanup_podman() {
    podman rm -a -f
}

cleanup_network_namespaces() {
    for ns in $(ip netns list | awk '{print $1}'); do
        ip netns del "$ns" &>/dev/null
    done
    rm -f /var/run/netns/*
}

start_bond() {
    nmcli con show "$PHY_PORT1" >/dev/null && nmcli con del "$PHY_PORT1" 2>/dev/null
    nmcli con show "$PHY_PORT2" >/dev/null && nmcli con del "$PHY_PORT2" 2>/dev/null
    nmcli con show bond0 >/dev/null && nmcli con del bond0 2>/dev/null
    nmcli con add type bond ifname bond0 con-name bond0 bond.options "mode=1,miimon=200${PHY_PORT1:+,primary=$PHY_PORT1}" ipv4.method auto autoconnect yes mtu 9000

    [ -n "$PHY_PORT1" ] && nmcli con add type bond-slave ifname "$PHY_PORT1" master bond0 con-name "$PHY_PORT1" autoconnect yes
    [ -n "$PHY_PORT2" ] && nmcli con add type bond-slave ifname "$PHY_PORT2" master bond0 con-name "$PHY_PORT2" autoconnect yes
    [ -n "$PHY_PORT1" ] || [ -n "$PHY_PORT2" ] && nmcli con up bond0
}

start_ovs() {
    systemctl start openvswitch
    systemctl enable openvswitch
}

configure_ovn_databases() {
    ovn-nbctl set-connection ptcp:$NB_PORT
    ovn-sbctl set-connection ptcp:$SB_PORT
}

configure_ovs_bridge() {
    local encap_ip="$1"
    local encap_nic="$2"
    local encap_mac="$3"
    local br_ip="$4"
    local gateway="$5"
    local mac="$6"
    echo "--- Configure OVS bridge structure ---"
    ovs-vsctl --may-exist add-br "$OVS_BR_INT"
    ovs-vsctl add-port "$OVS_BR_INT" patch-to-br-ex \
        -- set Interface patch-to-br-ex type=patch options:peer=patch-to-br-int

    ovs-vsctl --may-exist add-br "$OVS_BR_EX"
    ovs-vsctl add-port "$OVS_BR_EX" patch-to-br-int \
        -- set Interface patch-to-br-int type=patch options:peer=patch-to-br-ex
    ovs-vsctl add-port "$OVS_BR_EX" "$encap_nic"

    ip link set "$encap_nic" up
    ip link set "$OVS_BR_INT" up
    ip link set "$OVS_BR_EX" up

    ip addr flush "$encap_nic"
    ip addr add "$encap_ip/$SUBNET_MASK" dev "$OVS_BR_EX"
    ip link set "$encap_nic" address "$encap_mac"
    ip route add default via "$gateway" dev "$OVS_BR_EX"
    ovs-vsctl set bridge "$OVS_BR_EX" other-config:hwaddr="$mac"
}

configure_ovn_encap() {
    local remote_host="$1"
    local encap_ip="$2"
    local node_type="$3"
    echo "--- Configure OVN encapsulation (remote: $remote_host, encap-ip: $encap_ip) ---"
    ovs-vsctl set Open_vSwitch . external-ids:ovn-remote="tcp:$remote_host:$SB_PORT"
    ovs-vsctl set Open_vSwitch . external-ids:ovn-encap-type="geneve"
    ovs-vsctl set Open_vSwitch . external-ids:ovn-encap-ip="$encap_ip"
    ovs-vsctl set Open_vSwitch . external-ids:system-id="$node_type"
}

setup_ovn_logical_network() {
    echo "--- Setting up OVN logical network: router1 with 2 subnets ---"

    ovn-nbctl "$DB_CONN_NB" lr-add "$VROUTER1"

    ovn-nbctl "$DB_CONN_NB" ls-add "$VSWITCH1"
    ovn-nbctl "$DB_CONN_NB" ls-add "$VSWITCH2"

    ovn-nbctl "$DB_CONN_NB" lrp-add "$VROUTER1" lr1-to-ls1 "$VROUTER1_SUBNET1_MAC" "$VROUTER1_SUBNET1_IP/$SUBNET_MASK"
    ovn-nbctl "$DB_CONN_NB" lsp-add "$VSWITCH1" ls1-to-lr1 \
        -- set Logical_Switch_Port ls1-to-lr1 type=router options:router-port=lr1-to-ls1 addresses=\"$VROUTER1_SUBNET1_MAC\"
    ovn-nbctl "$DB_CONN_NB" set logical_router_port lr1-to-ls1 options:gateway_mtu=8880

    ovn-nbctl "$DB_CONN_NB" lrp-add "$VROUTER1" lr1-to-ls2 "$VROUTER1_SUBNET2_MAC" "$VROUTER1_SUBNET2_IP/$SUBNET_MASK"
    ovn-nbctl "$DB_CONN_NB" lsp-add "$VSWITCH2" ls2-to-lr1 \
        -- set Logical_Switch_Port ls2-to-lr1 type=router options:router-port=lr1-to-ls2 addresses=\"$VROUTER1_SUBNET2_MAC\"
    ovn-nbctl "$DB_CONN_NB" set logical_router_port lr1-to-ls2 options:gateway_mtu=8880

    ovn-nbctl "$DB_CONN_NB" lsp-add "$VSWITCH1" "$VSWITCH1_P1"
    ovn-nbctl "$DB_CONN_NB" lsp-set-addresses "$VSWITCH1_P1" "$VSWITCH1_P1_MAC $VSWITCH1_P1_IP1"

    ovn-nbctl "$DB_CONN_NB" lsp-add "$VSWITCH2" "$VSWITCH2_P1"
    ovn-nbctl "$DB_CONN_NB" lsp-set-addresses "$VSWITCH2_P1" "$VSWITCH2_P1_MAC $VSWITCH2_P1_IP1"

    echo "--- OVN logical network setup completed ---"
}


setup_controller() {
    local controller_host="$1"
    local worker_ip="$2"
    local worker_nic="$3"

    echo "=== Setting up OVN Controller ==="

    start_ovs
    cleanup_ovn_services
    cleanup_ovs_state
    cleanup_ovn_databases
    cleanup_podman
    cleanup_network_namespaces

    systemctl start openvswitch
    systemctl enable openvswitch
    systemctl start ovn-northd
    systemctl enable ovn-northd
    echo "Waiting 3 seconds for OVN database to start listening..."
    sleep 3

    configure_ovn_databases
    configure_ovs_bridge "$worker_ip" "$worker_nic" "$VROUTER2_SUBNET1_PORTMAC" "$VROUTER2_SUBNET1_IP/$SUBNET_MASK" "$VROUTER2_SUBNET1_GATEWAY" "$VROUTER2_SUBNET1_MAC"
    configure_ovn_encap "$controller_host" "$worker_ip" "controller"

    setup_ovn_logical_network
    systemctl is-active ovn-controller || systemctl start ovn-controller
    sleep 5

    setup_pod_in_vm "$VM_POD" "$POD1_NET" "$VSWITCH1_P1_IP1" "$VSWITCH1_P1_MAC" "$VROUTER1_SUBNET1_IP" "$VSWITCH1_P1"
    sleep 2

    #setup_ovn_netns "$VM1" "$VSWITCH1_P1" "$VSWITCH1_P1_IP1" "$VSWITCH1_P1_MAC" "$VROUTER1_SUBNET1_IP"
    #sleep 2
    #setup_tunnel_in_vm "$VM1" "$VSWITCH2_P1_IP1" "$TUL_IP1" "$VROUTER1_SUBNET1_IP"
    #sleep 2
    #setup_ovn_pod "$VM1" "$VSWITCH1_P1" "$VSWITCH1_P1_IP2"
    #sleep 2
    #setup_vm_in_pod "$VM_LAUNCHER" "$VSWITCH1_P1_IP1" "$VSWITCH2_P1_IP1" "$TUL_IP1" "$TUL_IP2" "$VSWITCH1_P1_MAC" "$VROUTER1_SUBNET1_IP" "$POD1_NET" "$POD2_NET"

    echo "--- Controller node Setup completed ---"
}

setup_worker() {
    local controller_host="$1"
    local worker_ip="$2"
    local worker_nic="$3"

    echo "=== Resetting OVN Worker Node ==="

    start_ovs
    cleanup_ovn_services
    cleanup_ovs_state
    cleanup_ovn_databases
    cleanup_podman
    cleanup_network_namespaces

    systemctl start openvswitch
    systemctl enable openvswitch
    echo "Waiting 3 seconds for OVS to start..."
    sleep 3

    configure_ovs_bridge "$worker_ip" "$worker_nic" "$VROUTER2_SUBNET2_PORTMAC" "$VROUTER2_SUBNET2_IP/$SUBNET_MASK" "$VROUTER2_SUBNET2_GATEWAY" "$VROUTER2_SUBNET2_MAC"
    configure_ovn_encap "$controller_host" "$worker_ip" "worker"

    systemctl is-active ovn-controller || systemctl start ovn-controller
    sleep 5

    setup_pod_in_vm "$VM_POD" "$POD2_NET" "$VSWITCH2_P1_IP1" "$VSWITCH2_P1_MAC" "$VROUTER1_SUBNET2_IP" "$VSWITCH2_P1"
    sleep 2
    #setup_ovn_netns "$VM2" "$VSWITCH2_P1" "$VSWITCH2_P1_IP1" "$VSWITCH2_P1_MAC" "$VROUTER1_SUBNET2_IP"
    #sleep 5
    #setup_tunnel_in_vm "$VM2" "$VSWITCH1_P1_IP1" "$TUL_IP2" "$VROUTER1_SUBNET2_IP"
    #sleep 2
    #setup_ovn_pod "$VM2" "$VSWITCH2_P1" "$VSWITCH2_P1_IP2"
    #sleep 2
    #setup_vm_in_pod "$VM_LAUNCHER" "$VSWITCH2_P1_IP1" "$VSWITCH1_P1_IP1" "$TUL_IP2" "$TUL_IP1" "$VSWITCH2_P1_MAC" "$VROUTER1_SUBNET2_IP" "$POD2_NET" "$POD1_NET"

    echo "--- Worker node reset and configuration completed ---"
}

setup_ovn_netns() {
    local ns="$1"
    local logical_port="$2"
    local ip_address="${3:-}"
    local mac_address="${4:-}"
    local gateway="${5:-}"
    local veth_ns="veth-${ns}"
    local veth_host="veth-${logical_port}"

    ip netns list | grep -qw "$ns" && ip netns del "$ns" &>/dev/null
    ip netns add "$ns"

    ip link show "$veth_host" &>/dev/null && ip link del "$veth_host" &>/dev/null
    ip link add "$veth_host" type veth peer name "$veth_ns"

    ip link set "$veth_ns" netns "$ns"

    ip link set "$veth_host" up
    ip -n "$ns" link set "$veth_ns" up

    if [[ -n "$mac_address" ]]; then
        ip -n "$ns" link set "$veth_ns" address "$mac_address"
    fi

    if [[ -n "$ip_address" ]]; then
        ip -n "$ns" addr add "$ip_address/$SUBNET_MASK" dev "$veth_ns"
    fi

    ovs-vsctl --may-exist add-port "$OVS_BR_INT" "$veth_host"
    ovs-vsctl set Interface "$veth_host" external-ids:iface-id="$logical_port"

    if [[ -n "$gateway" ]]; then
        ip -n "$ns" route add default via "$gateway" dev "$veth_ns"
    fi
}

setup_tunnel_in_vm() {
    local ns="$1"
    local remote_ip="$2"
    local tnl_ip="$3"

    ip -n "$ns" -br l | grep geneve1 && ip -n "$ns" link del geneve1
    ip -n "$ns" link add geneve1 type geneve id 100 remote "$remote_ip"
    ip -n "$ns" link set geneve1 up
    ip -n "$ns" addr add "$tnl_ip/$SUBNET_MASK" dev geneve1
}

setup_ovn_pod() {
    local pod="$1"
    local logical_port="$2"
    local br_ip="$3"
    local veth_pod="veth-${pod}"
    local veth_host="veth-${logical_port}"
    local vm_ns="vmns-$RANDOM"

    podman pod create --name $VM_POD -p 2222:22
    podman run -d --pod $VM_POD --name $VM_LAUNCHER --privileged \
        --entrypoint '["/usr/bin/sleep"]' --device /dev/kvm \
        -v /var/lib/libvirt/images:/data:Z quay.io/kubevirt/virt-launcher:20251220_1ad3561ad8 infinity

    podman exec -it $VM_LAUNCHER ip tuntap add tap0 mode tap
    podman exec -it $VM_LAUNCHER ip link set tap0 up
    podman exec -it $VM_LAUNCHER ip link set tap0 mtu $VM_MTU
    podman exec -it $VM_LAUNCHER ip link add br0 type bridge
    podman exec -it $VM_LAUNCHER ip link set br0 up
    podman exec -it $VM_LAUNCHER ip addr add "$br_ip/$SUBNET_MASK" dev br0
    podman exec -it $VM_LAUNCHER ip link set br0 mtu $VM_MTU
    podman exec -it $VM_LAUNCHER ip link set tap0 master br0

    ip link show "$veth_host" &>/dev/null && ip link del "$veth_host" &>/dev/null
    ip link add "$veth_host" type veth peer name "$veth_pod"
    ip link set "$veth_host" up

    mkdir -p /var/run/netns
    VM_LAUNCHER_PID=$(podman inspect --format '{{.State.Pid}}' $VM_LAUNCHER)
    ln -sf /proc/"$VM_LAUNCHER_PID"/ns/net /var/run/netns/$vm_ns
    ip link set "$veth_pod" netns "$vm_ns"

    podman exec -it $VM_LAUNCHER ip link set "$veth_pod" up
    podman exec -it $VM_LAUNCHER ip link set "$veth_pod" master br0

    ovs-vsctl --may-exist add-port "$OVS_BR_INT" "$veth_host"
    ovs-vsctl set Interface "$veth_host" external-ids:iface-id="$logical_port"

    # Create Management Network
    podman exec -it $VM_LAUNCHER ip tuntap add tap1 mode tap
    podman exec -it $VM_LAUNCHER ip link set tap1 up
    podman exec -it $VM_LAUNCHER ip link add br1 type bridge
    podman exec -it $VM_LAUNCHER ip link set br1 up
    podman exec -it $VM_LAUNCHER ip link set tap1 master br1
    podman exec -it $VM_LAUNCHER ip link set eth0 master br1
    podman exec -it $VM_LAUNCHER ip addr flush eth0
}

setup_vm_in_pod() {
    local pod="$1"
    local local_ip="$2"
    local remote_ip="$3"
    local tnl_ip1="$4"
    local tnl_ip2="$5"
    local mac_address="$6"
    local gateway="$7"
    local pod_net1="$8"
    local pod_net2="$9"

    podman exec -d "$pod" /usr/libexec/qemu-kvm \
        -name g1 \
        -m 4096 \
        -smp 2 \
        -cpu host \
        -enable-kvm \
        -drive file=/data/g1.qcow2,format=qcow2,if=virtio,file.locking=off \
        -netdev tap,id=net0,ifname=tap0,script=no,downscript=no \
        -device virtio-net-pci,netdev=net0,mac="$mac_address",host_tso4=on,host_tso6=on,guest_tso4=on,guest_tso6=on,guest_ecn=on,guest_ufo=on,host_ufo=on,host_ecn=on,gso=on \
        -netdev tap,id=net1,ifname=tap1,script=no,downscript=no \
        -device virtio-net-pci,netdev=net1 \
        -vnc 0.0.0.0:0 \
        -serial mon:stdio \
        -nographic

    sleep 40

    $VM_SSH "ip -br a"
    $VM_SSH "ip addr add $local_ip/$SUBNET_MASK dev ens3"
    $VM_SSH "ip route add default via $gateway dev ens3"
    $VM_SSH "ip link add geneve1 type geneve id 100 remote $remote_ip"
    $VM_SSH "ip link set geneve1 up"
    $VM_SSH "ip link set geneve1 mtu 65000"
    $VM_SSH "ip addr add $tnl_ip1/$SUBNET_MASK dev geneve1"

    $VM_SSH podman rm -f c1
    $VM_SSH "podman network inspect podnet >/dev/null 2>&1 || podman network create --subnet=\"$pod_net1\" podnet"
    $VM_SSH podman run -dt --privileged --systemd=true --name=c1 --network=podnet 3638e79f8aa9 /bin/bash

    $VM_SSH "ip route add $pod_net2 via $tnl_ip2 dev geneve1"
}

setup_pod_in_vm() {
    local pod="$1"
    local pod_net1="$2"
    local pod_ip="$3"
    local pod_mac="$4"
    local gateway="$5"
    local veth=$6
    local pod_veth=

    podman network inspect podnet >/dev/null 2>&1 && podman network rm podnet
    podman network create --subnet="$pod_net1" podnet
    podman run -dt --privileged --systemd=true --name="$pod" --network=podnet 3638e79f8aa9 /bin/bash

    pod_veth=$(ip link | grep podman | awk -F': ' '{print $2}' | awk '{print $1}' | grep veth | sed 's/@.*//')

    ip link show geneve1 >/dev/null 2>&1 && ip link del geneve1
    ip link set "$pod_veth" nomaster
    ovs-vsctl --may-exist add-port "$OVS_BR_INT" "$pod_veth"
    ovs-vsctl set interface "$pod_veth" external_ids:iface-id="$veth"

    podman exec -it $pod ip addr flush eth0
    podman exec -it $pod ip link set eth0 address "$pod_mac"
    podman exec -it $pod ip addr add "$pod_ip/$SUBNET_MASK" dev eth0
    podman exec -it $pod ip route add default via $gateway dev eth0
}

main() {
    local node_type="${1:-}"
    local controller_host="${2:-$CONTROLLER_HOST}"
    local worker_ip="${3:-$HOST_IP}"
    local worker_nic="${4:-$HOST_NIC}"

    if [[ -z "$node_type" ]]; then
        echo "Usage: $0 [controller|worker] [args...]"
        echo "  controller: Reset controller node (runs ovn-northd and databases)"
        echo "    $0 controller [controller_host] [worker_ip] [worker_nic]"
        echo "  worker: Reset worker node (runs ovn-controller)"
        echo "    $0 worker [controller_host] [worker_ip] [worker_nic]"
        echo ""
        echo "Examples:"
        echo "  $0 controller"
        echo "  $0 worker controller-host.example.com 192.168.1.20 ens2f0"
        exit 1
    fi

    [[ "$worker_nic" =~ "bond" ]] && start_bond

    case "$node_type" in
        controller)
            setup_controller "$controller_host" "$worker_ip" "$worker_nic"
            ;;
        worker)
            setup_worker "$controller_host" "$worker_ip" "$worker_nic"
            ;;
        *)
            echo "Error: Invalid node type '$node_type'. Must be 'controller' or 'worker'"
            exit 1
            ;;
    esac
}

main "$@"