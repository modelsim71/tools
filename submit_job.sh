#!/bin/bash

# enviroment
SCRIPT_DIR=$(pwd -P)
BASE_PATH=$(dirname "$SCRIPT_DIR")

#parameters
OPTS=()
SOPTS=()
COPTS=()
PARAMS=(
"--arch=x86_64"
"--retention-tag=active+1"
"--product=cpe:/o:redhat:enterprise_linux"
"--ks-meta=redhat_ca_cert no_networks"
"--param=SET_DMESG_CHECK_KEY=yes"
"--param=NAY=yes"
"--k-opts=selinux=0 enforcing=0"
"--k-opts-post=selinux=0 enforcing=0"
)
COMMAND=""
TOPO=""

#options
NEED_IDLE=yes
IDLE=no
LOC=(driver-Prototype--bj1 driver-Prototype--bj2 driver-Prototype)

#functions
search_available_system()
{
	local opts=("${@}")
	local raw_info=""
	raw_info=$(./parse_netqe_nic_info.sh --raw "${opts[@]}")
	awk -v t="${opts[*]}" '{
		split(t, opts, " ")
		f1 = $3
		for (i = 1; i <= length(opts); i++) {
			if (opts[i] ~ "--driver") {
				f2 = $4
			}
			if (opts[i] == "--model") {
				f3 = $6
			}
			if (opts[i] == "--speed") {
				f4 = $7
			}
		}
		f5=$12
		print f1"|"f2"|"f3"|"f4"|"f5
	}' <<< "$raw_info" | sort -u
}

search_idle_system()
{
	local status="" result=""
	local idle=()

	for i in $1; do
		name=$(echo "$i" | awk -F '|' '{print $1}')
		status=$(bkr system-status "$name" --format=json)
		result=$(echo "$status" | jq 'select(.current_reservation == null and .current_loan == null)')
		[ -n "$result" ] && idle+=($i)
	done
	echo "${idle[@]}"
}

Usage()
{
	cat <<- END
	Tools for submitting job

	Input options:
	-D, --distro        Distro kernel
	-B, --brew          Brew kernel
	-M, --match         Match system information
	-U, --unmatch       Unmatch system information
	-d, --driver        Match nic driver information
	-m, --model         Match nic model information
	-s, --speed         Match nic speed information
	-c, --num           Match nic number
	-T, --test          Test case
	-f					Force submit
	-i 					Need idle
	--wb                Job white board
	--url               Fetch url

	Examples:
	# optical module eeprom extend info
	./submit_job.sh -D RHEL-8.10.0-20231121.1 --wb eeprom --match \.\*driver-Prototype \\
	--test nic/functions/ethtool/sanity --unmatch wsfd-netdev \\
	-- --param=RUN_FUNC=eeprom_extended_info

	# nic consistent via leapp upgrade
	./submit_job.sh -D RHEL-8.10.0-20231214.0 --wb leapp-810-ctc1 --match \.\*driver-Prototype \\
	--test nic/functions/nic_driver_info,nic/functions/update_via_leapp,nic/functions/nic_driver_info \\
	-- --param=ORIGIN_VERSION=8.10 --param=TARGET_VERSION=9.4
	END
}

progname=${0##*/}

_at=$(getopt -o D:B:M:U:d:m:s:c:T:fih \
	--long distro: \
	--long brew: \
	--long match: \
	--long unmatch: \
	--long driver: \
	--long model: \
	--long speed: \
	--long num: \
	--long wb: \
	--long url: \
	--long test: \
	--long help \
	-n "$progname" -- "$@")
eval set -- "$_at"

while true; do
	case "$1" in
	-D|--distro)       distro="$2"; shift 2;;
	-B|--brew)         PARAMS+=("--brew=$2"); shift 2;;
	-d|--driver)       OPTS+=("--driver $2"); shift 2;;
	-m|--model)        OPTS+=("--model $2"); shift 2;;
	-s|--speed)        OPTS+=("--speed $2"); shift 2;;
	-c|--num)          OPTS+=("--num $2"); shift 2;;
	-M|--match)        OPTS+=("--match $2"); shift 2;;
	-U|--unmatch)      OPTS+=("--unmatch $2"); shift 2;;
	-T|--test)         test="$2"; shift 2;;
	--wb)              PARAMS+=("--wb-comment=$2"); shift 2;;
	--url)             fetch_url="$2"; shift 2;;
	-f)                FORCE_SUBMIT="yes"; shift 1;;
	-i)                NEED_IDLE="yes"; shift 1;;
	--)                shift; break;;
	-h|--help)         Usage; shift 1; exit 0;;
	esac
