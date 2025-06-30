#!/bin/bash
PF_ethx=$1
VM1=test
VM2=g2

MAX_ATTEMPTS=2
VM_IP4_PREFIX="192.100.23."
VM_IP4_MASK_LEN=24
VM_IP6_PREFIX="2021:db08:23::"
VM_IP6_MASK_LEN=64
declare -A VF_BUS_INFO
SSH_IMC="ssh -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no IMC"

get_vf_bus_info()
{
	local PF=$1
	local iPF=$2 # start from 0. For some NICs, VF is independent of PF, like cxgb4
	local iVF=$3 # index of VF, starting from 1
	local pf_bus_info=$(ethtool -i "$PF" | grep 'bus-info'| sed 's/bus-info: //')
	local fnid="" virtfn_path="" vf_bus_info="" max_attempts=60

	fnid=$((iVF - 1))
	virtfn_path="/sys/bus/pci/devices/${pf_bus_info}/virtfn$fnid"

	if [ -d "$virtfn_path" ]; then
		vf_bus_info=$(basename "$(readlink "$virtfn_path")")
		echo "$vf_bus_info"
	fi
}

get_vf_iface()
{
	local PF=$1
	local iPF=$2 # start from 0. For some NICs, VF is independent of PF, like cxgb4
	local iVF=$3 # index of VF, starting from 1
	local pf_bus_info=$(ethtool -i "$PF" | grep 'bus-info'| sed 's/bus-info: //')
	local fnid="" virtfn_path="" vf_bus_info="" vf_iface="" max_attempts=60

	fnid=$((iVF - 1))
	virtfn_path="/sys/bus/pci/devices/${pf_bus_info}/virtfn$fnid"

	if [ -d "$virtfn_path" ]; then
		vf_bus_info=$(basename "$(readlink "$virtfn_path")")

		for ((cx=0; cx<max_attempts; cx++)); do
			vf_iface=$(ls /sys/bus/pci/devices/"$vf_bus_info"/net 2>/dev/null | head -n 1)
			[ -n "$vf_iface" ] && break
			sleep 1
		done

		[ -n "$vf_iface" ] && echo "$vf_iface"
	fi
}

get_vf_mac()
{
	local PF=$1
	local iPF=$2 # start from 0. For some NICs, VF is independent of PF, like cxgb4
	local iVF=$3 # index of vf, starting from 1

	local vf_iface=$(get_vf_iface "$PF" "$iPF" "$iVF")
	local vf_mac=$(ip link show "$vf_iface" |grep link | awk '{print $2}')
	echo "$vf_mac"
}

attach_vf_to_vm()
{
	local PF=$1
	local iPF=$2 # start from 0.
	local iVF=$3 # index of vf, starting from 1
	local vm=$4
	local mac=$5

	local vf_bus_info=$(get_vf_bus_info "$PF" "$iPF" "$iVF")
	IFS=':.'
	read -r domain bus slot function <<< "$vf_bus_info"
	unset IFS
	local vf_nodedev="pci_${domain}_${bus}_${slot}_${function}"

	cat <<-EOF > "$vf_nodedev".xml
		<hostdev mode='subsystem' type='pci' managed='yes'>
			<source>
				<address domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'/>
			</source>
			</hostdev>
	EOF

	if virsh attach-device "$vm" "$vf_nodedev".xml; then
		echo "Printing out ${vf_nodedev}.xml of device $vm and mac $mac ..."
		cat "$vf_nodedev".xml
		if virsh dumpxml "$vm" | grep -A 10 "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" &>/dev/null
		then
			local guest_vf_bus=$(virsh dumpxml "$vm" | grep -A 10 "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
					grep -v "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
					grep -m 1 'address' |\
					sed -n "s/.*bus='0x\([[:alnum:]]\+\)'.*/\1/p")
			local guest_vf_slot=$(virsh dumpxml "$vm" | grep -A 10 "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
					grep -v "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
					grep -m 1 'address' |\
					sed -n "s/.*slot='0x\([[:alnum:]]\+\)'.*/\1/p")
			local guest_vf_function=$(virsh dumpxml "$vm" | grep -A 10 "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
					grep -v "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
					grep -m 1 'address' |\
					sed -n "s/.*function='0x\([[:alnum:]]\+\)'.*/\1/p")
			vmsh run_cmd "$vm" "lspci | grep ${guest_vf_bus}:${guest_vf_slot}.${guest_vf_function}"
			vmsh run_cmd "$vm" "lspci -ks ${guest_vf_bus}:${guest_vf_slot}.${guest_vf_function}"
			for((guest_vf_timeout=1;guest_vf_timeout<=5;guest_vf_timeout++)); do
				if vmsh run_cmd "$vm" "ip link show | grep \$(grep PCI_SLOT_NAME /sys/class/net/*/device/uevent | \
						grep ${guest_vf_bus}:${guest_vf_slot}.${guest_vf_function} | sed 's/\/sys\/class\/net\/\(.*\)\/device\/uevent.*/\1/g') &>/dev/null"; then
					break
				else
					echo "wait interface ${guest_vf_timeout} sec" && sleep 1
				fi
				if [ "${guest_vf_timeout}" -eq 5 ]; then
					echo "wait for ${guest_vf_timeout} sec still can not find interface"
					vmsh run_cmd "$vm" "ip link show"
					return 1
				fi
			done
			return 0
		else
			return 1
		fi
	fi
	return 1
}

