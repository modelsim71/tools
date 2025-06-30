#!/bin/bash
SERVER_IP4=192.168.0.1
CLIENT_IP4=192.168.0.2
SERVER_IP6=2003::1
CLIENT_IP6=2003::2

GROUP_IP4=239.0.0.1
GROUP_IP6=ff17::1
GROUP4=$(echo "$GROUP_IP4" | awk -F '.' '{print $1 "." $2 "." $3 ".0"}')
GROUP6=$(echo "$GROUP_IP6" | awk -F ':' '{print $1 "::0"}')

RX_OFFLOADS=(
	generic-receive-offload
	rx-udp-gro-forwarding
	rx-gro-list
)
TX_OFFLOADS=(
	tx-udp-segmentation
	tcp-segmentation-offload
	generic-segmentation-offload
)

usage ()
{
	echo "Usage: $progname [options] <action>"
	echo ""
	echo "optional arguments:"
	echo "  -o, --ovs             Use ovs instead of Linux bridge."
	echo "  -h, --help            Print this help and exit."
}

create_topo()
{
	ip netns add server
	ip netns add client

	ip link add veth_s type veth peer name veth_sb
	ip link add veth_c type veth peer name veth_cb

	ip link set veth_sb up
	ip link set veth_cb up
	ip link set veth_s netns server
	ip link set veth_c netns client

	ip netns exec server ip addr add $SERVER_IP4/24 dev veth_s
	ip netns exec server ip -6 addr add $SERVER_IP6/64 dev veth_s
	ip netns exec server ip link set lo up
	ip netns exec server ip link set veth_s up

	ip netns exec client ip addr add $CLIENT_IP4/24 dev veth_c
	ip netns exec client ip -6 addr add $CLIENT_IP6/64 dev veth_c
	ip netns exec client ip link set lo up
	ip netns exec client ip link set veth_c up

	if [ $opt_ovs -eq 0 ]; then
		ip link add dev br0 type bridge
		ip link set dev veth_sb master br0
		ip link set dev veth_cb master br0
	else
		systemctl start openvswitch
		ovs-vsctl --if-exists del-br br0
		ovs-vsctl add-br br0
		ovs-vsctl add-port br0 veth_sb
		ovs-vsctl add-port br0 veth_cb
	fi
	ip link set br0 up

	ip netns exec server ip route add "$GROUP4"/8 dev veth_s
	ip netns exec server ip -6 route add "$GROUP6"/64 dev veth_s table local
	sysctl -w net.ipv4.conf.all.forwarding=1
	sysctl -w net.ipv6.conf.all.forwarding=1

	for offload in "${TX_OFFLOADS[@]}"; do
		ip netns exec server ethtool -K veth_s "$offload" off
	done

	for offload in "${RX_OFFLOADS[@]}"; do
		ethtool -K veth_sb "$offload" on
	done

	echo 10000000000 | tee /sys/class/net/veth_sb/gro_flush_timeout
}

destroy_topo()
{
	ip link delete veth_sb
	ip link delete veth_cb
	ip netns del server
	ip netns del client
	if [ $opt_ovs -eq 0 ]; then
		ip link delete br0
	else
		ovs-vsctl --if-exists del-br br0
		systemctl stop openvswitch
	fi
}

opt_ovs=0

progname=$(basename "$0")

result=$(getopt -o ho --long help,ovs -n "$progname" -- "$@")
eval set -- "$result"
while true ; do
	case "$1" in
		-o|--ovs)
			opt_ovs=1
			;;
		-h|--help)
			usage
			exit 0
			;;
		--)
			shift
			break
			;;
		*)
			echo "Error: could not parse arguments" >&2
			exit 1
			;;
	esac
	shift
done

if [ $# -lt 1 ]; then
	echo "Error: too few arguments" >&2
	usage >&2
	exit 1
fi

action=$1
shift

case $action in
	create)
		create_topo
		;;
	destroy)
		destroy_topo
		;;
	*)
		echo "unknown arguments"
		;;
esac