done


if [[ -z $distro ]]; then
	echo ":::ERROR::: distro must be exist!"
	exit 1
else
	MAJOR_VER=$(echo "$distro" | awk -F"-" '{print $2}' |  awk -F"." '{print $1}')
	MINOR_VER=$(echo "$distro" | awk -F"-" '{print $2}' |  awk -F"." '{print $1}')
	if [ "$MAJOR_VER" -le 7 ];then
		PARAMS+=("--variant=Server")
	else
		PARAMS+=("--variant=baseos")
	fi

	if [ "$MAJOR_VER" -ge 9 ]; then
		COMMAND+="update-crypto-policies --set LEGACY;"
	fi
fi

if [[ -z $fetch_url ]]; then
	PARAMS+=("--fetch-url=kernel,https://gitlab.cee.redhat.com/kernel-qe/kernel/-/archive/master/kernel-master.tar.bz2")
else
	PARAMS+=("--fetch-url=$fetch_url")
fi

if [[ -z $test ]]; then
	echo ":::ERROR::: test must be exist!"
	exit 1
else
	[ -f tasks.list ] && rm -rf tasks.list
        touch tasks.list
	IFS=',' read -ra test <<< "$test"
	for t in "${test[@]}"; do
		pushd "$BASE_PATH/$t" > /dev/null 2>&1
		lstest -t 4h >> "$SCRIPT_DIR"/tasks.list
		popd > /dev/null 2>&1
	done

	if ! grep -q "update_via_leapp" tasks.list ; then
		PARAMS+=("--kdump=netqe-bj.usersys.redhat.com:/home/kdump/vmcore")
		COMMAND+=("grubby --args=net.naming-scheme=rhel-$MAJOR_VER.$MINOR_VER --update-kernel=ALL;")
	fi
fi