deatch_vf_from_vm()
{
	local PF=$1
	local iPF=$2 # start from 0. For some NICs, VF is independent of PF, like cxgb4
	local iVF=$3 # index of vf, starting from 1
	local vm=$4
	local attempt=0 max_attempts=10

	local vf_bus_info=$(get_vf_bus_info "$PF" "$iPF" "$iVF")
	IFS=':.'
	read -r domain bus slot function <<< "$vf_bus_info"
	unset IFS
	local vf_nodedev="pci_${domain}_${bus}_${slot}_${function}"

	local guest_vf_bus=$(virsh dumpxml "$vm" | grep -A 10 "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
			grep -v "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
			grep -m 1 'address' |\
			sed -n "s/.*bus='0x\([[:alnum:]]\+\)'.*/\1/p")
	local guest_vf_slot=$(virsh dumpxml "$vm" | grep -A 10 "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
			grep -v "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
			grep -m 1 'address' |\
			sed -n "s/.*slot='0x\([[:alnum:]]\+\)'.*/\1/p")
	local guest_vf_function=$(virsh dumpxml "$vm" | grep -A 10 "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
			grep -v "domain='0x${domain}' bus='0x${bus}' slot='0x${slot}' function='0x${function}'" |\
			grep -m 1 'address' |\
			sed -n "s/.*function='0x\([[:alnum:]]\+\)'.*/\1/p")

	if ! virsh detach-device "$vm" "$vf_nodedev".xml; then
		return 1
	fi

	for ((attempt=1;attempt<=max_attempts;attempt++)); do
		if ! vmsh run_cmd "$vm" "lspci | grep ${guest_vf_bus}:${guest_vf_slot}.${guest_vf_function}"; then
			break
		fi
		sleep 1
	done

	if [ $attempt -eq $max_attempts ]; then
		echo "detach-device $vf_bus_info from $vm timeout"
		return 1
	fi
	return 0
}

connet_vf_uplink()
{
	local hostid=$1
	local vfid=$2
	local uplinkid=$3
	$SSH_IMC "/usr/bin/scripts/cfg_net_routes.py host$hostid:vf:$vfid $uplinkid"
	sleep 0.1
}

wait_for_vf_net()
{
    local vf_pci="$1"
    local timeout=60
    for i in $(seq 1 $timeout); do
        interface=$(ls /sys/bus/pci/devices/${vf_pci}/net 2>/dev/null | head -n 1)
        if [[ -n "$interface" ]]; then
            echo "$interface"
            return 0
        fi
        sleep 1
    done
    return 1
}

dmesg -C
echo 0 > /sys/class/net/"$PF_ethx"/device/sriov_numvfs
sleep 1
virsh destroy "$VM1"
sleep 1
virsh start "$VM1"
sleep 5
virsh list
echo 64 > /sys/class/net/"$PF_ethx"/device/sriov_numvfs
sleep 2

PF_vport_id=$(cat /sys/class/net/"$PF_ethx"/dev_port)
PF_bus_id=$(ethtool -i "$PF_ethx" | grep 'bus-info'| sed 's/bus-info: //')
for i in $(seq 0 63); do
	VF_bus_info=$(ls -l /sys/bus/pci/devices/$PF_bus_id/virtfn$i | awk '{print $NF}' | sed 's/..\///')
	VF_ethx=$(wait_for_vf_net "$VF_bus_info")
	if [ -n "$VF_ethx" ]; then
		connet_vf_uplink 0 "$i" "$PF_vport_id"
		#VF_BUS_INFO[$VF_ethx]=$VF_bus_info
	fi
done

while (( attempt < MAX_ATTEMPTS )); do
	for i in $(seq 1 9); do
		vf_mac="$(get_vf_mac $PF_ethx 0 $i)"

		if ! attach_vf_to_vm "$PF_ethx" 0 "$i" "$VM1" "$vf_mac"; then
			echo "ERROR: Failed to attach $PF_ethx to $VM1"
			exit 1
		fi

		cmd=(
			{export NIC_TEST=\$\(ip link show \| grep "$vf_mac" -B1 \| head -n1 \| awk \'\{print \$2\}\' \| sed \'s/://\'\)}
			{ip link set \$NIC_TEST up}
			{ip link set mtu 7000 \$NIC_TEST}
			{ip addr add "$VM_IP4_PREFIX$i"/"$VM_IP4_MASK_LEN" dev \$NIC_TEST}
			{ip addr add "$VM_IP6_PREFIX$i"/"$VM_IP6_MASK_LEN" dev \$NIC_TEST}
			{ip a}
			{timeout 60s bash -c \"until ping -c1 192.100.23.100\; do sleep 5\; done\"}
			{ip addr flush dev \$NIC_TEST}
		)
		vmsh cmd_set "$VM1" "${cmd[*]}" >/dev/null
		if [ $? -ne 0 ];then
			echo "ERROR: Failed on $vf_mac"
			exit 1
		fi

		if ! deatch_vf_from_vm "$PF_ethx" 0 "$i" "$VM1"; then
			echo "ERROR: Failed to detach $PF_ethx from $VM1"
			exit 1
		fi
		echo "attach/detach mac($vf_mac) to $VM1"

	done
	((attempt++))
	echo "===> Round$attempt execute successfully!"
done