if [[ ${#OPTS[@]} -eq 0 ]]; then
	echo ":::ERROR::: match or driver or model or speed must be exist!"
	exit 1
else
	for opt in "${OPTS[@]}"; do
		key=${opt%% *}
		value=${opt##* }

		if [[ $value == *";"* ]]; then
			SOPTS+=($key "$([[ -z "${value%%;*}" ]] && echo "any" || echo "${value%%;*}")")
			COPTS+=($key "$([[ -z "${value##*;}" ]] && echo "any" || echo "${value##*;}")")
			TOPO="multiHost"
		else
			SOPTS+=("$key" "$value")
			COPTS+=("$key" any)
		fi
	done
fi

if [ -n "$COMMAND" ] ; then
	PARAMS+=("--cmd-and-reboot=$COMMAND")
fi

if [ -n "$TOPO" ]; then
	PARAMS+=("--topo=multiHost.1.1")
fi

if [ -z "$TOPO" ]; then
	avails=$(search_available_system "${SOPTS[@]}")
	if [ -z "$avails" ] ; then
		echo ":::WARN::: no available system!"
		exit 1
	fi

	if [ "$IDLE" = "yes" ] ; then
		idles=$(search_idle_system "$avails")
		if [ -z "$idles" ] && [ "$FORCE_SUBMIT" = "no" ] ; then
				echo ":::WARN::: no idle system!"
				exit 1
		fi
		[ -z "$idles" ] && hosts=$avails || hosts=$idles
	else
		hosts=$avails
	fi

	for host in $hosts; do
		name=$(echo "$host" | awk -F '|' '{print $1}')
		systype=$(echo "$host" | awk -F '|' '{print $5}' | awk -F '-' '{print $2}')

		driver=$(echo "$host" | awk -F '|' '{print $2}')
		[ -n "$driver" ] && PARAMS+=("--param=NIC_DRIVER=$driver ")

		model=$(echo "$host" | awk -F '|' '{print $3}')
		[ -n "$model" ] && PARAMS+=("--param=NIC_MODEL=$model")

		speed=$(echo "$host" | awk -F '|' '{print $4}' | sed 's/[^0-9]//g')
		[ -n "$speed" ] && PARAMS+=("--param=NIC_SPEED=$speed")

		runtest "$distro" --machine="$name" --systype="$systype" "${PARAMS[@]}" "$@" < tasks.list
	done

else
	if [ $NEED_IDLE = "no" ] ; then
		echo ":::ERROR::: multihost topo need availble system!"
		exit 1
	fi

	s_avail=$(search_available_system "${SOPTS[@]}")
	c_avail=$(search_available_system "${COPTS[@]}")
	if [ -z "$s_avail" ] || [ -z "$c_avail" ] ; then
		echo ":::WARNING::: no available system!!!"
		exit 1
	fi

	s_idle=$(search_idle_system "$s_avail")
	c_idle=$(search_idle_system "$c_avail")

	declare -A s_loc c_loc

	for loc in "${LOC[@]}" ; do
		s_loc[$loc]=$(echo "$s_avail" | grep -w "$loc")
		c_loc[$loc]=$(echo "$c_avail" | grep -w "$loc")

		server=$(echo "$s_idle" | grep -w "$loc")
		client=$(echo "$c_idle" | grep -w "$loc")

		if [[ -n "$server" && -n "$client" ]]; then
			break
		fi
	done

	if [[ -n "$server" && -n "$client" ]]; then
		server=$(echo "$server" | head -n1)
		name=$(echo "$server" | awk -F '|' '{print $1}')
		client=$(echo "$client" | grep -v "$name" | head -n1)
	else
		if [ "$FORCE_SUBMIT" = "no" ]; then
			echo ":::WARNING::: no idle system!!!"
			exit 1
		fi

		for loc in "${LOC[@]}" ; do
			echo "sloc ${s_loc[$loc]} cloc ${c_loc[$loc]}"
			if [[ -z "${s_loc[$loc]}" && -n "${c_loc[$loc]}" ]]; then
				client=$(echo "${c_loc[$loc]}" | head -n1)
				name=$(echo "$client" | awk -F '|' '{print $1}')
				server=$(echo "${s_loc[$loc]}" | grep -v "$name" | head -n1)
			elif [[ -n "${s_loc[$loc]}" && -z "${c_loc[$loc]}" ]]; then
				server=$(echo "${s_loc[$loc]}" | head -n1)
				name=$(echo "$server" | awk -F '|' '{print $1}')
				client=$(echo "${c_loc[$loc]}" | grep -v "$name" | head -n1)
			else
				server=$(echo "${s_loc[$loc]}" | head -n1)
				name=$(echo "$server" | awk -F '|' '{print $1}')
				client=$(echo "${c_loc[$loc]}" | grep -v "$name" | head -n1)
			fi
			echo "server $server client $client"
			if [ -n "$server" ] && [ -n "$client" ]; then
				break
			fi
		done
	fi

	if [[ -z "$server" || -z "$client" ]]; then
		echo ":::WARNING::: no available system!!!"
		exit 1
	fi

	s_name=$(echo "$server" | awk -F '|' '{print $1}')
	s_systype=$(echo "$server" | awk -F '|' '{print $5}' | awk -F '-' '{print $2}')

	c_name=$(echo "$client" | awk -F '|' '{print $1}')
	c_systype=$(echo "$client" | awk -F '|' '{print $5}' | awk -F '-' '{print $2}')

	s_driver=$(echo "$server" | awk -F '|' '{print $2}')
	c_driver=$(echo "$client" | awk -F '|' '{print $2}')
	if [ -n "$s_driver" ] && [ -n "$c_driver" ]; then
		PARAMS+=("--param=mh-NIC_DRIVER=$s_driver,$c_driver ")
	fi

	s_model=$(echo "$server" | awk -F '|' '{print $3}')
	c_model=$(echo "$client" | awk -F '|' '{print $3}')
	if [ -n "$s_model" ] && [ -n "$c_model" ]; then
		PARAMS+=("--param=mh-NIC_MODEL=$s_model,$c_model")
	fi

	s_speed=$(echo "$info" | awk -F '|' '{print $4}' | sed 's/[^0-9]//g')
	c_speed=$(echo "$info" | awk -F '|' '{print $4}' | sed 's/[^0-9]//g')
	if [ -n "$s_speed" ] && [ -n "$c_speed" ]; then
		PARAMS+=("--param=mh-NIC_SPEED=$s_speed,$c_speed")
	fi

	runtest "$distro" --machine="$s_name,$c_name" --systype="$s_systype,$c_systype" "${PARAMS[@]}" "$@"  < tasks.list
fi

rm tasks.list

